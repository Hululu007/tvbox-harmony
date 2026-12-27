package hiker;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.Arrays;
import java.util.Base64;
import java.util.Iterator;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.PublicKey;
import java.security.SecureRandom;
import java.security.spec.ECGenParameterSpec;
import java.security.spec.X509EncodedKeySpec;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.zip.Deflater;
import java.util.zip.GZIPInputStream;
import java.util.zip.Inflater;
import java.util.zip.GZIPOutputStream;

import javax.crypto.Cipher;
import javax.crypto.KeyAgreement;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import javax.net.ssl.HttpsURLConnection;

import org.mozilla.javascript.Context;
import org.mozilla.javascript.Scriptable;
import org.mozilla.javascript.ScriptableObject;
import org.mozilla.javascript.Undefined;

/**
 * 受限 Java API 兼容层（D3 安全沙箱）：
 *
 * 真实海阔规则的部分子页面（如 Mino / dsx）使用 Rhino 的 java.* / javax.* 桥接做
 * ECDH / HKDF / HMAC / AES-GCM / SHA-256 / BigInteger。本类只通过 __hiker('javacompat', ...)
 * 暴露白名单内的纯字节与加密原语，返回 JS 原生数组/字符串/Map，绝不向脚本暴露
 * java.lang.*、反射、文件、ClassLoader、Runtime、任意网络连接。
 */
public final class HikerJavaCompat {
    private static final int MAX_KEYS = 64;
    private static final SecureRandom RNG = new SecureRandom();
    private static final Map<String, PrivateKey> EC_PRIVATES = new ConcurrentHashMap<String, PrivateKey>();

    // 受控大字节缓冲句柄（脚本只持有外观对象，不暴露 Java 数组）
    private static final int MAX_HANDLES = 8192;
    private static final long MAX_HANDLE_BYTES = 192L * 1024 * 1024;
    private static final int MAX_STREAM_BYTES = 160 * 1024 * 1024;
    private static final int SMALL_BYTES = 2048;
    private static final Map<Integer, byte[]> HANDLES = new LinkedHashMap<Integer, byte[]>();
    private static long HANDLE_BYTES = 0;
    private static int NEXT_HANDLE = 1;
    private static final Map<Integer, Cipher> CIPHERS = new LinkedHashMap<Integer, Cipher>();
    private static int NEXT_CIPHER = 1;
    private static final Map<Integer, StreamHandle> STREAMS = new LinkedHashMap<Integer, StreamHandle>();
    private static int NEXT_STREAM = 1;
    private static final Map<Integer, ByteArrayOutputStream> BOS = new LinkedHashMap<Integer, ByteArrayOutputStream>();
    private static int NEXT_BOS = 1;

    private static final class StreamHandle {
        HttpURLConnection conn;
        InputStream in;
        int status;
        Map<String, Object> headers;
        long total;
    }

    /** 大字节数组的 JS 外观：支持 length / 下标读写，不暴露任何 Java 对象 */
    public static final class JsBytes extends ScriptableObject {
        private static final long serialVersionUID = 1L;
        int handleId;
        byte[] data;

        JsBytes() {}

        JsBytes(int id, byte[] d) { handleId = id; data = d; }

        @Override public String getClassName() { return "HikerBytes"; }

        @Override public Object get(String name, Scriptable start) {
            if ("length".equals(name)) return Integer.valueOf(data.length);
            if ("__hbytes".equals(name)) return Boolean.TRUE;
            if ("__id".equals(name)) return Integer.valueOf(handleId);
            return super.get(name, start);
        }

        @Override public Object get(int index, Scriptable start) {
            if (index < 0 || index >= data.length) return Undefined.instance;
            return Double.valueOf(data[index]);
        }

        @Override public Object getDefaultValue(Class<?> typeHint) {
            if (typeHint == String.class) return "[object HikerBytes]";
            return super.getDefaultValue(typeHint);
        }

        @Override public boolean has(String name, Scriptable start) {
            if ("length".equals(name) || "__hbytes".equals(name) || "__id".equals(name)) return true;
            return super.has(name, start);
        }

        @Override public boolean has(int index, Scriptable start) {
            return index >= 0 && index < data.length;
        }

        @Override public void put(String name, Scriptable start, Object value) {
            // 只读元信息，不写
        }

        @Override public void put(int index, Scriptable start, Object value) {
            if (index < 0 || index >= data.length || value == null || value instanceof Undefined) return;
            double d = value instanceof Number ? ((Number) value).doubleValue() : Context.toNumber(value);
            data[index] = (byte) ((int) d);
        }

        @Override public Object[] getIds() { return new Object[0]; }

        @Override public String toString() { return "[object HikerBytes]"; }
    }

    private static synchronized int registerHandle(byte[] data) {
        int id = NEXT_HANDLE++;
        HANDLES.put(Integer.valueOf(id), data);
        HANDLE_BYTES += data.length;
        Iterator<Map.Entry<Integer, byte[]>> it = HANDLES.entrySet().iterator();
        while (it.hasNext() && (HANDLES.size() > MAX_HANDLES || HANDLE_BYTES > MAX_HANDLE_BYTES)) {
            Map.Entry<Integer, byte[]> e = it.next();
            if (e.getKey().intValue() == id) continue;
            HANDLE_BYTES -= e.getValue().length;
            it.remove();
        }
        return id;
    }

    private static synchronized byte[] handle(int id) {
        byte[] b = HANDLES.get(Integer.valueOf(id));
        if (b == null) throw new IllegalArgumentException("字节缓冲已释放");
        return b;
    }

    private static byte[] bytesArg(Map<String, Object> p, String hidKey, String dataKey) {
        int hid = intOf(p.get(hidKey), 0);
        if (hid > 0) return handle(hid);
        return jsBytes(p.get(dataKey));
    }

    private static StreamHandle stream(int id) {
        synchronized (STREAMS) {
            StreamHandle sh = STREAMS.get(Integer.valueOf(id));
            if (sh == null) throw new IllegalArgumentException("网络流已关闭");
            return sh;
        }
    }

    private static Cipher cipherOf(int id) {
        synchronized (CIPHERS) {
            Cipher c = CIPHERS.get(Integer.valueOf(id));
            if (c == null) throw new IllegalArgumentException("Cipher 未创建");
            return c;
        }
    }

    private static ByteArrayOutputStream bosOf(int id) {
        synchronized (BOS) {
            ByteArrayOutputStream b = BOS.get(Integer.valueOf(id));
            if (b == null) throw new IllegalArgumentException("输出流未创建");
            return b;
        }
    }

    private static String mapCipherAlg(String alg) {
        String upper = alg == null ? "" : alg.trim().toUpperCase(Locale.ROOT);
        if (upper.startsWith("AES/")) {
            if (upper.contains("/CTR")) return "AES/CTR/NoPadding";
            if (upper.contains("/GCM")) return "AES/GCM/NoPadding";
            if (upper.contains("/CBC")) return upper.contains("NOPADDING") ? "AES/CBC/NoPadding" : "AES/CBC/PKCS5Padding";
            if (upper.contains("/ECB")) return upper.contains("NOPADDING") ? "AES/ECB/NoPadding" : "AES/ECB/PKCS5Padding";
            throw new IllegalArgumentException("不支持的 AES 模式: " + alg);
        }
        if (upper.startsWith("RSA")) {
            return upper.contains("OAEP") ? "RSA/ECB/OAEPWithSHA-1AndMGF1Padding" : "RSA/ECB/PKCS1Padding";
        }
        throw new IllegalArgumentException("不支持的 Cipher 算法: " + alg);
    }

    private static boolean within(File root, File target) {
        String r = root.getPath();
        String t = target.getPath();
        return t.equals(r) || t.startsWith(r + File.separator);
    }

    private static File allowedFile(String p) {
        String s = p == null ? "" : p.trim();
        if (s.isEmpty()) throw new IllegalArgumentException("非法文件路径");
        File target;
        if (s.startsWith("hiker://files/")) {
            target = HikerStore.resolvePublic(s);
            if (target == null) throw new IllegalArgumentException("路径越界");
        } else if (s.startsWith("file://")) {
            target = new File(s.substring("file://".length()));
        } else {
            target = new File(s);
        }
        File canon;
        try {
            canon = target.getCanonicalFile();
        } catch (Exception e) {
            throw new IllegalArgumentException("路径非法");
        }
        File filesRoot, tmpRoot;
        try {
            filesRoot = HikerStore.getFilesDir().getCanonicalFile();
            tmpRoot = new File(HikerStore.getRootDir(), "tmp").getCanonicalFile();
        } catch (Exception e) {
            throw new IllegalArgumentException("根目录不可用");
        }
        if (within(filesRoot, canon) || within(tmpRoot, canon)) return canon;
        throw new IllegalArgumentException("文件路径不在允许目录内");
    }

    private static String relPath(Object o) {
        if (o == null) return "";
        if (o instanceof Map) {
            Object p = ((Map<?, ?>) o).get("_p");
            if (p != null) return String.valueOf(p);
            Object p2 = ((Map<?, ?>) o).get("path");
            if (p2 != null) return String.valueOf(p2);
        }
        return String.valueOf(o);
    }

    private HikerJavaCompat() {}

    /** args: [op, payload]；返回仅含 JS 原生类型的值 */
    public static Object call(Object opObj, Object payload) {
        String op = opObj == null ? "" : String.valueOf(opObj);
        @SuppressWarnings("unchecked")
        Map<String, Object> p = payload instanceof Map ? (Map<String, Object>) payload
            : new LinkedHashMap<String, Object>();
        try {
            switch (op) {
                case "base64Encode":
                    return java.util.Base64.getEncoder().encodeToString(jsBytes(p.get("b")));
                case "base64Decode": {
                    String s = str(p.get("s")).trim();
                    try {
                        return bytesToJs(java.util.Base64.getDecoder().decode(s));
                    } catch (Exception e) {
                        try {
                            return bytesToJs(java.util.Base64.getMimeDecoder().decode(s));
                        } catch (Exception e2) {
                            return bytesToJs(java.util.Base64.getUrlDecoder().decode(s));
                        }
                    }
                }
                case "gzip": {
                    byte[] raw = jsBytes(p.get("b"));
                    if (raw.length > HikerHttp.MAX_RESPONSE_BYTES) {
                        throw new IllegalArgumentException("gzip 输入超限");
                    }
                    ByteArrayOutputStream bos = new ByteArrayOutputStream();
                    try (GZIPInputStream gis = new GZIPInputStream(new ByteArrayInputStream(raw))) {
                        byte[] buf = new byte[8192];
                        int n, total = 0;
                        while ((n = gis.read(buf)) > 0) {
                            total += n;
                            if (total > HikerHttp.MAX_RESPONSE_BYTES) {
                                throw new IllegalArgumentException("gzip 输出超限");
                            }
                            bos.write(buf, 0, n);
                        }
                    }
                    return bytesToJs(bos.toByteArray());
                }
                case "deflateBytes": {
                    byte[] in = jsBytes(p.get("data"));
                    if (in.length > HikerHttp.MAX_RESPONSE_BYTES) throw new IllegalArgumentException("deflate 输入超限");
                    int level = intOf(p.get("level"), Deflater.DEFAULT_COMPRESSION);
                    boolean raw = intOf(p.get("raw"), 0) != 0;
                    Deflater def = new Deflater(level, raw);
                    def.setInput(in);
                    def.finish();
                    ByteArrayOutputStream bos = new ByteArrayOutputStream();
                    byte[] buf = new byte[8192];
                    int guard = 0;
                    while (!def.finished() && guard++ < 1000000) {
                        int n = def.deflate(buf);
                        if (n > 0) bos.write(buf, 0, n);
                        else if (def.needsInput()) break;
                    }
                    def.end();
                    return bytesToJs(bos.toByteArray());
                }
                case "inflateBytes": {
                    byte[] in = jsBytes(p.get("data"));
                    if (in.length > HikerHttp.MAX_RESPONSE_BYTES) throw new IllegalArgumentException("inflate 输入超限");
                    boolean raw = intOf(p.get("raw"), 0) != 0;
                    Inflater inf = new Inflater(raw);
                    inf.setInput(in);
                    ByteArrayOutputStream bos = new ByteArrayOutputStream();
                    byte[] buf = new byte[8192];
                    int guard = 0;
                    try {
                        while (!inf.finished() && guard++ < 1000000) {
                            int n = inf.inflate(buf);
                            if (n > 0) {
                                if (bos.size() + n > HikerHttp.MAX_RESPONSE_BYTES) throw new IllegalArgumentException("inflate 输出超限");
                                bos.write(buf, 0, n);
                            } else if (inf.needsInput() || inf.needsDictionary()) break;
                        }
                    } finally {
                        inf.end();
                    }
                    return bytesToJs(bos.toByteArray());
                }
                case "cipher": {
                    String alg = str(p.get("alg"));
                    int mode = intOf(p.get("mode"), Cipher.DECRYPT_MODE);
                    int cmode = mode == Cipher.ENCRYPT_MODE ? Cipher.ENCRYPT_MODE : Cipher.DECRYPT_MODE;
                    byte[] data = jsBytes(p.get("data"));
                    String upper = alg.toUpperCase(Locale.ROOT);
                    if (upper.startsWith("RSA")) {
                        String jceAlg = upper.contains("OAEP") ? "RSA/ECB/OAEPWithSHA-1AndMGF1Padding"
                            : "RSA/ECB/PKCS1Padding";
                        byte[] der = hexBytes(str(p.get("pubDerHex")));
                        if (der.length == 0) der = jsBytes(p.get("pub"));
                        if (der.length == 0) throw new IllegalArgumentException("RSA 公钥为空");
                        PublicKey pub = KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(der));
                        Cipher cipher = Cipher.getInstance(jceAlg);
                        cipher.init(cmode, pub);
                        return bytesToJs(cipher.doFinal(data));
                    }
                    if (upper.startsWith("AES")) {
                        String jceAlg = mapCipherAlg(alg);
                        byte[] key = bytesArg(p, "keyHid", "key");
                        if (key.length != 16 && key.length != 24 && key.length != 32) {
                            throw new IllegalArgumentException("AES 密钥长度错误");
                        }
                        byte[] iv = p.get("ivHid") != null && intOf(p.get("ivHid"), 0) > 0
                            ? handle(intOf(p.get("ivHid"), 0)) : jsBytes(p.get("iv"));
                        Cipher cipher = Cipher.getInstance(jceAlg);
                        if (jceAlg.contains("GCM")) {
                            if (iv.length != 12) throw new IllegalArgumentException("AES-GCM IV 长度错误");
                            cipher.init(cmode, new SecretKeySpec(key, "AES"),
                                new GCMParameterSpec(intOf(p.get("tagLen"), 128), iv));
                        } else if (jceAlg.contains("CBC") || jceAlg.contains("CTR")) {
                            if (iv.length != 16) throw new IllegalArgumentException("AES-CBC/CTR IV 长度错误");
                            cipher.init(cmode, new SecretKeySpec(key, "AES"), new IvParameterSpec(iv));
                        } else {
                            cipher.init(cmode, new SecretKeySpec(key, "AES"));
                        }
                        return bytesToJs(cipher.doFinal(data));
                    }
                    throw new IllegalArgumentException("不支持的 Cipher 算法: " + alg);
                }
                case "httpBytes": {
                    String url = str(p.get("url"));
                    String lower = url.toLowerCase(Locale.ROOT);
                    if (!lower.startsWith("http://") && !lower.startsWith("https://")) {
                        throw new IllegalArgumentException("仅允许 http/https 网络请求");
                    }
                    String method = str(p.get("method"));
                    if (method.isEmpty()) method = "GET";
                    method = method.toUpperCase(Locale.ROOT);
                    int timeout = Math.min(HikerHttp.MAX_TIMEOUT_MS, Math.max(1000, intOf(p.get("timeout"), 10000)));
                    HttpURLConnection conn = (HttpURLConnection) new URL(url).openConnection();
                    try {
                        if (conn instanceof HttpsURLConnection) {
                            ((HttpsURLConnection) conn).setSSLSocketFactory(HikerHttp.trustedSocketFactory());
                        }
                        conn.setRequestMethod(method);
                        conn.setConnectTimeout(timeout);
                        conn.setReadTimeout(timeout);
                        conn.setInstanceFollowRedirects(true);
                        if (p.get("headers") instanceof Map) {
                            for (Map.Entry<?, ?> e : ((Map<?, ?>) p.get("headers")).entrySet()) {
                                if (e.getKey() != null && e.getValue() != null) {
                                    conn.setRequestProperty(String.valueOf(e.getKey()), String.valueOf(e.getValue()));
                                }
                            }
                        }
                        byte[] reqBody = jsBytes(p.get("body"));
                        if (reqBody.length > 0) {
                            conn.setDoOutput(true);
                            try (OutputStream os = conn.getOutputStream()) {
                                os.write(reqBody);
                            }
                        }
                        int status = conn.getResponseCode();
                        InputStream is = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
                        ByteArrayOutputStream bos = new ByteArrayOutputStream();
                        if (is != null) {
                            try (InputStream in = is) {
                                byte[] buf = new byte[8192];
                                int n, total = 0;
                                while ((n = in.read(buf)) > 0) {
                                    total += n;
                                    if (total > HikerHttp.MAX_RESPONSE_BYTES) {
                                        throw new IOException("response body exceeds limit");
                                    }
                                    bos.write(buf, 0, n);
                                }
                            }
                        }
                        Map<String, Object> out = new LinkedHashMap<String, Object>();
                        out.put("status", Integer.valueOf(status));
                        out.put("bodyHex", toHex(bos.toByteArray()));
                        out.put("headers", conn.getHeaderFields());
                        return out;
                    } catch (Exception e) {
                        conn.disconnect();
                        throw e;
                    }
                }
                case "randomBytes":
                    return bytesToJs(randomBytes(intOf(p.get("n"), 16)));
                case "utf8Bytes":
                    return bytesToJs(str(p.get("s")).getBytes(StandardCharsets.UTF_8));
                case "utf8String":
                    return new String(jsBytes(p.get("b")), StandardCharsets.UTF_8);
                case "digest": {
                    String alg = normalizeDigest(str(p.get("alg")));
                    if (alg == null) throw new IllegalArgumentException("不支持的摘要算法");
                    return bytesToJs(MessageDigest.getInstance(alg).digest(jsBytes(p.get("b"))));
                }
                case "hmac": {
                    String alg = normalizeHmac(str(p.get("alg")));
                    if (alg == null) throw new IllegalArgumentException("不支持的 HMAC 算法");
                    byte[] key = jsBytes(p.get("key"));
                    if (key.length == 0) throw new IllegalArgumentException("HMAC 密钥为空");
                    Mac mac = Mac.getInstance(alg);
                    mac.init(new SecretKeySpec(key, alg));
                    return bytesToJs(mac.doFinal(jsBytes(p.get("msg"))));
                }
                case "ecGen": {
                    KeyPairGenerator kpg = KeyPairGenerator.getInstance("EC");
                    kpg.initialize(new ECGenParameterSpec("secp256r1"));
                    KeyPair kp = kpg.generateKeyPair();
                    String token = UUID.randomUUID().toString();
                    if (EC_PRIVATES.size() >= MAX_KEYS) EC_PRIVATES.clear();
                    EC_PRIVATES.put(token, kp.getPrivate());
                    byte[] uncompressed = kp.getPublic().getEncoded();
                    // X.509 SubjectPublicKeyInfo: 前缀 23 字节 + 04 + 32 + 32
                    int off = uncompressed.length - 65;
                    if (off < 0 || uncompressed[off] != 4) throw new IllegalStateException("EC 公钥格式异常");
                    byte[] x = new byte[32], y = new byte[32];
                    System.arraycopy(uncompressed, off + 1, x, 0, 32);
                    System.arraycopy(uncompressed, off + 33, y, 0, 32);
                    Map<String, Object> out = new LinkedHashMap<String, Object>();
                    out.put("priv", token);
                    out.put("pubX", bytesToJs(x));
                    out.put("pubY", bytesToJs(y));
                    return out;
                }
                case "ecdh": {
                    PrivateKey priv = EC_PRIVATES.get(str(p.get("priv")));
                    if (priv == null) throw new IllegalArgumentException("EC 私钥不存在");
                    byte[] bx = hexBytes(str(p.get("xHex")));
                    byte[] by = hexBytes(str(p.get("yHex")));
                    if (bx.length != 32 || by.length != 32) throw new IllegalArgumentException("EC 公钥坐标长度错误");
                    java.security.spec.ECPoint point = new java.security.spec.ECPoint(
                        new java.math.BigInteger(1, bx), new java.math.BigInteger(1, by));
                    java.security.AlgorithmParameters ap = java.security.AlgorithmParameters.getInstance("EC");
                    ap.init(new ECGenParameterSpec("secp256r1"));
                    java.security.spec.ECParameterSpec spec = ap.getParameterSpec(java.security.spec.ECParameterSpec.class);
                    java.security.PublicKey pub = java.security.KeyFactory.getInstance("EC")
                        .generatePublic(new java.security.spec.ECPublicKeySpec(point, spec));
                    KeyAgreement ka = KeyAgreement.getInstance("ECDH");
                    ka.init(priv);
                    ka.doPhase(pub, true);
                    return bytesToJs(fixed32(ka.generateSecret()));
                }
                case "aesGcmDecrypt": {
                    byte[] key = hexBytes(str(p.get("keyHex")));
                    byte[] iv = jsBytes(p.get("iv"));
                    byte[] ct = jsBytes(p.get("ct"));
                    if (key.length != 16 && key.length != 24 && key.length != 32) {
                        throw new IllegalArgumentException("AES 密钥长度错误");
                    }
                    if (iv.length != 12) throw new IllegalArgumentException("AES-GCM IV 长度错误");
                    Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
                    cipher.init(Cipher.DECRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, iv));
                    return bytesToJs(cipher.doFinal(ct));
                }
                case "aesCbc": {
                    int mode = intOf(p.get("mode"), 2);
                    byte[] key = jsBytes(p.get("key"));
                    byte[] iv = jsBytes(p.get("iv"));
                    byte[] data = jsBytes(p.get("data"));
                    if (key.length != 16 && key.length != 24 && key.length != 32) {
                        throw new IllegalArgumentException("AES 密钥长度错误");
                    }
                    if (iv.length != 16) throw new IllegalArgumentException("AES-CBC IV 长度错误");
                    Cipher cipher = Cipher.getInstance("AES/CBC/PKCS5Padding");
                    cipher.init(mode == 1 ? Cipher.ENCRYPT_MODE : Cipher.DECRYPT_MODE,
                        new SecretKeySpec(key, "AES"), new javax.crypto.spec.IvParameterSpec(iv));
                    return bytesToJs(cipher.doFinal(data));
                }
                case "rsaEncrypt": {
                    byte[] der = jsBytes(p.get("pub"));
                    byte[] data = jsBytes(p.get("data"));
                    PublicKey pub = KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(der));
                    Cipher cipher = Cipher.getInstance("RSA/ECB/PKCS1Padding");
                    cipher.init(Cipher.ENCRYPT_MODE, pub);
                    return bytesToJs(cipher.doFinal(data));
                }
                case "bigint": {
                    String mode = str(p.get("mode"));
                    if ("random".equals(mode)) {
                        int bits = Math.max(8, Math.min(intOf(p.get("bits"), 120), 512));
                        byte[] b = new byte[(bits + 7) / 8];
                        RNG.nextBytes(b);
                        b[0] &= (byte) (0xFF >>> (8 - (bits % 8 == 0 ? 8 : bits % 8)));
                        return new java.math.BigInteger(1, b).toString(16);
                    }
                    if ("fromBytes".equals(mode)) {
                        return new java.math.BigInteger(intOf(p.get("signum"), 1), jsBytes(p.get("b"))).toString(16);
                    }
                    if ("fromHex".equals(mode)) {
                        return new java.math.BigInteger(str(p.get("hex")), 16).toString(16);
                    }
                    if ("fromDec".equals(mode)) {
                        String dec = str(p.get("dec"));
                        if (dec.isEmpty()) dec = "0";
                        return new java.math.BigInteger(dec, 10).toString(16);
                    }
                    if ("testBit".equals(mode)) {
                        return Boolean.valueOf(new java.math.BigInteger(str(p.get("a")), 16)
                            .testBit(intOf(p.get("n"), 0)));
                    }
                    if ("toBytes".equals(mode)) {
                        return bytesToJs(new java.math.BigInteger(str(p.get("a")), 16).toByteArray());
                    }
                    if ("toDec".equals(mode)) {
                        return new java.math.BigInteger(str(p.get("a")), 16).toString(10);
                    }
                    if ("add".equals(mode) || "subtract".equals(mode) || "multiply".equals(mode)
                        || "mod".equals(mode) || "modPow".equals(mode) || "divide".equals(mode)) {
                        java.math.BigInteger a = new java.math.BigInteger(str(p.get("a")), 16);
                        java.math.BigInteger b = new java.math.BigInteger(str(p.get("b")), 16);
                        java.math.BigInteger r;
                        if ("add".equals(mode)) r = a.add(b);
                        else if ("subtract".equals(mode)) r = a.subtract(b);
                        else if ("multiply".equals(mode)) r = a.multiply(b);
                        else if ("mod".equals(mode)) r = a.mod(b.abs());
                        else if ("divide".equals(mode)) r = a.divide(b);
                        else {
                            java.math.BigInteger m = new java.math.BigInteger(str(p.get("m")), 16);
                            r = a.modPow(b, m);
                        }
                        return r.toString(16);
                    }
                    throw new IllegalArgumentException("不支持的 BigInteger 模式");
                }
                // ---------------- 受控大字节缓冲 / 流 / 文件 / 有状态 Cipher ----------------
                case "bytesAlloc": {
                    int n = intOf(p.get("n"), 0);
                    if (n < 0 || n > MAX_STREAM_BYTES) throw new IllegalArgumentException("字节长度非法");
                    return bytesToJs(new byte[n]);
                }
                case "bytesToList": {
                    byte[] data = bytesArg(p, "hid", "data");
                    int off = intOf(p.get("off"), 0);
                    int len = intOf(p.get("len"), data.length - off);
                    if (off < 0 || len < 0 || off + len > data.length) throw new IllegalArgumentException("范围非法");
                    List<Integer> out = new ArrayList<Integer>(len);
                    for (int i = 0; i < len; i++) out.add(Integer.valueOf(data[off + i]));
                    return out;
                }
                case "arrayCopy": {
                    byte[] dst = handle(intOf(p.get("dHid"), 0));
                    byte[] src = intOf(p.get("sHid"), 0) > 0 ? handle(intOf(p.get("sHid"), 0)) : jsBytes(p.get("sArr"));
                    int sp = intOf(p.get("sp"), 0), dp = intOf(p.get("dp"), 0), len = intOf(p.get("len"), 0);
                    if (sp < 0 || dp < 0 || len < 0 || sp + len > src.length || dp + len > dst.length) {
                        throw new IllegalArgumentException("arraycopy 越界");
                    }
                    System.arraycopy(src, sp, dst, dp, len);
                    return null;
                }
                case "cipherNew": {
                    String jceAlg = mapCipherAlg(str(p.get("alg")));
                    Cipher cipher = Cipher.getInstance(jceAlg);
                    int id;
                    synchronized (CIPHERS) {
                        id = NEXT_CIPHER++;
                        CIPHERS.put(Integer.valueOf(id), cipher);
                        Iterator<Map.Entry<Integer, Cipher>> it = CIPHERS.entrySet().iterator();
                        while (CIPHERS.size() > 32 && it.hasNext()) {
                            if (it.next().getKey().intValue() == id) continue;
                            it.remove();
                        }
                    }
                    return Integer.valueOf(id);
                }
                case "cipherInit": {
                    Cipher cipher = cipherOf(intOf(p.get("h"), 0));
                    int mode = intOf(p.get("mode"), Cipher.DECRYPT_MODE) == Cipher.ENCRYPT_MODE
                        ? Cipher.ENCRYPT_MODE : Cipher.DECRYPT_MODE;
                    String upperAlg = cipher.getAlgorithm().toUpperCase(Locale.ROOT);
                    if (upperAlg.contains("RSA")) {
                        byte[] der = jsBytes(p.get("pub"));
                        if (der.length == 0) der = hexBytes(str(p.get("pubDerHex")));
                        if (der.length == 0) throw new IllegalArgumentException("RSA 公钥为空");
                        PublicKey pub = KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(der));
                        cipher.init(mode, pub);
                        return Boolean.TRUE;
                    }
                    byte[] key = bytesArg(p, "keyHid", "key");
                    if (key.length != 16 && key.length != 24 && key.length != 32) {
                        throw new IllegalArgumentException("AES 密钥长度错误");
                    }
                    SecretKeySpec ks = new SecretKeySpec(key, "AES");
                    byte[] iv = p.get("iv") != null || (p.get("ivHid") != null && intOf(p.get("ivHid"), 0) > 0)
                        ? bytesArg(p, "ivHid", "iv") : null;
                    if (upperAlg.contains("GCM")) {
                        if (iv == null || iv.length != 12) throw new IllegalArgumentException("AES-GCM IV 长度错误");
                        cipher.init(mode, ks, new GCMParameterSpec(intOf(p.get("tagLen"), 128), iv));
                    } else if (upperAlg.contains("CBC") || upperAlg.contains("CTR")) {
                        if (iv == null || iv.length != 16) throw new IllegalArgumentException("AES-CBC/CTR IV 长度错误");
                        cipher.init(mode, ks, new IvParameterSpec(iv));
                    } else {
                        cipher.init(mode, ks);
                    }
                    return Boolean.TRUE;
                }
                case "cipherUpdate5": {
                    Cipher cipher = cipherOf(intOf(p.get("h"), 0));
                    byte[] in = handle(intOf(p.get("inHid"), 0));
                    byte[] out = handle(intOf(p.get("outHid"), 0));
                    int inOff = intOf(p.get("inOff"), 0), len = intOf(p.get("len"), 0), outOff = intOf(p.get("outOff"), 0);
                    if (inOff < 0 || len < 0 || outOff < 0 || inOff + len > in.length) {
                        throw new IllegalArgumentException("update 范围非法");
                    }
                    byte[] seg = Arrays.copyOfRange(in, inOff, inOff + len);
                    byte[] res = cipher.update(seg);
                    int n = res == null ? 0 : res.length;
                    if (n > 0) {
                        if (outOff + n > out.length) throw new IllegalArgumentException("update 输出越界");
                        System.arraycopy(res, 0, out, outOff, n);
                    }
                    return Integer.valueOf(n);
                }
                case "cipherFinal5": {
                    Cipher cipher = cipherOf(intOf(p.get("h"), 0));
                    byte[] in = handle(intOf(p.get("inHid"), 0));
                    byte[] out = handle(intOf(p.get("outHid"), 0));
                    int inOff = intOf(p.get("inOff"), 0), len = intOf(p.get("len"), 0), outOff = intOf(p.get("outOff"), 0);
                    if (inOff < 0 || len < 0 || outOff < 0 || inOff + len > in.length) {
                        throw new IllegalArgumentException("doFinal 范围非法");
                    }
                    byte[] seg = Arrays.copyOfRange(in, inOff, inOff + len);
                    byte[] res = cipher.doFinal(seg);
                    int n = res == null ? 0 : res.length;
                    if (n > 0) {
                        if (outOff + n > out.length) throw new IllegalArgumentException("doFinal 输出越界");
                        System.arraycopy(res, 0, out, outOff, n);
                    }
                    return Integer.valueOf(n);
                }
                case "cipherFinal": {
                    Cipher cipher = cipherOf(intOf(p.get("h"), 0));
                    byte[] data = bytesArg(p, "hid", "data");
                    return bytesToJs(cipher.doFinal(data));
                }
                case "streamOpen": {
                    String url = str(p.get("url"));
                    String lower = url.toLowerCase(Locale.ROOT);
                    if (!lower.startsWith("http://") && !lower.startsWith("https://")) {
                        throw new IllegalArgumentException("仅允许 http/https 网络请求");
                    }
                    String method = str(p.get("method"));
                    if (method.isEmpty()) method = "GET";
                    method = method.toUpperCase(Locale.ROOT);
                    int connectMs = Math.max(1000, Math.min(30000, intOf(p.get("connectTimeout"), 15000)));
                    int readMs = Math.max(1000, Math.min(180000, intOf(p.get("readTimeout"), 30000)));
                    HttpURLConnection conn = (HttpURLConnection) new URL(url).openConnection();
                    try {
                        if (conn instanceof HttpsURLConnection) {
                            ((HttpsURLConnection) conn).setSSLSocketFactory(HikerHttp.trustedSocketFactory());
                        }
                        conn.setInstanceFollowRedirects(true);
                        conn.setConnectTimeout(connectMs);
                        conn.setReadTimeout(readMs);
                        conn.setRequestMethod(method);
                        if (p.get("headers") instanceof Map) {
                            for (Map.Entry<?, ?> e : ((Map<?, ?>) p.get("headers")).entrySet()) {
                                if (e.getKey() != null && e.getValue() != null) {
                                    conn.setRequestProperty(String.valueOf(e.getKey()), String.valueOf(e.getValue()));
                                }
                            }
                        }
                        byte[] body = p.get("body") != null || intOf(p.get("bodyHid"), 0) > 0
                            ? bytesArg(p, "bodyHid", "body") : null;
                        if (body != null && body.length > 0) {
                            conn.setDoOutput(true);
                            try (OutputStream os = conn.getOutputStream()) {
                                os.write(body);
                            }
                        }
                        int status = conn.getResponseCode();
                        InputStream in = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
                        if (in == null) in = new ByteArrayInputStream(new byte[0]);
                        Map<String, Object> headers = new LinkedHashMap<String, Object>();
                        Map<String, java.util.List<String>> raw = conn.getHeaderFields();
                        if (raw != null) {
                            for (Map.Entry<String, java.util.List<String>> e : raw.entrySet()) {
                                if (e.getKey() == null || e.getValue() == null || e.getValue().isEmpty()) continue;
                                headers.put(e.getKey(), String.valueOf(e.getValue().get(0)));
                            }
                        }
                        StreamHandle sh = new StreamHandle();
                        sh.conn = conn;
                        sh.in = in;
                        sh.status = status;
                        sh.headers = headers;
                        sh.total = 0;
                        int sid;
                        synchronized (STREAMS) {
                            sid = NEXT_STREAM++;
                            STREAMS.put(Integer.valueOf(sid), sh);
                            Iterator<Map.Entry<Integer, StreamHandle>> it = STREAMS.entrySet().iterator();
                            while (STREAMS.size() > 16 && it.hasNext()) {
                                Map.Entry<Integer, StreamHandle> e = it.next();
                                if (e.getKey().intValue() == sid) continue;
                                try { e.getValue().in.close(); } catch (Exception ignored) {}
                                try { e.getValue().conn.disconnect(); } catch (Exception ignored) {}
                                it.remove();
                            }
                        }
                        Map<String, Object> out = new LinkedHashMap<String, Object>();
                        out.put("sid", Integer.valueOf(sid));
                        out.put("status", Integer.valueOf(status));
                        out.put("headers", headers);
                        return out;
                    } catch (Exception e) {
                        try { conn.disconnect(); } catch (Exception ignored) {}
                        throw e;
                    }
                }
                case "streamRead": {
                    StreamHandle sh = stream(intOf(p.get("sid"), 0));
                    byte[] buf = handle(intOf(p.get("hid"), 0));
                    int off = intOf(p.get("off"), 0), len = intOf(p.get("len"), 0);
                    if (off < 0 || len < 0 || off + len > buf.length) throw new IllegalArgumentException("读取范围非法");
                    if (len == 0) return Integer.valueOf(0);
                    int n = sh.in.read(buf, off, len);
                    if (n > 0) {
                        sh.total += n;
                        if (sh.total > MAX_STREAM_BYTES) throw new IOException("下载超过大小上限");
                    }
                    return Integer.valueOf(n);
                }
                case "streamReadByte": {
                    StreamHandle sh = stream(intOf(p.get("sid"), 0));
                    return Integer.valueOf(sh.in.read());
                }
                case "streamReadSome": {
                    StreamHandle sh = stream(intOf(p.get("sid"), 0));
                    int max = Math.max(1, Math.min(8192, intOf(p.get("max"), 1024)));
                    byte[] buf = new byte[max];
                    int n = sh.in.read(buf);
                    if (n < 0) return null;
                    if (n > 0) {
                        sh.total += n;
                        if (sh.total > MAX_STREAM_BYTES) throw new IOException("下载超过大小上限");
                    }
                    return bytesToList(buf, n);
                }
                case "streamClose": {
                    int sid = intOf(p.get("sid"), 0);
                    StreamHandle sh;
                    synchronized (STREAMS) { sh = STREAMS.remove(Integer.valueOf(sid)); }
                    if (sh != null) {
                        try { sh.in.close(); } catch (Exception ignored) {}
                        try { sh.conn.disconnect(); } catch (Exception ignored) {}
                    }
                    return null;
                }
                case "bosNew": {
                    ByteArrayOutputStream bos = new ByteArrayOutputStream();
                    int bid;
                    synchronized (BOS) {
                        bid = NEXT_BOS++;
                        BOS.put(Integer.valueOf(bid), bos);
                        Iterator<Map.Entry<Integer, ByteArrayOutputStream>> it = BOS.entrySet().iterator();
                        while (BOS.size() > 32 && it.hasNext()) {
                            if (it.next().getKey().intValue() == bid) continue;
                            it.remove();
                        }
                    }
                    return Integer.valueOf(bid);
                }
                case "bosWrite": {
                    ByteArrayOutputStream bos = bosOf(intOf(p.get("bid"), 0));
                    byte[] src = bytesArg(p, "hid", "data");
                    int off = intOf(p.get("off"), 0), len = intOf(p.get("len"), src.length - off);
                    if (off < 0 || len < 0 || off + len > src.length) throw new IllegalArgumentException("写入范围非法");
                    if ((long) bos.size() + len > MAX_STREAM_BYTES) throw new IOException("内存输出超限");
                    bos.write(src, off, len);
                    return Integer.valueOf(bos.size());
                }
                case "bosToBytes":
                    return bytesToJs(bosOf(intOf(p.get("bid"), 0)).toByteArray());
                case "bosSize":
                    return Integer.valueOf(bosOf(intOf(p.get("bid"), 0)).size());
                case "bosString":
                    return new String(bosOf(intOf(p.get("bid"), 0)).toByteArray(), StandardCharsets.UTF_8);
                case "gzipEncode": {
                    byte[] raw = bytesArg(p, "hid", "data");
                    if (raw.length > HikerHttp.MAX_RESPONSE_BYTES) throw new IllegalArgumentException("gzip 输入超限");
                    ByteArrayOutputStream bos = new ByteArrayOutputStream();
                    try (GZIPOutputStream gz = new GZIPOutputStream(bos)) {
                        gz.write(raw);
                    }
                    return bytesToJs(bos.toByteArray());
                }
                case "base64UrlEncode":
                    return Base64.getUrlEncoder().withoutPadding().encodeToString(bytesArg(p, "bHid", "b"));
                case "base64UrlDecode": {
                    String s = str(p.get("s")).trim();
                    return bytesToJs(Base64.getUrlDecoder().decode(s));
                }
                case "fileCheck":
                    return allowedFile(str(p.get("p"))).getAbsolutePath();
                case "fileTemp": {
                    String prefix = str(p.get("prefix"));
                    if (prefix.length() < 3) prefix = (prefix + "___").substring(0, 3);
                    prefix = prefix.replaceAll("[^A-Za-z0-9_\\-]", "_");
                    if (prefix.length() > 24) prefix = prefix.substring(0, 24);
                    if (prefix.length() < 3) prefix = "tmp";
                    String suffix = str(p.get("suffix"));
                    if (!suffix.matches("\\.[A-Za-z0-9]{1,8}")) suffix = "";
                    File dir = new File(HikerStore.getRootDir(), "tmp");
                    if (!dir.exists() && !dir.mkdirs()) throw new IOException("临时目录不可用");
                    File dirCanon = dir.getCanonicalFile();
                    File f = File.createTempFile(prefix, suffix, dirCanon);
                    return f.getAbsolutePath();
                }
                case "fileStat": {
                    File f = allowedFile(str(p.get("p")));
                    Map<String, Object> out = new LinkedHashMap<String, Object>();
                    out.put("exists", Boolean.valueOf(f.exists()));
                    out.put("isFile", Boolean.valueOf(f.isFile()));
                    out.put("isDirectory", Boolean.valueOf(f.isDirectory()));
                    out.put("length", Long.valueOf(f.length()));
                    long usable = 0;
                    try { usable = f.getUsableSpace(); } catch (Exception ignored) {}
                    out.put("usableSpace", Long.valueOf(usable));
                    out.put("name", f.getName());
                    out.put("absPath", f.getAbsolutePath());
                    return out;
                }
                case "fileDelete": {
                    File f = allowedFile(str(p.get("p")));
                    try { return Boolean.valueOf(Files.deleteIfExists(f.toPath())); }
                    catch (IOException e) { return Boolean.FALSE; }
                }
                case "fileMkdirs": {
                    File f = allowedFile(str(p.get("p")));
                    return Boolean.valueOf(f.isDirectory() || f.mkdirs());
                }
                case "fileList": {
                    File f = allowedFile(str(p.get("p")));
                    File[] arr = f.listFiles();
                    List<String> out = new ArrayList<String>();
                    if (arr != null) for (File c : arr) out.add(c.getAbsolutePath());
                    return out;
                }
                case "fileRename": {
                    File from = allowedFile(str(p.get("p")));
                    File to = allowedFile(str(p.get("to")));
                    boolean ok = from.renameTo(to);
                    if (!ok) {
                        try {
                            File parent = to.getParentFile();
                            if (parent != null && !parent.exists()) parent.mkdirs();
                            Files.move(from.toPath(), to.toPath(), StandardCopyOption.REPLACE_EXISTING);
                            ok = true;
                        } catch (Exception ignored) {}
                    }
                    return Boolean.valueOf(ok);
                }
                case "fileWriteBytes": {
                    File f = allowedFile(str(p.get("p")));
                    byte[] src = bytesArg(p, "hid", "data");
                    int off = intOf(p.get("off"), 0), len = intOf(p.get("len"), src.length - off);
                    if (off < 0 || len < 0 || off + len > src.length) throw new IllegalArgumentException("写入范围非法");
                    boolean append = Boolean.TRUE.equals(p.get("append")) || "true".equalsIgnoreCase(str(p.get("append")));
                    File parent = f.getParentFile();
                    if (parent != null && !parent.exists()) parent.mkdirs();
                    try (FileOutputStream fos = new FileOutputStream(f, append)) {
                        fos.write(src, off, len);
                    }
                    return Integer.valueOf(len);
                }
                case "fileReadBytes": {
                    File f = allowedFile(str(p.get("p")));
                    if (!f.isFile()) throw new IllegalArgumentException("文件不存在");
                    if (f.length() > MAX_STREAM_BYTES) throw new IllegalArgumentException("文件过大");
                    return bytesToJs(Files.readAllBytes(f.toPath()));
                }
                case "fileCopy": {
                    File from = allowedFile(str(p.get("p")));
                    File to = allowedFile(str(p.get("to")));
                    File parent = to.getParentFile();
                    if (parent != null && !parent.exists()) parent.mkdirs();
                    Files.copy(from.toPath(), to.toPath(), StandardCopyOption.REPLACE_EXISTING);
                    return Boolean.TRUE;
                }
                default:
                    throw new IllegalArgumentException("不支持的兼容层操作: " + op);
            }
        } catch (Exception e) {
            return "error:" + (e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage());
        }
    }

    private static byte[] randomBytes(int n) {
        int len = Math.max(0, Math.min(n, 4096));
        byte[] b = new byte[len];
        RNG.nextBytes(b);
        return b;
    }

    private static byte[] fixed32(byte[] src) {
        if (src.length == 32) return src;
        byte[] out = new byte[32];
        if (src.length > 32) {
            System.arraycopy(src, src.length - 32, out, 0, 32);
        } else {
            System.arraycopy(src, 0, out, 32 - src.length, src.length);
        }
        return out;
    }

    private static String normalizeDigest(String alg) {
        if (alg == null) return null;
        String u = alg.toUpperCase(java.util.Locale.ROOT);
        if ("MD5".equals(u) || "SHA-1".equals(u) || "SHA1".equals(u)) {
            return "SHA-1".equals(u) ? "SHA-1" : u;
        }
        if ("SHA-256".equals(u) || "SHA256".equals(u)) return "SHA-256";
        if ("SHA-512".equals(u) || "SHA512".equals(u)) return "SHA-512";
        return null;
    }

    private static String normalizeHmac(String alg) {
        if (alg == null) return null;
        String u = alg.toUpperCase(java.util.Locale.ROOT);
        if ("HMACSHA256".equals(u) || "HMAC-SHA256".equals(u)) return "HmacSHA256";
        if ("HMACSHA1".equals(u) || "HMAC-SHA1".equals(u)) return "HmacSHA1";
        if ("HMACMD5".equals(u) || "HMAC-MD5".equals(u)) return "HmacMD5";
        return null;
    }

    private static byte[] jsBytes(Object o) {
        if (o instanceof List) {
            List<?> list = (List<?>) o;
            byte[] out = new byte[list.size()];
            for (int i = 0; i < out.length; i++) {
                Object v = list.get(i);
                out[i] = (byte) (v instanceof Number ? ((Number) v).intValue() : 0);
            }
            return out;
        }
        if (o instanceof String) return str(o).getBytes(StandardCharsets.UTF_8);
        return new byte[0];
    }

    private static String toHex(byte[] data) {
        char[] hex = "0123456789abcdef".toCharArray();
        char[] out = new char[data.length * 2];
        for (int i = 0; i < data.length; i++) {
            int u = data[i] & 0xff;
            out[i * 2] = hex[u >> 4];
            out[i * 2 + 1] = hex[u & 15];
        }
        return new String(out);
    }

    private static Object bytesToJs(byte[] data) {
        if (data == null) return null;
        if (data.length > SMALL_BYTES) {
            return new JsBytes(registerHandle(data), data);
        }
        return bytesToList(data, data.length);
    }

    private static List<Integer> bytesToList(byte[] data, int len) {
        int n = Math.max(0, Math.min(data.length, len));
        List<Integer> out = new ArrayList<Integer>(n);
        for (int i = 0; i < n; i++) out.add(Integer.valueOf(data[i]));
        return out;
    }

    private static byte[] hexBytes(String hex) {
        String h = hex == null ? "" : hex.trim();
        if (h.length() % 2 != 0) h = "0" + h;
        int n = h.length() / 2;
        byte[] out = new byte[n];
        for (int i = 0; i < n; i++) {
            int hi = Character.digit(h.charAt(i * 2), 16);
            int lo = Character.digit(h.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return new byte[0];
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }

    private static String str(Object o) {
        return o == null ? "" : String.valueOf(o);
    }

    private static int intOf(Object o, int def) {
        if (o instanceof Number) return ((Number) o).intValue();
        if (o instanceof String) {
            try { return Integer.parseInt((String) o); } catch (Exception ignored) {}
        }
        return def;
    }
}

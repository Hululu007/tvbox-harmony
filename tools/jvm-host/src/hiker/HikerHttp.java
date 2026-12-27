package hiker;

import com.google.gson.Gson;
import com.google.gson.GsonBuilder;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.Charset;
import java.security.KeyStore;
import java.security.cert.Certificate;
import java.security.cert.CertificateFactory;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Callable;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.zip.GZIPInputStream;
import java.util.zip.InflaterInputStream;
import javax.net.ssl.HostnameVerifier;
import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.SSLSocketFactory;
import javax.net.ssl.TrustManagerFactory;

/**
 * C4: Hiker 网络 API 的纯 JVM 实现（JDK HttpURLConnection）。
 *
 * 支持：
 * - fetch / request / post / postRequest / fetchCookie / getCookie / batchFetch
 * - options: headers(header)、method、body、timeout、redirect、withHeaders、withStatusCode、
 *   onlyHeaders、toHex、charset
 * - URL 增强：`url;POST;GBK;{Key@Value&&...}`、`？？/＆＆/；；` 冲突字符解码
 * - 响应大小上限 20MB、默认超时 10s、gzip/deflate 解压、Cookie Jar 复用
 *
 * 安全：不暴露 Java 对象给 JS；异常统一转为空串或带 error 字段的 JSON。
 */
public final class HikerHttp {
    public static final int MAX_RESPONSE_BYTES = 20 * 1024 * 1024;
    public static final int DEFAULT_TIMEOUT_MS = 10000;
    public static final int MAX_TIMEOUT_MS = 60000;
    /** 详情页状态按钮探测等短预算场景的线程级 HTTP 超时上限（null 表示不限制） */
    private static final ThreadLocal<Integer> PROBE_TIMEOUT_MS = new ThreadLocal<Integer>();
    /** 分站渲染等场景的线程级总截止时间：脚本内多次连续 fetch 也不能超出预算 */
    private static final ThreadLocal<Long> REQUEST_DEADLINE_MS = new ThreadLocal<Long>();

    public static void setProbeTimeoutMs(Integer ms) {
        if (ms == null) PROBE_TIMEOUT_MS.remove();
        else PROBE_TIMEOUT_MS.set(ms);
    }

    public static void setRequestDeadlineMs(Long epochMs) {
        if (epochMs == null) REQUEST_DEADLINE_MS.remove();
        else REQUEST_DEADLINE_MS.set(epochMs);
    }

    private static final Gson GSON = new GsonBuilder().disableHtmlEscaping().create();

    /** 虚拟文件/资源读取钩子（C7 注入 hiker://files 等实现） */
    public interface ResourceReader {
        String read(String url, boolean toHex) throws Exception;
    }

    private static volatile ResourceReader resourceReader;

    /** 手册 §01.8/§01.9：链接参数与 header 值的 `.js:` 求值钩子（由 HikerRuntime 注入沙箱执行器） */
    public interface JsEval {
        String eval(String js, String input);
    }

    private static volatile JsEval jsEval;
    private static final Map<String, String> DNS_MAP = new ConcurrentHashMap<String, String>();
    private static final Map<String, Map<String, String>> REQUEST_HEADERS =
        new ConcurrentHashMap<String, Map<String, String>>();

    private static volatile SSLSocketFactory trustedSocketFactory;
    private static final String[] BUILTIN_CA_PEMS = {
        "oiste-wisekey-root.pem",
        "turing-sign-ca2.pem"
    };
    private static final int MAX_EXTRA_CAS = 32;

    private HikerHttp() {}

    /**
     * 合并 JVM 默认信任库与随宿主分发的自定义 CA（certs/*.pem），构造严格校验证书的 SSLSocketFactory。
     * 不信任所有证书、不做空 X509TrustManager；新增 CA 只需放入 resfile/jvm-host/certs/。
     */
    public static synchronized SSLSocketFactory trustedSocketFactory() {
        if (trustedSocketFactory != null) return trustedSocketFactory;
        SSLSocketFactory fallback = (SSLSocketFactory) HttpsURLConnection.getDefaultSSLSocketFactory();
        try {
            String password = "changeit";
            KeyStore ks = KeyStore.getInstance(KeyStore.getDefaultType());
            File defaultCacerts = new File(System.getProperty("java.home", ""), "lib/security/cacerts");
            if (defaultCacerts.isFile()) {
                InputStream in = new FileInputStream(defaultCacerts);
                try {
                    ks.load(in, password.toCharArray());
                } finally {
                    in.close();
                }
            } else {
                ks.load(null, password.toCharArray());
            }
            int added = loadExtraCas(ks);
            if (added > 0) {
                TrustManagerFactory tmf = TrustManagerFactory.getInstance(
                    TrustManagerFactory.getDefaultAlgorithm());
                tmf.init(ks);
                SSLContext ctx = SSLContext.getInstance("TLS");
                ctx.init(null, tmf.getTrustManagers(), null);
                trustedSocketFactory = ctx.getSocketFactory();
                HttpsURLConnection.setDefaultSSLSocketFactory(trustedSocketFactory);
            } else {
                trustedSocketFactory = fallback;
            }
        } catch (Exception e) {
            trustedSocketFactory = fallback;
        }
        return trustedSocketFactory;
    }

    private static int loadExtraCas(KeyStore ks) {
        CertificateFactory cf;
        try {
            cf = CertificateFactory.getInstance("X.509");
        } catch (Exception e) {
            return 0;
        }
        Set<String> aliases = new LinkedHashSet<String>();
        for (String pem : BUILTIN_CA_PEMS) aliases.add(pem);
        List<File> dirs = certDirs();
        for (File dir : dirs) {
            File[] files = dir.listFiles();
            if (files == null) continue;
            for (File f : files) {
                String n = f.getName().toLowerCase(Locale.ROOT);
                if (n.endsWith(".pem") || n.endsWith(".crt") || n.endsWith(".cer")) {
                    aliases.add(f.getName());
                    if (aliases.size() >= MAX_EXTRA_CAS) break;
                }
            }
            if (aliases.size() >= MAX_EXTRA_CAS) break;
        }
        int added = 0;
        for (String name : aliases) {
            InputStream in = null;
            try {
                in = openCertStream(name, dirs);
                if (in == null) continue;
                Certificate cert = cf.generateCertificate(in);
                String alias = "hiker-ca-" + name.replaceAll("[^A-Za-z0-9._-]", "_");
                if (ks.getCertificateAlias(cert) == null) {
                    ks.setCertificateEntry(alias, cert);
                    added++;
                }
            } catch (Exception ignored) {
            } finally {
                if (in != null) {
                    try { in.close(); } catch (Exception ignored) {}
                }
            }
        }
        return added;
    }

    private static List<File> certDirs() {
        List<File> out = new ArrayList<File>();
        String prop = System.getProperty("hiker.certs.dir");
        if (prop != null && !prop.trim().isEmpty()) out.add(new File(prop.trim()));
        try {
            URL loc = HikerHttp.class.getProtectionDomain().getCodeSource().getLocation();
            if (loc != null && "file".equalsIgnoreCase(loc.getProtocol())) {
                File src = new File(loc.toURI());
                File base = src.isFile() ? src.getParentFile() : src;
                if (base != null) out.add(new File(base, "certs"));
            }
        } catch (Exception ignored) {
        }
        out.add(new File("certs"));
        return out;
    }

    private static InputStream openCertStream(String name, List<File> dirs) {
        for (File dir : dirs) {
            File f = new File(dir, name);
            if (f.isFile()) {
                try {
                    return new FileInputStream(f);
                } catch (Exception ignored) {
                }
            }
        }
        return HikerHttp.class.getResourceAsStream("/certs/" + name);
    }

    public static void setResourceReader(ResourceReader reader) {
        resourceReader = reader;
    }

    public static void setJsEval(JsEval eval) {
        jsEval = eval;
    }

    /** 手册 §07：返回指定链接上次请求实际携带的 header（供 getRequestHeaders 使用） */
    public static Map<String, String> getRequestHeaders(String url) {
        if (url == null || url.trim().isEmpty()) return new LinkedHashMap<String, String>();
        Map<String, String> h = REQUEST_HEADERS.get(url.trim());
        return h == null ? new LinkedHashMap<String, String>() : new LinkedHashMap<String, String>(h);
    }

    /** 手册 §07：返回自动附加请求 header 的播放地址 url;{Cookie@xxx&&Referer@xxx} */
    public static String getHeaderUrl(String url) {
        if (url == null || url.trim().isEmpty()) return "";
        String u = url.trim();
        Map<String, String> h = getRequestHeaders(u);
        if (h.isEmpty()) return u;
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, String> e : h.entrySet()) {
            if ("Host".equalsIgnoreCase(e.getKey()) || "Content-Length".equalsIgnoreCase(e.getKey())) continue;
            if (sb.length() > 0) sb.append("&&");
            sb.append(e.getKey()).append('@').append(e.getValue());
        }
        return sb.length() == 0 ? u : u + ";{" + sb + "}";
    }

    private static void recordRequestHeaders(String key, Map<String, String> headers) {
        if (key == null || key.isEmpty() || headers == null) return;
        if (REQUEST_HEADERS.size() > 512) REQUEST_HEADERS.clear();
        REQUEST_HEADERS.put(key, new LinkedHashMap<String, String>(headers));
    }

    /** 手册 §06：registerDNS({'a.com': '1.1.1.1 2.2.2.2'})，支持 .domain 后缀半匹配 */
    public static void registerDns(Map<String, String> rules) {
        if (rules == null) return;
        for (Map.Entry<String, String> e : rules.entrySet()) {
            if (e.getKey() == null || e.getValue() == null) continue;
            String k = e.getKey().trim().toLowerCase(Locale.ROOT);
            String v = e.getValue().trim();
            if (!k.isEmpty() && !v.isEmpty()) DNS_MAP.put(k, v);
        }
    }

    public static String registeredDns(String host) {
        if (host == null) return "";
        String h = host.toLowerCase(Locale.ROOT);
        String exact = DNS_MAP.get(h);
        if (exact != null) return exact;
        for (Map.Entry<String, String> e : DNS_MAP.entrySet()) {
            String k = e.getKey();
            if (k.startsWith(".") && (h.equals(k.substring(1)) || h.endsWith(k))) return e.getValue();
        }
        return "";
    }

    /** 检测 IP 可达性（手册 §06.7 ipping / findReachableIP） */
    public static boolean ipReachable(String ip, int timeoutMs) {
        if (ip == null || ip.trim().isEmpty()) return false;
        int t = timeoutMs > 0 ? Math.min(timeoutMs, 10000) : 3000;
        try {
            java.net.Socket s = new java.net.Socket();
            try {
                s.connect(new InetSocketAddress(ip.trim(), 80), t);
                return true;
            } finally {
                try { s.close(); } catch (Exception ignored) {}
            }
        } catch (Exception e) {
            return false;
        }
    }

    /** 多线路详情重放等纯读取重渲染场景的线程内短时去重缓存，仅窗口存活期内生效 */
    private static final ThreadLocal<Map<String, String>> WINDOW_CACHE = new ThreadLocal<Map<String, String>>();

    public static void beginWindowCache() {
        WINDOW_CACHE.set(new LinkedHashMap<String, String>());
    }

    public static void endWindowCache() {
        WINDOW_CACHE.remove();
    }

    public static String fetch(String url, Map<String, Object> options) {
        return fetch0(url, options, false);
    }

    public static String request(String url, Map<String, Object> options) {
        return fetch0(url, options, true);
    }

    public static String post(String url, Map<String, Object> options, boolean requestMode) {
        Map<String, Object> op = options == null
            ? new LinkedHashMap<String, Object>() : new LinkedHashMap<String, Object>(options);
        op.put("method", "POST");
        return fetch0(url, op, requestMode);
    }

    public static String fetchCookie(String url, Map<String, Object> options) {
        Map<String, Object> op = options == null
            ? new LinkedHashMap<String, Object>() : new LinkedHashMap<String, Object>(options);
        op.put("withHeaders", Boolean.TRUE);
        String res = fetch0(url, op, false);
        if (res == null || res.isEmpty()) return "";
        try {
            Map<?, ?> obj = GSON.fromJson(res, Map.class);
            if (obj == null || !obj.containsKey("headers")) return "";
            Object h = obj.get("headers");
            if (!(h instanceof Map)) return "";
            Map<?, ?> headers = (Map<?, ?>) h;
            Object cookies = null;
            for (Map.Entry<?, ?> e : headers.entrySet()) {
                if (e.getKey() != null && "set-cookie".equalsIgnoreCase(String.valueOf(e.getKey()))) {
                    cookies = e.getValue();
                    break;
                }
            }
            if (cookies == null) return "";
            return GSON.toJson(cookies);
        } catch (Exception e) {
            return "";
        }
    }

    public static String getCookie(String url) {
        String c = HikerCookieJar.get().getCookieHeader(url);
        return c == null ? "" : c;
    }

    /** params: [{url, options}, ...]；返回与输入等长的 JSON 数组字符串（失败项为空串） */
    public static String batchFetch(List<Object> params, int threadNum) {
        if (params == null || params.isEmpty()) return "[]";
        int threads = threadNum > 0 ? Math.min(Math.min(threadNum, 16), params.size()) : Math.min(16, params.size());
        ExecutorService pool = Executors.newFixedThreadPool(Math.max(1, threads));
        try {
            List<Future<String>> futures = new ArrayList<Future<String>>();
            for (Object item : params) {
                final Object it = item;
                futures.add(pool.submit(new Callable<String>() {
                    @Override
                    public String call() {
                        try {
                            if (!(it instanceof Map)) return "";
                            Map<?, ?> m = (Map<?, ?>) it;
                            Object u = m.get("url");
                            if (u == null || String.valueOf(u).isEmpty()) return "";
                            Map<String, Object> op = null;
                            Object o = m.get("options");
                            if (o instanceof Map) {
                                op = new LinkedHashMap<String, Object>();
                                for (Map.Entry<?, ?> e : ((Map<?, ?>) o).entrySet()) {
                                    op.put(String.valueOf(e.getKey()), e.getValue());
                                }
                            }
                            return fetch0(String.valueOf(u), op, false);
                        } catch (Exception e) {
                            return "";
                        }
                    }
                }));
            }
            List<String> out = new ArrayList<String>();
            for (Future<String> f : futures) {
                try {
                    String v = f.get();
                    out.add(v == null ? "" : v);
                } catch (Exception e) {
                    out.add("");
                }
            }
            return GSON.toJson(out);
        } finally {
            pool.shutdownNow();
        }
    }

    // ---------- core ----------

    private static String fetch0(String rawUrl, Map<String, Object> options, boolean defaultMobileUa) {
        String cacheKey = null;
        Map<String, String> wc = WINDOW_CACHE.get();
        if (wc != null && rawUrl != null && rawUrl.trim().startsWith("http")) {
            // 切线状态仅由 JS getMyVar 读取、不影响接口入参，窗口内按 URL+输出格式合并重复请求
            String method = options == null ? "GET" : String.valueOf(options.get("method"));
            cacheKey = method + "|" + rawUrl.trim()
                + "|" + (options != null && boolOpt(options, "withHeaders", false))
                + "|" + (options != null && boolOpt(options, "onlyHeaders", false))
                + "|" + (options != null && boolOpt(options, "withStatusCode", false))
                + "|" + (options != null && boolOpt(options, "toHex", false));
            String hit = wc.get(cacheKey);
            if (hit != null) return hit;
        }
        return fetch0Inner(rawUrl, options, defaultMobileUa, cacheKey, wc);
    }

    private static String fetch0Inner(String rawUrl, Map<String, Object> options, boolean defaultMobileUa,
                                      String cacheKey, Map<String, String> wc) {
        Map<String, Object> op = options == null ? Collections.<String, Object>emptyMap() : options;
        boolean withHeaders = boolOpt(op, "withHeaders", false);
        boolean onlyHeaders = boolOpt(op, "onlyHeaders", false);
        if (onlyHeaders) withHeaders = true;
        boolean withStatusCode = boolOpt(op, "withStatusCode", false);
        boolean redirect = boolOpt(op, "redirect", true);
        boolean toHex = boolOpt(op, "toHex", false);
        boolean rejectCoding = boolOpt(op, "rejectCoding", false);
        int timeout = intOpt(op, "timeout", DEFAULT_TIMEOUT_MS);
        Integer probeCap = PROBE_TIMEOUT_MS.get();
        if (probeCap != null) timeout = Math.min(timeout, probeCap);
        if (timeout <= 0) timeout = DEFAULT_TIMEOUT_MS;
        if (timeout > MAX_TIMEOUT_MS) timeout = MAX_TIMEOUT_MS;
        Long deadline = REQUEST_DEADLINE_MS.get();
        if (deadline != null) {
            long remain = deadline - System.currentTimeMillis();
            if (remain <= 0) return "";
            timeout = (int) Math.min(timeout, Math.max(1, remain));
        }

        if (rawUrl == null || rawUrl.trim().isEmpty()) return "";
        String raw = rawUrl.trim();

        // 虚拟文件/本地资源
        if (raw.startsWith("hiker://") || raw.startsWith("file://")) {
            ResourceReader rr = resourceReader;
            if (rr == null) {
                return withHeaders || withStatusCode
                    ? wrapper(null, null, raw, 0, "no resource reader") : "";
            }
            try {
                String r = rr.read(raw, toHex);
                if (r == null) r = "";
                return withHeaders || withStatusCode
                    ? wrapper(r, null, raw, r.isEmpty() ? 0 : 200, r.isEmpty() ? "no content" : "") : r;
            } catch (Exception e) {
                return withHeaders || withStatusCode
                    ? wrapper(null, null, raw, 0, e.getMessage()) : "";
            }
        }

        UrlSpec spec = parseUrl(raw);
        String targetUrl = spec.url;
        Map<String, String> headers = new LinkedHashMap<String, String>();
        headers.putAll(spec.headers);
        Map<String, String> optHeaders = headersOpt(op);
        if (optHeaders != null) headers.putAll(optHeaders);

        // 手册 §76：Cookie 值设为 #noCookie# 时禁止携带任何 Cookie
        boolean noCookie = false;
        Iterator<Map.Entry<String, String>> hit = headers.entrySet().iterator();
        while (hit.hasNext()) {
            Map.Entry<String, String> he = hit.next();
            if ("#noCookie#".equals(he.getValue())) {
                if ("cookie".equalsIgnoreCase(he.getKey())) noCookie = true;
                hit.remove();
            }
        }

        String method = optStr(op, "method");
        if (method == null || method.isEmpty()) method = spec.method;
        if (method == null || method.isEmpty()) method = "GET";
        method = method.toUpperCase(Locale.ROOT);

        String charset = optStr(op, "charset");
        if (charset == null || charset.isEmpty()) charset = optStr(op, "encoding");
        if (charset == null || charset.isEmpty()) charset = spec.charset;
        if (charset == null || charset.isEmpty()) charset = charsetOfHeader(headers, "content-type");
        if (charset == null || charset.isEmpty()) charset = charsetOfHeader(headers, "Content-Type");

        String bodyText = null;
        Object bodyObj = op.containsKey("body") ? op.get("body") : op.get("data");
        boolean jsonBody = false;
        if (bodyObj != null) {
            if (bodyObj instanceof String) {
                bodyText = (String) bodyObj;
                String t = bodyText.trim();
                if ((t.startsWith("{") && t.endsWith("}")) || (t.startsWith("[") && t.endsWith("]"))) {
                    jsonBody = true;
                } else if (t.contains("=") && !"GET".equals(method) && !"HEAD".equals(method)
                    && !rejectCoding) {
                    bodyText = encodeForm(bodyText, charset == null ? "UTF-8" : charset);
                }
            } else if (bodyObj instanceof Map) {
                if ("GET".equals(method) || "HEAD".equals(method)) {
                    method = "POST";
                }
                bodyText = encodeFormMap((Map<?, ?>) bodyObj, charset == null ? "UTF-8" : charset);
            } else {
                if ("GET".equals(method) || "HEAD".equals(method)) {
                    method = "POST";
                }
                bodyText = GSON.toJson(bodyObj);
                jsonBody = true;
            }
        }
        if ("POST".equals(method) && bodyText == null) bodyText = "";

        // 手册 §01.7：POST 请求可通过 URL 中的 JsonBody=... 直接传 JSON 参数
        if ("POST".equals(method) && targetUrl.contains("JsonBody=")) {
            int jb = targetUrl.indexOf("JsonBody=");
            String rest = targetUrl.substring(jb + "JsonBody=".length());
            int amp = rest.indexOf('&');
            String jsonPart = amp >= 0 ? rest.substring(0, amp) : rest;
            String tail = amp >= 0 ? rest.substring(amp + 1) : "";
            String prefix = targetUrl.substring(0, jb);
            if (prefix.endsWith("?")) prefix = prefix.substring(0, prefix.length() - 1);
            else if (prefix.endsWith("&")) prefix = prefix.substring(0, prefix.length() - 1);
            targetUrl = tail.isEmpty() ? prefix : prefix + "?" + tail;
            bodyText = decodeConflict(jsonPart);
            jsonBody = true;
        }

        if (defaultMobileUa && !hasHeader(headers, "user-agent")) {
            headers.put("User-Agent", HikerRuntime.MOBILE_UA);
        }
        // 对齐 OkHttp 默认行为：未显式指定时声明 gzip，服务端据此返回压缩响应（宿主已自动解压）
        if (!hasHeader(headers, "accept-encoding")) {
            headers.put("Accept-Encoding", "gzip");
        }
        String cookie = noCookie ? null : HikerCookieJar.get().getCookieHeader(targetUrl);
        if (cookie != null && !hasHeader(headers, "cookie")) {
            headers.put("Cookie", cookie);
        }
        if (jsonBody && !hasHeader(headers, "content-type")) {
            headers.put("Content-Type", "application/json; charset=" + (charset == null ? "UTF-8" : charset));
        } else if (bodyText != null && !jsonBody && !hasHeader(headers, "content-type")) {
            headers.put("Content-Type", "application/x-www-form-urlencoded");
        }

        // 手册 §06.5/§06.6：dns 选项与 registerDNS 自定义 DNS（DoH 或 IP 列表）
        String originalHost = "";
        int originalPort = -1;
        try {
            URL ou = new URL(targetUrl);
            originalHost = ou.getHost();
            originalPort = ou.getPort();
        } catch (Exception ignored) {
        }
        String dnsSpec = optStr(op, "dns");
        if ((dnsSpec == null || dnsSpec.trim().isEmpty()) && !originalHost.isEmpty()) {
            dnsSpec = registeredDns(originalHost);
        }
        String resolvedIp = null;
        if (dnsSpec != null && !dnsSpec.trim().isEmpty() && !originalHost.isEmpty()) {
            resolvedIp = resolveDns(dnsSpec.trim(), originalHost, timeout);
        }
        if (resolvedIp != null && !resolvedIp.isEmpty() && !originalHost.equalsIgnoreCase(resolvedIp)) {
            headers.put("Host", originalHost + (originalPort > 0 ? ":" + originalPort : ""));
            targetUrl = replaceHost(targetUrl, originalHost, resolvedIp);
        }

        HttpURLConnection conn = null;
        String error = null;
        int status = 0;
        String finalUrl = spec.url;
        Map<String, List<String>> respHeaders = null;
        String result = null;
        try {
            URL u = new URL(targetUrl);
            conn = (HttpURLConnection) u.openConnection();
            if (conn instanceof HttpsURLConnection) {
                HttpsURLConnection hu = (HttpsURLConnection) conn;
                if (resolvedIp != null && !originalHost.isEmpty()) {
                    int port = u.getPort() > 0 ? u.getPort() : 443;
                    hu.setSSLSocketFactory(new HostOverrideSocketFactory(originalHost, resolvedIp, port, timeout));
                    final String allowedHost = originalHost;
                    final String allowedIp = resolvedIp;
                    hu.setHostnameVerifier((hostname, session) ->
                        hostname != null && (hostname.equalsIgnoreCase(allowedHost)
                            || hostname.equalsIgnoreCase(allowedIp)));
                } else {
                    hu.setSSLSocketFactory(trustedSocketFactory());
                }
            }
            conn.setInstanceFollowRedirects(redirect);
            conn.setConnectTimeout(timeout);
            conn.setReadTimeout(timeout);
            try {
                conn.setRequestMethod(method);
            } catch (Exception e) {
                conn.setRequestMethod("GET");
            }
            for (Map.Entry<String, String> e : headers.entrySet()) {
                if (e.getKey() == null || e.getValue() == null) continue;
                conn.setRequestProperty(e.getKey(), e.getValue());
            }
            recordRequestHeaders(spec.url, headers);
            if (bodyText != null && !"GET".equals(method) && !"HEAD".equals(method)) {
                conn.setDoOutput(true);
                byte[] bytes = bodyText.getBytes(Charset.forName(charset == null ? "UTF-8" : charset));
                OutputStream os = conn.getOutputStream();
                try {
                    os.write(bytes);
                    os.flush();
                } finally {
                    os.close();
                }
            }
            status = conn.getResponseCode();
            finalUrl = conn.getURL() == null ? spec.url : conn.getURL().toString();
            respHeaders = normalizeHeaders(conn.getHeaderFields());
            HikerCookieJar.get().storeFromResponse(finalUrl, respHeaders.get("set-cookie"));

            if (!onlyHeaders && !"HEAD".equals(method)) {
                InputStream in = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
                if (in == null) in = conn.getErrorStream();
                byte[] rawBytes = readAll(in, MAX_RESPONSE_BYTES);
                rawBytes = decompressIfNeeded(rawBytes, respHeaders);
                if (toHex) {
                    result = toHex(rawBytes);
                } else {
                    String cs = charset;
                    if (cs == null || cs.isEmpty()) {
                        cs = charsetOfRespHeader(respHeaders, "content-type");
                    }
                    if (cs == null || cs.isEmpty()) cs = "UTF-8";
                    result = new String(rawBytes, Charset.forName(cs));
                }
            } else {
                result = "";
            }
        } catch (Exception e) {
            error = e.getClass().getSimpleName() + ": " + e.getMessage();
            result = null;
        } finally {
            if (conn != null) {
                try { conn.disconnect(); } catch (Exception ignored) {}
            }
        }

        String out = (withHeaders || withStatusCode)
            ? wrapper(result, respHeaders, finalUrl, status, error)
            : (result == null ? "" : result);
        if (cacheKey != null && wc != null && out != null && !out.isEmpty()) {
            wc.put(cacheKey, out);
        }
        return out;
    }

    /**
     * 流式下载到本地文件（供受控媒体缓存使用，避免 20MB 响应/hex 内存上限）。
     * 返回写入字节数（>0 成功）；HTTP 非 2xx、失败或超过 maxBytes 返回 -1。
     * 仅支持 http(s)，使用与 fetch 相同的 URL 解析、header 合并与证书校验。
     */
    public static long fetchToFile(String rawUrl, Map<String, Object> options, File outFile, long maxBytes) {
        if (rawUrl == null || rawUrl.trim().isEmpty() || outFile == null) return -1;
        Map<String, Object> op = options == null ? Collections.<String, Object>emptyMap() : options;
        int timeout = intOpt(op, "timeout", 30000);
        if (timeout <= 0) timeout = 30000;
        if (timeout > MAX_TIMEOUT_MS) timeout = MAX_TIMEOUT_MS;
        UrlSpec spec = parseUrl(rawUrl.trim());
        String targetUrl = spec.url;
        if (targetUrl == null || !(targetUrl.startsWith("http://") || targetUrl.startsWith("https://"))) return -1;
        Map<String, String> headers = new LinkedHashMap<String, String>();
        headers.putAll(spec.headers);
        Map<String, String> optHeaders = headersOpt(op);
        if (optHeaders != null) headers.putAll(optHeaders);
        if (!hasHeader(headers, "user-agent")) headers.put("User-Agent", HikerRuntime.MOBILE_UA);
        if (!hasHeader(headers, "accept-encoding")) headers.put("Accept-Encoding", "identity");
        HttpURLConnection conn = null;
        FileOutputStream fos = null;
        try {
            URL u = new URL(targetUrl);
            conn = (HttpURLConnection) u.openConnection();
            if (conn instanceof HttpsURLConnection) {
                ((HttpsURLConnection) conn).setSSLSocketFactory(trustedSocketFactory());
            }
            conn.setInstanceFollowRedirects(true);
            conn.setConnectTimeout(timeout);
            conn.setReadTimeout(timeout);
            conn.setRequestMethod("GET");
            for (Map.Entry<String, String> e : headers.entrySet()) {
                if (e.getKey() == null || e.getValue() == null) continue;
                conn.setRequestProperty(e.getKey(), e.getValue());
            }
            int status = conn.getResponseCode();
            if (status < 200 || status >= 300) return -1;
            InputStream in = conn.getInputStream();
            if (in == null) return -1;
            fos = new FileOutputStream(outFile);
            byte[] buf = new byte[64 * 1024];
            long total = 0;
            int n;
            while ((n = in.read(buf)) > 0) {
                total += n;
                if (maxBytes > 0 && total > maxBytes) return -1;
                fos.write(buf, 0, n);
            }
            fos.flush();
            return total;
        } catch (Exception e) {
            return -1;
        } finally {
            if (fos != null) {
                try { fos.close(); } catch (Exception ignored) {}
            }
            if (conn != null) {
                try { conn.disconnect(); } catch (Exception ignored) {}
            }
        }
    }

    private static String wrapper(String body, Map<String, List<String>> headers, String url, int status, String error) {
        Map<String, Object> obj = new LinkedHashMap<String, Object>();
        obj.put("body", body);
        obj.put("headers", headers);
        obj.put("url", url);
        obj.put("statusCode", Integer.valueOf(status));
        obj.put("error", error);
        return GSON.toJson(obj);
    }

    // ---------- URL / headers / options ----------

    public static final class UrlSpec {
        public String url = "";
        public String method = "";
        public String charset = "";
        public Map<String, String> headers = new LinkedHashMap<String, String>();
    }

    /** 解析 `url;method;charset;{Key@Value&&...}` 增强格式；支持 URL 及参数 `.js:` 处理 */
    public static UrlSpec parseUrl(String raw) {
        UrlSpec spec = new UrlSpec();
        if (raw == null) return spec;
        String[] parts = raw.split(";", -1);
        String head = decodeConflict(parts[0]).trim();
        int lazyIdx = head.indexOf("@lazyRule=");
        if (lazyIdx < 0) lazyIdx = head.indexOf("@rule=");
        int cut = lazyIdx >= 0 ? lazyIdx : head.length();
        String main = head.substring(0, cut);
        String suffix = head.substring(cut);
        int q = main.indexOf('?');
        String path = q >= 0 ? main.substring(0, q) : main;
        String query = q >= 0 ? main.substring(q + 1) : "";
        path = evalSuffix(path);
        if (!query.isEmpty()) {
            StringBuilder qb = new StringBuilder();
            for (String pair : query.split("&", -1)) {
                if (qb.length() > 0) qb.append('&');
                int eq = pair.indexOf('=');
                if (eq >= 0) qb.append(pair.substring(0, eq)).append('=')
                    .append(evalSuffix(pair.substring(eq + 1)));
                else qb.append(evalSuffix(pair));
            }
            query = qb.toString();
        }
        spec.url = (path + (q >= 0 ? "?" + query : "") + suffix).trim();
        for (int i = 1; i < parts.length; i++) {
            String seg = parts[i];
            if (seg.isEmpty()) continue;
            String t = seg.trim();
            if (t.startsWith("{") && t.endsWith("}")) {
                parseHeaderBlock(t, spec.headers);
            } else if ("*".equals(t)) {
                if (spec.method.isEmpty()) spec.method = "GET";
            } else if ("get".equalsIgnoreCase(t) || "post".equalsIgnoreCase(t)
                || "put".equalsIgnoreCase(t) || "head".equalsIgnoreCase(t)
                || "delete".equalsIgnoreCase(t)) {
                spec.method = t.toUpperCase(Locale.ROOT);
            } else {
                spec.charset = t;
            }
        }
        return spec;
    }

    /** 解析 `{Key@Value&&Key2@Value2}`（与海阔 HttpParser.getHeaders 对齐） */
    public static void parseHeaderBlock(String block, Map<String, String> out) {
        if (block == null) return;
        String h = block.trim();
        if (h.startsWith("{")) h = h.substring(1);
        if (h.endsWith("}")) h = h.substring(0, h.length() - 1);
        h = decodeConflict(h);
        for (String pair : h.split("&&")) {
            if (pair.isEmpty()) continue;
            int at = pair.indexOf('@');
            if (at <= 0) continue;
            String k = pair.substring(0, at).trim();
            String v = pair.substring(at + 1);
            if ("getTimeStamp()".equals(v)) v = String.valueOf(System.currentTimeMillis());
            else v = evalSuffix(v);
            out.put(k, v);
        }
    }

    /** 手册 §01.8/§01.9：value.js:JS 代码处理，input 为 .js: 前的原值 */
    private static String evalSuffix(String raw) {
        if (raw == null) return "";
        JsEval ev = jsEval;
        if (ev == null) return raw;
        int idx = raw.indexOf(".js:");
        if (idx < 0) return raw;
        String input = raw.substring(0, idx);
        String js = raw.substring(idx + 4);
        try {
            String out = ev.eval(js, input);
            if (out != null && !out.startsWith("error:")) return out;
        } catch (Exception ignored) {
        }
        return raw;
    }

    /** 把 DNS 结果（DoH 地址或空格分隔 IP 列表）解析为可连接的 IP */
    private static String resolveDns(String spec, String host, int timeout) {
        if (spec.startsWith("http://") || spec.startsWith("https://")) {
            try {
                String doh = spec + (spec.contains("?") ? "&" : "?") + "name=" + host + "&type=A";
                String json = fetch0(doh, Collections.<String, Object>emptyMap(), false);
                if (json == null || json.isEmpty()) return null;
                Map<?, ?> m = GSON.fromJson(json, Map.class);
                Object answers = m == null ? null : m.get("Answer");
                if (!(answers instanceof List)) return null;
                for (Object a : (List<?>) answers) {
                    if (!(a instanceof Map)) continue;
                    Object data = ((Map<?, ?>) a).get("data");
                    if (data != null && data.toString().matches("\\d+\\.\\d+\\.\\d+\\.\\d+")) {
                        return data.toString();
                    }
                }
            } catch (Exception ignored) {
            }
            return null;
        }
        String[] ips = spec.split("\\s+");
        String first = null;
        for (String ip : ips) {
            if (!ip.matches("\\d+\\.\\d+\\.\\d+\\.\\d+")) continue;
            if (first == null) first = ip;
            if (ipReachable(ip, Math.min(timeout, 2000))) return ip;
        }
        return first;
    }

    private static String replaceHost(String url, String oldHost, String ip) {
        try {
            URL u = new URL(url);
            StringBuilder sb = new StringBuilder();
            sb.append(u.getProtocol()).append("://").append(ip);
            if (u.getPort() > 0) sb.append(':').append(u.getPort());
            sb.append(u.getFile());
            if (u.getRef() != null) sb.append('#').append(u.getRef());
            return sb.toString();
        } catch (Exception e) {
            return url;
        }
    }

    /** DNS 覆盖时保留原 SNI 主机名，仅把 TCP 连接指向解析出的 IP */
    private static final class HostOverrideSocketFactory extends SSLSocketFactory {
        private final SSLSocketFactory base;
        private final String host;
        private final String ip;
        private final int port;
        private final int timeout;

        HostOverrideSocketFactory(String host, String ip, int port, int timeout) {
            this.base = trustedSocketFactory();
            this.host = host;
            this.ip = ip;
            this.port = port;
            this.timeout = timeout;
        }

        @Override
        public Socket createSocket() throws IOException {
            java.net.Socket plain = new java.net.Socket();
            plain.connect(new InetSocketAddress(ip, port), timeout);
            return base.createSocket(plain, host, port, true);
        }

        @Override
        public Socket createSocket(String h, int p) throws IOException {
            return createSocket();
        }

        @Override
        public Socket createSocket(String h, int p, java.net.InetAddress localHost, int localPort) throws IOException {
            return createSocket();
        }

        @Override
        public Socket createSocket(java.net.InetAddress h, int p) throws IOException {
            return createSocket();
        }

        @Override
        public Socket createSocket(java.net.InetAddress h, int p, java.net.InetAddress localHost, int localPort)
            throws IOException {
            return createSocket();
        }

        @Override
        public Socket createSocket(Socket s, String h, int p, boolean autoClose) throws IOException {
            return base.createSocket(s, host, port, autoClose);
        }

        @Override
        public String[] getDefaultCipherSuites() { return base.getDefaultCipherSuites(); }

        @Override
        public String[] getSupportedCipherSuites() { return base.getSupportedCipherSuites(); }
    }

    @SuppressWarnings("unchecked")
    private static Map<String, String> headersOpt(Map<String, Object> op) {
        Object h = op.get("headers");
        if (h == null) h = op.get("header");
        if (!(h instanceof Map)) return null;
        Map<String, String> out = new LinkedHashMap<String, String>();
        for (Map.Entry<?, ?> e : ((Map<?, ?>) h).entrySet()) {
            if (e.getKey() == null || e.getValue() == null) continue;
            out.put(String.valueOf(e.getKey()), decodeConflict(String.valueOf(e.getValue())));
        }
        return out;
    }

    private static boolean hasHeader(Map<String, String> headers, String name) {
        for (String k : headers.keySet()) {
            if (name.equalsIgnoreCase(k)) return true;
        }
        return false;
    }

    private static String charsetOfHeader(Map<String, String> headers, String name) {
        for (Map.Entry<String, String> e : headers.entrySet()) {
            if (name.equalsIgnoreCase(e.getKey())) {
                return parseCharset(e.getValue());
            }
        }
        return null;
    }

    private static String charsetOfRespHeader(Map<String, List<String>> headers, String name) {
        if (headers == null) return null;
        List<String> vals = headers.get(name.toLowerCase(Locale.ROOT));
        if (vals == null || vals.isEmpty()) return null;
        return parseCharset(vals.get(0));
    }

    private static String parseCharset(String contentType) {
        if (contentType == null) return null;
        String lower = contentType.toLowerCase(Locale.ROOT);
        int i = lower.indexOf("charset=");
        if (i < 0) return null;
        String v = contentType.substring(i + "charset=".length()).trim();
        int semi = v.indexOf(';');
        if (semi >= 0) v = v.substring(0, semi);
        v = v.trim().replace("\"", "");
        return v.isEmpty() ? null : v;
    }

    private static boolean boolOpt(Map<String, Object> op, String key, boolean def) {
        Object v = op.get(key);
        if (v == null) return def;
        if (v instanceof Boolean) return ((Boolean) v).booleanValue();
        if (v instanceof Number) return ((Number) v).intValue() != 0;
        return Boolean.parseBoolean(String.valueOf(v));
    }

    private static int intOpt(Map<String, Object> op, String key, int def) {
        Object v = op.get(key);
        if (v == null) return def;
        if (v instanceof Number) return ((Number) v).intValue();
        try {
            return Integer.parseInt(String.valueOf(v).trim());
        } catch (Exception e) {
            return def;
        }
    }

    private static String optStr(Map<String, Object> op, String key) {
        Object v = op.get(key);
        return v == null ? null : String.valueOf(v);
    }

    private static String encodeForm(String body, String charset) {
        StringBuilder sb = new StringBuilder();
        for (String pair : body.split("&")) {
            if (pair.isEmpty()) continue;
            int eq = pair.indexOf('=');
            String k = eq < 0 ? pair : pair.substring(0, eq);
            String v = eq < 0 ? "" : pair.substring(eq + 1);
            if (sb.length() > 0) sb.append('&');
            sb.append(encode(k, charset)).append('=').append(encode(decodeConflict(v), charset));
        }
        return sb.toString();
    }

    private static String encodeFormMap(Map<?, ?> map, String charset) {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<?, ?> e : map.entrySet()) {
            if (e.getKey() == null) continue;
            if (sb.length() > 0) sb.append('&');
            sb.append(encode(String.valueOf(e.getKey()), charset)).append('=')
                .append(encode(e.getValue() == null ? "" : String.valueOf(e.getValue()), charset));
        }
        return sb.toString();
    }

    private static String encode(String s, String charset) {
        try {
            return URLEncoder.encode(s, charset);
        } catch (Exception e) {
            try {
                return URLEncoder.encode(s, "UTF-8");
            } catch (Exception ex) {
                return s;
            }
        }
    }

    public static String decodeConflict(String s) {
        if (s == null) return null;
        return s.replace("？？", "?").replace("＆＆", "&")
            .replace("；；", ";").replace("，，", ",");
    }

    // ---------- response ----------

    private static Map<String, List<String>> normalizeHeaders(Map<String, List<String>> raw) {
        Map<String, List<String>> out = new LinkedHashMap<String, List<String>>();
        if (raw == null) return out;
        for (Map.Entry<String, List<String>> e : raw.entrySet()) {
            if (e.getKey() == null) continue;
            String k = e.getKey().toLowerCase(Locale.ROOT);
            List<String> vals = e.getValue() == null ? new ArrayList<String>() : new ArrayList<String>(e.getValue());
            List<String> prev = out.get(k);
            if (prev == null) {
                out.put(k, vals);
            } else {
                prev.addAll(vals);
            }
        }
        return out;
    }

    private static byte[] readAll(InputStream in, int max) throws IOException {
        if (in == null) return new byte[0];
        try {
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int total = 0;
            int n;
            while ((n = in.read(buf)) != -1) {
                total += n;
                if (total > max) throw new IOException("response body exceeds limit " + max);
                bos.write(buf, 0, n);
            }
            return bos.toByteArray();
        } finally {
            try { in.close(); } catch (Exception ignored) {}
        }
    }

    private static byte[] decompressIfNeeded(byte[] data, Map<String, List<String>> headers) {
        if (data == null || data.length == 0 || headers == null) return data;
        List<String> enc = headers.get("content-encoding");
        if (enc == null || enc.isEmpty()) return data;
        String e = String.valueOf(enc.get(0)).toLowerCase(Locale.ROOT);
        try {
            if (e.contains("gzip")) {
                return readAll(new GZIPInputStream(new java.io.ByteArrayInputStream(data)), MAX_RESPONSE_BYTES);
            }
            if (e.contains("deflate")) {
                return readAll(new InflaterInputStream(new java.io.ByteArrayInputStream(data)), MAX_RESPONSE_BYTES);
            }
        } catch (Exception ignored) {
        }
        return data;
    }

    private static String toHex(byte[] bytes) {
        if (bytes == null || bytes.length == 0) return "";
        char[] digits = "0123456789abcdef".toCharArray();
        char[] out = new char[bytes.length * 2];
        for (int i = 0; i < bytes.length; i++) {
            int v = bytes[i] & 0xFF;
            out[i * 2] = digits[v >>> 4];
            out[i * 2 + 1] = digits[v & 0x0F];
        }
        return new String(out);
    }
}

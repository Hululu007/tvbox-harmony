package hiker;

import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStreamWriter;
import java.io.Writer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;

/**
 * C7: Hiker 存储与虚拟文件。
 *
 * 目录布局（rootDir 由宿主设置为 filesDir/hiker）：
 * - rootDir/files/                hiker://files/ 根（公开文件，规则间共享）
 * - rootDir/private/&lt;ruleKey&gt;/    规则私有文件（saveFile/readFile/deleteFile 相对名）
 * - rootDir/storage/&lt;ruleKey&gt;.json 规则持久化存储（getItem/setItem/clearItem）
 *
 * 安全：所有路径 canonicalize 后必须仍在各自根目录内，拒绝绝对路径与 .. 穿越。
 */
public final class HikerStore {
    public static final int MAX_RESOURCE_BYTES = HikerHttp.MAX_RESPONSE_BYTES;

    private static final Gson GSON = new GsonBuilder().disableHtmlEscaping().create();
    private static final Object ITEM_LOCK = new Object();
    private static final String[] BLOCKED_SUFFIX = {".zip", ".db", ".apk", ".mp4", ".png", ".jpg"};

    private static volatile String rootDir = defaultRootDir();

    private HikerStore() {}

    private static String defaultRootDir() {
        String tmp = System.getProperty("java.io.tmpdir");
        if (tmp == null || tmp.isEmpty()) tmp = ".";
        return new File(tmp, "tvbox-hiker").getAbsolutePath();
    }

    /** 宿主启动时设置为 context.getFilesDir()/hiker */
    public static void setRootDir(String dir) {
        if (dir == null || dir.trim().isEmpty()) return;
        rootDir = new File(dir.trim()).getAbsolutePath();
    }

    public static String getRootDir() {
        return rootDir;
    }

    public static File getFilesDir() {
        return new File(rootDir, "files");
    }

    /** 注入 hiker://files/ 与 file:// 读取钩子（HikerHttp.fetch 使用） */
    public static void install() {
        HikerHttp.setResourceReader(new HikerHttp.ResourceReader() {
            @Override
            public String read(String url, boolean toHex) throws Exception {
                return readResource(url, toHex);
            }
        });
    }

    // ---------- path safety ----------

    private static File resolveUnder(File base, String rel) {
        if (rel == null) return null;
        String r = rel.trim().replace('\\', '/');
        if (r.isEmpty()) return null;
        if (r.startsWith("/")) return null;
        if (r.length() > 1 && r.charAt(1) == ':') return null;
        try {
            File baseCanon = base.getCanonicalFile();
            String prefix = baseCanon.getPath();
            if (!prefix.endsWith(File.separator)) prefix += File.separator;
            File target = new File(baseCanon, r);
            String targetCanon = target.getCanonicalPath();
            if (!targetCanon.startsWith(prefix)) return null;
            return new File(targetCanon);
        } catch (IOException e) {
            return null;
        }
    }

    /** 解析 hiker://files/xxx、file://&lt;rootDir/files 内绝对路径&gt; 或相对路径到公开文件根 */
    public static File resolvePublic(String pathOrUri) {
        if (pathOrUri == null) return null;
        String p = pathOrUri.trim();
        if (p.isEmpty()) return null;
        if (p.startsWith("hiker://files/")) {
            return resolveUnder(getFilesDir(), p.substring("hiker://files/".length()));
        }
        if ("hiker://files".equals(p)) return null;
        if (p.startsWith("file://")) {
            String abs = p.substring("file://".length());
            if (abs.isEmpty()) return null;
            try {
                File base = getFilesDir().getCanonicalFile();
                String prefix = base.getPath();
                if (!prefix.endsWith(File.separator)) prefix += File.separator;
                String target = new File(abs).getCanonicalPath();
                if (!target.startsWith(prefix)) return null;
                return new File(target);
            } catch (IOException e) {
                return null;
            }
        }
        if (p.contains("://")) return null;
        return resolveUnder(getFilesDir(), p);
    }

    /**
     * 受控媒体缓存目标：仅允许 hiker://files/_cache/<name>.mp4（用于规则大文件落盘，不放宽公开写接口）。
     * 返回规范化后的文件；不满足前缀/后缀或越界时返回 null。
     */
    public static File resolveCacheMedia(String pathOrUri) {
        if (pathOrUri == null) return null;
        String p = pathOrUri.trim();
        if (!p.startsWith("hiker://files/_cache/")) return null;
        if (!p.toLowerCase(Locale.ROOT).endsWith(".mp4")) return null;
        File f = resolveUnder(getFilesDir(), p.substring("hiker://files/".length()));
        if (f == null) return null;
        try {
            File cacheDir = new File(getFilesDir(), "_cache").getCanonicalFile();
            String prefix = cacheDir.getPath();
            if (!prefix.endsWith(File.separator)) prefix += File.separator;
            String target = f.getCanonicalPath();
            if (!target.startsWith(prefix)) return null;
            return new File(target);
        } catch (IOException e) {
            return null;
        }
    }

    /** 将已下载完成的临时文件提交到受控媒体缓存目标（同目录原子替换） */
    public static boolean commitCacheMedia(String pathOrUri, File tmp) {
        if (tmp == null || !tmp.isFile()) return false;
        File target = resolveCacheMedia(pathOrUri);
        if (target == null) return false;
        File dir = target.getParentFile();
        if (dir != null && !dir.isDirectory() && !dir.mkdirs() && !dir.isDirectory()) return false;
        try {
            Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING);
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    private static File privateDir(String ruleTitle) {
        return new File(new File(rootDir, "private"), safeName(ruleTitle));
    }

    private static File resolvePrivate(String ruleTitle, String name) {
        if (ruleTitle == null || ruleTitle.isEmpty() || name == null) return null;
        String n = name.trim().replace('\\', '/');
        int idx = n.lastIndexOf('/');
        if (idx >= 0) n = n.substring(idx + 1);
        if (n.isEmpty() || ".".equals(n) || "..".equals(n)) return null;
        return resolveUnder(privateDir(ruleTitle), n);
    }

    /** 规则标题转安全目录/文件名（保留可读前缀 + 哈希避免冲突） */
    public static String safeName(String s) {
        String raw = s == null ? "" : s;
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < raw.length() && sb.length() < 40; i++) {
            char c = raw.charAt(i);
            boolean ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                || c == '.' || c == '_' || c == '-';
            sb.append(ok ? c : '_');
        }
        String base = sb.length() == 0 ? "default" : sb.toString();
        return base + "_" + sha256(raw).substring(0, 12);
    }

    private static boolean isBlocked(String path) {
        if (path == null) return true;
        String lower = path.toLowerCase(Locale.ROOT).replace('\\', '/');
        for (String s : BLOCKED_SUFFIX) {
            if (lower.endsWith(s)) return true;
        }
        return lower.contains("/backup/");
    }

    // ---------- file APIs ----------

    public static boolean fileExist(String path, String ruleTitle) {
        if (path == null) return false;
        String p = path.trim();
        if (p.isEmpty() || "undefined".equalsIgnoreCase(p)) return false;
        boolean hasSep = p.indexOf('/') >= 0 || p.indexOf('\\') >= 0;
        if (hasSep || p.startsWith("hiker://") || p.startsWith("file://")) {
            File f = resolvePublic(p);
            return f != null && f.exists();
        }
        if (ruleTitle != null && !ruleTitle.isEmpty()) {
            File f = resolvePrivate(ruleTitle, p);
            return f != null && f.exists();
        }
        return false;
    }

    public static String readFile(String path, String ruleTitle) {
        return readFile(path, ruleTitle, true);
    }

    /** 官方 §7.7：mode==1 时纯文件名走规则私有目录 AES 解密；含分隔符/协议前缀一律明文读 */
    public static String readFile(String path, String ruleTitle, boolean decrypt) {
        if (path == null) return "";
        String p = path.trim();
        if (p.isEmpty() || "undefined".equalsIgnoreCase(p)) return "";
        boolean hasSep = p.indexOf('/') >= 0 || p.indexOf('\\') >= 0;
        boolean privateName = !(hasSep || p.startsWith("hiker://") || p.startsWith("file://"));
        File target = privateName ? resolvePrivate(ruleTitle, p) : resolvePublic(p);
        if (target == null || !target.isFile()) return "";
        if (isBlocked(target.getPath())) return "";
        try {
            String text = readText(target);
            if (privateName && decrypt) {
                String key = getRuleFileKey(ruleTitle);
                if (key.isEmpty()) return "";
                return HikerCrypto.aesDecode(key, text);
            }
            return text;
        } catch (IOException e) {
            return "";
        }
    }

    public static void writeFile(String path, String content) {
        File target = resolvePublic(path);
        if (target == null || isBlocked(target.getPath())) return;
        writeText(target, content == null ? "" : content);
    }

    public static void saveFile(String path, String content, String ruleTitle) {
        saveFile(path, content, ruleTitle, true);
    }

    /** 官方 §7.7：mode==1 时纯文件名写规则私有目录并 AES 加密；密钥存规则 storage 的 'i--' 键，首次自动生成 */
    public static void saveFile(String path, String content, String ruleTitle, boolean encrypt) {
        if (path == null) return;
        String p = path.trim();
        if (p.isEmpty()) return;
        boolean hasSep = p.indexOf('/') >= 0 || p.indexOf('\\') >= 0;
        boolean privateName = !(hasSep || p.startsWith("hiker://"));
        File target = privateName ? resolvePrivate(ruleTitle, p) : resolvePublic(p);
        if (target == null || isBlocked(target.getPath())) return;
        String text = content == null ? "" : content;
        if (privateName && encrypt) {
            String key = getRuleFileKey(ruleTitle);
            if (key.isEmpty()) return;
            text = HikerCrypto.aesEncode(key, text);
        }
        writeText(target, text);
    }

    /** 规则文件 AES 密钥：存于规则 storage 的 'i--' 键，首次访问自动生成 */
    private static String getRuleFileKey(String ruleTitle) {
        if (ruleTitle == null || ruleTitle.isEmpty()) return "";
        String key = getItem(ruleTitle, "i--", "");
        if (key.isEmpty()) {
            key = UUID.randomUUID().toString().replace("-", "");
            setItem(ruleTitle, "i--", key);
        }
        return key;
    }

    public static void deleteFile(String path, String ruleTitle) {
        if (path == null) return;
        String p = path.trim();
        if (p.isEmpty()) return;
        boolean hasSep = p.indexOf('/') >= 0 || p.indexOf('\\') >= 0;
        if (hasSep || p.startsWith("hiker://") || p.startsWith("file://")) {
            File f = resolvePublic(p);
            if (f != null && f.isFile()) f.delete();
        }
        File pf = resolvePrivate(ruleTitle, p);
        if (pf != null && pf.isFile()) pf.delete();
    }

    public static void writeHexFile(String path, String hex) {
        File target = resolvePublic(path);
        if (target == null || isBlocked(target.getPath())) return;
        try {
            writeBytesAtomic(target, HikerCrypto.hexToBytes(hex));
        } catch (IOException ignored) {
        }
    }

    public static String getPath(String path) {
        File f = resolvePublic(path);
        if (f == null) return "";
        // 统一为 / 分隔，便于在 JS 字符串/URL 中使用（Android 上本来就是 /）
        return "file://" + f.getPath().replace('\\', '/');
    }

    /** 官方 hiker://assets/ 白名单：仅 6 项，其余一律 ''（误判清单 #46） */
    private static final String[] ASSET_WHITELIST = {
        "home.js", "beautify.js", "crypto-java.js", "wasm.js", "localmanager.txt"
    };

    /** 读取宿主内置 classpath 资源（hiker://assets/ 白名单使用） */
    private static String readClasspathResource(String name) {
        if (name == null || name.isEmpty()) return "";
        String res = "crypto-java.js".equals(name) ? "hiker/aes.js" : "hiker/assets/" + name;
        try (InputStream in = HikerStore.class.getClassLoader().getResourceAsStream(res)) {
            if (in == null) return "";
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            byte[] buf = new byte[4096];
            int n;
            while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
            return new String(bos.toByteArray(), StandardCharsets.UTF_8);
        } catch (Exception ignored) {
            return "";
        }
    }

    private static String readAsset(String url) {
        String rest = url.substring("hiker://assets/".length());
        int cut = rest.indexOf('?');
        if (cut >= 0) rest = rest.substring(0, cut);
        cut = rest.indexOf('#');
        if (cut >= 0) rest = rest.substring(0, cut);
        if (rest.isEmpty() || rest.indexOf('\\') >= 0 || rest.indexOf("..") >= 0 || rest.startsWith("/")) return "";
        boolean allowed = rest.startsWith("translate/");
        if (!allowed) {
            for (int i = 0; i < ASSET_WHITELIST.length; i++) {
                if (ASSET_WHITELIST[i].equals(rest)) { allowed = true; break; }
            }
        }
        if (!allowed) return "";
        return readClasspathResource(rest);
    }

    /** HikerHttp ResourceReader：读取 hiker://files/、hiker://assets/（白名单）或 file://（限 files 根） */
    public static String readResource(String url, boolean toHex) throws IOException {
        if (url != null && url.startsWith("hiker://assets/")) {
            return readAsset(url);
        }
        File f = resolvePublic(url);
        if (f == null) throw new IOException("路径不允许或越界: " + url);
        if (!f.isFile()) throw new IOException("文件不存在: " + url);
        if (f.length() > MAX_RESOURCE_BYTES) throw new IOException("文件过大: " + f.length());
        byte[] data = readBytes(f);
        return toHex ? hex(data) : new String(data, StandardCharsets.UTF_8);
    }

    // ---------- persistent item storage (per rule) ----------

    private static File itemFile(String ruleTitle) {
        return new File(new File(rootDir, "storage"), safeName(ruleTitle) + ".json");
    }

    private static File publicItemFile() {
        return new File(new File(rootDir, "storage"), "public.json");
    }

    private static Map<String, String> loadItems(String ruleTitle) {
        return loadMap(itemFile(ruleTitle));
    }

    private static Map<String, String> loadMap(File f) {
        Map<String, String> map = new LinkedHashMap<String, String>();
        if (f == null || !f.isFile()) return map;
        try {
            String s = readText(f);
            JsonElement el = JsonParser.parseString(s);
            if (el != null && el.isJsonObject()) {
                JsonObject o = el.getAsJsonObject();
                for (Map.Entry<String, JsonElement> e : o.entrySet()) {
                    JsonElement v = e.getValue();
                    if (v == null || v.isJsonNull()) map.put(e.getKey(), "");
                    else if (v.isJsonPrimitive()) map.put(e.getKey(), v.getAsString());
                    else map.put(e.getKey(), v.toString());
                }
            }
        } catch (Exception ignored) {
        }
        return map;
    }

    private static void saveItems(String ruleTitle, Map<String, String> map) {
        saveMap(itemFile(ruleTitle), map);
    }

    private static void saveMap(File f, Map<String, String> map) {
        try {
            writeTextAtomic(f, GSON.toJson(map));
        } catch (IOException ignored) {
        }
    }

    public static String getItem(String ruleTitle, String key, String defaultValue) {
        String def = defaultValue == null ? "" : defaultValue;
        if (ruleTitle == null || ruleTitle.isEmpty() || key == null || key.isEmpty()) return def;
        synchronized (ITEM_LOCK) {
            Map<String, String> map = loadItems(ruleTitle);
            if (map.containsKey(key)) {
                String v = map.get(key);
                return v == null ? "" : v;
            }
            return def;
        }
    }

    public static void setItem(String ruleTitle, String key, String value) {
        if (ruleTitle == null || ruleTitle.isEmpty() || key == null || key.isEmpty()) return;
        synchronized (ITEM_LOCK) {
            Map<String, String> map = loadItems(ruleTitle);
            map.put(key, value == null ? "" : value);
            saveItems(ruleTitle, map);
        }
    }

    public static void clearItem(String ruleTitle, String key) {
        if (ruleTitle == null || ruleTitle.isEmpty() || key == null || key.isEmpty()) return;
        synchronized (ITEM_LOCK) {
            Map<String, String> map = loadItems(ruleTitle);
            if (!map.containsKey(key)) return;
            map.remove(key);
            saveItems(ruleTitle, map);
        }
    }

    /** 列出指定规则存储中的全部键（供 deleteCache 等按前缀清理使用） */
    public static List<String> listItemKeys(String ruleTitle) {
        if (ruleTitle == null || ruleTitle.isEmpty()) return new ArrayList<String>();
        synchronized (ITEM_LOCK) {
            Map<String, String> map = loadItems(ruleTitle);
            return new ArrayList<String>(map.keySet());
        }
    }

    /** 仅清理指定规则存储中匹配前缀的键（用于票根/会话失效时精准重置） */
    public static int clearItemPrefix(String ruleTitle, String prefix) {
        if (ruleTitle == null || ruleTitle.isEmpty() || prefix == null || prefix.isEmpty()) return 0;
        synchronized (ITEM_LOCK) {
            Map<String, String> map = loadItems(ruleTitle);
            List<String> hits = new ArrayList<String>();
            for (String k : map.keySet()) {
                if (k != null && k.startsWith(prefix)) hits.add(k);
            }
            if (hits.isEmpty()) return 0;
            for (String k : hits) map.remove(k);
            saveItems(ruleTitle, map);
            return hits.size();
        }
    }

    /** 清空某规则的全部持久化数据（重置/删除规则时调用） */
    public static void clearAllItems(String ruleTitle) {
        if (ruleTitle == null || ruleTitle.isEmpty()) return;
        synchronized (ITEM_LOCK) {
            File f = itemFile(ruleTitle);
            if (f.isFile()) f.delete();
        }
    }

    // ---------- public item storage (shared across rules, not deleted with rules) ----------

    public static String getPublicItem(String key, String defaultValue) {
        String def = defaultValue == null ? "" : defaultValue;
        if (key == null || key.isEmpty()) return def;
        synchronized (ITEM_LOCK) {
            Map<String, String> map = loadMap(publicItemFile());
            if (map.containsKey(key)) {
                String v = map.get(key);
                return v == null ? "" : v;
            }
            return def;
        }
    }

    public static void setPublicItem(String key, String value) {
        if (key == null || key.isEmpty()) return;
        synchronized (ITEM_LOCK) {
            File f = publicItemFile();
            Map<String, String> map = loadMap(f);
            map.put(key, value == null ? "" : value);
            saveMap(f, map);
        }
    }

    public static void clearPublicItem(String key) {
        if (key == null || key.isEmpty()) return;
        synchronized (ITEM_LOCK) {
            File f = publicItemFile();
            Map<String, String> map = loadMap(f);
            if (!map.containsKey(key)) return;
            map.remove(key);
            saveMap(f, map);
        }
    }

    // ---------- io helpers ----------

    private static String readText(File f) throws IOException {
        byte[] data = readBytes(f);
        return new String(data, StandardCharsets.UTF_8);
    }

    private static byte[] readBytes(File f) throws IOException {
        if (f.length() > MAX_RESOURCE_BYTES) throw new IOException("文件过大: " + f.length());
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try (InputStream in = new FileInputStream(f)) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) {
                out.write(buf, 0, n);
                if (out.size() > MAX_RESOURCE_BYTES) throw new IOException("文件过大");
            }
        }
        return out.toByteArray();
    }

    private static void writeText(File f, String content) {
        try {
            writeTextAtomic(f, content);
        } catch (IOException ignored) {
        }
    }

    private static void writeTextAtomic(File f, String content) throws IOException {
        File dir = f.getParentFile();
        if (dir != null && !dir.isDirectory() && !dir.mkdirs() && !dir.isDirectory()) {
            throw new IOException("无法创建目录: " + dir);
        }
        File tmp = uniqueTempFile(dir, f.getName());
        try (Writer w = new OutputStreamWriter(new FileOutputStream(tmp), StandardCharsets.UTF_8)) {
            w.write(content == null ? "" : content);
        }
        try {
            Files.move(tmp.toPath(), f.toPath(), StandardCopyOption.REPLACE_EXISTING,
                StandardCopyOption.ATOMIC_MOVE);
        } catch (Exception e) {
            Files.move(tmp.toPath(), f.toPath(), StandardCopyOption.REPLACE_EXISTING);
        }
    }

    /** 每次写入使用唯一临时名，避免并发写同一目标时互相覆盖/读半文件 */
    private static File uniqueTempFile(File dir, String name) {
        return new File(dir, name + "." + java.util.UUID.randomUUID().toString().replace("-", "") + ".tmp");
    }

    private static void writeBytesAtomic(File f, byte[] data) throws IOException {
        File dir = f.getParentFile();
        if (dir != null && !dir.isDirectory() && !dir.mkdirs() && !dir.isDirectory()) {
            throw new IOException("无法创建目录: " + dir);
        }
        File tmp = uniqueTempFile(dir, f.getName());
        try (java.io.OutputStream out = new FileOutputStream(tmp)) {
            out.write(data == null ? new byte[0] : data);
        }
        try {
            Files.move(tmp.toPath(), f.toPath(), StandardCopyOption.REPLACE_EXISTING,
                StandardCopyOption.ATOMIC_MOVE);
        } catch (Exception e) {
            Files.move(tmp.toPath(), f.toPath(), StandardCopyOption.REPLACE_EXISTING);
        }
    }

    private static String hex(byte[] data) {
        StringBuilder sb = new StringBuilder(data.length * 2);
        for (byte b : data) {
            sb.append(Character.forDigit((b >> 4) & 0xF, 16));
            sb.append(Character.forDigit(b & 0xF, 16));
        }
        return sb.toString();
    }

    private static String sha256(String s) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            return hex(md.digest((s == null ? "" : s).getBytes(StandardCharsets.UTF_8)));
        } catch (Exception e) {
            return "000000000000";
        }
    }
}

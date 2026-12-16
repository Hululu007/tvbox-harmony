import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;

/**
 * 最小可行性验证：在纯 JVM 里把一个 CatVod spider 跑起来。
 *
 * 用法: java SpiderRunner <spider类名> [方法]
 *   方法: home | category <tid> <pg> | detail <id> | search <key>
 *
 * 目的不是做产品，而是回答一个问题：
 * 这些 spider 能不能脱离 Android 运行时、在纯 JVM 里被加载并产出数据。
 */
public class SpiderRunner {
    static {
        // 注册 Android PKCS7Padding 别名 provider（否则部分 spider AES/ECB/PKCS7Padding 直接 NoSuchAlgorithmException）
        try { com.tvboxhost.AndroidCrypto.install(); } catch (Throwable ignore) {}
    }


    /**
     * JNI 入口：在鸿蒙内嵌 JVM 里被 libjvm_napi.so 调用。
     * 与 main() 的反射逻辑一致，但直接返回 JSON 字符串，不打印、不写文件。
     * 任何异常都返回 {"ok":false,...}，绝不向外抛。
     */
    public static String call(String spiderClass, String method, String ext, String arg1, String arg2) {
        return call(spiderClass, method, ext, arg1, arg2, "");
    }

    /** arg3：categoryContent 的 extend JSON（cateId/area/year/by/class…） */
    public static String call(String spiderClass, String method, String ext, String arg1, String arg2, String arg3) {
        return callWithLoader(ClassLoader.getSystemClassLoader(), "", spiderClass, method, ext, arg1, arg2, arg3);
    }

    /**
     * 站点自带 jar（dex2jar 转换后的 class jar）专用入口：
     * 用 child-first URLClassLoader 加载 jar 内的 spider 类 —— TVBox DexClassLoader 的 JVM 等价物。
     */
    public static String callJar(String jarPath, String spiderClass, String method, String ext, String arg1, String arg2) {
        return callJar(jarPath, spiderClass, method, ext, arg1, arg2, "");
    }

    public static String callJar(String jarPath, String spiderClass, String method, String ext, String arg1, String arg2, String arg3) {
        try {
            return callWithLoader(jarLoader(jarPath), jarPath, spiderClass, method, ext, arg1, arg2, arg3);
        } catch (Throwable t) {
            Throwable u = t;
            while (u.getCause() != null) u = u.getCause();
            return "{\"ok\":false,\"error\":" + quote(String.valueOf(u)) + "}";
        }
    }

    private static final java.util.concurrent.ConcurrentHashMap<String, ClassLoader> JAR_LOADERS =
        new java.util.concurrent.ConcurrentHashMap<>();

    private static ClassLoader jarLoader(String jarPath) throws Exception {
        ClassLoader existing = JAR_LOADERS.get(jarPath);
        if (existing != null) return existing;
        synchronized (JAR_LOADERS) {
            existing = JAR_LOADERS.get(jarPath);
            if (existing != null) return existing;
            // 修正 dex2jar 把 Pan.init 的 super 调用错编成自递归的问题
            com.tvboxhost.ClassFilePatcher.patchPanInit(jarPath);
            // Amns 系 NativeAmns 加载 so 前补 chmod +x（否则 Harmony dlopen Invalid argument）
            com.tvboxhost.ClassFilePatcher.patchNativeAmnsLoad(jarPath);
            java.net.URL url = new java.io.File(jarPath).toURI().toURL();
            ClassLoader loader = new ChildFirstLoader(new java.net.URL[]{url}, ClassLoader.getSystemClassLoader());
            JAR_LOADERS.put(jarPath, loader);
            return loader;
        }
    }

    /** 先查自己 jar、再回退系统 classpath —— 等价于 TVBox 的 DexClassLoader 隔离语义 */
    static class ChildFirstLoader extends java.net.URLClassLoader {
        ChildFirstLoader(java.net.URL[] urls, ClassLoader parent) { super(urls, parent); }
        @Override
        protected Class<?> loadClass(String name, boolean resolve) throws ClassNotFoundException {
            synchronized (getClassLoadingLock(name)) {
                Class<?> c = findLoadedClass(name);
                if (c == null) {
                    try { c = findClass(name); } catch (ClassNotFoundException ignore) {}
                }
                if (c == null) return super.loadClass(name, resolve);
                if (resolve) resolveClass(c);
                return c;
            }
        }
    }

    /** dex2jar 转换：dex → class jar（内嵌 JRE 用 jdk.zipfs 写 jar） */
    public static String convert(String dexPath, String outJarPath) {
        try {
            long t0 = System.currentTimeMillis();
            com.googlecode.d2j.dex.Dex2jar.from(new java.io.File(dexPath)).to(java.nio.file.Paths.get(outJarPath));
            return "{\"ok\":true,\"ms\":" + (System.currentTimeMillis() - t0) + "}";
        } catch (Throwable t) {
            Throwable u = t;
            while (u.getCause() != null) u = u.getCause();
            return "{\"ok\":false,\"error\":" + quote(String.valueOf(u)) + "}";
        }
    }

    private static final java.util.Set<String> GUARD_WARMED =
        java.util.Collections.newSetFromMap(new java.util.concurrent.ConcurrentHashMap<String, Boolean>());

    /**
     * guard payload 的「配置中心」远程配置预热：
     *   merge.c0.f.x()  ->  merge.b0.f.h()  ->  b0.f.p() 下载 api.txt/siteconfig -> 填 b0.f.y
     * 其它 guard spider 的 init 里调 b0.f.q() 等 8 秒拿这个静态实例；拿不到就抛「远程配置未初始化」。
     * x() 会阻塞（网络），放后台线程跑，最多等 waitMs 后返回状态；每个 jar 只跑一次。
     */
    public static String guardWarmup(String jarPath, long waitMs) {
        try {
            if (GUARD_WARMED.contains(jarPath)) return "cached";
            GUARD_WARMED.add(jarPath);
            ClassLoader cl = jarLoader(jarPath);
            injectInitContext(cl);
            Class<?> cf;
            try {
                cf = cl.loadClass("com.github.catvod.spider.merge.c0.f");
            } catch (Throwable t) {
                return "no-c0f";
            }
            Object inst = null;
            try { inst = cf.getField("i").get(null); } catch (Throwable ignore) {}
            if (inst == null) {
                try { inst = cf.getDeclaredConstructor().newInstance(); } catch (Throwable ignore) {}
            }
            if (inst == null) return "no-inst";
            final Object fInst = inst;
            final Class<?> fCf = cf;
            Thread th = new Thread(new Runnable() {
                public void run() {
                    try { fCf.getMethod("x").invoke(fInst); } catch (Throwable ignore) {}
                }
            }, "guard-warmup");
            th.setDaemon(true);
            th.start();
            Class<?> bf = null;
            try { bf = cl.loadClass("com.github.catvod.spider.merge.b0.f"); } catch (Throwable ignore) {}
            long deadline = System.currentTimeMillis() + Math.max(0L, waitMs);
            while (System.currentTimeMillis() < deadline) {
                if (bf != null) {
                    try {
                        Object y = bf.getField("y").get(null);
                        if (y != null) return "ready";
                    } catch (Throwable ignore) {}
                }
                Thread.sleep(80);
            }
            return "timeout";
        } catch (Throwable t) {
            Throwable u = t;
            while (u.getCause() != null) u = u.getCause();
            return "err:" + u;
        }
    }

    /**
     * 把 App 端「设置 > 网盘配置」的凭证写进 JVM 内 Android SharedPreferences。
     * Guard spider 用 merge.y0.e.I("Wex_quark_cookie", "") 这种方式读凭证，
     * 我们之前没写入，导致所有网盘类资源解析都拿不到 Cookie。
     */
    /**
     * 通用本地代理入口（对齐 TVBox 的 ProxyOrigin.proxy / JarLoader.proxyInvoke）。
     * 参数 paramsJson 是 query 键值 JSON，含 do=动作 以及各 spider 需要的 bvid/aid/cid/qn/media 等。
     * jarPath 指定从哪个 jar 找 ProxyOrigin；为空则尝试系统 classpath 及所有已加载 jar。
     * 返回 JSON：{"ok":true,"status":200|302,"contentType":"...","location":"...","bodyBase64":"..."}
     * body 用 base64 承载二进制（mpd/ts/m3u8 都可能），避免 JSON 转义损坏。
     */
    public static String callProxy(String jarPath, String paramsJson) {
        try {
            org.json.JSONObject p = new org.json.JSONObject(paramsJson == null ? "{}" : paramsJson);
            java.util.Map<String, String> map = new java.util.HashMap<String, String>();
            java.util.Iterator<String> it = p.keys();
            while (it.hasNext()) {
                String k = it.next();
                Object v = p.get(k);
                map.put(k, v == null || v == org.json.JSONObject.NULL ? "" : String.valueOf(v));
            }
            java.lang.reflect.Method proxyMethod = null;
            // 1) 指定 jar：优先 ProxyOrigin.proxy，其次任意 spider 的 proxy(Map)
            if (jarPath != null && jarPath.length() > 0) {
                ClassLoader cl = jarLoader(jarPath);
                proxyMethod = findProxyMethod(cl, "com.github.catvod.spider.ProxyOrigin");
                if (proxyMethod == null) proxyMethod = findProxyMethod(cl, "com.github.catvod.spider.Proxy");
            }
            // 2) 遍历所有已加载 jar：新版 spider.jar 的代理入口类叫 Proxy（旧版叫 ProxyOrigin）
            if (proxyMethod == null) {
                for (ClassLoader cl : JAR_LOADERS.values()) {
                    proxyMethod = findProxyMethod(cl, "com.github.catvod.spider.ProxyOrigin");
                    if (proxyMethod == null) proxyMethod = findProxyMethod(cl, "com.github.catvod.spider.Proxy");
                    if (proxyMethod != null) break;
                }
            }
            // 3) 系统 classpath 兜底
            if (proxyMethod == null) proxyMethod = findProxyMethod(ClassLoader.getSystemClassLoader(), "com.github.catvod.spider.ProxyOrigin");
            if (proxyMethod == null) proxyMethod = findProxyMethod(ClassLoader.getSystemClassLoader(), "com.github.catvod.spider.Proxy");
            if (proxyMethod == null) return "{\"ok\":false,\"error\":\"no proxy method in any jar\"}";
            Object[] rs = (Object[]) proxyMethod.invoke(null, (Object) map);
            if (rs == null || rs.length < 3) return "{\"ok\":false,\"error\":\"empty proxy result\"}";
            int status = rs[0] instanceof Number ? ((Number) rs[0]).intValue() : 200;
            String contentType = rs[1] == null ? "application/octet-stream" : String.valueOf(rs[1]);
            java.io.InputStream is = (java.io.InputStream) rs[2];
            byte[] body = is == null ? new byte[0] : readAll(is);
            String loc = "";
            // rs[3] 可能是 header map，里面含 Location（302 重定向）
            if (rs.length > 3 && rs[3] instanceof java.util.Map) {
                java.util.Map<?,?> h = (java.util.Map<?,?>) rs[3];
                Object lv = h.get("Location");
                if (lv == null) lv = h.get("location");
                if (lv != null) loc = String.valueOf(lv);
            }
            org.json.JSONObject out = new org.json.JSONObject();
            out.put("ok", true);
            out.put("status", status);
            out.put("contentType", contentType);
            out.put("location", loc);
            out.put("bodyBase64", android.util.Base64.encodeToString(body, android.util.Base64.NO_WRAP));
            return out.toString();
        } catch (Throwable t) {
            Throwable u = t; while (u.getCause() != null) u = u.getCause();
            return "{\"ok\":false,\"error\":" + quote(String.valueOf(u)) + "}";
        }
    }

    private static java.lang.reflect.Method findProxyMethod(ClassLoader cl, String className) {
        try {
            Class<?> c = cl.loadClass(className);
            java.lang.reflect.Method m = c.getMethod("proxy", java.util.Map.class);
            if (java.lang.reflect.Modifier.isStatic(m.getModifiers())) return m;
        } catch (Throwable ignore) {}
        return null;
    }

    private static byte[] readAll(java.io.InputStream is) throws java.io.IOException {
        java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = is.read(buf)) > 0) bos.write(buf, 0, n);
        return bos.toByteArray();
    }

    public static String setPanCredentials(String json) {
        try {
            org.json.JSONObject o = new org.json.JSONObject(json == null ? "{}" : json);
            android.content.SharedPreferences.Editor ed = android.app.Application.getInstance()
                .getSharedPreferences("NewWexFnw_preferences", 0).edit();
            java.util.Iterator<String> it = o.keys();
            int n = 0;
            while (it.hasNext()) {
                String k = it.next();
                ed.putString(k, String.valueOf(o.get(k)));
                n++;
            }
            ed.apply();
            return "{\"ok\":true,\"n\":" + n + "}";
        } catch (Throwable t) {
            Throwable u = t; while (u.getCause() != null) u = u.getCause();
            return "{\"ok\":false,\"error\":" + quote(String.valueOf(u)) + "}";
        }
    }

    /** 把 App 传下来的 extend JSON 还原成 HashMap，坏 JSON 当空处理 */
    private static HashMap<String, String> parseExtMap(String json) {
        HashMap<String, String> map = new HashMap<String, String>();
        if (json == null || json.length() == 0) return map;
        try {
            org.json.JSONObject o = new org.json.JSONObject(json);
            java.util.Iterator<String> it = o.keys();
            while (it.hasNext()) {
                String k = it.next();
                map.put(k, String.valueOf(o.get(k)));
            }
        } catch (Throwable ignore) {}
        return map;
    }

    private static String callWithLoader(ClassLoader cl, String cacheKey, String spiderClass, String method, String ext, String arg1, String arg2, String arg3) {
        try {
            // NAPI 线程的上下文类加载器是系统加载器，看不到 classpath 里的 spider jar。
            // 显式用系统类加载器（java.class.path 已含全部 jar），绕过 TCCL 问题。
            // （callJar 传入的是 child-first URLClassLoader，可加载站点自带 jar 的类）
            // 【关键】Init.context() 返回私有字段 c。必须在创建 spider 实例【之前】注入：
            // 部分 spider（如 Douban）构造函数/init 内部走 InitCheck 校验失败会把 c 置 null。
            // 走正常 Init.init(ctx) 也会被 InitCheck 拦，直接反射注入绕过校验。
            // 对齐 TVBox JarLoader：同一 jar+spider+ext 复用实例，避免每次
            // newInstance + init（guard spider 的 init 会解析远程配置，很贵）。
        final String spKey = cacheKey + "|" + spiderClass + "|" + (ext == null ? "" : ext);
            Object spider = SPIDERS.get(spKey);
            if (spider == null) {
                injectInitContext(cl);
                Class<?> c = cl.loadClass(spiderClass);
                spider = c.getDeclaredConstructor().newInstance();
                Method init = cachedMethod(c, "init", 2);
                if (init != null) {
                    init.setAccessible(true);
                    init.invoke(spider, android.app.Application.getInstance(), ext == null ? "" : ext);
                }
                injectInitContext(cl);
                Object prev = SPIDERS.putIfAbsent(spKey, spider);
                if (prev != null) spider = prev;
            } else {
                injectInitContext(cl);
            }
            Class<?> c = spider.getClass();
            Object out;
            synchronized (spider) {
            switch (method) {
                case "home": {
                    Method m = cachedMethod(c, "homeContent", 1);
                    if (m == null) return "{\"ok\":false,\"error\":\"no homeContent\"}";
                    m.setAccessible(true);
                    out = m.invoke(spider, false);
                    break;
                }
                case "homeVideo": {
                    // TVBox 的 homeVideoContent()：优先真方法；没有则退化到 homeContent(false)
                    Method m = cachedMethod(c, "homeVideoContent", 0);
                    if (m == null) {
                        m = cachedMethod(c, "homeContent", 1);
                        if (m == null) return "{\"ok\":false,\"error\":\"no homeVideoContent/homeContent\"}";
                        m.setAccessible(true);
                        out = m.invoke(spider, false);
                    } else {
                        m.setAccessible(true);
                        out = m.invoke(spider);
                    }
                    break;
                }
                case "category": {
                    Method m = cachedMethod(c, "categoryContent", 4);
                    if (m == null) return "{\"ok\":false,\"error\":\"no categoryContent\"}";
                    m.setAccessible(true);
                    // 标准签名 categoryContent(String tid, String pg, boolean filter, Map<String,String> extend)
                    // 关键：很多 spider 只看 extend.get("cateId")，不看 tid；必须把筛选参数传下去。
                    // Amns 系 payload 里的 spider 在 filter=true 时只返回筛选配置，列表为空；
                    // 对它们传 false 才是正常分类列表。
                    boolean filterFlag = spiderClass.indexOf("Amns") < 0;
                    out = m.invoke(spider, arg1, arg2, filterFlag, parseExtMap(arg3));
                    break;
                }
                case "detail": {
                    Method m = cachedMethod(c, "detailContent", 1);
                    if (m == null) return "{\"ok\":false,\"error\":\"no detailContent\"}";
                    m.setAccessible(true);
                    java.util.List<String> ids = new java.util.ArrayList<>();
                    ids.add(arg1);
                    out = m.invoke(spider, ids);
                    break;
                }
                case "search": {
                    Method m = cachedMethod(c, "searchContent", 3);
                    if (m == null) {
                        m = cachedMethod(c, "searchContent", 2);
                        if (m != null) { m.setAccessible(true); out = m.invoke(spider, arg1, false); break; }
                        return "{\"ok\":false,\"error\":\"no searchContent\"}";
                    }
                    m.setAccessible(true);
                    out = m.invoke(spider, arg1, false, arg2);
                    break;
                }
                case "play": {
                    // catvod 标准签名 playerContent(String flag, String id, List<String> skipFlags)
                    Method m = cachedMethod(c, "playerContent", 3);
                    if (m == null) return "{\"ok\":false,\"error\":\"no playerContent\"}";
                    m.setAccessible(true);
                    java.util.List<String> skip = new java.util.ArrayList<>();
                    out = m.invoke(spider, arg1, arg2, skip);
                    break;
                }
                default:
                    return "{\"ok\":false,\"error\":\"unknown method: " + method + "\"}";
            }
            }
            if (out == null) return "{\"ok\":true,\"data\":\"\"}";
            String s = String.valueOf(out);
            // 若返回的是 JSON 字符串，直接当 data 返回；否则包装
            String trimmed = s.trim();
            if (trimmed.startsWith("{") || trimmed.startsWith("[")) {
                if (spiderClass.indexOf("Amns") >= 0 && trimmed.startsWith("{")) {
                    Class<?> dc = c;
                    java.lang.reflect.Field df = null;
                    while (dc != null && df == null) {
                        try { df = dc.getDeclaredField("l1lIl1l1IlIlIl1l1I"); } catch (Throwable ignore) { dc = dc.getSuperclass(); }
                    }
                    if (df != null) {
                        df.setAccessible(true);
                        Object d = df.get(spider);
                        String dn = d == null ? "NULL" : d.getClass().getName();
                        if (d != null) {
                            // 把 .amns 里的实际 spider class dump 出来，便于 javap 看 ROUTES 怎么初始化
                            try {
                                Object appCtx = android.app.Application.getInstance();
                                java.io.File filesDir = ((android.app.Application) appCtx).getFilesDir();
                                Class<?> k = d.getClass();
                                for (int di = 0; di < 3 && k != null; di++, k = k.getSuperclass()) {
                                    String resName = k.getName().replace('.', '/') + ".class";
                                    java.io.InputStream cis = k.getClassLoader().getResourceAsStream(resName);
                                    if (cis != null) {
                                        java.nio.file.Path dst = java.nio.file.Paths.get(filesDir.getAbsolutePath(), "diag-" + k.getSimpleName() + ".class");
                                        java.nio.file.Files.copy(cis, dst, java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                                        cis.close();
                                    }
                                }
                            } catch (Throwable ignore) {}
                            StringBuilder dbg = new StringBuilder(dn);
                            dbg.append("|ext=").append(ext == null ? "" : ext.substring(0, Math.min(200, ext.length())));
                            // 抓 AppV7 类的静态字段：ROUTES 为空时能看到配置键/URL 到底从哪来
                            try {
                                Class<?> k = d.getClass();
                                for (int depth = 0; depth < 4 && k != null && dbg.length() < 4000; depth++, k = k.getSuperclass()) {
                                    for (java.lang.reflect.Field sf : k.getDeclaredFields()) {
                                        if (!java.lang.reflect.Modifier.isStatic(sf.getModifiers())) continue;
                                        sf.setAccessible(true);
                                        Object v = sf.get(null);
                                        String sv = String.valueOf(v);
                                        if (v instanceof java.util.Map) {
                                            StringBuilder mb = new StringBuilder("{");
                                            int n = 0;
                                            for (java.util.Map.Entry<?, ?> en : ((java.util.Map<?, ?>) v).entrySet()) {
                                                if (n++ > 10) { mb.append("..."); break; }
                                                if (mb.length() > 1) mb.append(',');
                                                mb.append(String.valueOf(en.getKey())).append('=').append(String.valueOf(en.getValue()));
                                            }
                                            sv = mb.append('}').toString();
                                        }
                                        dbg.append("|static ").append(k.getSimpleName()).append('.').append(sf.getName()).append('=').append(sv.substring(0, Math.min(160, sv.length())));
                                        if (dbg.length() > 4000) break;
                                    }
                                }
                            } catch (Throwable ignore) {}
                            try {
                                for (java.lang.reflect.Field f : d.getClass().getDeclaredFields()) {
                                    f.setAccessible(true);
                                    Object v = f.get(d);
                                    String sv = String.valueOf(v);
                                    if (v instanceof java.util.Map) {
                                        StringBuilder mb = new StringBuilder("{");
                                        java.util.Map<?, ?> mm = (java.util.Map<?, ?>) v;
                                        int n = 0;
                                        for (java.util.Map.Entry<?, ?> en : mm.entrySet()) {
                                            if (n++ > 12) { mb.append("..."); break; }
                                            if (mb.length() > 1) mb.append(',');
                                            mb.append(String.valueOf(en.getKey())).append('=').append(String.valueOf(en.getValue()));
                                        }
                                        sv = mb.append('}').toString();
                                    }
                                    dbg.append('|').append(f.getName()).append('=').append(sv.substring(0, Math.min(200, sv.length())));
                                    if (dbg.length() > 2000) break;
                                }
                            } catch (Throwable ignore) {}
                            dn = dbg.toString();
                        }
                        trimmed = trimmed.substring(0, trimmed.length() - 1) + ",\"_diag\":\"" + dn.replace('"', '\'') + "\"}";
                    }
                }
                return trimmed;
            }
            return "{\"ok\":true,\"data\":" + quote(s) + "}";
        } catch (Throwable t) {
            Throwable u = t;
            while (u.getCause() != null) u = u.getCause();
            // 诊断：把完整堆栈打到 stdout（真机进 jvm_boot.log），定位 init/home 到底哪步失败
            StringBuilder sb = new StringBuilder("[SpiderRunner] fail: " + u + "\n");
            for (StackTraceElement e : u.getStackTrace()) sb.append("  at ").append(e).append('\n');
            System.out.println(sb);
            String em = String.valueOf(u);
            if (u instanceof StackOverflowError) {
                // 真机 stdout 捕获不到时，把栈顶几帧带进错误信息，便于定位递归点
                StackTraceElement[] st = u.getStackTrace();
                StringBuilder loc = new StringBuilder();
                for (int i = 0; i < st.length && i < 5; i++) {
                    loc.append(i == 0 ? " @" : " <- ").append(st[i].toString());
                }
                em = em + loc;
                if (em.length() > 280) em = em.substring(0, 280);
            }
            return "{\"ok\":false,\"error\":" + quote(em) + "}";
        }
    }

    /**
     * 通用 Init.context 注入（跨不同 spider jar 的 Init 版本）：
     * 1) lmw 系：Init.get() 单例 + 私有字段 c
     * 2) 混淆 jar（如 XYQ）：找类型为 android.app.Application 的静态字段直接赋值
     * 3) 兜底：静态 Init.init(Context)
     */
    /**
     * 向所有可能用到 Init.context() 的 classloader 注入 Application。
     * Amns/newwex 系有 3 套 Init：ChildFirstLoader 的、系统的、Init$Loader 里
     * DexClassLoader 的；NativeAmns.<clinit> 用的是最后一套，只注入 cl 会 NPE。
     */
    private static void injectInitContext(ClassLoader cl) {
        java.util.List<ClassLoader> loaders = new java.util.ArrayList<ClassLoader>();
        loaders.add(cl);
        loaders.add(SpiderRunner.class.getClassLoader());
        loaders.add(ClassLoader.getSystemClassLoader());
        // 从 Init 单例里取出内部 DexClassLoader（Amns 的 NativeAmns 由它加载）
        try {
            Class<?> initCls = Class.forName("com.github.catvod.spider.Init", true, cl);
            Object singleton = null;
            try { singleton = initCls.getMethod("get").invoke(null); } catch (Throwable ignore) {}
            if (singleton != null) {
                for (java.lang.reflect.Field f : initCls.getDeclaredFields()) {
                    if (ClassLoader.class.isAssignableFrom(f.getType())) {
                        f.setAccessible(true);
                        Object v = f.get(singleton);
                        if (v instanceof ClassLoader) loaders.add((ClassLoader) v);
                    }
                }
            }
        } catch (Throwable ignore) {}
        java.util.Set<Class<?>> patched = java.util.Collections.newSetFromMap(
            new java.util.IdentityHashMap<Class<?>, Boolean>());
        for (ClassLoader loader : loaders) {
            if (loader == null) continue;
            String[] names = {"com.github.catvod.spider.Init", "com.github.catvod.spider.InitOrigin"};
            for (String nm : names) {
                try {
                    Class<?> initCls = Class.forName(nm, true, loader);
                    if (!patched.add(initCls)) continue;
                    injectIntoInitClass(initCls, loader);
                } catch (Throwable t) {
                    if (System.getenv("YSC_DEBUG") != null) {
                        System.err.println("[inject] FAIL " + nm + " loader=" + loader + " " + t);
                        t.printStackTrace(System.err);
                    }
                }
            }
        }
    }

    private static void injectIntoInitClass(Class<?> initCls, ClassLoader loader) {
        String nm = initCls.getName();
        Object ctx = android.app.Application.getInstance();
        Object singleton = null;
        try { singleton = initCls.getMethod("get").invoke(null); } catch (Throwable ignore) {}
        // Amns 系单例在 Init$Loader 静态字段；get() 直接返回，未初始化时 new 一个塞进去。
        if (singleton == null) {
            try {
                Class<?> nested = Class.forName(nm + "$Loader", true, loader);
                java.lang.reflect.Constructor<?> ctor = initCls.getDeclaredConstructor();
                ctor.setAccessible(true);
                Object fresh = ctor.newInstance();
                for (java.lang.reflect.Field f : nested.getDeclaredFields()) {
                    if (f.getType() == initCls) {
                        f.setAccessible(true);
                        if (java.lang.reflect.Modifier.isStatic(f.getModifiers()) && f.get(null) == null) f.set(null, fresh);
                    }
                }
                singleton = initCls.getMethod("get").invoke(null);
            } catch (Throwable ignore) {}
        }
        if (System.getenv("YSC_DEBUG") != null) System.err.println("[inject] " + nm + " singleton=" + (singleton != null) + " loader=" + loader);
        boolean done = false;
        try {
            java.lang.reflect.Field cField = initCls.getDeclaredField("c");
            cField.setAccessible(true);
            if (java.lang.reflect.Modifier.isStatic(cField.getModifiers())) cField.set(null, ctx);
            else if (singleton != null) cField.set(singleton, ctx);
            done = true;
        } catch (Throwable ignore) {}
        if (!done) {
            for (java.lang.reflect.Field f : initCls.getDeclaredFields()) {
                if (f.getType().getName().equals("android.app.Application")) {
                    f.setAccessible(true);
                    try {
                        if (java.lang.reflect.Modifier.isStatic(f.getModifiers())) f.set(null, ctx);
                        else if (singleton != null) f.set(singleton, ctx);
                        else continue;
                        done = true;
                    } catch (Throwable ignore) {}
                }
            }
        }
        if (!done) {
            try {
                java.lang.reflect.Method im = initCls.getMethod("init", android.content.Context.class);
                im.invoke(null, ctx);
            } catch (Throwable ignore) {}
        }
        // Amns 的 Init.getSpider 依赖内部 DexClassLoader：正常由 Init.init() 从网络下载
        // woshinidie.jar 再加载 aowunnn.amns。这里直接把 HAP 里随包带的 .amns 喂给
        // NativeAmns.getLoader，省掉网络下载并避免 filesDir 的 dlopen namespace 问题。
        try {
            Class<?> nat = Class.forName("com.github.catvod.spider.NativeAmns", true, loader);
            java.lang.reflect.Method glm = nat.getMethod("getLoader", Object.class, java.io.InputStream.class);
            String dir = java.lang.System.getProperty("tvbox.nativeLibDir", "");
            java.io.File amns = new java.io.File(dir, "aowunnn.amns");
            if (amns.isFile()) {
                java.io.InputStream in = new java.io.FileInputStream(amns);
                try {
                    Object dex = glm.invoke(null, ctx, in);
                    for (java.lang.reflect.Field f : initCls.getDeclaredFields()) {
                        if (!ClassLoader.class.isAssignableFrom(f.getType())) continue;
                        f.setAccessible(true);
                        if (java.lang.reflect.Modifier.isStatic(f.getModifiers())) f.set(null, dex);
                        else if (singleton != null) f.set(singleton, dex);
                    }
                } finally { in.close(); }
            }
        } catch (Throwable ignore) {}
        if (System.getenv("YSC_DEBUG") != null) {
            Object cv = null;
            try { cv = initCls.getMethod("context").invoke(null); } catch (Throwable ignore) {}
            System.err.println("[inject] " + nm + " after done=" + done + " ctx=" + (cv != null));
        }
    }

    private static String quote(String s) {
        StringBuilder b = new StringBuilder("\"");
        for (int i = 0; i < s.length(); i++) {
            char ch = s.charAt(i);
            if (ch == '"') b.append("\\\"");
            else if (ch == '\\') b.append("\\\\");
            else if (ch == '\n') b.append("\\n");
            else if (ch == '\r') b.append("\\r");
            else if (ch == '\t') b.append("\\t");
            else b.append(ch);
        }
        return b.append('"').toString();
    }

    public static void main(String[] args) throws Exception {
        String cls = args.length > 0 ? args[0] : "com.github.catvod.spider.Bili";
        String method = args.length > 1 ? args[1] : "home";

        line("=== 加载类: " + cls + " ===");
        Class<?> c;
        try {
            c = Class.forName(cls);
            line("✅ 类加载成功，父类: " + (c.getSuperclass() != null ? c.getSuperclass().getName() : "(none)"));
        } catch (Throwable t) {
            line("❌ 类加载失败: " + t);
            return;
        }

        Object spider;
        try {
            spider = c.getDeclaredConstructor().newInstance();
            line("✅ 实例化成功");
        } catch (Throwable t) {
            line("❌ 实例化失败: " + t);
            return;
        }

        // init(Context, String) —— 大部分 spider 在这里做配置解析
        try {
            Method init = cachedMethod(c, "init", 2);
            if (init != null) {
                init.setAccessible(true);
                String ext = System.getenv("SPIDER_EXT");
                if (ext == null) ext = "";
                init.invoke(spider, null, ext);
                line("✅ init(null, ext=" + (ext.length() > 60 ? ext.substring(0, 60) + "…(" + ext.length() + "字符)" : "\"" + ext + "\"") + ") 调用成功");
            } else {
                line("… 没有 init(Context, String) 方法，跳过");
            }
        } catch (Throwable t) {
            line("⚠ init 抛异常（继续尝试取数据）: " + unwrap(t));
        }

        line("");
        line("=== 调用 " + method + " ===");
        try {
            Object out;
            switch (method) {
                case "category": {
                    String tid = args.length > 2 ? args[2] : "1";
                    String pg = args.length > 3 ? args[3] : "1";
                    Method m = cachedMethod(c, "categoryContent", 4);
                    if (m == null) { line("❌ 没有 categoryContent 方法"); return; }
                    m.setAccessible(true);
                    out = m.invoke(spider, tid, pg, false, new HashMap<String, String>());
                    break;
                }
                case "detail": {
                    String id = args.length > 2 ? args[2] : "";
                    Method m = cachedMethod(c, "detailContent", 1);
                    if (m == null) { line("❌ 没有 detailContent 方法"); return; }
                    List<String> ids = new ArrayList<>();
                    ids.add(id);
                    m.setAccessible(true);
                    out = m.invoke(spider, ids);
                    break;
                }
                case "search": {
                    String key = args.length > 2 ? args[2] : "测试";
                    Method m = cachedMethod(c, "searchContent", 2);
                    if (m == null) { line("❌ 没有 searchContent 方法"); return; }
                    m.setAccessible(true);
                    out = m.invoke(spider, key, true);
                    break;
                }
                default: {
                    Method m = cachedMethod(c, "homeContent", 1);
                    if (m == null) { line("❌ 没有 homeContent 方法"); return; }
                    m.setAccessible(true);
                    out = m.invoke(spider, false);
                }
            }
            if (out == null) {
                line("⚠ 返回 null");
            } else {
                String s = String.valueOf(out);
                // 完整内容写文件，避免 stdout 截断导致统计误判
                try {
                    java.nio.file.Files.write(
                        java.nio.file.Paths.get("/tmp/spider_out.json"),
                        s.getBytes(java.nio.charset.StandardCharsets.UTF_8));
                } catch (Exception ignore) {
                }
                line("✅ 返回 " + s.length() + " 字符");
                line(pretty(s));
            }
        } catch (Throwable t) {
            line("❌ 调用失败: " + unwrap(t));
        }
    }

    /** 按参数个数找方法（子类可能用不同签名，比如 categoryContent 有 3 参和 4 参版本） */
    private static final java.util.concurrent.ConcurrentHashMap<String, Method> METHOD_CACHE =
        new java.util.concurrent.ConcurrentHashMap<String, Method>();
    private static final java.util.concurrent.ConcurrentHashMap<String, Object> SPIDERS =
        new java.util.concurrent.ConcurrentHashMap<String, Object>();

    private static Method cachedMethod(Class<?> c, String name, int paramCount) {
        String key = c.getName() + "#" + name + "#" + paramCount;
        Method m = METHOD_CACHE.get(key);
        if (m != null) return m;
        m = findMethod(c, name, paramCount);
        if (m != null) METHOD_CACHE.putIfAbsent(key, m);
        return m;
    }

    private static Method findMethod(Class<?> c, String name, int paramCount) {
        for (Method m : c.getMethods()) {
            // 反射调用一律传 spider 实例，静态方法会抛
            // "object is not an instance of declaring class"，直接跳过。
            if (m.getName().equals(name) && m.getParameterCount() == paramCount
                && !java.lang.reflect.Modifier.isStatic(m.getModifiers())) return m;
        }
        for (Method m : c.getDeclaredMethods()) {
            if (m.getName().equals(name) && m.getParameterCount() == paramCount
                && !java.lang.reflect.Modifier.isStatic(m.getModifiers())) return m;
        }
        return null;
    }

    private static Throwable unwrap(Throwable t) {
        while (t.getCause() != null) t = t.getCause();
        return t;
    }

    private static String pretty(String s) {
        s = s.trim();
        if (s.length() > 1200) return s.substring(0, 1200) + "\n…(截断，共 " + s.length() + " 字符)";
        return s;
    }

    private static void line(String s) {
        System.out.println(s);
    }
}

package hiker;

import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import org.jsoup.Jsoup;
import org.jsoup.nodes.Element;
import org.jsoup.select.Elements;
import org.mozilla.javascript.Context;
import org.mozilla.javascript.Scriptable;
import org.mozilla.javascript.Undefined;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * C2/C3: Hiker JS API 的 Java 实现（结果回调、错误、resCode、URL/参数辅助、日志）。
 *
 * 由 HikerRuntime 通过单个 JS 函数 `__hiker(name, args...)` 调用，不暴露任何 Java 对象。
 */
public class HikerApi {
    private static final Gson GSON = new GsonBuilder().disableHtmlEscaping().create();
    private final HikerSession session;
    private final String ruleJson;
    private final HikerRuleParser.RuleLookup ruleLookup;
    /** pdfa/pdfh/pd 的元素句柄表：JS 侧只拿整数 id，绝不暴露 Java DOM 对象 */
    private final Map<Integer, Element> domCache = new HashMap<Integer, Element>();
    private int domSeq = 0;

    public HikerApi(HikerSession session) {
        this(session, "{}", null);
    }

    public HikerApi(HikerSession session, String ruleJson, HikerRuleParser.RuleLookup ruleLookup) {
        this.session = session;
        this.ruleJson = ruleJson == null || ruleJson.trim().isEmpty() ? "{}" : ruleJson;
        this.ruleLookup = ruleLookup;
    }

    /** 从 JS 调用进入；args 为原始 Rhino 值 */
    public Object invoke(Context cx, Scriptable scope, Object[] rawArgs) {
        if (rawArgs == null || rawArgs.length == 0) return null;
        String name = String.valueOf(rawArgs[0]);
        Object[] args = new Object[rawArgs.length - 1];
        for (int i = 1; i < rawArgs.length; i++) args[i - 1] = HikerJs.toJava(rawArgs[i]);
        try {
            return HikerJs.toJs(cx, scope, call(cx, scope, name, args));
        } catch (Exception e) {
            session.setError("API " + name + " 执行出错：" + e.getMessage());
            return null;
        }
    }

    private Object call(Context cx, Scriptable scope, String name, Object[] a) {
        switch (name) {
            case "compat":
                // 动态 eval 源码与主脚本走同一流水线：ES6 兼容转换 + 受限 Java 桥重写（__hikerJC），
                // 否则规则内 eval(request('hiker://page/xxx').rule) 会因沙箱无全局 java/android 而失败。
                return HikerJsCompat.rewriteJavaNames(HikerJsCompat.transform(asString(arg(a, 0))));
            case "javacompat":
                return HikerJavaCompat.call(arg(a, 0), a.length > 1 ? arg(a, 1) : null);
            case "pdfa":
                return doPdfa(arg(a, 0), arg(a, 1));
            case "pdfh":
                return doPdfh(arg(a, 0), arg(a, 1));
            case "pd":
                return doPd(arg(a, 0), arg(a, 1), arg(a, 2));
            case "pdfla":
                return doPdfla(arg(a, 0), arg(a, 1), arg(a, 2));
            case "joinUrl":
                return HikerSelector.joinUrl(asString(arg(a, 0)), asString(arg(a, 1)));
            case "setResult":
                doSetResult(arg(a, 0), arg(a, 1), arg(a, 2), arg(a, 3));
                return null;
            case "setHomeResult":
                doSetHomeResult(arg(a, 0), arg(a, 1), arg(a, 2), arg(a, 3));
                return null;
            case "setSearchResult":
                doSetSearchResult(arg(a, 0), arg(a, 1), arg(a, 2), arg(a, 3));
                return null;
            case "setStrResult":
                doSetStrResult(arg(a, 0), arg(a, 1), arg(a, 2));
                return null;
            case "setLastChapterResult":
                doSetStrResult(arg(a, 0), arg(a, 1), arg(a, 2));
                return null;
            case "setPreResult":
                session.putPreResult(arg(a, 0));
                return null;
            case "setError":
                doSetError(arg(a, 0), arg(a, 2));
                return null;
            case "getResCode":
                return strOrNull(session.getResCode(asString(arg(a, 0))));
            case "getUrl":
                return strOrNull(asString(arg(a, 0)));
            case "getParam":
                return doGetParam(cx, scope, arg(a, 0), arg(a, 1), arg(a, 2));
            case "getRule":
                return strOrNull(asString(arg(a, 0)));
            case "getHome":
                return doGetHome(arg(a, 0), arg(a, 1));
            case "log":
                doLog(arg(a, 0), arg(a, 1));
                return null;
            case "toast":
                session.addToast(asString(arg(a, 0)));
                return null;
            case "back":
                return null;
            case "refresh":
                // 官方 §0.2：refresh 是 setPageReverse 的 alias（兼容取向），非布尔一律 true
                HikerSession.putProcessVar("__hiker_page_reverse", oneOrZero(arg(a, 0)));
                return null;
            case "fetch":
                return doFetch("fetch", arg(a, 0), arg(a, 1));
            case "request":
                return doFetch("request", arg(a, 0), arg(a, 1));
            case "post":
                return doFetch("post", arg(a, 0), arg(a, 1));
            case "postRequest":
                return doFetch("postRequest", arg(a, 0), arg(a, 1));
            case "fetchCookie":
                return doFetch("fetchCookie", arg(a, 0), arg(a, 1));
            case "getCookie":
                return HikerHttp.getCookie(asString(arg(a, 0)));
            case "getHeaderUrl":
                return HikerHttp.getHeaderUrl(asString(arg(a, 0)));
            case "getRequestHeaders":
                return GSON.toJson(HikerHttp.getRequestHeaders(asString(arg(a, 0))));
            case "batchFetch":
                return doBatchFetch(arg(a, 0), arg(a, 1));
            // ---- C7: 存储与虚拟文件 ----
            case "getVar":
                return doGetVar(arg(a, 0), arg(a, 1));
            case "putVar":
                doPutVar(arg(a, 0), arg(a, 1));
                return null;
            case "clearVar":
                session.removeVar(asString(arg(a, 0)));
                return null;
            case "getMyVar":
                return doGetMyVar(arg(a, 0), arg(a, 1), arg(a, 2));
            case "putMyVar":
                doPutMyVar(arg(a, 0), arg(a, 1), arg(a, 2));
                return null;
            case "clearMyVar":
                doClearMyVar(arg(a, 0), arg(a, 1));
                return null;
            case "getItem":
                return doGetItem(arg(a, 0), arg(a, 1), arg(a, 2));
            case "setItem":
                doSetItem(arg(a, 0), arg(a, 1), arg(a, 2));
                return null;
            case "clearItem":
                HikerStore.clearItem(ruleTitle(arg(a, 1)), getStringOrNull(arg(a, 0)));
                return null;
            case "getPublicItem":
                return doGetPublicItem(arg(a, 0), arg(a, 1));
            case "setPublicItem":
                doSetPublicItem(arg(a, 0), arg(a, 1));
                return null;
            case "clearPublicItem":
                HikerStore.clearPublicItem(getStringOrNull(arg(a, 0)));
                return null;
            // ---- C9: 子页面/模块/协议 ----
            case "pageCode":
                return pageCode(asString(arg(a, 0)));
            case "requireRemote":
                return HikerHttp.fetch(asString(arg(a, 0)), asOptions(arg(a, 1)));
            // ---- C9: 页面 UI/生命周期 API（无 UI 宿主，安全降级） ----
            case "refreshPage":
                session.setRefreshRequested(true);
                return null;
            case "setPageTitle":
                session.setPageTitle(asString(arg(a, 0)));
                return null;
            case "setPagePicUrl":
                session.setPagePicUrl(asString(arg(a, 0)));
                return null;
            case "getAppVersion":
                // 官方 §6/§7.12：Num 类型 versionCode（构建号），非版本名换算；对齐官方 8.83 兼容基线
                return Integer.valueOf(883);
            // ---- C11: 结果列表动态变更（作用于当前 setResult 列表） ----
            case "updateItem":
                session.updateItem(arg(a, 0), arg(a, 1));
                return null;
            case "deleteItem":
                session.deleteItem(arg(a, 0));
                return null;
            case "deleteItemByCls":
                session.deleteItemByCls(asString(arg(a, 0)));
                return null;
            case "addItemBefore":
                session.addItem(asString(arg(a, 0)), arg(a, 1), false);
                return null;
            case "addItemAfter":
                session.addItem(asString(arg(a, 0)), arg(a, 1), true);
                return null;
            case "addItem":
            case "addItems":
                session.appendItems(arg(a, 0));
                return null;
            case "findItem":
                return HikerJs.toJs(cx, scope, session.findItem(asString(arg(a, 0))));
            case "findItemsByCls":
                return HikerJs.toJs(cx, scope, session.findItemsByCls(asString(arg(a, 0))));
            case "setTextColor":
            case "setTitleColor":
            case "setRefresh":
            case "addListener":
            case "removeListener":
            case "showLoading":
            case "hideLoading":
            case "confirm":
            case "showSelectOptions":
                session.putVar("__hiker_select_options", asString(arg(a, 0)) == null ? "" : GSON.toJson(arg(a, 0)));
                return null;
            case "openWeb":
            case "copy":
                return null;
            case "setPreLine": {
                Object n = arg(a, 0);
                if (n instanceof Number) session.setPreLine(((Number) n).intValue());
                return null;
            }
            case "globalMap": {
                String op = asString(arg(a, 0));
                String k = asString(arg(a, 1));
                if (op == null || k == null) return null;
                if ("containsKey".equals(op)) return HikerSession.globalMapContains(k) ? "true" : "false";
                if ("get".equals(op)) {
                    return HikerSession.globalMapContains(k) ? HikerSession.globalMapGet(k) : arg(a, 2);
                }
                if ("put".equals(op)) { HikerSession.globalMapPut(k, arg(a, 2)); return null; }
                if ("remove".equals(op)) return HikerSession.globalMapRemove(k);
                return null;
            }
            case "fileExist":
                return HikerStore.fileExist(asString(arg(a, 0)), ruleTitle(arg(a, 1))) ? "true" : "false";
            case "readFile":
                return strOrNull(HikerStore.readFile(asString(arg(a, 0)), ruleTitle(arg(a, 2)), fileMode(a, 1)));
            case "writeFile":
                HikerStore.writeFile(asString(arg(a, 0)), asString(arg(a, 1)));
                return null;
            case "saveFile":
                HikerStore.saveFile(asString(arg(a, 0)), asString(arg(a, 1)), ruleTitle(arg(a, 3)), fileMode(a, 2));
                return null;
            case "deleteFile":
                HikerStore.deleteFile(asString(arg(a, 0)), ruleTitle(arg(a, 1)));
                return null;
            case "getPath":
                return strOrNull(HikerStore.getPath(asString(arg(a, 0))));
            case "writeHexFile":
                HikerStore.writeHexFile(asString(arg(a, 0)), asString(arg(a, 1)));
                return null;
            // ---- C8: 加密/编码 ----
            case "base64Encode":
                return HikerCrypto.base64Encode(asString(arg(a, 0)));
            case "base64Decode":
                return HikerCrypto.base64Decode(asString(arg(a, 0)));
            case "base64EncodeBytes":
                return HikerCrypto.base64EncodeBytes(arg(a, 0));
            case "base64DecodeBytes":
                return HikerCrypto.base64DecodeBytesJson(asString(arg(a, 0)));
            case "base64DecodeString":
                return HikerCrypto.base64DecodeString(asString(arg(a, 0)));
            case "encodeStr":
                return HikerCrypto.encodeStr(asString(arg(a, 0)), asString(arg(a, 1)));
            case "decodeStr":
                return HikerCrypto.decodeStr(asString(arg(a, 0)), asString(arg(a, 1)));
            case "aesEncode":
                return HikerCrypto.aesEncode(asString(arg(a, 0)), asString(arg(a, 1)));
            case "aesDecode":
                return HikerCrypto.aesDecode(asString(arg(a, 0)), asString(arg(a, 1)));
            case "rsaEncrypt":
                return HikerCrypto.rsaEncrypt(asString(arg(a, 0)), asString(arg(a, 1)), arg(a, 2));
            case "rsaDecrypt":
                return HikerCrypto.rsaDecrypt(asString(arg(a, 0)), asString(arg(a, 1)), arg(a, 2));
            case "getCryptoJS":
                return HikerCrypto.getCryptoJS();
            case "getPrivateJS":
                return HikerCrypto.getPrivateJS(asString(arg(a, 0)));
            case "evalPrivateJS":
                return HikerCrypto.evalPrivateJS(asString(arg(a, 0)));
            case "rc4Encode":
                return HikerCrypto.rc4Encode(asString(arg(a, 0)), asString(arg(a, 1)), asString(arg(a, 2)));
            case "rc4Decode":
                return HikerCrypto.rc4Decode(asString(arg(a, 0)), asString(arg(a, 1)), asString(arg(a, 2)));
            // 手册 §07 网页桥与 §06 常用辅助：在规则 JS 环境内直接提供等价能力
            case "parseLazyRule": {
                String raw = asString(arg(a, 0));
                if (raw == null || raw.isEmpty()) return "";
                HikerUrl.RuleSplit sp = HikerUrl.split(raw);
                String base = HikerUrl.clearTag(sp.url);
                String lazy = sp.lazyRule.isEmpty() ? sp.rule : sp.lazyRule;
                String resolved = HikerRuleParser.resolveLazyRule(lazy, base, ruleJson, paramsJson());
                return resolved == null ? "" : resolved;
            }
            case "listMyVarKeys":
                return HikerSession.listProcessVarKeys(ruleTitle(arg(a, 0)));
            case "listItemKeys":
                return HikerStore.listItemKeys(ruleTitle(arg(a, 0)));
            case "isVideoOrMusic":
                return HikerUrl.isVideoOrMusic(asString(arg(a, 0))) ? "true" : "false";
            case "getUa":
                return HikerRuntime.MOBILE_UA;
            case "clearM3u8Ad":
                return doClearM3u8Ad(arg(a, 0), arg(a, 1), arg(a, 2));
            case "clearM3u8AdLazy":
                return "hiker://empty@lazyRule=.js:setResult(clearM3u8Ad('"
                    + String.valueOf(arg(a, 0)).replace("'", "\\'") + "', {}, null))";
            case "fixM3u8":
                return doFixM3u8(arg(a, 0), arg(a, 1));
            // ---- 手册 §01-§86：补齐脚本可调用的辅助 API ----
            case "registerDNS": {
                Object v = arg(a, 0);
                if (v instanceof Map) {
                    Map<String, String> rules = new LinkedHashMap<String, String>();
                    for (Map.Entry<?, ?> e : ((Map<?, ?>) v).entrySet()) {
                        rules.put(String.valueOf(e.getKey()), String.valueOf(e.getValue()));
                    }
                    HikerHttp.registerDns(rules);
                }
                return null;
            }
            case "ipping": {
                Object t = arg(a, 1);
                int timeout = 3000;
                if (t instanceof Number) timeout = ((Number) t).intValue();
                return HikerHttp.ipReachable(asString(arg(a, 0)), timeout) ? "true" : "false";
            }
            case "findReachableIP": {
                Object v = arg(a, 0);
                Object t = arg(a, 1);
                int timeout = 3000;
                if (t instanceof Number) timeout = ((Number) t).intValue();
                if (v instanceof List) {
                    for (Object item : (List<?>) v) {
                        String ip = asString(item);
                        if (ip != null && HikerHttp.ipReachable(ip.trim(), timeout)) return ip.trim();
                    }
                } else if (v instanceof String) {
                    for (String ip : ((String) v).split("[\\s,;]+")) {
                        if (!ip.isEmpty() && HikerHttp.ipReachable(ip, timeout)) return ip;
                    }
                }
                return "";
            }
            case "getColTypes":
                return HikerHandbook.colTypesJson();
            case "getLastRules":
                return "[]";
            case "getRuleCount":
                return "0";
            case "getHomeSub":
                return "[]";
            case "hasHomeSub":
                return "false";
            case "getPastes":
                return "[]";
            case "sharePaste":
            case "parsePaste":
                return "";
            case "getPageTitle":
                return session.getPageTitle() == null ? "" : session.getPageTitle();
            case "setPageParams":
            case "setLastChapterRule":
            case "backToHome":
            case "refreshX5WebView":
            case "refreshX5Desc":
            case "refreshVideoUrl":
            case "publishRule":
            case "openAppIntent":
            case "createQRCode":
            case "createQRCodeToFile":
            case "startQRScanPage":
            case "shareDirectory":
            case "registerTask":
            case "unRegisterTask":
            case "startProxyServer":
                return "";
            case "fetchCodeByWebView":
            case "executeWebRule":
                return HikerHttp.fetch(asString(arg(a, 0)), asOptions(arg(a, 2)));
            case "getCpuAbi":
                return "arm64-v8a";
            case "getIP":
                return HikerHandbook.getIP();
            case "md5":
                return HikerHandbook.md5(asString(arg(a, 0)));
            case "hexToBase64":
                return HikerHandbook.hexToBase64(asString(arg(a, 0)));
            case "hexToBytes":
                return HikerHandbook.hexToBytesJson(asString(arg(a, 0)));
            case "convertBase64Image":
                return HikerHandbook.convertBase64Image(asString(arg(a, 0)));
            case "saveImage":
                return HikerHandbook.saveImage(asString(arg(a, 0)), asString(arg(a, 1)));
            case "downloadFile":
            case "requireDownload":
                return HikerHandbook.downloadFile(asString(arg(a, 0)), asString(arg(a, 1)), asOptions(arg(a, 2)));
            case "cacheM3u8":
                return HikerHandbook.cacheM3u8(asString(arg(a, 0)), asOptions(arg(a, 1)), asString(arg(a, 2)));
            case "cacheM3u8WithPngProxy":
                return HikerHandbook.cacheM3u8(asString(arg(a, 0)), asOptions(arg(a, 1)), asString(arg(a, 2)));
            case "convertM3u8WithPngProxy":
                return asString(arg(a, 0)) == null ? "" : asString(arg(a, 0));
            case "batchCacheM3u8": {
                Object v = arg(a, 0);
                JsonArray out = new JsonArray();
                if (v instanceof List) {
                    for (Object item : (List<?>) v) {
                        if (!(item instanceof Map)) { out.add(""); continue; }
                        Map<?, ?> m = (Map<?, ?>) item;
                        Object opts = m.get("options");
                        out.add(HikerHandbook.cacheM3u8(String.valueOf(m.get("url")),
                            opts instanceof Map ? asOptions(opts) : null, null));
                    }
                }
                return out.toString();
            }
            case "xpath":
                return HikerHandbook.xpath(arg(a, 0), asString(arg(a, 1)), asString(arg(a, 2)));
            case "xpathArray":
                return GSON.toJson(HikerHandbook.xpathArray(arg(a, 0), asString(arg(a, 1))));
            case "searchContains":
                return HikerHandbook.searchContains(asString(arg(a, 0)), asString(arg(a, 1)),
                    arg(a, 2) instanceof Boolean && (Boolean) arg(a, 2)) ? "true" : "false";
            case "getSearchMode": {
                String v = HikerSession.getProcessVar("__hiker_search_mode");
                return v == null ? "0" : v;
            }
            case "setSearchMode":
                HikerSession.putProcessVar("__hiker_search_mode", oneOrZero(arg(a, 0)));
                return null;
            case "setPageReverse":
                HikerSession.putProcessVar("__hiker_page_reverse", oneOrZero(arg(a, 0)));
                return null;
            case "isPageReversed": {
                String v = HikerSession.getProcessVar("__hiker_page_reverse");
                return "1".equals(v) ? "true" : "false";
            }
            case "initConfig": {
                Object v = arg(a, 0);
                if (v instanceof Map) {
                    for (Map.Entry<?, ?> e : ((Map<?, ?>) v).entrySet()) {
                        session.putVar("__hiker_config_" + e.getKey(), String.valueOf(e.getValue()));
                    }
                }
                return null;
            }
            // 手册 §10 开放接口：WebDAV / EPUB；Python(Chaquopy) 按 D3 沙箱明确拒绝
            case "webdav":
                return HikerHandbook.webdav(asString(arg(a, 0)), asString(arg(a, 1)),
                    asString(arg(a, 2)), asString(arg(a, 3)), asString(arg(a, 4)));
            case "getEpubChapters":
                return HikerHandbook.getEpubChapters(asString(arg(a, 0)));
            case "getEpubContent":
                return HikerHandbook.getEpubContent(asString(arg(a, 0)), asString(arg(a, 1)));
            case "getEpubMetadata":
                return HikerHandbook.getEpubMetadata(asString(arg(a, 0)));
            case "initChaquopy":
                session.setError("Python/Chaquopy 运行已被 D3 安全沙箱拒绝");
                return null;
            // ---- 官方 8.83 API 对齐（29 项缺失可见名中的 Java 侧实现） ----
            case "_pdfh":
                return HikerHtmlParser.parseDomForUrl(asString(arg(a, 0)), asString(arg(a, 1)), "");
            case "_pd":
                return HikerHtmlParser.parseDomForUrl(asString(arg(a, 0)), asString(arg(a, 1)), asString(arg(a, 2)));
            case "_pdfa":
                return HikerHtmlParser.parseDomForArray(asString(arg(a, 0)), asString(arg(a, 1)));
            case "_pdfl":
                return HikerHtmlParser.parseDomForUrlList(asString(arg(a, 0)), asString(arg(a, 1)),
                    asString(arg(a, 2)), asString(arg(a, 3)), asString(arg(a, 4)));
            case "toCorrectJSONString":
                return HikerHandbook.toCorrectJSONString(asString(arg(a, 0)));
            case "getUaObject":
                return "{\"mobileUa\":" + GSON.toJson(HikerRuntime.MOBILE_UA)
                    + ",\"pcUa\":" + GSON.toJson(HikerRuntime.PC_UA) + "}";
            case "putVar2": {
                String k = asString(arg(a, 0));
                if (k != null && !k.isEmpty()) doPutVar(k, arg(a, 1));
                return null;
            }
            case "cacheCode0":
                doCacheCode0(arg(a, 0));
                return null;
            case "getEpubContent0":
                return HikerHandbook.getEpubContent(asString(arg(a, 0)), asString(arg(a, 1)));
            case "proxyClearM3u8":
                return doClearM3u8Ad(arg(a, 0), arg(a, 1), arg(a, 2));
            case "getJsPlugin":
                return loadJsPluginResource();
            case "getJsLazyPlugin":
                // plugin.js 的导出已由 HikerRuntime 内联注入，返回空串避免重复定义
                return "";
            // 宿主/UI/安全专有能力：按 D3 沙箱安全降级，不崩溃、不开放反射与任意文件访问
            case "findJavaClass":
            case "getCurrentActivity":
                return null;
            case "isLogin":
            case "checkPrivacyPassword":
                return "true";
            case "getPrivacyPasswordLen":
            case "copyFiles":
                return Integer.valueOf(0);
            case "justTestSign":
                return "";
            case "addWebProxyRule":
            case "removeWebProxyRule":
            case "refreshWebProxyRule":
            case "png2Ts":
            case "refreshReadData":
            case "refreshVideoSource":
                return null;
            default:
                session.setError("不支持的 Hiker API: " + name);
                return null;
        }
    }

    private static String jsPluginCache;

    private static String loadJsPluginResource() {
        if (jsPluginCache != null) return jsPluginCache;
        try (InputStream in = HikerApi.class.getClassLoader().getResourceAsStream("hiker/Hikerurl.js")) {
            if (in == null) return "";
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            byte[] buf = new byte[4096];
            int n;
            while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
            jsPluginCache = new String(bos.toByteArray(), StandardCharsets.UTF_8);
            return jsPluginCache;
        } catch (Exception ignored) {
            return "";
        }
    }

    private void doCacheCode0(Object code) {
        String s = asString(code);
        if (s == null || s.trim().isEmpty()) return;
        if (s.length() > 256 * 1024) s = s.substring(0, 256 * 1024);
        session.putVar("__hiker_cache_code", s);
        synchronized (CODE_CACHE) {
            if (CODE_CACHE.size() >= 64) CODE_CACHE.remove(0);
            CODE_CACHE.add(s);
        }
    }

    private static final List<String> CODE_CACHE = new ArrayList<String>();

    // ---------- C7 helpers ----------

    private Object doGetVar(Object o, Object def) {
        String defaultVal = "";
        if (def != null && !(def instanceof Undefined)) {
            String d = asString(def);
            if (d != null) defaultVal = d;
        }
        if (!(o instanceof String)) return defaultVal;
        String v = session.getVar((String) o);
        return v == null ? defaultVal : v;
    }

    private void doPutVar(Object o, Object o2) {
        if (o2 != null && !(o2 instanceof Undefined) && o instanceof String) {
            String v = (o2 instanceof String) ? (String) o2 : GSON.toJson(o2);
            session.putVar((String) o, v);
            return;
        }
        if (!(o instanceof Map)) return;
        Map<?, ?> map = (Map<?, ?>) o;
        Object k = map.get("key");
        if (k == null) return;
        Object v = map.get("value");
        String val = v == null ? "" : (v instanceof String ? (String) v : GSON.toJson(v));
        session.putVar(String.valueOf(k), val);
    }

    private Object doGetMyVar(Object o, Object def, Object ruleKey) {
        if (!(o instanceof String)) return "";
        String defaultVal = "";
        if (def != null && !(def instanceof Undefined)) {
            String d = asString(def);
            if (d != null) defaultVal = d;
        }
        String v = HikerSession.getProcessVar(ruleTitle(ruleKey) + "@" + o);
        return v == null ? defaultVal : v;
    }

    private void doPutMyVar(Object o, Object o2, Object ruleKey) {
        if (!(o instanceof String)) return;
        if (o2 == null || o2 instanceof Undefined) return;
        String v = (o2 instanceof String) ? (String) o2 : GSON.toJson(o2);
        HikerSession.putProcessVar(ruleTitle(ruleKey) + "@" + o, v);
    }

    private void doClearMyVar(Object o, Object ruleKey) {
        if (!(o instanceof String)) return;
        HikerSession.removeProcessVar(ruleTitle(ruleKey) + "@" + o);
    }

    private Object doGetPublicItem(Object k1, Object def) {
        String key = getStringOrNull(k1);
        String defaultValue = getStringOrNull(def);
        if (defaultValue == null) defaultValue = "";
        return strOrNull(HikerStore.getPublicItem(key, defaultValue));
    }

    private void doSetPublicItem(Object k1, Object v) {
        String key = getStringOrNull(k1);
        String value = getStringOrNull(v);
        if (key == null || value == null) throw new IllegalArgumentException("参数类型只能是字符串");
        HikerStore.setPublicItem(key, value);
    }

    /** C9: fetch/request/post/postRequest/fetchCookie 统一入口；hiker://page/ 走子页面解析 */
    private Object doFetch(String kind, Object urlObj, Object optsObj) {
        String url = asString(urlObj);
        Map<String, Object> opts = asOptions(optsObj);
        if (url != null) {
            String u = url.trim();
            if (u.startsWith("hiker://page/")) {
                return pageJson(u);
            }
        }
        switch (kind) {
            case "fetch":
                return HikerHttp.fetch(url, opts);
            case "request":
                return HikerHttp.request(url, opts);
            case "post":
                return HikerHttp.post(url, opts, false);
            case "postRequest":
                return HikerHttp.post(url, opts, true);
            case "fetchCookie":
                return HikerHttp.fetchCookie(url, opts);
            default:
                return "";
        }
    }

    /** request("hiker://page/xxx") 返回页面规则 JSON（含 path/name/rule 等原始字段） */
    private String pageJson(String url) {
        try {
            HikerRuleParser.PageResult pr = HikerRuleParser.parsePage(ruleJson, url, ruleLookup);
            if (pr.rawJson != null && !pr.rawJson.isEmpty()) {
                try {
                    JsonObject obj = GSON.fromJson(pr.rawJson, JsonObject.class);
                    if (obj != null && obj.has("rule") && obj.get("rule").isJsonPrimitive()) {
                        obj.addProperty("rule", pageRuleCode(obj.get("rule").getAsString()));
                    }
                    return obj == null ? pr.rawJson : obj.toString();
                } catch (Exception ignored) {
                    return pr.rawJson;
                }
            }
            Map<String, Object> m = new LinkedHashMap<String, Object>();
            m.put("path", pr.path);
            if (pr.name != null && !pr.name.isEmpty()) m.put("name", pr.name);
            m.put("rule", pageRuleCode(pr.rule));
            if (pr.colType != null && !pr.colType.isEmpty()) m.put("col_type", pr.colType);
            return GSON.toJson(m);
        } catch (Exception e) {
            return "";
        }
    }

    /** 子页面规则统一转为可直接 eval 的 JS：剥离 js: 标记后再做兼容变换 */
    private static String pageRuleCode(String r) {
        if (r == null || r.isEmpty()) return "";
        if (r.startsWith("js:")) r = r.substring(3);
        return patchDetailPreResolve(HikerJsCompat.transform(r));
    }

    /**
     * 详情页选集预解析降级：部分规则（如咕噜咕噜）详情脚本会把当前线路每一集都同步请求一次
     * play 接口换成直链，24 集剧集 × 单次 0.5~1s 直接顶穿详情脚本超时，且线路重放时成倍放大。
     * 选集本身已带 @rule=js:...play() 懒解析地址，播放时解析即可（宿主播放链路已支持），
     * 这里跳过这段「选集直链预解析」循环，保留懒解析 URL。
     */
    private static String patchDetailPreResolve(String code) {
        if (code == null || !code.contains("_resolveEp(cl.parser_id, epR.id)")
            || !code.contains("epR.url = uR ?")) return code;
        return code.replaceAll(
            "for\\s*\\(\\s*var\\s+ri\\s*=\\s*0\\s*;\\s*ri\\s*<\\s*cl\\.episodes\\.length\\s*;\\s*ri\\+\\+\\s*\\)",
            "for (var ri = 0; ri < 0; ri++)");
    }

    /** $.require 取子页面代码：去掉 js: 前缀后返回给 JS eval */
    private String pageCode(String url) {
        try {
            HikerRuleParser.PageResult pr = HikerRuleParser.parsePage(ruleJson, url, ruleLookup);
            return pageRuleCode(pr.rule);
        } catch (Exception e) {
            return "";
        }
    }

    private Object doGetItem(Object k1, Object def, Object ruleKey) {
        String key = getStringOrNull(k1);
        String defaultValue = getStringOrNull(def);
        if (defaultValue == null) defaultValue = "";
        return strOrNull(HikerStore.getItem(ruleTitle(ruleKey), key, defaultValue));
    }

    private void doSetItem(Object k1, Object v, Object ruleKey) {
        String key = getStringOrNull(k1);
        String value = getStringOrNull(v);
        if (key == null || value == null) throw new IllegalArgumentException("参数类型只能是字符串");
        HikerStore.setItem(ruleTitle(ruleKey), key, value);
    }

    /** 规则 JSON 中的全局 params 字段（与 HikerRuleParser.PageResult.paramsJson 对齐） */
    private String paramsJson() {
        try {
            JsonObject o = GSON.fromJson(ruleJson, JsonObject.class);
            if (o != null && o.has("params")) {
                return o.get("params").isJsonPrimitive()
                    ? o.get("params").getAsString() : o.get("params").toString();
            }
        } catch (Exception ignored) {
        }
        return "";
    }

    /**
     * 手册 §73：移除 M3U8 中 #EXT-X-DISCONTINUITY 包裹的疑似广告片段。
     * 入参可为 m3u8 文本或 http(s) 地址；返回修正为绝对 URI 的清理后文本，
     * 由调用方决定缓存落盘或交给播放器，不把伪地址直接传给 mpv。
     */
    private Object doClearM3u8Ad(Object src, Object options, Object rulesObj) {
        String url = "";
        String text = asString(src);
        if (text == null || text.isEmpty()) return "";
        if (!text.trim().startsWith("#EXTM3U")) {
            url = HikerUrl.clearTag(text.trim());
            if (!url.startsWith("http://") && !url.startsWith("https://")) return "";
            text = HikerHttp.fetch(url, asOptions(options));
            if (text == null || text.isEmpty()) return "";
        }
        String[] lines = text.split("\\r?\\n", -1);
        StringBuilder sb = new StringBuilder(text.length());
        int discont = 0;
        for (int i = 0; i < lines.length; i++) {
            String line = lines[i];
            String trimmed = line.trim();
            if (trimmed.startsWith("#EXT-X-DISCONTINUITY")) {
                discont++;
                // 两个 DISCONTINUITY 标记之间的片段为广告段，直接丢弃
                continue;
            }
            if (discont % 2 == 1) continue;
            if (sb.length() > 0) sb.append('\n');
            sb.append(line);
        }
        return doFixM3u8(url, sb.toString());
    }

    public static String fixM3u8Text(String base, String text) {
        Object out = doFixM3u8(base, text);
        return out == null ? "" : String.valueOf(out);
    }

    /** 手册 §51：把 M3U8 文本中的相对 URI 按 base 补全为绝对路径 */
    private static String doFixM3u8(Object baseObj, Object textObj) {
        String text = asString(textObj);
        if (text == null || text.isEmpty()) return "";
        String base = asString(baseObj);
        if (base == null || base.trim().isEmpty()) return text;
        String[] lines = text.split("\\r?\\n", -1);
        StringBuilder sb = new StringBuilder(text.length());
        for (int i = 0; i < lines.length; i++) {
            String line = lines[i];
            if (!line.trim().startsWith("#") && !line.trim().isEmpty()) {
                String u = line.trim();
                if (!u.startsWith("http://") && !u.startsWith("https://") && !u.startsWith("data:")) {
                    line = HikerSelector.joinUrl(base, u);
                }
            } else if (line.indexOf("URI=\"") >= 0) {
                int s = line.indexOf("URI=\"") + 5;
                int e = line.indexOf('"', s);
                if (e > s) {
                    String u = line.substring(s, e);
                    if (!u.startsWith("http://") && !u.startsWith("https://") && !u.startsWith("data:")) {
                        line = line.substring(0, s) + HikerSelector.joinUrl(base, u) + line.substring(e);
                    }
                }
            }
            if (sb.length() > 0) sb.append('\n');
            sb.append(line);
        }
        return sb.toString();
    }

    private static String getStringOrNull(Object o) {
        if (o == null || o instanceof Undefined) return null;
        return o instanceof String ? (String) o : null;
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> asOptions(Object o) {
        if (o instanceof Map) return (Map<String, Object>) o;
        return null;
    }

    @SuppressWarnings("unchecked")
    private static Object doBatchFetch(Object params, Object threadNum) {
        if (!(params instanceof List)) return "[]";
        int threads = 0;
        if (threadNum instanceof Number) threads = ((Number) threadNum).intValue();
        else if (threadNum != null && !(threadNum instanceof Undefined)) {
            try { threads = Integer.parseInt(String.valueOf(threadNum)); } catch (Exception ignored) {}
        }
        return HikerHttp.batchFetch((List<Object>) params, threads);
    }

    /** C12: pdfa/pdfh/pd DOM 辅助 API（对齐 drpy/HikerView，元素以整数句柄传递） */
    private Element resolveDom(Object o) {
        if (o instanceof Number) {
            return domCache.get(Integer.valueOf(((Number) o).intValue()));
        }
        if (o instanceof Map) {
            Object id = ((Map<?, ?>) o).get("__hikerDom");
            if (id instanceof Number) return domCache.get(Integer.valueOf(((Number) id).intValue()));
        }
        String html = asString(o);
        if (html == null || html.trim().isEmpty()) return null;
        try {
            return Jsoup.parse(html);
        } catch (Exception ignored) {
            return null;
        }
    }

    private Object doPdfa(Object h, Object ruleObj) {
        Element el = resolveDom(h);
        String rule = asString(ruleObj);
        if (el == null || rule == null || rule.isEmpty()) return new ArrayList<Map<String, Object>>();
        String[] chain = rule.split("&&", -1);
        List<Element> cur = new ArrayList<Element>();
        cur.add(el);
        for (int c = 0; c < chain.length; c++) {
            String part = chain[c].trim();
            if (part.isEmpty()) continue;
            Elements next = new Elements();
            for (int k = 0; k < cur.size(); k++) {
                next.addAll(HikerSelector.selectElements(cur.get(k), part));
            }
            cur = new ArrayList<Element>(next);
        }
        List<Map<String, Object>> out = new ArrayList<Map<String, Object>>();
        for (int i = 0; i < cur.size(); i++) {
            Element e = cur.get(i);
            int id = ++domSeq;
            domCache.put(Integer.valueOf(id), e);
            Map<String, Object> m = new LinkedHashMap<String, Object>();
            m.put("__hikerDom", Integer.valueOf(id));
            m.put("text", e.text());
            m.put("html", e.html());
            out.add(m);
        }
        return out;
    }

    private Object doPdfh(Object h, Object ruleObj) {
        Element el = resolveDom(h);
        String rule = asString(ruleObj);
        if (el == null || rule == null || rule.isEmpty()) return "";
        return HikerSelector.getTextByRule(el, rule, null);
    }

    private Object doPd(Object h, Object ruleObj, Object baseObj) {
        Element el = resolveDom(h);
        String rule = asString(ruleObj);
        if (el == null || rule == null || rule.isEmpty()) return "";
        String base = asString(baseObj);
        return HikerSelector.getUrlByRule(base == null ? "" : base, el, rule, null);
    }

    private Object doPdfla(Object h, Object ruleObj, Object baseObj) {
        Element el = resolveDom(h);
        String rule = asString(ruleObj);
        if (el == null || rule == null || rule.isEmpty()) return new ArrayList<String>();
        Elements es = HikerSelector.selectElements(el, rule);
        String base = asString(baseObj);
        List<String> out = new ArrayList<String>();
        for (int i = 0; i < es.size(); i++) {
            out.add(HikerSelector.getUrl(es.get(i), "href", base == null ? "" : base, null));
        }
        return out;
    }

    private void doSetResult(Object o, Object callbackKey, Object ruleKey, Object typeKey) {
        String type = asString(typeKey);
        if ("lastChapter".equals(type)) {
            doSetStrResult(o, callbackKey, ruleKey);
        } else if ("search".equals(type)) {
            doSetSearchResult(o, callbackKey, ruleKey, typeKey);
        } else {
            doSetHomeResult(o, callbackKey, ruleKey, typeKey);
        }
    }

    private void doSetHomeResult(Object o, Object callbackKey, Object ruleKey, Object typeKey) {
        if ("search".equals(asString(typeKey))) {
            doSetSearchResult(o, callbackKey, ruleKey, typeKey);
            return;
        }
        List<Map<String, Object>> items = HikerSession.normalizeItems(o, false);
        if (items == null) {
            session.setError(prefixRuleTitle(ruleKey, "分类结果解析失败！请检查规则：setHomeResult is not JSONObject"));
            return;
        }
        session.putRawResult(asString(callbackKey), o, "home");
        session.putRawList(asString(callbackKey), HikerSession.extractRawItems(o), false);
    }

    private void doSetSearchResult(Object o, Object callbackKey, Object ruleKey, Object typeKey) {
        if ("home".equals(asString(typeKey))) {
            doSetHomeResult(o, callbackKey, ruleKey, typeKey);
            return;
        }
        List<Map<String, Object>> items = HikerSession.normalizeItems(o, true);
        if (items == null) {
            session.setError(prefixRuleTitle(ruleKey, "搜索结果解析失败！请检查规则"));
            return;
        }
        session.putRawResult(asString(callbackKey), o, "search");
        session.putRawList(asString(callbackKey), HikerSession.extractRawItems(o), true);
    }

    private void doSetStrResult(Object o, Object callbackKey, Object ruleKey) {
        if (!(o instanceof String)) {
            session.setError(prefixRuleTitle(ruleKey, "解析失败！请检查规则"));
            return;
        }
        session.putStrResult(asString(callbackKey), (String) o);
    }

    private void doSetError(Object o, Object ruleKey) {
        String msg = errorText(o);
        // 规范 §6.4：Rhino 行号用 MY_PRE_LINE 换算回用户规则文件真实行号（N - MY_PRE_LINE - 1）
        if (o instanceof Map) {
            Object ln = ((Map<?, ?>) o).get("lineNumber");
            Object src = ((Map<?, ?>) o).get("sourceName");
            String source = src == null ? "" : String.valueOf(src);
            if (ln instanceof Number && source.indexOf("eval") < 0) {
                int real = ((Number) ln).intValue() - session.getPreLine() - 1;
                if (real > 0) msg = msg + " (第 " + real + " 行)";
            }
        }
        if (msg.length() > 2000) msg = msg.substring(0, 2000);
        String prefix = ruleTitle(ruleKey);
        String full = (prefix.isEmpty() ? "" : prefix) + "解析失败！" + msg;
        session.setError(full);
    }

    private Object doGetParam(Context cx, Scriptable scope, Object key, Object defaultVal, Object urlKey) {
        String k = asString(key);
        Map<String, String> params = parseParams(asString(urlKey));
        if (k != null && params.containsKey(k)) return params.get(k);
        if (defaultVal instanceof Undefined) return Undefined.instance;
        return HikerJs.toJs(cx, scope, defaultVal);
    }

    private Object doGetHome(Object url, Object urlKey) {
        String u = asString(url);
        if (u == null || u.isEmpty()) u = asString(urlKey);
        if (u == null || u.isEmpty()) return "";
        try {
            URL parsed = new URL(u);
            return parsed.getProtocol() + "://" + parsed.getHost() + "/";
        } catch (Exception e) {
            return "";
        }
    }

    private void doLog(Object o, Object ruleKey) {
        String title = ruleTitle(ruleKey);
        String msg = o instanceof String ? (String) o : String.valueOf(o);
        session.addLog(title.isEmpty() ? msg : title + ": " + msg);
    }

    // ---------- helpers ----------

    private static String oneOrZero(Object o) {
        if (o instanceof Boolean) return ((Boolean) o) ? "1" : "0";
        if (o instanceof Number) return ((Number) o).doubleValue() != 0 ? "1" : "0";
        String s = asString(o);
        return "1".equals(s) || "true".equalsIgnoreCase(s) ? "1" : "0";
    }

    private static Object arg(Object[] a, int i) {
        return i >= 0 && i < a.length ? a[i] : null;
    }

    private static String asString(Object o) {
        if (o == null || o instanceof Undefined) return null;
        if (o instanceof String) return (String) o;
        if (o instanceof Number || o instanceof Boolean) return String.valueOf(o);
        return String.valueOf(o);
    }

    private static Object strOrNull(String s) {
        return s == null ? Undefined.instance : s;
    }

    private static String ruleTitle(Object ruleKey) {
        if (ruleKey instanceof Map) {
            Map<?, ?> m = (Map<?, ?>) ruleKey;
            Object dn = m.get("displayName");
            if (dn != null && !String.valueOf(dn).isEmpty()) return String.valueOf(dn);
            Object t = m.get("title");
            if (t != null) return String.valueOf(t);
        } else if (ruleKey instanceof String) {
            // 规范隐藏注入键 ruleTitleKey = MY_TICKET：反查规则标题作为存储命名空间
            String mapped = HikerRuntime.titleForTicket((String) ruleKey);
            if (mapped != null) return mapped;
        }
        return "";
    }

    /** 官方 readFile/saveFile 的 mode 默认 1（AES 加解密），仅显式 0/false 为明文 */
    private static boolean fileMode(Object[] args, int idx) {
        Object v = arg(args, idx);
        if (v == null || v instanceof Undefined) return true;
        if (v instanceof Boolean) return ((Boolean) v).booleanValue();
        if (v instanceof Number) return ((Number) v).doubleValue() != 0;
        String s = String.valueOf(v).trim();
        return !s.isEmpty() && !"0".equals(s) && !"false".equalsIgnoreCase(s);
    }

    private static String prefixRuleTitle(Object ruleKey, String msg) {
        String t = ruleTitle(ruleKey);
        return t.isEmpty() ? msg : t + "---" + msg;
    }

    private static String errorText(Object o) {
        if (o == null || o instanceof Undefined) return "";
        if (o instanceof String) return (String) o;
        if (o instanceof Map) {
            Map<?, ?> m = (Map<?, ?>) o;
            if (m.containsKey("message")) return String.valueOf(m.get("message"));
            return String.valueOf(o);
        }
        return String.valueOf(o);
    }

    private static String decodeConflict(String s) {
        if (s == null) return null;
        return s.replace("？？", "?").replace("＆＆", "&").replace("；；", ";").replace("，，", ",");
    }

    /** 与海阔 HttpParser.getParamsByUrl 对齐：去掉 ; 附加段，解析 ? 后 k=v（值做冲突字符解码） */
    public static Map<String, String> parseParams(String url) {
        Map<String, String> out = new HashMap<String, String>();
        if (url == null || url.isEmpty()) return out;
        String first = url.split(";", -1)[0];
        int q = first.indexOf('?');
        if (q < 0) return out;
        String query = first.substring(q + 1);
        for (String pair : query.split("&")) {
            if (pair.isEmpty()) continue;
            int eq = pair.indexOf('=');
            if (eq < 0) continue;
            String k = pair.substring(0, eq);
            String v = decodeConflict(pair.substring(eq + 1));
            out.put(k, v);
        }
        return out;
    }
}

package com.github.catvod.spider;

import android.content.Context;
import com.github.catvod.crawler.Spider;
import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import hiker.HikerHttp;

import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * XBiubiu（猫影视 XB / 小黄瓜规则）通用规则 Spider。
 *
 * 背景：聚合配置里 `csp_XBiubiu` 有 14 站，全部无站点 jar，但 `ext` 是明文
 * JSONC（含 // 注释）规则 URL，此前因内置 JVM 无该类而成为头号高频缺类。
 *
 * 规则语义（按 12 份真实规则样本与 dmxq.fun / bidiys.cc 实测归纳）：
 *   - url / fenlei / houzhui：站点根、分类 `名称$路径#...`、分类路径后缀，
 *     分类页 URL = url + tid + (pg>1 ? pg : "") + houzhui（MACCMS 伪静态分页）
 *   - shifouercijiequ=1：先按 jiequqian/jiequhou 截出列表区，再按
 *     jiequshuzuqian/jiequshuzuhou 切成条目块；=0 时直接切条目块
 *   - tupianqian/hou、biaotiqian/hou、lianjieqian/hou：条目块内起止字符串截取
 *   - ssmoshi=0：搜索走 suggest JSON（jspic/jsname/jsid + sousuohouzhui）
 *   - ssmoshi=1：搜索页 HTML 用 ss* 系列规则切片
 *   - bf* / bfy*：详情页播放列表分组与选集链接
 *   - player_aaaa JSON 或直链正则：播放页解析真实 m3u8/mp4 地址
 *
 * 只输出合法 TVBox/CatVod JSON，不向 SpiderRunner 抛异常。
 */
public class XBiubiu extends Spider {
    private static final Gson GSON = new GsonBuilder().disableHtmlEscaping().create();
    private static final int MAX_RULE_BYTES = 512 * 1024;
    private static final int TIMEOUT_MS = 12000;
    private static final long RULE_TTL_MS = 30L * 60L * 1000L;
    private static final String DEFAULT_UA = "Mozilla/5.0 (Linux; Android 12; Pixel 5) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36";

    /** 规则缓存：ext（URL 或内联 JSON）→ 带时间戳的规则对象 */
    private static final Map<String, CachedRule> RULE_CACHE = new ConcurrentHashMap<String, CachedRule>();
    private static final Pattern DIRECT_VIDEO = Pattern.compile(
        "(https?:\\\\?/\\\\?/[^\\s\"'<>\\\\]+?\\.(?:m3u8|mp4|mkv|flv|webm)(?:\\?[^\\s\"'<>\\\\]*)?)",
        Pattern.CASE_INSENSITIVE);
    private static final Pattern TITLE_TAG = Pattern.compile("<title[^>]*>([\\s\\S]*?)</title>", Pattern.CASE_INSENSITIVE);
    private static final Pattern H1_TAG = Pattern.compile("<h1[^>]*>([\\s\\S]*?)</h1>", Pattern.CASE_INSENSITIVE);
    private static final Pattern OG_IMAGE = Pattern.compile(
        "<meta[^>]+property=[\"']og:image[\"'][^>]+content=[\"']([^\"']+)[\"']", Pattern.CASE_INSENSITIVE);

    private static final class CachedRule {
        final Rule rule;
        final long at;
        CachedRule(Rule rule) { this.rule = rule; this.at = System.currentTimeMillis(); }
    }

    private static final class Slice {
        String picPre = "", picPost = "";
        String namePre = "", namePost = "";
        String linkPre = "", linkPost = "";
        boolean secondary = false;
        String outerPre = "", outerPost = "";
        String blockPre = "", blockPost = "";
    }

    private static final class Rule {
        String url = "";
        String tihuan = "";
        String user = "";
        String shouye = "";
        String fenlei = "";
        String houzhui = "";
        String sousuoQian = "", sousuoHou = "", sousuoHouzhui = "";
        String ssMode = "0";
        String jsPic = "pic", jsName = "name", jsId = "id";
        String zhuangtaiPre = "", zhuangtaiPost = "";
        String daoyanPre = "", daoyanPost = "";
        String zhuyanPre = "", zhuyanPost = "";
        String juqingPre = "", juqingPost = "";
        Slice home = new Slice();
        Slice search = new Slice();
        Slice playList = new Slice();
        Slice playEpisode = new Slice();
    }

    private Rule rule;

    @Override
    public void init(Context context, String extend) {
        String ext = extend == null ? "" : extend.trim();
        CachedRule cached = RULE_CACHE.get(ext);
        if (cached != null && System.currentTimeMillis() - cached.at < RULE_TTL_MS) {
            this.rule = cached.rule;
            return;
        }
        try {
            String raw = ext;
            if (raw.startsWith("http://") || raw.startsWith("https://")) {
                Map<String, String> h = new HashMap<String, String>();
                h.put("User-Agent", DEFAULT_UA);
                raw = httpGet(raw, h);
            }
            if (raw.length() > MAX_RULE_BYTES) raw = raw.substring(0, MAX_RULE_BYTES);
            this.rule = parseRule(raw);
            RULE_CACHE.put(ext, new CachedRule(this.rule));
        } catch (Throwable ignored) {
            if (this.rule == null) this.rule = new Rule();
        }
    }

    private static String s(JsonObject o, String key) {
        if (o == null || !o.has(key) || o.get(key).isJsonNull()) return "";
        String v = o.get(key).getAsString().trim();
        return "空".equals(v) ? "" : v;
    }

    private static void fillSlice(Slice dst, JsonObject o, String pre, String post,
                                  String sec, String outerPre, String outerPost,
                                  String blockPre, String blockPost,
                                  String picPre, String picPost,
                                  String namePre, String namePost,
                                  String linkPre, String linkPost) {
        dst.secondary = "1".equals(s(o, sec));
        dst.outerPre = s(o, outerPre);
        dst.outerPost = s(o, outerPost);
        dst.blockPre = s(o, blockPre);
        dst.blockPost = s(o, blockPost);
        dst.picPre = s(o, picPre);
        dst.picPost = s(o, picPost);
        dst.namePre = s(o, namePre);
        dst.namePost = s(o, namePost);
        dst.linkPre = s(o, linkPre);
        dst.linkPost = s(o, linkPost);
    }

    /** 规则文件是 JSONC（含 // 与 /* ... *\/ 注释、偶发尾逗号），先清洗再交给 Gson */
    private static String stripJsonComments(String src) {
        if (src == null) return "";
        StringBuilder out = new StringBuilder(src.length());
        boolean inStr = false, esc = false;
        int i = 0, n = src.length();
        while (i < n) {
            char c = src.charAt(i);
            if (inStr) {
                out.append(c);
                if (esc) esc = false;
                else if (c == '\\') esc = true;
                else if (c == '"') inStr = false;
                i++;
                continue;
            }
            if (c == '"') {
                inStr = true;
                out.append(c);
                i++;
            } else if (c == '/' && i + 1 < n && src.charAt(i + 1) == '/') {
                while (i < n && src.charAt(i) != '\n') i++;
            } else if (c == '/' && i + 1 < n && src.charAt(i + 1) == '*') {
                i += 2;
                while (i + 1 < n && !(src.charAt(i) == '*' && src.charAt(i + 1) == '/')) i++;
                i += 2;
            } else {
                out.append(c);
                i++;
            }
        }
        return out.toString().replaceAll(",\\s*([}\\]])", "$1");
    }

    private static Rule parseRule(String raw) {
        Rule r = new Rule();
        JsonObject o = JsonParser.parseString(stripJsonComments(raw)).getAsJsonObject();
        r.url = s(o, "url");
        r.tihuan = s(o, "tihuan");
        r.user = s(o, "User");
        r.shouye = s(o, "shouye");
        r.fenlei = s(o, "fenlei");
        r.houzhui = s(o, "houzhui");
        r.sousuoQian = s(o, "sousuoqian");
        r.sousuoHou = s(o, "sousuohou");
        r.sousuoHouzhui = s(o, "sousuohouzhui");
        r.ssMode = s(o, "ssmoshi");
        r.jsPic = s(o, "jspic");
        r.jsName = s(o, "jsname");
        r.jsId = s(o, "jsid");
        r.zhuangtaiPre = s(o, "zhuangtaiqian");
        r.zhuangtaiPost = s(o, "zhuangtaihou");
        r.daoyanPre = s(o, "daoyanqian");
        r.daoyanPost = s(o, "daoyanhou");
        r.zhuyanPre = s(o, "zhuyanqian");
        r.zhuyanPost = s(o, "zhuyanhou");
        r.juqingPre = s(o, "juqingqian");
        r.juqingPost = s(o, "juqinghou");

        fillSlice(r.home, o, "shifouercijiequ", "", "shifouercijiequ",
            "jiequqian", "jiequhou", "jiequshuzuqian", "jiequshuzuhou",
            "tupianqian", "tupianhou", "biaotiqian", "biaotihou", "lianjieqian", "lianjiehou");
        fillSlice(r.search, o, "sousuoshifouercijiequ", "", "sousuoshifouercijiequ",
            "ssjiequqian", "ssjiequhou", "ssjiequshuzuqian", "ssjiequshuzuhou",
            "sstupianqian", "sstupianhou", "ssbiaotiqian", "ssbiaotihou", "sslianjieqian", "sslianjiehou");
        // 搜索 HTML 规则样本里 ss* 常留空，此时回退到首页切片规则（同一套页面模板）
        if (r.search.blockPre.isEmpty()) {
            r.search.blockPre = r.home.blockPre;
            r.search.blockPost = r.home.blockPost;
            r.search.secondary = r.home.secondary;
            r.search.outerPre = r.home.outerPre;
            r.search.outerPost = r.home.outerPost;
        }
        if (r.search.picPre.isEmpty()) { r.search.picPre = r.home.picPre; r.search.picPost = r.home.picPost; }
        if (r.search.namePre.isEmpty()) { r.search.namePre = r.home.namePre; r.search.namePost = r.home.namePost; }
        if (r.search.linkPre.isEmpty()) { r.search.linkPre = r.home.linkPre; r.search.linkPost = r.home.linkPost; }

        fillSlice(r.playList, o, "bfshifouercijiequ", "", "bfshifouercijiequ",
            "bfjiequqian", "bfjiequhou", "bfjiequshuzuqian", "bfjiequshuzuhou",
            "", "", "", "", "", "");
        fillSlice(r.playEpisode, o, "bfyshifouercijiequ", "", "bfyshifouercijiequ",
            "bfyjiequqian", "bfyjiequhou", "bfyjiequshuzuqian", "bfyjiequshuzuhou",
            "", "", "bfbiaotiqian", "bfbiaotihou", "bflianjieqian", "bflianjiehou");
        return r;
    }

    private Map<String, String> headers() {
        Map<String, String> h = new LinkedHashMap<String, String>();
        if (rule.user != null && !rule.user.isEmpty() && !"空".equals(rule.user)) {
            if (rule.user.toLowerCase().startsWith("user-agent:")) {
                h.put("User-Agent", rule.user.substring(rule.user.indexOf(':') + 1).trim());
            } else {
                h.put("User-Agent", rule.user);
            }
        } else {
            // 不带 UA 时 Java 默认 Java/17 会被 MACCMS 站点的 robots/UA 拦截返回 403
            h.put("User-Agent", DEFAULT_UA);
        }
        return h;
    }

    private static String httpGet(String url, Map<String, String> headers) {
        Map<String, Object> op = new HashMap<String, Object>();
        op.put("timeout", TIMEOUT_MS);
        if (headers != null && !headers.isEmpty()) op.put("headers", headers);
        return HikerHttp.fetch(url, op);
    }

    private String absUrl(String link) {
        if (link == null) return "";
        String v = unescape(link.trim());
        if (v.isEmpty() || v.startsWith("javascript:") || v.contains("cnzz.com")) return "";
        if (v.startsWith("http://") || v.startsWith("https://")) return v;
        String base = rule.url.endsWith("/") ? rule.url : rule.url + "/";
        if (v.startsWith("/")) {
            String root = rule.url;
            int p = root.indexOf("://");
            if (p >= 0) {
                int slash = root.indexOf('/', p + 3);
                if (slash > 0) root = root.substring(0, slash);
            }
            return root + v;
        }
        return base + v;
    }

    private static String unescape(String s) {
        if (s == null || s.isEmpty()) return "";
        return s.replace("&amp;", "&").replace("\\/", "/").replace("\\\"", "\"").trim();
    }

    private static String stripTags(String s) {
        if (s == null) return "";
        return s.replaceAll("<[^>]+>", "").replace("&nbsp;", " ").replace("&amp;", "&").trim();
    }

    /** 起止字符串之间的内容；空起点从 0 开始，空终点到末尾 */
    private static String between(String text, String pre, String post) {
        if (text == null || text.isEmpty()) return "";
        int a = 0;
        if (pre != null && !pre.isEmpty()) {
            a = text.indexOf(pre);
            if (a < 0) return "";
            a += pre.length();
        }
        int b = text.length();
        if (post != null && !post.isEmpty()) {
            b = text.indexOf(post, a);
            if (b < 0) b = text.length();
        }
        return text.substring(a, b);
    }

    /** 按起止标记顺序截取全部片段（不重叠） */
    private static List<String> sliceAll(String text, String pre, String post, int limit) {
        List<String> out = new ArrayList<String>();
        if (text == null || text.isEmpty()) return out;
        if (pre == null || pre.isEmpty()) {
            int b = (post == null || post.isEmpty()) ? text.length() : text.indexOf(post);
            if (b < 0) b = text.length();
            out.add(text.substring(0, b));
            return out;
        }
        int from = 0;
        while (out.size() < limit) {
            int a = text.indexOf(pre, from);
            if (a < 0) break;
            a += pre.length();
            int b = (post == null || post.isEmpty()) ? text.length() : text.indexOf(post, a);
            if (b < 0) b = text.length();
            out.add(text.substring(a, b));
            from = b > a ? b : a + 1;
        }
        return out;
    }

    /** 先按外层区域裁剪，再按块起止切出条目，逐条抽取图片/标题/链接 */
    private List<JsonObject> parseItems(String html, Slice sl, String baseUrl) {
        List<JsonObject> out = new ArrayList<JsonObject>();
        if (html == null || html.isEmpty() || sl.blockPre.isEmpty()) return out;
        String region = html;
        if (sl.secondary || !sl.outerPre.isEmpty()) {
            List<String> outer = sliceAll(html, sl.outerPre, sl.outerPost, 1);
            if (outer.isEmpty()) return out;
            region = outer.get(0);
        }
        List<String> blocks = sliceAll(region, sl.blockPre, sl.blockPost, 300);
        for (String blk : blocks) {
            String name = stripTags(unescape(between(blk, sl.namePre, sl.namePost)));
            String link = between(blk, sl.linkPre, sl.linkPost);
            String pic = unescape(between(blk, sl.picPre, sl.picPost));
            String url = absUrl(link);
            if (url.isEmpty()) continue;
            // 有些规则（如 lianjieqian="qianoo.cn"）截出的是域名之后的相对路径，
            // 拼上站点根即可得到完整详情地址。
            if (sl.linkPre.contains("://") == false && link.startsWith("/") == false
                && !link.startsWith("http") && sl.linkPre.indexOf('.') > 0 && !name.isEmpty()) {
                String candidate = absUrl(sl.linkPre + link);
                if (!candidate.isEmpty()) url = candidate;
            }
            JsonObject vod = new JsonObject();
            vod.addProperty("vod_id", url);
            vod.addProperty("vod_name", name.isEmpty() ? url : name);
            vod.addProperty("vod_pic", pic);
            out.add(vod);
        }
        return out;
    }

    private static String classList(Rule r) {
        JsonArray arr = new JsonArray();
        String[] cats = r.fenlei.split("#");
        for (String cat : cats) {
            int idx = cat.indexOf('$');
            if (idx <= 0) continue;
            JsonObject c = new JsonObject();
            c.addProperty("type_id", cat.substring(idx + 1).trim());
            c.addProperty("type_name", cat.substring(0, idx).trim());
            arr.add(c);
        }
        return arr.toString();
    }

    private static String listJson(JsonArray classes, List<JsonObject> list) {
        JsonObject root = new JsonObject();
        root.add("class", classes);
        root.add("list", toArray(list));
        return root.toString();
    }

    private static JsonArray toArray(List<JsonObject> list) {
        JsonArray arr = new JsonArray();
        for (JsonObject o : list) arr.add(o);
        return arr;
    }

    @Override
    public String homeContent(boolean filter) {
        if (rule == null || rule.url.isEmpty()) return emptyResult();
        JsonArray classes = new JsonArray();
        try {
            for (JsonElement e : JsonParser.parseString(classList(rule)).getAsJsonArray()) classes.add(e);
        } catch (Throwable ignored) {}
        List<JsonObject> list = new ArrayList<JsonObject>();
        if ("1".equals(rule.shouye)) {
            String html = httpGet(rule.url, headers());
            list = parseItems(html, rule.home, rule.url);
        }
        return listJson(classes, list);
    }

    @Override
    public String homeVideoContent() {
        if (rule == null || rule.url.isEmpty()) return emptyList();
        return "{\"list\":" + toArray(parseItems(httpGet(rule.url, headers()), rule.home, rule.url)) + "}";
    }

    @Override
    public String categoryContent(String tid, String pg, boolean filter, HashMap<String, String> extend) {
        if (rule == null || rule.url.isEmpty()) return emptyList();
        String page = "";
        try {
            int p = Integer.parseInt(pg == null ? "1" : pg);
            if (p > 1) page = String.valueOf(p);
        } catch (Throwable ignored) {}
        String target = absUrl(tid + page + rule.houzhui);
        String html = httpGet(target, headers());
        List<JsonObject> list = parseItems(html, rule.home, rule.url);
        JsonObject root = new JsonObject();
        root.add("list", toArray(list));
        root.addProperty("page", pg == null ? "1" : pg);
        root.addProperty("pagecount", 999);
        root.addProperty("limit", list.size());
        root.addProperty("total", list.size());
        return root.toString();
    }

    @Override
    public String searchContent(String key, boolean quick, String pg) {
        if (rule == null || rule.url.isEmpty() || rule.sousuoQian.isEmpty()) return emptyList();
        List<JsonObject> list = new ArrayList<JsonObject>();
        try {
            String kw = URLEncoder.encode(key == null ? "" : key, "UTF-8");
            String searchUrl = absUrl(rule.sousuoQian + kw + rule.sousuoHou);
            String body = httpGet(searchUrl, headers());
            if ("1".equals(rule.ssMode)) {
                list = parseItems(body, rule.search, rule.url);
            } else {
                // MacCMS ajax/suggest：{"list":[{"id":...,"name":...,"pic":...}]}
                JsonObject obj = JsonParser.parseString(body).getAsJsonObject();
                JsonArray arr = obj.has("list") && obj.get("list").isJsonArray()
                    ? obj.getAsJsonArray("list") : new JsonArray();
                for (JsonElement e : arr) {
                    if (!e.isJsonObject()) continue;
                    JsonObject it = e.getAsJsonObject();
                    String id = it.has(rule.jsId) ? it.get(rule.jsId).getAsString() : "";
                    String name = it.has(rule.jsName) ? it.get(rule.jsName).getAsString() : "";
                    String pic = it.has(rule.jsPic) ? it.get(rule.jsPic).getAsString() : "";
                    String detail = rule.sousuoHouzhui.isEmpty()
                        ? absUrl(id) : absUrl(rule.sousuoHouzhui + id + ".html");
                    if (detail.isEmpty() || name.isEmpty()) continue;
                    JsonObject vod = new JsonObject();
                    vod.addProperty("vod_id", detail);
                    vod.addProperty("vod_name", name);
                    vod.addProperty("vod_pic", unescape(pic));
                    list.add(vod);
                }
            }
        } catch (Throwable ignored) {}
        return "{\"list\":" + toArray(list) + "}";
    }

    @Override
    public String searchContent(String key, boolean quick) {
        return searchContent(key, quick, "1");
    }

    @Override
    public String detailContent(List<String> ids) {
        if (rule == null || rule.url.isEmpty() || ids == null || ids.isEmpty()) return emptyList();
        String id = ids.get(0);
        String detailUrl = absUrl(id);
        String html = httpGet(detailUrl, headers());
        JsonObject vod = new JsonObject();
        vod.addProperty("vod_id", detailUrl);

        String name = "";
        Matcher h1 = H1_TAG.matcher(html);
        if (h1.find()) name = stripTags(h1.group(1));
        if (name.isEmpty()) {
            Matcher t = TITLE_TAG.matcher(html);
            if (t.find()) {
                String raw = stripTags(t.group(1));
                int cut = raw.indexOf('-');
                if (cut < 0) cut = raw.indexOf('_');
                name = (cut > 0 ? raw.substring(0, cut) : raw).trim();
            }
        }
        vod.addProperty("vod_name", name.isEmpty() ? id : name);

        String pic = "";
        Matcher og = OG_IMAGE.matcher(html);
        if (og.find()) pic = unescape(og.group(1));
        if (pic.isEmpty() && !rule.home.picPre.isEmpty()) {
            pic = unescape(between(html, rule.home.picPre, rule.home.picPost));
        }
        vod.addProperty("vod_pic", pic);
        vod.addProperty("vod_remarks", stripTags(between(html, rule.zhuangtaiPre, rule.zhuangtaiPost)));
        vod.addProperty("vod_director", stripTags(between(html, rule.daoyanPre, rule.daoyanPost)));
        vod.addProperty("vod_actor", stripTags(between(html, rule.zhuyanPre, rule.zhuyanPost)));
        vod.addProperty("vod_content", stripTags(between(html, rule.juqingPre, rule.juqingPost)));

        // 播放列表：按 bf* 规则切出分组与选集；无规则时用兜底 <a href="/vodplay/...">
        // MACCMS 多线路页中每个 class="module-play-list" 对应一个线路，
        // 线路名来自其前面 .module-tab-item 的 data-dropdown-value。
        Pattern tabLabel = Pattern.compile("data-dropdown-value=[\"']([^\"']+)[\"']");
        List<String> labels = new ArrayList<String>();
        Matcher tm = tabLabel.matcher(html);
        while (tm.find() && labels.size() < 64) labels.add(unescape(tm.group(1)));

        String region = html;
        if (rule.playList.secondary || !rule.playList.outerPre.isEmpty()) {
            List<String> outer = sliceAll(html, rule.playList.outerPre, rule.playList.outerPost, 8);
            if (!outer.isEmpty()) region = outer.get(0);
        }
        String epPre = rule.playEpisode.blockPre.isEmpty() ? "<a" : rule.playEpisode.blockPre;
        String epPost = rule.playEpisode.blockPost.isEmpty() ? "/a>" : rule.playEpisode.blockPost;
        List<String> blocks = rule.playList.blockPre.isEmpty()
            ? java.util.Collections.singletonList(html)
            : sliceAll(region, rule.playList.blockPre, rule.playList.blockPost, 32);
        List<String> froms = new ArrayList<String>();
        List<String> urls = new ArrayList<String>();
        for (int bi = 0; bi < blocks.size(); bi++) {
            List<String> eps = sliceAll(blocks.get(bi), epPre, epPost, 1000);
            if (eps.isEmpty()) eps = java.util.Collections.singletonList(blocks.get(bi));
            StringBuilder episodes = new StringBuilder();
            Map<String, String> seen = new LinkedHashMap<String, String>();
            for (String ep : eps) {
                String epName = stripTags(unescape(between(ep, rule.playEpisode.namePre, rule.playEpisode.namePost)));
                String epLink = between(ep, rule.playEpisode.linkPre, rule.playEpisode.linkPost);
                String epUrl = absUrl(epLink);
                if (epUrl.isEmpty() || seen.containsKey(epUrl)) continue;
                seen.put(epUrl, epName);
                if (episodes.length() > 0) episodes.append('#');
                episodes.append(epName.isEmpty() ? "播放" : epName).append('$').append(epUrl);
            }
            if (episodes.length() == 0) continue;
            froms.add(bi < labels.size() ? labels.get(bi) : ("线路" + (bi + 1)));
            urls.add(episodes.toString());
        }
        vod.addProperty("vod_play_from", froms.isEmpty() ? "biubiu" : join(froms, "$$$"));
        vod.addProperty("vod_play_url", join(urls, "$$$"));
        JsonArray list = new JsonArray();
        list.add(vod);
        return "{\"list\":" + list + "}";
    }

    private static String join(List<String> list, String sep) {
        StringBuilder sb = new StringBuilder();
        for (String s : list) {
            if (sb.length() > 0) sb.append(sep);
            sb.append(s);
        }
        return sb.toString();
    }

    /** 从 HTML 中按大括号配对提取 player_aaaa={...}（其内部有 vod_data 嵌套对象） */
    private static String extractJsonObject(String html, String marker) {
        int i = html.indexOf(marker);
        if (i < 0) return "";
        int start = html.indexOf('{', i + marker.length());
        if (start < 0) return "";
        int depth = 0;
        boolean inStr = false, esc = false;
        for (int p = start; p < html.length(); p++) {
            char c = html.charAt(p);
            if (inStr) {
                if (esc) esc = false;
                else if (c == '\\') esc = true;
                else if (c == '"') inStr = false;
                continue;
            }
            if (c == '"') inStr = true;
            else if (c == '{') depth++;
            else if (c == '}') {
                depth--;
                if (depth == 0) return html.substring(start, p + 1);
            }
        }
        return "";
    }

    @Override
    public String playerContent(String flag, String id, List<String> vipFlags) {
        String playUrl = absUrl(id);
        if (playUrl.isEmpty()) return "{\"parse\":0,\"url\":\"\"}";
        String html = httpGet(playUrl, headers());
        String direct = "";
        String json = extractJsonObject(html, "player_aaaa=");
        if (!json.isEmpty()) {
            try {
                JsonObject o = JsonParser.parseString(json).getAsJsonObject();
                String u = s(o, "url");
                if (u.isEmpty()) u = s(o, "url_next");
                if (u.startsWith("//")) u = "https:" + u;
                if (u.startsWith("http")) direct = unescape(u);
            } catch (Throwable ignored) {}
        }
        if (direct.isEmpty()) {
            Matcher m = DIRECT_VIDEO.matcher(html);
            if (m.find()) direct = unescape(m.group(1));
        }
        Map<String, String> h = headers();
        String referer = playUrl.substring(0, playUrl.indexOf('/', playUrl.indexOf("://") + 3));
        h.put("Referer", referer + "/");
        JsonObject root = new JsonObject();
        root.addProperty("parse", direct.isEmpty() ? 1 : 0);
        root.addProperty("url", direct.isEmpty() ? playUrl : direct);
        root.addProperty("flag", flag == null ? "biubiu" : flag);
        root.addProperty("header", GSON.toJson(h));
        return root.toString();
    }
}

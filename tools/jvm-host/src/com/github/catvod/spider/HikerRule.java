package com.github.catvod.spider;

import android.content.Context;
import com.github.catvod.crawler.Spider;
import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import hiker.HikerApi;
import hiker.HikerHandbook;
import hiker.HikerHttp;
import hiker.HikerItem;
import hiker.HikerProtocol;
import hiker.HikerRuleParser;
import hiker.HikerRuntime;
import hiker.HikerSelector;
import hiker.HikerSession;
import hiker.HikerStore;
import hiker.HikerUrl;
import hiker.model.HikerRuleModel;

import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.net.URLDecoder;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * C11/D1: 海阔视界规则 → TVBox/CatVod Spider 桥接。
 *
 * ArkTS 侧通过 `api = "csp_HikerRule"` 与 `ext = "hiker:v1;dir=<filesDir>;key=<key>"`
 * 进入现有 `JvmSpider` 通道，最终由 `SpiderRunner.call("com.github.catvod.spider.HikerRule", ...)` 调度。
 *
 * 所有方法只产出合法 TVBox JSON，不向 SpiderRunner 抛异常（避免外层出现 "ok":false）。
 * JS 执行严格走 HikerSandbox 白名单，规则内容来自独立 Hiker 目录，不触碰 config_json。
 */
public class HikerRule extends Spider {
    private static final Gson GSON = new GsonBuilder().disableHtmlEscaping().create();
    private static final int MAX_RULE_BYTES = 4 * 1024 * 1024;
    /** 小程序式海阔规则无 class_name/class_url 时，从首页导航项合成的 TVBox 分类 tid 前缀 */
    private static final String NAV_PREFIX = "hiker_nav:";
    private static final int MAX_NAV_CLASSES = 24;
    /** 小程序式海阔规则无 class_name/class_url 时，规则自身真实分类筛选的 tid 前缀 */
    private static final String CATE_PREFIX = "hiker_cate:";
    private static final String FILTER_KEY_CHANNEL = "channel";
    private static final String FILTER_KEY_CLASS = "class";
    private static final String FILTER_KEY_AREA = "area";
    private static final String FILTER_KEY_LANG = "lang";
    private static final String FILTER_KEY_YEAR = "year";
    private static final String FILTER_KEY_SORT = "sort";
    /** 规则自身真实分类筛选缓存：key=规则标识，value=解析出的分区与筛选组 */
    private static final int MAX_STATIC_CACHE = 256;
    private static final Map<String, HikerCategorySchema> CATEGORY_SCHEMAS =
        new ConcurrentHashMap<String, HikerCategorySchema>();
    /** 无内容价值的导航项标题，不作为 TVBox 分类 */
    private static final Set<String> MEANINGLESS_NAV_TITLES = new HashSet<String>(Arrays.asList(
        "收藏", "我的收藏", "搜索", "历史", "播放记录", "观看记录", "下载", "我的下载", "设置", "关于", "反馈",
        "清除缓存", "清理缓存", "清空缓存", "清除数据", "清理数据", "清空数据"
    ));
    /** 非音视频/非直播分类名关键词：小说/漫画/图片/文章等；听书/音频/音乐予以保留（可解析播放） */
    private static final Pattern NON_VIDEO_CATEGORY_NAME = Pattern.compile(
        "小说|网文|电子书|书城|图书|书籍|书库|书架|阅读|文学|漫画|条漫|四格|连环画|绘本|画册|字帖|书法"
        + "|图片|壁纸|美图|写真|图库|相册|图集|高清图|头像|表情包|表情|插画|摄影|套图|街拍|福利图|动图|闪图"
        + "|段子|笑话|文案|语录|文章|资讯|科普"
        + "|(?i)\\b(gif|jpg|png|webp)\\b",
        Pattern.CASE_INSENSITIVE);
    /** 非音视频分类 type_id / 接口路径关键词（audio/music 不属于过滤目标） */
    private static final Pattern NON_VIDEO_CATEGORY_ID = Pattern.compile(
        "(?i)(?:^|[^a-z])(novel|books?|read|reader|manga|comic|pics?|pictures?|images?|photos?|wallpapers?"
        + "|avatars?|emoji|gallery|article|articles|joke|txt|epub|pdf"
        + "|meitu|shutu|xiezhen|xiaoshuo|manhua)(?:$|[^a-z])"
        + "|(?:fq=)(comic|novel|book|pic|image|photo|wallpaper)",
        Pattern.CASE_INSENSITIVE);
    /** 明确属于音视频/直播的分类词，命中时优先保留（如「小说改编剧」「音乐MV」「听书」） */
    private static final Pattern POSITIVE_VIDEO_CATEGORY = Pattern.compile(
        "视频|影视|影片|电影|剧|综艺|动漫|动画|纪录|直播|频道|卫视|央视"
        + "|影院|片场|预告|短片|MV|追剧|看剧|大片|点播|回看|播放|舞台|演唱会"
        + "|听书|评书|有声|音频|音乐|歌曲|广播|电台|播客|MP3",
        Pattern.CASE_INSENSITIVE);
    /** 规则标题自身即非音视频内容（且无音视频语义）时，隐藏其全部分类（例如「XX小说」「XX图库」） */
    private static final Pattern NON_VIDEO_RULE_TITLE = Pattern.compile(
        "小说|漫画|图片|壁纸|美图|图库|阅读|书城|绘本|相册|文案|语录|段子",
        Pattern.CASE_INSENSITIVE);
    /** 导航动作缓存：key=规则标识，value=按合成 class 下标存放的 HikerItem */
    private static final Map<String, List<HikerItem>> NAV_ACTIONS = new ConcurrentHashMap<String, List<HikerItem>>();

    /** 一个 TVBox 筛选组 {key,name,init,value:[{n,v}]} */
    private static final class HikerFilterGroup {
        final String key;
        final String name;
        final String init;
        final List<String[]> options; // [value, label]

        HikerFilterGroup(String key, String name, String init, List<String[]> options) {
            this.key = key;
            this.name = name;
            this.init = init;
            this.options = options;
        }

        Map<String, Object> toJson() {
            Map<String, Object> m = new LinkedHashMap<String, Object>();
            m.put("key", key);
            m.put("name", name);
            m.put("init", init);
            List<Map<String, Object>> vals = new ArrayList<Map<String, Object>>();
            for (String[] o : options) {
                Map<String, Object> v = new LinkedHashMap<String, Object>();
                v.put("n", o[1]);
                v.put("v", o[0]);
                vals.add(v);
            }
            m.put("value", vals);
            return m;
        }
    }

    /** 规则内 UI 筛选按钮的一个可选项：[value, label, actionJs] */
    private static final class HikerUiOption {
        final String value;
        final String label;
        final String action;
        HikerUiOption(String value, String label, String action) {
            this.value = value;
            this.label = label;
            this.action = action;
        }
    }

    /** 规则内同一状态键的一组 UI 筛选按钮（由 scroll_button / flex_button / icon_* 通用提取） */
    private static final class HikerUiGroup {
        final String key;
        final String name;
        final boolean primary;
        final List<HikerUiOption> options = new ArrayList<HikerUiOption>();
        HikerUiGroup(String key, String name, boolean primary) {
            this.key = key;
            this.name = name;
            this.primary = primary;
        }
    }

    /** 从规则自身子页面解析出的真实分类分区与筛选配置 */
    private static final class HikerCategorySchema {
        final List<String[]> zones = new ArrayList<String[]>(); // [type_id, type_name]
        final List<HikerFilterGroup> groups = new ArrayList<HikerFilterGroup>();
        /** 小程序式规则内下拉筛选：TVBox 筛选 key -> 规则状态 key */
        final List<String[]> rowFilterKeys = new ArrayList<String[]>();
        /** 规则内 UI 按钮提取的分类/筛选组：主组作为 zones，其余作为下拉 filters */
        final List<HikerUiGroup> uiGroups = new ArrayList<HikerUiGroup>();
        String defaultChannel = "电影";
        String rowModule = "";
        String rowStateKey = "";
        String uiContextAction = "";
        /** UI 分组来自「分类」导航子页面（hiker://page/...）时的子页地址（不含 query 与 #tag），回放后执行该子页渲染 */
        String uiPageUrl = "";

        boolean available() {
            return !zones.isEmpty();
        }

        boolean useRowFilters() {
            return !rowFilterKeys.isEmpty() && !rowModule.isEmpty();
        }

        boolean useUiFilters() {
            return !uiGroups.isEmpty();
        }

        boolean hasZone(String id) {
            for (String[] z : zones) {
                if (z[0].equals(id)) return true;
            }
            return false;
        }

        String[][] classes() {
            String[][] out = new String[zones.size()][2];
            for (int i = 0; i < zones.size(); i++) {
                out[i][0] = zones.get(i)[1];
                out[i][1] = CATE_PREFIX + zones.get(i)[0];
            }
            return out;
        }

        Map<String, Object> filters() {
            Map<String, Object> out = new LinkedHashMap<String, Object>();
            for (String[] z : zones) {
                List<Map<String, Object>> fs = new ArrayList<Map<String, Object>>();
                for (HikerFilterGroup g : groups) fs.add(g.toJson());
                out.put(CATE_PREFIX + z[0], fs);
            }
            return out;
        }
    }

    private String ruleJson = "";
    /** 是否在分类解析时隐藏小说/图片/听书等非视频分类（默认开启，可由 ext hideNonVideo=0 关闭） */
    private boolean hideNonVideo = true;
    private HikerRuleModel model;
    private String ruleKey = "";
    private final HikerRuleParser.RuleLookup lookup = new HikerRuleParser.RuleLookup() {
        @Override
        public String findRuleJsonByTitle(String title) {
            if (title == null || model == null || ruleJson.isEmpty()) return null;
            String dn = model.getString("displayName", "");
            if (title.equals(dn) || title.equals(model.getTitle())) return ruleJson;
            return null;
        }
    };

    public HikerRule() {
    }

    @Override
    public void init(Context context) {
        init(context, "");
    }

    @Override
    public void init(Context context, String extend) {
        HikerStore.install();
        loadRule(context, extend);
    }

    @Override
    public String getName() {
        return model == null ? "HikerRule" : firstNonEmpty(model.getString("displayName", ""), model.getTitle(), "HikerRule");
    }

    private void loadRule(Context context, String extend) {
        ruleJson = "";
        model = null;
        ruleKey = "";
        hideNonVideo = true;
        String ext = extend == null ? "" : extend.trim();
        if (ext.isEmpty()) return;
        // 允许直接把规则 JSON 作为 ext（测试/调试用），尾部可附 ;hideNonVideo=0
        if (ext.startsWith("{")) {
            String tail = ";hideNonVideo=";
            int idx = ext.lastIndexOf(tail);
            if (idx > 0) {
                String flag = ext.substring(idx + tail.length()).trim();
                hideNonVideo = !"0".equals(flag) && !"false".equalsIgnoreCase(flag);
                setRuleJson(ext.substring(0, idx));
            } else {
                setRuleJson(ext);
            }
            return;
        }
        String dir = "";
        String key = "";
        for (String part : ext.split(";")) {
            int eq = part.indexOf('=');
            if (eq <= 0) continue;
            String k = part.substring(0, eq).trim();
            String v = part.substring(eq + 1).trim();
            if ("dir".equals(k)) dir = v;
            else if ("key".equals(k)) key = v;
            else if ("hideNonVideo".equals(k)) hideNonVideo = !"0".equals(v) && !"false".equalsIgnoreCase(v);
        }
        if (dir.isEmpty() && context != null) {
            try {
                File f = context.getFilesDir();
                if (f != null) dir = f.getAbsolutePath();
            } catch (Throwable ignored) {
            }
        }
        if (!dir.isEmpty()) {
            String root = dir.endsWith("/hiker") ? dir : dir + "/hiker";
            HikerStore.setRootDir(root);
            if (!key.isEmpty()) {
                String id = key.replaceFirst("^hiker:", "");
                if (id.isEmpty() || id.contains("/") || id.contains("\\") || id.contains("..")) return;
                ruleKey = key;
                String fileName = id + ".json";
                File ruleFile = new File(new File(root, "rules"), fileName);
                String text = readRuleFile(ruleFile);
                if (text != null) {
                    setRuleJson(text);
                    return;
                }
            }
            // 兼容旧约定：dir 直接指向规则所在目录
            if (!key.isEmpty()) {
                String text = readRuleFile(new File(dir, key.replaceFirst("^hiker:", "") + ".json"));
                if (text != null) {
                    setRuleJson(text);
                    return;
                }
            }
        }
        // 兜底：ext 本身就是规则文本
        if (ext.startsWith("{")) setRuleJson(ext);
    }

    private static String readRuleFile(File file) {
        if (file == null || !file.isFile()) return null;
        try {
            if (file.length() > MAX_RULE_BYTES) return null;
            InputStream in = new FileInputStream(file);
            try {
                byte[] buf = new byte[(int) file.length()];
                int off = 0;
                while (off < buf.length) {
                    int n = in.read(buf, off, buf.length - off);
                    if (n <= 0) break;
                    off += n;
                }
                return new String(buf, 0, off, StandardCharsets.UTF_8);
            } finally {
                in.close();
            }
        } catch (Exception e) {
            return null;
        }
    }

    private void setRuleJson(String json) {
        try {
            model = new HikerRuleModel(json);
            ruleJson = model.rawJson;
        } catch (Exception e) {
            model = null;
            ruleJson = "";
        }
    }

    private String paramsJson() {
        return model == null ? "" : model.getString("params", "");
    }

    // ---------- home / category ----------

    @Override
    public String homeContent(boolean filter) {
        if (model == null) return emptyHome();
        try {
            String[][] classes = classEntries();
            String classUrl = classes.length > 0 ? classes[0][1] : "";
            String url = HikerSelector.parsePageClassUrl(model.getUrl(), 1, classUrl, "", "", "", "");
            runPreRule(url, "preHome");
            List<HikerItem> items = runListRule(model.getFindRule(), url, "home", 1, "", "", classUrl, paramsJson());
            Map<String, Object> out = new LinkedHashMap<String, Object>();
            List<HikerItem> navItems = extractNavItems(items);
            HikerCategorySchema schema = categorySchema(items, navItems);
            Map<String, Object> filters = new LinkedHashMap<String, Object>();
            if (schema.available()) {
                // 小程序式规则优先使用规则自身真实分类筛选（平台/类型/分类/地区/语言/年份/排序），
                // 首页导航按钮（含收藏、搜索等无内容项）不再冒充 TVBox 分类。
                classes = schema.classes();
                items = removeNavItems(items, navItems);
                filters.putAll(schema.filters());
            } else {
                // 兜底：无结构化筛选配置时，从首页导航项合成可切换分类
                if (classes.length == 0 && !navItems.isEmpty()) {
                    NAV_ACTIONS.put(navActionKey(), navItems);
                    classes = navClasses(navItems);
                    items = removeNavItems(items, navItems);
                }
            }
            // 小说/图片/听书等非视频分类在分类解析阶段直接隐藏，不依赖规则 type 字段
            classes = filterVideoClasses(classes);
            out.put("class", classList(classes));
            out.put("filters", filterNonVideoFilterOptions(filters, classes));
            out.put("list", toVodList(items));
            return GSON.toJson(out);
        } catch (Exception e) {
            return emptyHome();
        }
    }

    @Override
    public String homeVideoContent() {
        return homeContent(false);
    }

    @Override
    public String categoryContent(String tid, String pg, boolean filter, HashMap<String, String> extend) {
        int page = parseInt(pg, 1);
        if (model == null) return emptyList(page);
        if (tid != null && tid.startsWith(CATE_PREFIX)) {
            return categoryFilterContent(tid, page, extend);
        }
        if (tid != null && tid.startsWith(NAV_PREFIX)) {
            return navCategoryContent(tid, page);
        }
        try {
            String[][] classes = classEntries();
            String className = "";
            String classUrl = "";
            int idx = findClassIndex(classes, tid);
            if (idx >= 0) {
                classUrl = classes[idx][1];
                className = classes[idx][0];
            } else {
                className = tid == null ? "" : tid;
                classUrl = className;
            }
            HashMap<String, String> ext = extend == null ? new HashMap<String, String>() : extend;
            String extClassUrl = firstNonEmpty(ext.get("cateId"));
            if (!extClassUrl.isEmpty()) classUrl = extClassUrl;
            String extClassName = firstNonEmpty(ext.get("className"), ext.get("cateName"));
            if (!extClassName.isEmpty()) className = extClassName;
            String yearUrl = firstNonEmpty(ext.get("year"), ext.get("fyyear"), ext.get("fyyear_url"));
            String areaUrl = firstNonEmpty(ext.get("area"), ext.get("fyarea"), ext.get("fyarea_url"));
            String sortUrl = firstNonEmpty(ext.get("by"), ext.get("sort"), ext.get("fysort"), ext.get("fysort_url"));

            String baseUrl = model.getUrl();
            if (!baseUrl.contains("fyclass") && !classUrl.isEmpty()) {
                // 手册 class_url 可为各分类独立页面地址；首页 url 无 fyclass 占位符时直接访问该地址
                baseUrl = classUrl;
            }
            String url = HikerSelector.parsePageClassUrl(baseUrl, page,
                baseUrl.equals(model.getUrl()) ? classUrl : "", yearUrl, areaUrl, sortUrl, "");
            runPreRule(url, "preHome");
            List<HikerItem> items = runListRule(model.getFindRule(), url, "home", page, "", className, classUrl, paramsJson());
            return listJson(items, page);
        } catch (Exception e) {
            return emptyList(page);
        }
    }

    /** 执行小程序式规则的首页导航分类动作，再按最新规则状态渲染列表 */
    private String navCategoryContent(String tid, int page) {
        if (model == null) return emptyList(page);
        int idx = -1;
        try {
            idx = Integer.parseInt(tid.substring(NAV_PREFIX.length()).trim());
        } catch (NumberFormatException ignored) {
        }
        String key = navActionKey();
        List<HikerItem> navs = NAV_ACTIONS.get(key);
        if (navs == null || idx < 0 || idx >= navs.size()) {
            homeContent(false);
            navs = NAV_ACTIONS.get(key);
        }
        if (navs == null || idx < 0 || idx >= navs.size()) return emptyList(page);
        HikerItem nav = navs.get(idx);
        String action = nav.url == null ? "" : nav.url.trim();
        try {
            HikerUrl.RuleSplit split = HikerUrl.split(action);
            String base = HikerUrl.clearTag(split.url);
            if (!split.lazyRule.isEmpty()) {
                // 海阔导航动作通常写 putMyVar("dx_navtitle", ...) + refreshPage()，
                // 结果存入 HikerSession.PROCESS_VARS，供随后的 find_rule 读取。
                String resolved = HikerRuleParser.resolveLazyRule(split.lazyRule, base, ruleJson, paramsJson());
                if (resolved == null || resolved.startsWith("error:")) return emptyList(page);
            } else if (!split.rule.isEmpty()) {
                // 小程序式导航 `$('hiker://empty#page=fypage#').rule(fn, arg)` 生成的 @rule=
                // 直接调用规则子页面并 setResult(频道列表)，应作为该分类页内容渲染。
                String navJs = split.rule.trim();
                if (navJs.startsWith(".js:")) navJs = navJs.substring(4);
                else if (navJs.startsWith("js:")) navJs = navJs.substring(3);
                HikerRuntime rt = HikerRuleParser.runtime(ruleJson, base, "home", String.valueOf(page),
                    "", cleanNavTitle(nav.title), "", paramsJson(), null);
                rt.setRuleLookup(lookup);
                HikerSession session = rt.runScript(navJs);
                if (session.hasError()) return emptyList(page);
                List<Map<String, Object>> raw = new ArrayList<Map<String, Object>>();
                List<Map<String, Object>> pre = HikerSession.normalizeItems(session.getPreResult(), false);
                if (pre != null) raw.addAll(pre);
                raw.addAll(session.getHomeResults());
                List<HikerItem> out = new ArrayList<HikerItem>();
                for (Map<String, Object> m : raw) out.add(HikerItem.fromMap(m));
                return listJson(filterContentItems(out), page);
            } else if (base.startsWith("hiker://page/")) {
                List<HikerItem> pageItems = runPageRule(base, "", paramsJson());
                return listJson(filterContentItems(pageItems), page);
            } else if (base.startsWith("hiker://empty") || base.isEmpty()) {
                // 纯占位导航，保持当前状态渲染
            } else {
                return emptyList(page);
            }
            String url = HikerSelector.parsePageClassUrl(model.getUrl(), page, "", "", "", "", "");
            runPreRule(url, "preHome");
            List<HikerItem> items = runListRule(model.getFindRule(), url, "home", page, "",
                cleanNavTitle(nav.title), "", paramsJson());
            return listJson(filterContentItems(items), page);
        } catch (Exception e) {
            return emptyList(page);
        }
    }

    private String navActionKey() {
        // 规则频繁导入/删除时防止静态缓存无限增长
        if (NAV_ACTIONS.size() > MAX_STATIC_CACHE) NAV_ACTIONS.clear();
        if (CATEGORY_SCHEMAS.size() > MAX_STATIC_CACHE) CATEGORY_SCHEMAS.clear();
        return ruleKey.isEmpty() ? "json@" + Integer.toHexString(ruleJson.hashCode()) : ruleKey;
    }

    /**
     * 从规则自身子页面（hs / CategoryFilter）解析真实分类分区与筛选组，不做规则名硬编码。
     * 解析结果仅读取 getCategoryZones()/getCategoryFilters()，不写入规则变量，避免污染首页状态。
     */
    private HikerCategorySchema categorySchema() {
        return categorySchema(null, null);
    }

    private HikerCategorySchema categorySchema(List<HikerItem> homeItems, List<HikerItem> navItems) {
        String key = navActionKey();
        HikerCategorySchema cached = CATEGORY_SCHEMAS.get(key);
        if (cached != null) return cached;
        HikerCategorySchema schema = new HikerCategorySchema();
        probeRowFilterSchema(schema);
        if (schema.available()) {
            CATEGORY_SCHEMAS.put(key, schema);
            return schema;
        }
        if (ruleJson.isEmpty() || (!ruleJson.contains("getCategoryZones") && !ruleJson.contains("CategoryFilter"))) {
            probeUiFilterSchema(schema, homeItems, navItems);
            CATEGORY_SCHEMAS.put(key, schema);
            return schema;
        }
        try {
            String js = "var __zones=[],__filters={},__chans=[];"
                + "try{var __hs=JSON.parse(request(\"hiker://page/hs\")).rule;"
                + "if(__hs.indexOf(\"js:\")===0)__hs=__hs.substring(3);eval(__hs);"
                + "if(typeof getCategoryZones===\"function\")__zones=getCategoryZones()||[];"
                + "if(typeof getCategoryFilters===\"function\"&&__zones.length)"
                + "__filters=getCategoryFilters(String(__zones[0].type_id))||{};"
                + "}catch(e){}"
                + "try{var __cf=JSON.parse(request(\"hiker://page/CategoryFilter\")).rule;"
                + "if(__cf.indexOf(\"js:\")===0)__cf=__cf.substring(3);"
                + "var __m=__cf.match(/var\\s+__\\w+\\s*=\\s*\"((?:[^\"\\\\]|\\\\.){100,})\"/);"
                + "if(__m){var __s=JSON.parse('\"'+__m[1]+'\"'),__d=\"\";"
                + "for(var __j=0;__j<__s.length;__j++){var __c=__s.charCodeAt(__j);"
                + "__d+=(__c>=33&&__c<=126)?String.fromCharCode(33+((__c-33+47)%94)):__s.charAt(__j);}"
                + "var __a=__d.match(/\\[\\s*\"[^\"]+\"(?:\\s*,\\s*\"[^\"]+\")+\\s*\\]/);"
                + "if(__a)__chans=JSON.parse(__a[0]);}"
                + "}catch(e){}"
                + "setStrResult(JSON.stringify({zones:__zones,filters:__filters,chans:__chans}));";
            HikerRuntime rt = HikerRuleParser.runtime(ruleJson, "hiker://empty##cate##1", "home", "1",
                "", "", "", "", "");
            rt.setRuleLookup(lookup);
            HikerSession session = rt.runScript(js);
            Object last = session.getLastResult();
            if (!session.hasError() && last instanceof String && ((String) last).startsWith("{")) {
                JsonObject obj = GSON.fromJson((String) last, JsonObject.class);
                JsonArray zones = arrayOf(obj, "zones");
                for (JsonElement ze : zones) {
                    if (!ze.isJsonObject()) continue;
                    JsonObject zo = ze.getAsJsonObject();
                    String id = firstNonEmpty(strOf(zo, "type_id"), strOf(zo, "id"));
                    String name = firstNonEmpty(strOf(zo, "type_name"), strOf(zo, "name"), id);
                    if (!id.isEmpty() && !name.isEmpty()) schema.zones.add(new String[]{id, name});
                }
                JsonObject filters = obj.has("filters") && obj.get("filters").isJsonObject()
                    ? obj.getAsJsonObject("filters") : new JsonObject();
                JsonArray chans = arrayOf(obj, "chans");
                List<String[]> chanOpts = new ArrayList<String[]>();
                for (JsonElement ce : chans) {
                    if (ce.isJsonPrimitive()) {
                        String s = ce.getAsString().trim();
                        if (!s.isEmpty()) chanOpts.add(new String[]{s, s});
                    }
                }
                if (!chanOpts.isEmpty()) schema.defaultChannel = chanOpts.get(0)[0];
                if (schema.available()) {
                    addFilterGroup(schema.groups, FILTER_KEY_CHANNEL, "类型", schema.defaultChannel, chanOpts, false);
                    addFilterGroup(schema.groups, FILTER_KEY_CLASS, "分类", "", optionsOf(filters, "classes"), true);
                    addFilterGroup(schema.groups, FILTER_KEY_AREA, "地区", "", optionsOf(filters, "areas"), true);
                    addFilterGroup(schema.groups, FILTER_KEY_LANG, "语言", "", optionsOf(filters, "langs"), true);
                    addFilterGroup(schema.groups, FILTER_KEY_YEAR, "年份", "", optionsOf(filters, "years"), true);
                    addFilterGroup(schema.groups, FILTER_KEY_SORT, "排序", "hits", optionsOf(filters, "sorts"), false);
                }
            }
        } catch (Exception ignored) {
        }
        if (!schema.available()) probeUiFilterSchema(schema, homeItems, navItems);
        CATEGORY_SCHEMAS.put(key, schema);
        return schema;
    }

    /**
     * 通用探测规则子模块内的小程序下拉筛选（如 gz46._filterRows + _catItems）：
     * 从规则原文扫描 $.require(...) 模块名，动态检查 _filterRows/_catItems/_pd().categories，
     * 并从 _filterState 的 href 差异反推状态键，不做规则名硬编码。
     */
    private void probeRowFilterSchema(HikerCategorySchema schema) {
        if (ruleJson.isEmpty() || !ruleJson.contains("_filterRows") || !ruleJson.contains("$.require")) return;
        String js =
            "var __out={zones:[],rows:[],state:'',mod:'',keys:{}};"
            + "var __src=String(JSON.stringify(MY_RULE)),__rx=/\\$\\.require\\(\\s*['\"]([^'\"]+)['\"]\\s*\\)/g,"
            + "__mods=[],__m;"
            + "while((__m=__rx.exec(__src))!==null){if(__mods.indexOf(__m[1])<0)__mods.push(__m[1]);}"
            + "for(var __i=0;__i<__mods.length&&!__out.zones.length;__i++){"
            + "try{"
            + "var __g=$.require(__mods[__i]);"
            + "if(!__g||typeof __g._filterRows!=='function'||typeof __g._catItems!=='function')continue;"
            + "var __pd=typeof __g._pd==='function'?__g._pd():null;"
            + "if(!__pd||typeof __pd.categories!=='function')continue;"
            + "var __cs=__pd.categories()||[],__z=[];"
            + "for(var __j=0;__j<__cs.length;__j++){var __c=__cs[__j];"
            + "if(__c&&__c.id)__z.push({id:String(__c.id),name:String(__c.name||__c.id)});}"
            + "if(!__z.length)continue;"
            + "var __first=String(__z[0].id);"
            + "var __st=typeof __g._filterState==='function'?__g._filterState(__first):{};"
            + "var __rows=__g._filterRows(__first)||[],__keys={};"
            + "for(var __r=0;__r<__rows.length;__r++){"
            + "var __row=__rows[__r],__opts=__row&&__row.opts?__row.opts:[];"
            + "if(!__opts.length)continue;"
            + "var __k='';"
            + "for(var __oi=0;__oi<__opts.length&&!__k;__oi++){"
            + "try{var __h=JSON.parse(__opts[__oi].href||'{}');"
            + "for(var __hk in __h)if(String(__h[__hk])!==String(__st[__hk])){__k=__hk;break;}"
            + "}catch(e){}"
            + "}"
            + "if(__k)__keys[String(__row.label||__k)]=__k;"
            + "}"
            + "var __sk='';"
            + "if(typeof __g._filterState==='function'){"
            + "var __ms=String(__g._filterState).match(/_sget\\(\\s*['\"]([^'\"]+)['\"]\\s*\\)/);"
            + "if(__ms)__sk=__ms[1];"
            + "}"
            + "__out={zones:__z,rows:__rows,state:__sk,mod:__mods[__i],keys:__keys};"
            + "}catch(e){}"
            + "}"
            + "setStrResult(JSON.stringify(__out));";
        try {
            HikerRuntime rt = HikerRuleParser.runtime(ruleJson, "hiker://empty##cate##1", "home", "1",
                "", "", "", "", "");
            rt.setRuleLookup(lookup);
            HikerSession session = rt.runScript(js);
            Object last = session.getLastResult();
            if (session.hasError() || !(last instanceof String) || !((String) last).startsWith("{")) return;
            JsonObject obj = GSON.fromJson((String) last, JsonObject.class);
            JsonArray zones = arrayOf(obj, "zones");
            JsonArray rows = arrayOf(obj, "rows");
            JsonObject keys = obj.has("keys") && obj.get("keys").isJsonObject()
                ? obj.getAsJsonObject("keys") : new JsonObject();
            String stateKey = strOf(obj, "state");
            String module = strOf(obj, "mod");
            if (zones.size() == 0 || rows.size() == 0 || stateKey.isEmpty() || module.isEmpty()) return;
            for (JsonElement ze : zones) {
                if (!ze.isJsonObject()) continue;
                JsonObject zo = ze.getAsJsonObject();
                String id = firstNonEmpty(strOf(zo, "id"), strOf(zo, "type_id"));
                String name = firstNonEmpty(strOf(zo, "name"), strOf(zo, "type_name"), id);
                if (!id.isEmpty() && !name.isEmpty()) schema.zones.add(new String[]{id, name});
            }
            for (JsonElement re : rows) {
                if (!re.isJsonObject()) continue;
                JsonObject ro = re.getAsJsonObject();
                String label = firstNonEmpty(strOf(ro, "label"), strOf(ro, "name"));
                String stateProp = keys.has(label) ? strOf(keys, label) : "";
                if (stateProp.isEmpty()) continue;
                String groupKey = rowGroupKey(label, stateProp);
                List<String[]> opts = new ArrayList<String[]>();
                String init = "";
                for (JsonElement oe : arrayOf(ro, "opts")) {
                    if (!oe.isJsonObject()) continue;
                    JsonObject oo = oe.getAsJsonObject();
                    String name = firstNonEmpty(strOf(oo, "name"), strOf(oo, "value"));
                    if (name.isEmpty()) continue;
                    opts.add(new String[]{name, name});
                    if (init.isEmpty() || oo.has("active") && oo.get("active").isJsonPrimitive()
                        && oo.get("active").getAsBoolean()) init = name;
                }
                if (opts.size() <= 1) continue;
                addFilterGroup(schema.groups, groupKey, label, init, opts, false);
                schema.rowFilterKeys.add(new String[]{groupKey, stateProp});
            }
            schema.rowModule = module;
            schema.rowStateKey = stateKey;
            if (schema.available() && schema.useRowFilters()) {
                return;
            }
            schema.zones.clear();
            schema.groups.clear();
            schema.rowFilterKeys.clear();
            schema.rowModule = "";
            schema.rowStateKey = "";
        } catch (Exception ignored) {
        }
    }

    /**
     * 通用探测规则内过程式 UI 分类/筛选按钮（scroll_button / flex_button / icon_*）：
     * 从按钮 @lazyRule/@rule 中解析 putMyVar(key, value) 状态动作，同键多值归为一组；
     * 主组映射为 TVBox 分类，其余组映射为下拉筛选，点击时回放对应动作并重跑规则渲染。
     * 不依赖规则名或上游业务 API，保持 D3 沙箱边界不变。
     */
    private void probeUiFilterSchema(HikerCategorySchema schema, List<HikerItem> homeItems,
                                     List<HikerItem> navItems) {
        if (ruleJson.isEmpty() || model == null) return;
        List<HikerItem> pageItems = homeItems;
        String contextAction = "";
        if (pageItems == null || pageItems.isEmpty()) {
            pageItems = runHomeItems(1, "", "");
        }
        List<HikerUiGroup> groups = extractUiGroups(pageItems);
        String pageContextUrl = "";
        List<HikerUiGroup> pageGroups = new ArrayList<HikerUiGroup>();
        // 存在「分类」导航时始终采集一次其页内筛选按钮，合并到首页采集结果
        if (navItems != null) {
            for (HikerItem nav : navItems) {
                String title = cleanNavTitle(nav.title);
                if (!title.contains("分类") && !title.contains("频道")) continue;
                String rawNavUrl = nav.url == null ? "" : nav.url.trim();
                String action = stripRefresh(uiActionFromUrl(rawNavUrl));
                Map<String, String> saved = saveUiVars(action);
                try {
                    if (!action.isEmpty()) {
                        runJsRule(action, "hiker://empty##cate##1", "home", 1, "", "", "", paramsJson());
                        List<HikerItem> cateItems = runHomeItems(1, title, "");
                        List<HikerUiGroup> cateGroups = extractUiGroups(cateItems);
                        if (!cateGroups.isEmpty()) {
                            mergeUiGroups(groups, cateGroups);
                            contextAction = action;
                        }
                    } else if (rawNavUrl.startsWith("hiker://page/")) {
                        // 「分类」按钮直接跳转子页（hiker://page/fen?...）时，子页本身渲染分类与筛选按钮行
                        String pageWithQuery = stripPageFragment(rawNavUrl);
                        runPageRule(pageWithQuery, "", paramsJson(), 1);
                        // 子页首次渲染常顺带拉取并缓存上游分类目录，二次渲染才能拿到完整分类列表
                        List<HikerItem> subItems = runPageRule(pageWithQuery, "", paramsJson(), 1);
                        pageGroups = extractUiGroups(subItems);
                        // 展开页内「筛选 ▾」按钮以采集折叠的排序/地区/年份等下拉筛选
                        for (HikerItem it : subItems) {
                            if (it == null || it.title == null) continue;
                            if (!cleanNavTitle(it.title).contains("筛选")) continue;
                            String[] openAct = parseUiButtonAction(uiActionFromUrl(it.url));
                            if (openAct == null) continue;
                            runJsRule(openAct[2], "hiker://empty##cate##1", "home", 1, "", "", "", paramsJson());
                            List<HikerItem> openItems = runPageRule(pageWithQuery, "", paramsJson(), 1);
                            mergeUiGroups(pageGroups, extractUiGroups(openItems));
                            // 维度切换子标签（排序/地区/年份等）仅在激活时渲染对应选项行，逐个切换采集一次
                            Set<String> seenDims = new HashSet<String>();
                            for (HikerItem dimIt : openItems) {
                                if (dimIt == null || dimIt.title == null) continue;
                                String lbl = cleanNavTitle(dimIt.title)
                                    .replaceFirst("^[🟢🟡🔘●•·✓✔√\\s]+", "")
                                    .replaceAll("[\\s●]+$", "").trim();
                                if (!"排序".equals(lbl) && !"地区".equals(lbl) && !"年份".equals(lbl)
                                    && !"语言".equals(lbl) && !"类型".equals(lbl)) continue;
                                if (!seenDims.add(lbl)) continue;
                                String[] dimAct = parseUiButtonAction(uiActionFromUrl(dimIt.url));
                                if (dimAct == null) continue;
                                runJsRule(dimAct[2], "hiker://empty##cate##1", "home", 1, "", "", "", paramsJson());
                                List<HikerItem> dimItems = runPageRule(pageWithQuery, "", paramsJson(), 1);
                                mergeUiGroups(pageGroups, extractUiGroups(dimItems));
                            }
                            break;
                        }
                        if (!pageGroups.isEmpty()) mergeUiGroups(groups, pageGroups);
                        if (contextAction.isEmpty()) pageContextUrl = stripPageFragment(pageWithQuery);
                    }
                } catch (Exception ignored) {
                } finally {
                    restoreUiVars(saved);
                }
                break;
            }
        }
        if (groups.isEmpty()) return;
        int primary = 0;
        int best = -1;
        for (int i = 0; i < groups.size(); i++) {
            int score = uiPrimaryScore(groups.get(i));
            if (score > best) { best = score; primary = i; }
        }
        HikerUiGroup main = groups.remove(primary);
        for (HikerUiOption opt : main.options) {
            if (!schema.hasZone(opt.value)) schema.zones.add(new String[]{opt.value, opt.label});
        }
        if (!main.options.isEmpty()) schema.defaultChannel = main.options.get(0).label;
        schema.uiContextAction = contextAction;
        if (contextAction.isEmpty() && !pageContextUrl.isEmpty() && hasUiGroupKey(pageGroups, main.key)) {
            int qi = pageContextUrl.indexOf('?');
            schema.uiPageUrl = qi >= 0 ? pageContextUrl.substring(0, qi) : pageContextUrl;
        }
        schema.uiGroups.add(new HikerUiGroup(main.key, main.name, true));
        schema.uiGroups.get(0).options.addAll(main.options);
        for (HikerUiGroup g : groups) {
            schema.uiGroups.add(g);
            String key = uiFilterKey(g.key, g.name);
            List<String[]> opts = new ArrayList<String[]>();
            for (HikerUiOption opt : g.options) opts.add(new String[]{opt.value, opt.label});
            addFilterGroup(schema.groups, key, g.name, "", opts, false);
        }
    }

    private List<HikerItem> runHomeItems(int page, String className, String classUrl) {
        return runHomeItems(page, className, classUrl, 0);
    }

    private List<HikerItem> runHomeItems(int page, String className, String classUrl, int timeoutMs) {
        try {
            String url = HikerSelector.parsePageClassUrl(model.getUrl(), page, classUrl, "", "", "", "");
            String rule = model.getFindRule();
            if (rule != null && rule.trim().startsWith("js:") && timeoutMs > 0) {
                return runJsRule(rule.trim().substring(3), url, "home", page, "", className, classUrl,
                    paramsJson(), "", timeoutMs);
            }
            return runListRule(rule, url, "home", page, "", className, classUrl, paramsJson());
        } catch (Exception ignored) {
            return new ArrayList<HikerItem>();
        }
    }

    private static String uiActionFromUrl(String raw) {
        if (raw == null || raw.isEmpty()) return "";
        int idx = raw.indexOf("@lazyRule=");
        if (idx < 0) idx = raw.indexOf("@rule=");
        if (idx < 0) return "";
        String rest = raw.substring(idx);
        if (rest.startsWith("@lazyRule=")) rest = rest.substring("@lazyRule=".length());
        else if (rest.startsWith("@rule=")) rest = rest.substring("@rule=".length());
        if (rest.startsWith(".js:")) rest = rest.substring(4);
        else if (rest.startsWith("js:")) rest = rest.substring(3);
        else return "";
        return rest.trim();
    }

    /** 去掉 refreshPage(...) 与 Date.now() 重置戳副作用，仅保留状态写入动作，避免分页被强制重置回第 1 页 */
    private static String stripRefresh(String js) {
        if (js == null || js.isEmpty()) return "";
        return js.replaceAll("refreshPage\\s*\\([^)]*\\)", ";")
            .replaceAll("putMyVar\\s*\\(\\s*['\"][^'\"]+['\"]\\s*,\\s*(?:decodeURIComponent\\s*\\(\\s*)?['\"]?1\\d{12}['\"]?\\s*\\)?\\s*\\)\\s*;?", ";")
            .trim();
    }

    private static final Pattern WRAP_CALL_EXPR = Pattern.compile(
        "^[A-Za-z_$][A-Za-z0-9_$.]*\\s*\\((.*)\\)$", java.util.regex.Pattern.DOTALL);
    private static final Pattern UI_PUT_VAR = Pattern.compile(
        "(?:putMyVar|setMyVar)\\s*\\(\\s*((?:['\"][^'\"]*['\"]|[A-Za-z_$][A-Za-z0-9_$.]*|\\s*\\+\\s*)+)\\s*,\\s*((?:[^();]|\\([^()]*\\))+)\\)");
    private static final Pattern UI_CALL_ARG = Pattern.compile(
        "\\)\\s*\\(\\s*(?:\"((?:[^\"\\\\]|\\\\.)*)\"|'([^']*)'|([^)]*?))\\s*\\)\\s*$");
    /** 按钮动作尾部的 IIFE 实参列表，如 )("vod/detail?vodId=1", 2) */
    private static final Pattern UI_CALL_ARGS = Pattern.compile(
        "\\)\\s*\\(\\s*((?:\"(?:[^\"\\\\]|\\\\.)*\"|'[^']*'|[^,()]+)"
        + "(?:\\s*,\\s*(?:\"(?:[^\"\\\\]|\\\\.)*\"|'[^']*'|[^,()]+))*)\\s*\\)\\s*$");
    /** 尾部 IIFE 传入对象实参，如 })({"title":"种子吧","id":"zzs","base":"..."}) */
    private static final Pattern UI_CALL_OBJ_ARG = Pattern.compile(
        "\\)\\s*\\(\\s*(\\{[^{}]*(?:\\{[^{}]*\\}[^{}]*)*\\})\\s*\\)\\s*$");
    /** 按钮动作中的形参声明，如 (str1, yzi) => { 或 function (str1, yzi) { */
    private static final Pattern UI_FN_PARAMS = Pattern.compile(
        "(?:function\\s*\\(|\\()\\s*([A-Za-z_$][A-Za-z0-9_$]*(?:\\s*,\\s*[A-Za-z_$][A-Za-z0-9_$]*)*)\\s*\\)"
        + "\\s*(?:=>|\\{)");

    /** 从按钮动作 JS 中解析 (状态键, 状态值, 可执行动作) */
    private static final Pattern UI_DECODE_URI = Pattern.compile(
        "decodeURIComponent\\s*\\(\\s*(['\"])(.*?)\\1\\s*\\)");

    private static String stripPageFragment(String url) {
        if (url == null) return "";
        String u = url.trim();
        int hash = u.indexOf('#');
        return hash >= 0 ? u.substring(0, hash) : u;
    }

    private static boolean hasUiGroupKey(List<HikerUiGroup> groups, String key) {
        for (HikerUiGroup g : groups) if (g.key.equals(key)) return true;
        return false;
    }

    /** 从按钮动作 JS 中解析 (状态键, 状态值, 可执行动作)；支持字符串拼接键与多实参 IIFE */
    private static String[] parseUiButtonAction(String js) {
        if (js == null || js.isEmpty()) return null;
        Matcher pm = UI_PUT_VAR.matcher(js);
        if (!pm.find()) return null;
        Map<String, String> args = uiCallArgs(js);
        String key = simplifyUiExpr(pm.group(1), args);
        if (key == null || key.isEmpty()) return null;
        String raw = pm.group(2).trim();
        String val = "";
        if (raw.startsWith("decodeURIComponent")) {
            // UI_PUT_VAR 的值正则在 ')' 处截断，故从原始 JS 重新完整匹配 decodeURIComponent('...') 并解码
            Matcher dm = UI_DECODE_URI.matcher(js);
            if (!dm.find() || dm.start() < pm.start(2) || dm.start() > pm.end()) return null;
            val = urlDecode(dm.group(2));
        } else {
            val = simplifyUiExpr(raw, args);
            if (val == null && raw.matches("[A-Za-z_$][A-Za-z0-9_$]*")) {
                // 兼容形参声明不在动作内的旧规则：从尾部单参调用补齐实参
                Matcher cm = UI_CALL_ARG.matcher(js.trim());
                if (cm.find()) {
                    val = firstNonEmpty(cm.group(1), cm.group(2), cm.group(3)).trim();
                    if (val.startsWith("\"") || val.startsWith("'")) {
                        val = val.length() >= 2 ? val.substring(1, val.length() - 1) : "";
                    }
                }
            }
        }
        if (val == null || val.isEmpty() || "全部".equals(val)) return null;
        return new String[]{key, val, stripRefresh(js)};
    }

    /** 提取按钮动作尾部 IIFE 的形参→实参字面量映射，供动态键/值常量折叠 */
    private static Map<String, String> uiCallArgs(String js) {
        Map<String, String> out = new LinkedHashMap<String, String>();
        Matcher fm = UI_FN_PARAMS.matcher(js);
        boolean hasFn = fm.find();
        String tailArgs = extractTrailingCallArgs(js);
        if (tailArgs == null) return out;
        String trimmedArgs = tailArgs.trim();
        if (trimmedArgs.startsWith("{") && trimmedArgs.endsWith("}")) {
            try {
                Map<?, ?> obj = GSON.fromJson(trimmedArgs, Map.class);
                if (obj != null && hasFn) {
                    List<String> params = splitUiArgs(fm.group(1));
                    String p = params.isEmpty() ? "item" : params.get(0).trim();
                    for (String field : new String[]{"id", "value", "key", "url"}) {
                        Object v = obj.get(field);
                        if (v != null) out.put(p + "." + field, String.valueOf(v));
                    }
                }
            } catch (Exception ignored) {
            }
            return out;
        }
        if (!hasFn) return out;
        List<String> params = splitUiArgs(fm.group(1));
        List<String> values = splitUiArgs(tailArgs);
        for (int i = 0; i < params.size() && i < values.size(); i++) {
            String lit = uiStringLiteral(values.get(i));
            if (lit != null) out.put(params.get(i).trim(), lit);
        }
        return out;
    }

    /**
     * 提取动作尾部 IIFE 调用 `)(...)` 的括号内实参文本。
     * 手写括号匹配替代易回溯的正则，避免详情页内嵌大段 lazyRule 脚本导致 StackOverflow。
     */
    private static String extractTrailingCallArgs(String js) {
        if (js == null) return null;
        String s = js.trim();
        if (s.length() < 3 || !s.endsWith(")")) return null;
        // 从末尾向前匹配最后一个右括号对应的左括号（跳过字符串内的引号内容，从后往前按未转义引号近似处理）
        int depth = 0;
        int open = -1;
        boolean inSingle = false, inDouble = false;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (inSingle) {
                if (c == '\\' && i + 1 < s.length()) { i++; continue; }
                if (c == '\'') inSingle = false;
                continue;
            }
            if (inDouble) {
                if (c == '\\' && i + 1 < s.length()) { i++; continue; }
                if (c == '"') inDouble = false;
                continue;
            }
            if (c == '\'') { inSingle = true; continue; }
            if (c == '"') { inDouble = true; continue; }
            if (c == '(') {
                depth++;
                if (open < 0) open = i;
            } else if (c == ')') {
                depth--;
                if (depth == 0) {
                    if (i != s.length() - 1) { open = -1; }
                    else break;
                }
            }
        }
        if (open < 0 || depth != 0) return null;
        int p = open - 1;
        while (p >= 0 && Character.isWhitespace(s.charAt(p))) p--;
        if (p < 0 || s.charAt(p) != ')') return null;
        return s.substring(open + 1, s.length() - 1);
    }

    /** 按顶层逗号拆分实参/形参列表，忽略引号内的逗号 */
    private static List<String> splitUiArgs(String s) {
        List<String> out = new ArrayList<String>();
        if (s == null || s.trim().isEmpty()) return out;
        int depth = 0;
        char quote = 0;
        int start = 0;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (quote != 0) {
                if (c == '\\' && i + 1 < s.length()) { i++; continue; }
                if (c == quote) quote = 0;
                continue;
            }
            if (c == '\'' || c == '"') { quote = c; continue; }
            if (c == '(' || c == '[' || c == '{') depth++;
            else if (c == ')' || c == ']' || c == '}') depth--;
            else if (c == ',' && depth == 0) {
                out.add(s.substring(start, i).trim());
                start = i + 1;
            }
        }
        out.add(s.substring(start).trim());
        return out;
    }

    /** 将字符串/数字字面量还原为纯文本；非字面量返回 null */
    private static String uiStringLiteral(String s) {
        if (s == null) return null;
        String t = s.trim();
        if (t.length() >= 2 && ((t.startsWith("\"") && t.endsWith("\""))
            || (t.startsWith("'") && t.endsWith("'")))) {
            return t.substring(1, t.length() - 1);
        }
        if (t.matches("-?\\d+(\\.\\d+)?")) return t;
        return null;
    }

    /** 简化 putMyVar 的键/值表达式：字面量、形参变量和字符串拼接均可折叠 */
    private static String simplifyUiExpr(String expr, Map<String, String> args) {
        if (expr == null) return null;
        String t = expr.trim();
        String lit = uiStringLiteral(t);
        if (lit != null) return lit;
        if (t.matches("[A-Za-z_$][A-Za-z0-9_$]*")) return args.get(t);
        // 对象实参的形如 item.id 的属性访问，已由 uiCallArgs 折叠为字面量
        if (t.matches("[A-Za-z_$][A-Za-z0-9_$]*\\.[A-Za-z_$][A-Za-z0-9_$]*")) return args.get(t);
        // 包裹调用：String(idx) / Number(idx) / parseInt(idx, 10) / String((idx)) 等
        java.util.regex.Matcher call = WRAP_CALL_EXPR.matcher(t);
        if (call.matches()) {
            String inner = call.group(1).trim();
            List<String> parts = splitUiArgs(inner);
            if (!parts.isEmpty()) {
                String v = simplifyUiExpr(parts.get(0), args);
                if (v != null) return v;
            }
            return simplifyUiExpr(inner, args);
        }
        if (t.startsWith("(") && t.endsWith(")") && t.length() > 2) return simplifyUiExpr(t.substring(1, t.length() - 1), args);
        if (t.indexOf(',') >= 0) return null;
        List<String> terms = splitUiPlus(t);
        if (terms.size() < 2) return null;
        StringBuilder sb = new StringBuilder();
        for (String term : terms) {
            String v = simplifyUiExpr(term, args);
            if (v == null) return null;
            sb.append(v);
        }
        return sb.toString();
    }

    /** 按顶层 + 拆分字符串拼接表达式 */
    private static List<String> splitUiPlus(String s) {
        List<String> out = new ArrayList<String>();
        char quote = 0;
        int start = 0;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (quote != 0) {
                if (c == '\\' && i + 1 < s.length()) { i++; continue; }
                if (c == quote) quote = 0;
                continue;
            }
            if (c == '\'' || c == '"') { quote = c; continue; }
            if (c == '+') {
                out.add(s.substring(start, i).trim());
                start = i + 1;
            }
        }
        out.add(s.substring(start).trim());
        return out;
    }

    private static void mergeUiGroups(List<HikerUiGroup> target, List<HikerUiGroup> extra) {
        for (HikerUiGroup g : extra) {
            HikerUiGroup found = null;
            for (HikerUiGroup t : target) if (t.key.equals(g.key)) { found = t; break; }
            if (found == null) {
                target.add(g);
            } else {
                for (HikerUiOption o : g.options) {
                    boolean exists = false;
                    for (HikerUiOption e : found.options) if (e.value.equals(o.value)) { exists = true; break; }
                    if (!exists) found.options.add(o);
                }
            }
        }
    }

    private static List<HikerUiGroup> extractUiGroups(List<HikerItem> items) {
        List<HikerUiGroup> out = new ArrayList<HikerUiGroup>();
        if (items == null) return out;
        HikerUiGroup current = null;
        String lastLabel = "";
        for (HikerItem it : items) {
            if (it == null) { current = null; lastLabel = ""; continue; }
            String ct = lower(it.colType);
            boolean button = ct.equals("scroll_button") || ct.equals("flex_button") || ct.startsWith("icon_");
            if (!button) {
                String text = cleanNavTitle(it.title);
                if (!text.isEmpty() && text.length() <= 12) lastLabel = text;
                current = null;
                continue;
            }
            String[] parsed = parseUiButtonAction(uiActionFromUrl(it.url));
            if (parsed == null) { current = null; continue; }
            String key = parsed[0];
            String val = parsed[1];
            String action = parsed[2];
            String label = cleanNavTitle(it.title).replaceFirst("^[🟢🟡🔘●•·✓✔√\\s]+", "").trim();
            if (label.isEmpty() || action.isEmpty() || isMeaninglessNavTitle(label)) {
                current = null;
                continue;
            }
            if (current == null || !current.key.equals(key)) {
                current = null;
                for (HikerUiGroup g : out) {
                    if (g.key.equals(key)) { current = g; break; }
                }
                if (current == null) {
                    String name = uiGroupName(key, lastLabel);
                    if (name.isEmpty()) continue;
                    current = new HikerUiGroup(key, name, false);
                    out.add(current);
                }
            }
            boolean exists = false;
            for (HikerUiOption o : current.options) if (o.value.equals(val)) { exists = true; break; }
            if (!exists) current.options.add(new HikerUiOption(val, label, action));
        }
        List<HikerUiGroup> valid = new ArrayList<HikerUiGroup>();
        for (HikerUiGroup g : out) {
            String k = g.key.toLowerCase(Locale.ROOT);
            if (k.contains("nav") || "频道".equals(g.name)) continue;
            if (g.options.size() >= 2) valid.add(g);
        }
        return valid;
    }

    private static String uiGroupName(String key, String lastLabel) {
        String k = key.toLowerCase(Locale.ROOT);
        if (k.contains("type") || k.contains("cls") || k.contains("cate")
            || k.equals("c") || k.endsWith("_c") || k.endsWith("_cat")) return "分类";
        if (k.contains("area")) return "地区";
        if (k.contains("year")) return "年份";
        if (k.contains("sort")) return "排序";
        if (k.contains("lang")) return "语言";
        if (k.contains("nav")) return "频道";
        if (!lastLabel.isEmpty() && lastLabel.length() <= 4
            && !lastLabel.matches(".*(首页|分类|热榜|搜索|收藏|最新|更多|榜单).*")) return lastLabel;
        return "";
    }

    private static int uiPrimaryScore(HikerUiGroup g) {
        String k = g.key.toLowerCase(Locale.ROOT);
        String n = g.name;
        int score = 0;
        if (k.contains("subtype") || k.contains("type") || k.contains("cls")
            || k.contains("cate") || k.contains("channel")
            || k.equals("c") || k.endsWith("_c")) score += 5;
        if (n.contains("分类") || n.contains("类型") || n.contains("频道")) score += 3;
        if (g.options.size() >= 3) score += 1;
        return score;
    }

    private static String uiFilterKey(String key, String name) {
        if (name.contains("分类") || name.contains("类型")) return FILTER_KEY_CLASS;
        if (name.contains("地区")) return FILTER_KEY_AREA;
        if (name.contains("年份")) return FILTER_KEY_YEAR;
        if (name.contains("排序")) return FILTER_KEY_SORT;
        if (name.contains("语言")) return FILTER_KEY_LANG;
        if (name.contains("频道")) return FILTER_KEY_CHANNEL;
        return key;
    }

    private static Map<String, String> saveUiVars(String js) {
        return HikerSession.snapshotProcessVars();
    }

    private static void restoreUiVars(Map<String, String> saved) {
        HikerSession.restoreProcessVars(saved);
    }

    private static String rowGroupKey(String label, String stateProp) {
        if (label.contains("类型") || label.contains("分类")) return FILTER_KEY_CLASS;
        if (label.contains("地区")) return FILTER_KEY_AREA;
        if (label.contains("年份")) return FILTER_KEY_YEAR;
        if (label.contains("排序")) return FILTER_KEY_SORT;
        if (label.contains("语言")) return FILTER_KEY_LANG;
        return stateProp;
    }

    /** 按规则自身真实筛选参数调用海阔分类视频接口，生成 TVBox 分类列表 */
    private String categoryFilterContent(String tid, int page, HashMap<String, String> extend) {
        HikerCategorySchema schema = categorySchema();
        String zoneId = tid.substring(CATE_PREFIX.length()).trim();
        if (!schema.available() || !schema.hasZone(zoneId)) return emptyList(page);
        if (schema.useRowFilters()) return categoryRowFilterContent(schema, zoneId, page, extend);
        if (schema.useUiFilters()) return categoryUiFilterContent(schema, zoneId, page, extend);
        HashMap<String, String> ext = extend == null ? new HashMap<String, String>() : extend;
        String channel = firstNonEmpty(ext.get(FILTER_KEY_CHANNEL), schema.defaultChannel);
        String cls = firstNonEmpty(ext.get(FILTER_KEY_CLASS));
        String area = firstNonEmpty(ext.get(FILTER_KEY_AREA));
        String lang = firstNonEmpty(ext.get(FILTER_KEY_LANG));
        String year = firstNonEmpty(ext.get(FILTER_KEY_YEAR));
        String sort = firstNonEmpty(ext.get(FILTER_KEY_SORT), "hits");
        String js = "eval(JSON.parse(request(\"hiker://page/hs\")).rule);"
            + "var d=[];"
            + "var obj={type_id:" + parseInt(zoneId, 1) + ",channel:" + jsStr(channel)
            + ",sort:" + jsStr(sort) + ",page:" + page + ",page_size:24};"
            + "try{putMyVar(\"cate_type\"," + jsStr(zoneId) + ");"
            + "putMyVar(\"cate_chan\"," + jsStr(channel) + ");"
            + "putMyVar(\"cate_sort\"," + jsStr(sort) + ");"
            + (cls.isEmpty() ? "clearMyVar(\"cate_class\");" : "putMyVar(\"cate_class\"," + jsStr(cls) + ");")
            + (area.isEmpty() ? "clearMyVar(\"cate_area\");" : "putMyVar(\"cate_area\"," + jsStr(area) + ");")
            + (lang.isEmpty() ? "clearMyVar(\"cate_lang\");" : "putMyVar(\"cate_lang\"," + jsStr(lang) + ");")
            + (year.isEmpty() ? "clearMyVar(\"cate_year\");" : "putMyVar(\"cate_year\"," + jsStr(year) + ");")
            + "}catch(e){}"
            + (cls.isEmpty() ? "" : "obj.class=" + jsStr(cls) + ";")
            + (area.isEmpty() ? "" : "obj.area=" + jsStr(area) + ";")
            + (lang.isEmpty() ? "" : "obj.lang=" + jsStr(lang) + ";")
            + (year.isEmpty() ? "" : "obj.year=" + jsStr(year) + ";")
            + "var __res=minoRequest(\"/api/v1/category/videos\",obj);"
            + "var __list=__res&&__res.videos?__res.videos:[];"
            + "for(var i=0;i<__list.length;i++){var it=__list[i];if(!it)continue;"
            + "d.push({title:String(it.vod_name||\"\"),"
            + "desc:(it.vod_area?it.vod_area+\" · \":\"\")+String(it.vod_remarks||\"\"),"
            + "img:String(it.vod_pic||\"\"),"
            + "url:\"hiker://empty\"+it.vod_id+'#immersiveTheme##gameTheme##autoCache#@rule=js:$.require(\"erji\")',"
            + "col_type:\"movie_3\",extra:{vid:String(it.vod_id||\"\")}});}"
            + "setResult(d);";
        try {
            List<HikerItem> items = runJsRule(js, "hiker://empty##cate##" + page, "home", page,
                "", "", CATE_PREFIX + zoneId, paramsJson());
            return listJson(items, page);
        } catch (Exception e) {
            return emptyList(page);
        }
    }

    /** 小程序式规则内下拉筛选：将 TVBox extend 写回规则状态并调用规则自身 _catItems */
    private String categoryRowFilterContent(HikerCategorySchema schema, String zoneId, int page,
                                            HashMap<String, String> extend) {
        HashMap<String, String> ext = extend == null ? new HashMap<String, String>() : extend;
        StringBuilder assigns = new StringBuilder();
        for (String[] pair : schema.rowFilterKeys) {
            String v = firstNonEmpty(ext.get(pair[0]));
            if (!v.isEmpty()) {
                assigns.append("__st[").append(jsStr(pair[1])).append("]=").append(jsStr(v)).append(";");
            }
        }
        String js = "var __g=$.require(" + jsStr(schema.rowModule) + ");"
            + "var __st=__g._filterState(" + jsStr(zoneId) + ");"
            + assigns
            + "try{putMyVar(" + jsStr(schema.rowStateKey) + ",JSON.stringify(__st));}catch(e){}"
            + "var __items=__g._catItems(" + jsStr(zoneId) + "," + page + ")||[],d=[];"
            + "for(var i=0;i<__items.length;i++){var it=__items[i];if(!it||!it.title)continue;"
            + "d.push({title:String(it.title),img:String(it.img||it.pic||''),"
            + "desc:String(it.desc||''),url:String(it.url||'hiker://empty'),"
            + "col_type:'movie_3'});}"
            + "setResult(d);";
        try {
            List<HikerItem> items = runJsRule(js, "hiker://empty##cate##" + page, "home", page,
                "", "", CATE_PREFIX + zoneId, paramsJson());
            return listJson(items, page);
        } catch (Exception e) {
            return emptyList(page);
        }
    }

    /** 规则内 UI 按钮筛选：回放分类与筛选项对应的状态写入动作，再重新渲染规则列表 */
    private String categoryUiFilterContent(HikerCategorySchema schema, String zoneId, int page,
                                           HashMap<String, String> extend) {
        HashMap<String, String> ext = extend == null ? new HashMap<String, String>() : extend;
        StringBuilder js = new StringBuilder();
        if (!schema.uiContextAction.isEmpty()) js.append(schema.uiContextAction).append(";");
        for (HikerUiGroup g : schema.uiGroups) {
            String selected = g.primary ? zoneId : firstNonEmpty(ext.get(uiFilterKey(g.key, g.name)));
            if (selected.isEmpty()) {
                // 子页模式下未选中的下拉组显式重置为空（默认），避免其他变量或上次状态残留
                if (!g.primary && !schema.uiPageUrl.isEmpty()) {
                    js.append("putMyVar(").append(jsStr(g.key)).append(",\"\");");
                }
                continue;
            }
            for (HikerUiOption opt : g.options) {
                if (selected.equals(opt.value)) {
                    js.append(opt.action).append(";");
                    break;
                }
            }
        }
        Map<String, String> savedVars = HikerSession.snapshotProcessVars();
        try {
            String act = js.toString().trim();
            if (!act.isEmpty()) {
                runJsRule(act, "hiker://empty##cate##" + page, "home", page,
                    "", "", CATE_PREFIX + zoneId, paramsJson());
            }
            // UI 筛选子页一次渲染常串行请求列表/banner/筛选元数据，10s 默认脚本预算偏紧；
            // 此处放宽至 18s，仍留在外层 category 22s JVM 调用硬超时之内
            List<HikerItem> items = !schema.uiPageUrl.isEmpty()
                ? runPageRule(schema.uiPageUrl, "", paramsJson(), page, 18000)
                : runHomeItems(page, "", "", 18000);
            return listJson(filterContentItems(items), page);
        } catch (Exception e) {
            return emptyList(page);
        } finally {
            restoreUiVars(savedVars);
        }
    }

    private static JsonArray arrayOf(JsonObject obj, String key) {
        return obj != null && obj.has(key) && obj.get(key).isJsonArray()
            ? obj.getAsJsonArray(key) : new JsonArray();
    }

    private static String strOf(JsonObject obj, String key) {
        if (obj == null || !obj.has(key) || obj.get(key).isJsonNull()) return "";
        JsonElement e = obj.get(key);
        return e.isJsonPrimitive() ? e.getAsString().trim() : "";
    }

    private static List<String[]> optionsOf(JsonObject filters, String key) {
        List<String[]> out = new ArrayList<String[]>();
        for (JsonElement e : arrayOf(filters, key)) {
            if (e.isJsonPrimitive()) {
                String s = e.getAsString().trim();
                if (!s.isEmpty()) out.add(new String[]{s, s});
            } else if (e.isJsonObject()) {
                JsonObject o = e.getAsJsonObject();
                String v = firstNonEmpty(strOf(o, "value"), strOf(o, "id"));
                String n = firstNonEmpty(strOf(o, "label"), strOf(o, "name"), v);
                if (!v.isEmpty() && !"全部".equals(n)) out.add(new String[]{v, n});
            }
        }
        return out;
    }

    private static void addFilterGroup(List<HikerFilterGroup> groups, String key, String name,
                                       String init, List<String[]> raw, boolean withAll) {
        List<String[]> opts = new ArrayList<String[]>();
        if (withAll) opts.add(new String[]{"", "全部"});
        for (String[] o : raw) {
            if (o[0] != null && !o[0].isEmpty() && !o[0].equals("全部")) opts.add(o);
        }
        if (opts.size() > 1 || !withAll) groups.add(new HikerFilterGroup(key, name, init, opts));
    }

    private static String urlDecode(String raw) {
        if (raw == null || raw.isEmpty() || raw.indexOf('%') < 0) return raw == null ? "" : raw;
        try {
            return URLDecoder.decode(raw.replace("+", "%2B"), "UTF-8");
        } catch (Exception e) {
            return raw;
        }
    }

    private static String jsStr(String raw) {
        String s = raw == null ? "" : raw;
        return "\"" + s.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n").replace("\r", "") + "\"";
    }

    /** 从首页列表中识别导航/频道按钮（icon_* / scroll_button / flex_button） */
    private static List<HikerItem> extractNavItems(List<HikerItem> items) {
        List<HikerItem> out = new ArrayList<HikerItem>();
        Set<String> seen = new HashSet<String>();
        if (items == null) return out;
        for (HikerItem it : items) {
            if (out.size() >= MAX_NAV_CLASSES) break;
            if (it == null || it.title == null) continue;
            String ct = lower(it.colType);
            boolean navType = ct.startsWith("icon_") || "scroll_button".equals(ct)
                || "flex_button".equals(ct);
            if (!navType) continue;
            String title = cleanNavTitle(it.title);
            if (isMeaninglessNavTitle(title) || isMeaningfulSearchEntryTitle(title)) continue;
            if (!seen.add(title)) continue;
            String u = it.url == null ? "" : it.url.trim();
            if (u.isEmpty() || "hiker://empty".equals(HikerUrl.clearTag(u))) continue;
            if (!u.contains("@lazyRule=") && !u.contains("@rule=") && !u.startsWith("hiker://page/")) continue;
            // 搜索子页面在 TVBox 模型下无法提供输入交互，改用 App 全局搜索（已走 searchContent）
            if (u.startsWith("hiker://page/Search")) continue;
            out.add(it);
        }
        return out;
    }

    private static String[][] navClasses(List<HikerItem> navItems) {
        String[][] out = new String[navItems.size()][2];
        for (int i = 0; i < navItems.size(); i++) {
            out[i][0] = cleanNavTitle(navItems.get(i).title);
            out[i][1] = NAV_PREFIX + i;
        }
        return out;
    }

    /** 导航项已映射为顶部分类栏，其余按钮/占位/网页容器不再作为视频卡片 */
    private static List<HikerItem> removeNavItems(List<HikerItem> items, List<HikerItem> navItems) {
        List<HikerItem> out = new ArrayList<HikerItem>();
        for (HikerItem it : items) {
            if (isNonContentItem(it) || navItems.contains(it)) continue;
            String ct = lower(it.colType);
            if ("input".equals(ct) || ct.startsWith("icon_") || ct.equals("scroll_button") || ct.equals("flex_button")
                || ct.startsWith("blank") || ct.startsWith("text_") || ct.equals("rich_text")
                || ct.equals("x5_webview_single") || ct.equals("pic_1_full")) continue;
            String u = it.url == null ? "" : HikerUrl.clearTag(it.url.trim());
            if (u.isEmpty() || "hiker://empty".equals(u) || "javascript:;".equalsIgnoreCase(u)
                || u.startsWith("data:") || u.startsWith("about:blank")) continue;
            out.add(it);
        }
        return out;
    }

    /** 海阔页面列表包含按钮/筛选行/占位文本等非视频组件，分类页只保留可播放内容 */
    private static List<HikerItem> filterContentItems(List<HikerItem> items) {
        List<HikerItem> out = new ArrayList<HikerItem>();
        if (items == null) return out;
        for (HikerItem it : items) {
            if (isNonContentItem(it)) continue;
            String ct = lower(it.colType);
            if ("input".equals(ct) || ct.startsWith("icon_") || ct.equals("scroll_button") || ct.equals("flex_button")
                || ct.equals("flex") || ct.startsWith("text_") || ct.startsWith("blank")
                || ct.equals("rich_text") || ct.equals("pic_1_full")
                || ct.equals("x5_webview_single")) continue;
            String u = it.url == null ? "" : it.url.trim();
            if (u.isEmpty() || "hiker://empty".equals(HikerUrl.clearTag(u))
                || "javascript:;".equalsIgnoreCase(u) || u.startsWith("data:")
                || u.startsWith("about:blank")) continue;
            out.add(it);
        }
        return out;
    }

    /** 通用无意义导航标题判定（繁简与装饰符号兼容） */
    private static boolean isMeaninglessNavTitle(String t) {
        if (t == null || t.isEmpty() || MEANINGLESS_NAV_TITLES.contains(t)) return true;
        // 工具型规则（如磁力搜索）的全局搜索结果常返回「🔍 + 实际关键词」作为进入规则内页的入口，
        // 它承载真实业务关键词，不能与纯「搜索 / 🔍」功能按钮一并过滤。
        if (isMeaningfulSearchEntryTitle(t)) return false;
        // 聚合搜索入口「点我开始聚合搜索<关键词>」（磁力君.简等）同样承载真实关键词，需保留为可点击结果
        if (t.contains("聚合搜索") && t.length() > 4) return false;
        return t.matches(".*(收藏|搜索|🔍|历史|歷史|播放记录|播放記錄|观看记录|下载|下載|设置|設置|关于|關於|反馈|反饋|诊断|診斷|切换|切換|更多|我的|个人中心|個人中心"
            + "|清除缓存|清理缓存|清空缓存|清缓存|清除数据|清理数据|清空数据|清除记录|清理记录|清空记录|缓存管理|网页搜|搜片|搜索片"
            + "|鸣谢|鳴謝|免责|免責|版权声明|版權聲明|小程序提供者).*");
    }

    /** 仅「🔍 + 真实关键词」算有业务语义的搜索入口；纯 🔍 / 搜索 / 请输入关键词仍是控件 */
    private static boolean isMeaningfulSearchEntryTitle(String t) {
        if (t == null) return false;
        String s = t.trim();
        if (!s.startsWith("🔍")) return false;
        // 按 Unicode 码点跳过 🔍（UTF-16 占 2 个 code unit，不能按 char 截断）
        String kw = s.substring(Character.charCount(s.codePointAt(0)))
            .replaceAll("^[\\s:：·-]+", "").trim();
        if (kw.length() < 1) return false;
        if (kw.matches("(?:请输入|输入)?(?:关键词|关键字|片名|搜索内容|搜索|搜片|网页搜|input keyword)")) return false;
        return !kw.matches(".*(?:请输入|输入关键词|input keyword).*");
    }

    /** 通用非内容项判定：排除搜索入口、纯状态控制动作与无图片的无意义功能行 */
    private static boolean isNonContentItem(HikerItem it) {
        if (it == null) return true;
        String u = it.url == null ? "" : it.url.trim();
        String t = cleanNavTitle(it.title);
        if (u.contains("hiker://search")) return true;
        if (isControlAction(u) && !HikerUrl.isVideoOrMusic(u)) return true;
        boolean noPic = it.pic == null || it.pic.isEmpty() || "*".equals(it.pic);
        return noPic && isMeaninglessNavTitle(t);
    }

    private static String cleanNavTitle(String raw) {
        return firstLine(stripHtmlTitle(raw));
    }

    /** 海阔富文本标题（含 ““””/‘‘’’ 前缀、HTML 标签与实体）转为纯文本，保留换行供主标题切分 */
    private static String stripHtmlTitle(String raw) {
        if (raw == null) return "";
        String s = raw.replace("““””", "").replace("‘‘’’", "")
            .replaceAll("(?is)<br\\s*/?>", "\n")
            .replaceAll("<[^>]+>", "")
            .replace("&nbsp;", " ").replace("&amp;", "&")
            .replace("&lt;", "<").replace("&gt;", ">")
            .replace("&quot;", "\"").replace("&#39;", "'")
            .replaceAll("[ \\t\\r\\f]+", " ")
            .replaceAll("\\n{2,}", "\n")
            .trim();
        // 部分上游把片名做成 JSON 字符串字面量（如 "像风一样自由"），成对引号应剥离
        if (s.length() >= 2) {
            char a = s.charAt(0);
            char b = s.charAt(s.length() - 1);
            if ((a == '"' && b == '"') || (a == '\'' && b == '\'')
                || (a == '“' && b == '”') || (a == '‘' && b == '’')) {
                s = s.substring(1, s.length() - 1).trim();
            }
        }
        // 装饰性引号/缩进残留在海阔规则中常作占位（如 ‘‘’’年份2025），不作为片名内容
        s = s.replaceAll("^[‘’“\"']+", "").replaceAll("[‘’”\"']+$", "").trim();
        return s;
    }

    /** 取第一行纯文本作为 TVBox 单字段标题（vod_name / 选集名 / 分类名） */
    private static String cleanSingleLineTitle(String raw) {
        return firstLine(stripHtmlTitle(raw)).replaceAll("\\s+", " ").trim();
    }

    /** 详情页状态/说明行，不能作为详情标题（如 "Size: 2.16 GB"、"BTSOW · 17 on this page"） */
    private static boolean isStatusLikeTitle(String raw) {
        String t = raw == null ? "" : raw.trim();
        if (t.isEmpty()) return true;
        String l = t.toLowerCase(Locale.ROOT);
        if (l.matches("^(size|filesize|大小|文件大小)\\s*[:：].*")) return true;
        if (l.matches("^(hash|md5|sha1|sha256|info|note|desc|备注|说明|哈希|校验|磁力|链接|编号)\\s*[:：].*")) return true;
        if (l.matches("^[\\d.]+\\s*(gb|mb|kb|tb|b|g|m|k)$")) return true;
        if (l.startsWith("no result") || l.startsWith("blocked") || l.startsWith("请输入")
            || l.startsWith("请选择") || l.startsWith("点击进入") || l.startsWith("当前关键词")
            || l.startsWith("搜索中") || l.contains(" on this page") || l.contains("total (")) return true;
        // 鸣谢/声明/设置等卡片文字不是影片标题（如轻合集 Config 页的「特别鸣谢，小程序提供者：」）
        return isMeaninglessNavTitle(t);
    }

    // ---------- search ----------

    @Override
    public String searchContent(String key, boolean quick) {
        return searchContent(key, quick, "1");
    }

    @Override
    public String searchContent(String key, boolean quick, String pg) {
        int page = parseInt(pg, 1);
        if (model == null) return emptyList(page);
        try {
            String searchUrl = model.getSearchUrl();
            String findRule = model.getSearchFind();
            if ("*".equals(findRule.trim())) {
                // 手册《搜索规则的二级列表规则》：写 * 时继承首页 find_rule 的二级规则
                String full = model.getFindRule();
                int sep = full.indexOf("==>");
                findRule = sep >= 0 ? full.substring(sep + 3).trim() : full;
            }
            if (searchUrl.isEmpty() || findRule.isEmpty()) return emptyList(page);
            String kw = key == null ? "" : key;
            String encoded = searchUrl.trim().toLowerCase(Locale.ROOT).startsWith("hiker://")
                ? kw : urlEncode(kw);
            String url = searchUrl;
            if (url.contains("**")) url = url.replace("**", encoded);
            else if (url.contains("%%")) url = url.replace("%%", encoded);
            url = HikerSelector.parsePageClassUrl(url, page, "", "", "", "", "");
            runPreRule(url, "preEngine");
            List<HikerItem> items = runListRule(findRule, url, "search", page, kw, "", "", paramsJson());
            return listJson(items, page);
        } catch (Exception e) {
            return emptyList(page);
        }
    }

    /** 解出 rule://<base64> 内嵌规则 JSON（标准/URL 安全 base64，限 1MB，不递归） */
    private static String decodeNestedRuleJson(String raw) {
        if (raw == null || !raw.toLowerCase(Locale.ROOT).startsWith("rule://")) return null;
        String payload = raw.substring("rule://".length()).trim();
        if (payload.isEmpty() || payload.length() > 1400000) return null;
        String json;
        try {
            json = new String(java.util.Base64.getDecoder().decode(payload), StandardCharsets.UTF_8);
        } catch (Exception ignored) {
            try {
                json = new String(java.util.Base64.getUrlDecoder().decode(payload), StandardCharsets.UTF_8);
            } catch (Exception e2) {
                return null;
            }
        }
        if (json.length() > MAX_RULE_BYTES || !json.trim().startsWith("{")) return null;
        try {
            JsonObject o = com.google.gson.JsonParser.parseString(json).getAsJsonObject();
            if (!o.has("find_rule") && !o.has("pages") && !o.has("url")) return null;
            return json;
        } catch (Exception ignored) {
            return null;
        }
    }

    /** 把 rule://<base64> 内嵌规则的首页列表作为详情结果返回，避免把伪地址当详情/播放 ID */
    private String nestedRuleContent(String json) {
        HikerRule nested = new HikerRule();
        nested.setRuleJson(json);
        nested.ruleKey = this.ruleKey;
        nested.hideNonVideo = this.hideNonVideo;
        String home = nested.homeContent(false);
        try {
            JsonObject obj = com.google.gson.JsonParser.parseString(home).getAsJsonObject();
            JsonElement list = obj.get("list");
            Map<String, Object> out = new LinkedHashMap<String, Object>();
            out.put("list", list == null || list.isJsonNull()
                ? new ArrayList<Object>() : GSON.fromJson(list, Object.class));
            return GSON.toJson(out);
        } catch (Exception ignored) {
            return emptyDetail();
        }
    }

    // ---------- detail ----------

    @Override
    public String detailContent(List<String> ids) {
        if (model == null || ids == null || ids.isEmpty()) return emptyDetail();
        try {
            String raw = ids.get(0) == null ? "" : ids.get(0).trim();
            if (raw.isEmpty()) return emptyDetail();
            long detailStartMs = System.currentTimeMillis();
            // 站点清单快通道：前端搜索页只需 __sites，跳过状态按钮探测/多线路展开/详情标题拼装，
            // 避免一次 getRuleSites 触发 3 次状态重绘 + 22s JVM 硬超时。
            boolean sitesOnly = raw.contains("#__sitesonly=1");
            if (sitesOnly) raw = raw.replace("#__sitesonly=1", "").trim();
            // rule://<base64> 内嵌规则（轻合集/听合集等）：解码后以内嵌规则首页内容作为详情列表
            if (raw.startsWith("rule://")) {
                String nestedJson = decodeNestedRuleJson(raw);
                return nestedJson == null ? emptyDetail() : nestedRuleContent(nestedJson);
            }
            // 通用分站入口：hiker://...@rule=...#__state=<key>=<value>
            // 在执行详情脚本前预设规则进程变量（MyVar），使工具型规则直接渲染指定站点/状态的内容，
            // 而不是由宿主自动探测并锁死首个可用状态。
            boolean statePreset = applyDetailStateSpec(raw);
            boolean fastSiteProbe = sitesOnly && !statePreset;
            // 分站预设入口：单次 HTTP 1.2s、整次脚本 HTTP 总预算 3.5s；
            // 清单快通道total 4s，保证任一死站不会把串行扫描的总预算耗在前两站。
            if (fastSiteProbe) {
                HikerHttp.setProbeTimeoutMs(1500);
                HikerHttp.setRequestDeadlineMs(System.currentTimeMillis() + 4000L);
            } else if (statePreset) {
                HikerHttp.setProbeTimeoutMs(1200);
                HikerHttp.setRequestDeadlineMs(System.currentTimeMillis() + 3500L);
            }
            try {
            HikerUrl.RuleSplit split = HikerUrl.split(raw);
            String base = HikerUrl.clearTag(split.url);
            String paramsJson = paramsOfUrl(base);
            List<HikerItem> items = new ArrayList<HikerItem>();
            boolean handled = false;
            String targetUrl = base;
            // 记录详情渲染方式与脚本，供多线路详情按切线动作重放其它线路
            int detailMode = 0;
            String detailCode = "";
            String detailRunUrl = base;
            String detailInput = "";

            if (base.startsWith("hiker://page/")) {
                // 小程序式规则常把详情页写成 hiker://page/<name>?id=...，由规则自身 pages 中的同名页面渲染
                HikerRuleParser.PageResult pr = HikerRuleParser.parsePage(ruleJson, base, lookup);
                String pageRule = pr.rule == null ? "" : pr.rule.trim();
                if (pageRule.startsWith("js:")) {
                    detailCode = pageRule.substring(3);
                    detailInput = pr.input == null ? "" : pr.input;
                    String pageRunUrl = pr.decodedUrl == null ? "" : pr.decodedUrl.trim();
                    if (pageRunUrl.isEmpty()) pageRunUrl = pr.url == null ? "" : pr.url.trim();
                    if (pageRunUrl.isEmpty()) pageRunUrl = base;
                    detailRunUrl = pageRunUrl;
                    items = runJsRule(detailCode, pageRunUrl, "home", 1, "", "", "", paramsJson, detailInput);
                    detailMode = 1;
                    handled = true;
                }
            }
            if (!handled && !split.rule.isEmpty()) {
                String rule = split.rule.trim();
                if ("*".equals(rule)) {
                    // 手册《搜索规则的二级列表规则》：二级规则写 * 时继承首页 find_rule 的二级规则
                    String full = model == null ? "" : model.getFindRule();
                    int sep = full.indexOf("==>");
                    rule = sep >= 0 ? full.substring(sep + 3).trim() : full;
                }
                if (rule.startsWith("js:")) {
                    detailCode = rule.substring(3);
                    detailRunUrl = base;
                    items = runJsRule(detailCode, base, "home", 1, "", "", "", paramsJson);
                    detailMode = 2;
                    handled = true;
                } else if (rule.startsWith("hiker://page/")) {
                    detailCode = rule;
                    detailRunUrl = base;
                    items = runPageRule(rule, base, paramsJson);
                    detailMode = 3;
                    handled = true;
                } else {
                    detailCode = rule;
                    detailRunUrl = base;
                    items = runDetailRule(rule, base, paramsJson);
                    detailMode = 4;
                    handled = true;
                }
            } else if (!split.lazyRule.isEmpty()) {
                String resolved = HikerRuleParser.resolveLazyRule(split.lazyRule, base, ruleJson, paramsJson);
                if (resolved != null && !resolved.isEmpty() && !resolved.startsWith("error:")) {
                    String clean = HikerUrl.clearTag(resolved);
                    if (clean.startsWith("hiker://page/")) {
                        items = runPageRule(clean, base, paramsJson);
                        handled = true;
                    } else if (HikerProtocol.HTTP.equals(HikerProtocol.classify(clean))
                        && !HikerUrl.isVideoOrMusic(clean)
                        && !firstNonEmpty(model.getDetailFindRule(), model.getSdetailFindRule()).isEmpty()) {
                        targetUrl = clean;
                        items = runDetailRule(firstNonEmpty(model.getDetailFindRule(), model.getSdetailFindRule()),
                            targetUrl, paramsJson);
                        handled = true;
                    } else if (isPlayableResolvedPayload(clean)) {
                        // 直播/单集规则常把 item 写成 #noLoading#@lazyRule=.js:...，lazyRule 直接产出
                        // JSON 播放载荷 {"urls":[...]} 或音视频直链，没有独立详情页；直接映射为单集播放项。
                        HikerItem play = new HikerItem();
                        play.title = getName();
                        play.url = clean;
                        items.add(play);
                        handled = true;
                    }
                }
            }
            if (!handled) {
                String rule = firstNonEmpty(model.getDetailFindRule(), model.getSdetailFindRule());
                if (!rule.isEmpty() && !targetUrl.isEmpty()) {
                    String proto = HikerProtocol.classify(HikerUrl.stripModifiers(targetUrl));
                    boolean jsDetail = rule.startsWith("js:") || rule.startsWith(".js:");
                    // 规范 §03 §5：点击分发统一由 detail_find_rule 承接，
                    // 小程序式规则常把详情入口写成 hiker://empty?s=<id> / hiker://empty?bt=...，
                    // 参数由 JS 规则用 getParam 读取；js: 详情规则应以 MY_URL=targetUrl 执行。
                    if (HikerProtocol.HTTP.equals(proto)
                        || HikerProtocol.FILES.equals(proto)
                        || jsDetail) {
                        detailCode = rule;
                        detailRunUrl = targetUrl;
                        items = runDetailRule(rule, targetUrl, paramsJson);
                        detailMode = 4;
                    }
                }
            }
            // 站点清单快通道：只跑首轮详情脚本并抽取按钮组，绝不触发状态探测/重绘
            if (fastSiteProbe) {
                List<Map<String, Object>> siteOpts = extractSiteOptions(items);
                Map<String, Object> out = new LinkedHashMap<String, Object>();
                out.put("list", new ArrayList<Map<String, Object>>());
                if (!siteOpts.isEmpty()) out.put("__sites", siteOpts);
                return GSON.toJson(out);
            }
            // 通用：工具型规则（如磁力搜索）的详情页常只渲染站点/筛选状态按钮组，
            // 无直接播放项；自动探测按钮状态并重绘详情，取首个能产出内容项的状态。
            if (detailMode > 0) {
                List<HikerItem> interactive = resolveInteractiveStateButtons(items, paramsJson,
                    detailCode, detailRunUrl, detailInput, detailMode);
                if (interactive != null && !interactive.isEmpty()) items = interactive;
            }
            DetailLines detailLines = null;
            if (detailMode > 0) {
                // 首轮详情本身已经很慢（如需要握手/boot 的规则），不再串行重放其它线路，
                // 否则多线路展开会把详情拖出前端 12s 超时；当前线路已可正常选集播放。
                long firstCost = System.currentTimeMillis() - detailStartMs;
                if (firstCost < 4000L) {
                    detailLines = expandDetailLines(items, base, paramsJson, detailMode, detailCode, detailRunUrl, detailInput, raw);
                }
            }
            Map<String, Object> vod = toDetailVod(items, base, raw, detailLines);
            Map<String, Object> out = new LinkedHashMap<String, Object>();
            List<Map<String, Object>> one = new ArrayList<Map<String, Object>>();
            one.add(vod);
            out.put("list", one);
            // 通用站点清单：详情页存在 putMyVar + refreshPage 驱动的按钮组时一并返回，
            // 供前端把规则内站点与「全部来源」并列展示、分站加载内容。
            List<Map<String, Object>> siteOpts = extractSiteOptions(items);
            if (!siteOpts.isEmpty()) out.put("__sites", siteOpts);
            if (items.isEmpty()) {
                out.put("__hiker_error", "detail items empty: " + split.rule + " / " + split.lazyRule);
            }
            return GSON.toJson(out);
            } finally {
                if (fastSiteProbe || statePreset) {
                    HikerHttp.setProbeTimeoutMs(null);
                    HikerHttp.setRequestDeadlineMs(null);
                }
            }
        } catch (Exception e) {
            Map<String, Object> out = new LinkedHashMap<String, Object>();
            out.put("list", new ArrayList<Map<String, Object>>());
            out.put("__hiker_error", "detail exception: " + e);
            return GSON.toJson(out);
        }
    }

    // ---------- player ----------

    @Override
    public String playerContent(String flag, String id, List<String> vipFlags) {
        if (id == null || id.trim().isEmpty()) return errorPlay("播放地址为空");
        try {
            String raw = id.trim();
            raw = HikerUrl.clearTag(raw);
            // 详情选集写入 vod_play_url 时，裸 # 会与 TVBox 分集分隔符冲突，统一编码为 %23，此处按需还原
            if (raw.startsWith("@lazyRule=") || raw.startsWith(".js:") || raw.startsWith("js:")) {
                raw = raw.replace("%23", "#");
            }
            // 详情写入 vod_play_url 时 #concat# 被一并编码，需还原分段分隔符
            if (raw.contains("%23concat%23")) raw = raw.replace("%23concat%23", HikerUrl.CONCAT_DELIM);
            HikerUrl.RuleSplit split = HikerUrl.split(raw);
            String base = HikerUrl.clearTag(split.url);
            String paramsJson = paramsOfUrl(base);
            String resolved = raw;
            String jsCode = "";
            if (!split.lazyRule.isEmpty()) {
                String code = stripJsPrefix(split.lazyRule);
                if (!code.isEmpty()) jsCode = code;
                resolved = HikerRuleParser.resolveLazyRule(split.lazyRule, base, ruleJson, paramsJson);
                if (resolved == null) resolved = "";
                if (resolved.startsWith("error:")) return errorPlay(resolved);
                resolved = resolved.trim();
            } else if (!split.rule.isEmpty()) {
                // 播放链路里出现 @rule= 时不该二次跳详情，尝试按 lazyRule 语义执行
                String r = split.rule.trim();
                String code = stripJsPrefix(r);
                if (code.isEmpty()) return errorPlay("不支持的播放规则: " + r);
                jsCode = code;
                // resolveLazyRule 自身识别 js:/.js: 前缀，这里必须传原始动作，否则会被当成选择器规则抓网页
                resolved = HikerRuleParser.resolveLazyRule(r, base, ruleJson, paramsJson);
                if (resolved == null) resolved = "";
                if (resolved.startsWith("error:")) return errorPlay(resolved);
                resolved = resolved.trim();
            } else if (base.startsWith("hiker://page/")) {
                // 小程序式规则（如红果听书）：选集是子页目录项，播放须执行对应子页脚本取真实音视频直链
                return playFromPage(base, paramsJson);
            }
            // 工具型规则的 JS 动作常用 setResult(...) 输出列表（如 Copy Magnet / Open Magnet），
            // evalJs 只能拿到表达式返回值（常为空/undefined）；此时把动作当渲染脚本执行并提取可复制/可播载荷。
            if (!jsCode.isEmpty() && isNoDirectResult(resolved)) {
                String fromItems = playFromJsResultItems(jsCode, base, paramsJson);
                if (!fromItems.isEmpty()) resolved = fromItems;
            }
            if (resolved.isEmpty()) return errorPlay("播放解析返回空");
            return playJson(resolved);
        } catch (Exception e) {
            String msg = "播放解析失败: " + e.getMessage();
            resetTicketSessionCaches(msg);
            return errorPlay(msg);
        }
    }

    private static String stripJsPrefix(String s) {
        String r = s == null ? "" : s.trim();
        if (r.startsWith(".js:")) return r.substring(4).trim();
        if (r.startsWith("js:")) return r.substring(3).trim();
        return "";
    }

    private static boolean isNoDirectResult(String resolved) {
        if (resolved == null) return true;
        String s = resolved.trim();
        return s.isEmpty() || "undefined".equals(s) || "null".equals(s)
            || s.startsWith("hiker://empty") || "hiker://empty".equals(HikerUrl.clearTag(s));
    }

    /** 规则 JS 动作通过 setResult 输出列表而非返回单个直链时，提取首个可复制/可播载荷 */
    private String playFromJsResultItems(String jsCode, String base, String paramsJson) {
        List<HikerItem> items = runJsRule(jsCode, base, "home", 1, "", "", "", paramsJson);
        if (items == null || items.isEmpty()) return "";
        // 1) 显式 copy:// 优先：规则通常把它排在 Open Magnet 前，代表「一键复制」主操作
        for (HikerItem it : items) {
            if (it == null || it.url == null) continue;
            String u = HikerUrl.clearTag(it.url.trim());
            if (u.startsWith("copy://")) return u;
        }
        // 2) magnet:/thunder:/ed2k: 下载协议
        for (HikerItem it : items) {
            if (it == null || it.url == null) continue;
            String u = HikerUrl.clearTag(it.url.trim());
            if (isCopyableLink(u)) return u;
        }
        // 3) 普通媒体直链 / 网页嗅探路由
        for (HikerItem it : items) {
            if (it == null || it.url == null) continue;
            String u = HikerUrl.clearTag(it.url.trim());
            if (isDirectPlayPayload(u) || isPlayableUrl(u) || u.startsWith("video://")) return u;
        }
        return "";
    }

    /** 详情入口携带 #__state=<key>=<value>[&<key>=<value>] 时，预设规则 MyVar 后再渲染 */
    private boolean applyDetailStateSpec(String raw) {
        if (raw == null) return false;
        int idx = raw.indexOf("#__state=");
        if (idx < 0) return false;
        String spec = raw.substring(idx + "#__state=".length()).split("#")[0];
        String ns = ruleTitleNamespace() + "@";
        boolean applied = false;
        for (String pair : spec.split("&")) {
            int eq = pair.indexOf('=');
            if (eq <= 0 || eq >= pair.length() - 1) continue;
            String k = pair.substring(0, eq).trim();
            String v = pair.substring(eq + 1).trim();
            if (k.isEmpty()) continue;
            try { v = java.net.URLDecoder.decode(v.replace("+", "%2B"), "UTF-8"); } catch (Exception ignored) {}
            HikerSession.putProcessVar(ns + k, v);
            applied = true;
        }
        return applied;
    }

    /** 通用：从详情页状态按钮组中提取站点/筛选选项 [{label,key,value}]，供前端分站展示 */
    private static List<Map<String, Object>> extractSiteOptions(List<HikerItem> items) {
        List<Map<String, Object>> out = new ArrayList<Map<String, Object>>();
        if (items == null || items.isEmpty()) return out;
        int i = 0;
        while (i < items.size()) {
            if (items.get(i) == null || !isSwitchButtonCol(items.get(i).colType)) { i++; continue; }
            int j = i;
            while (j < items.size() && items.get(j) != null && isSwitchButtonCol(items.get(j).colType)) j++;
            if (j - i >= 2) {
                List<String[]> actions = new ArrayList<String[]>();
                Map<String, Integer> counts = new LinkedHashMap<String, Integer>();
                for (int k = i; k < j; k++) {
                    HikerItem it = items.get(k);
                    String[] p = parseUiButtonAction(uiActionFromUrl(it.url == null ? "" : it.url));
                    if (p == null || p[2].isEmpty()) continue;
                    actions.add(new String[]{it.title == null ? "" : it.title.trim(), p[0], p[1]});
                    Integer n = counts.get(p[0]);
                    counts.put(p[0], n == null ? 1 : n + 1);
                }
                String mainKey = "";
                int best = 1;
                for (Map.Entry<String, Integer> e : counts.entrySet()) {
                    if (e.getValue() >= best) { best = e.getValue(); mainKey = e.getKey(); }
                }
                if (!mainKey.isEmpty() && best >= 2) {
                    Set<String> seen = new HashSet<String>();
                    for (String[] a : actions) {
                        if (!a[1].equals(mainKey) || a[0].isEmpty() || seen.contains(a[2])) continue;
                        seen.add(a[2]);
                        String label = cleanSingleLineTitle(a[0]).replaceFirst("^[✓✔√\\s]+", "").trim();
                        if (label.isEmpty()) continue;
                        Map<String, Object> one = new LinkedHashMap<String, Object>();
                        one.put("label", label);
                        one.put("key", mainKey);
                        one.put("value", a[2]);
                        out.add(one);
                    }
                    if (!out.isEmpty()) return out;
                }
            }
            i = j;
        }
        return out;
    }

    /**
     * 通用：工具型规则的详情页只渲染一组 putMyVar + refreshPage 状态/站点按钮（如磁力搜索站点选择），
     * 没有直接可播条目。逐个应用按钮状态并重绘同一详情脚本，取首个产出真实内容项的状态作为当前结果，
     * 使用户无需在 TVBox 单页模型下手动点无播放动作的按钮。
     */
    private List<HikerItem> resolveInteractiveStateButtons(List<HikerItem> items, String paramsJson,
            String detailCode, String detailRunUrl, String detailInput, int detailMode) {
        if (items == null || items.isEmpty() || detailMode <= 0 || detailCode.isEmpty()) return null;
        if (selectDetailPlayItems(items, "").size() >= 1 || !pageNavEpisodeItems(items).isEmpty()) return null;
        List<String[]> candidates = new ArrayList<String[]>();
        Map<String, Integer> keyCount = new LinkedHashMap<String, Integer>();
        for (HikerItem it : items) {
            if (it == null || it.url == null) continue;
            String ct = lower(it.colType);
            if (!ct.equals("scroll_button") && !ct.equals("flex_button") && !ct.startsWith("icon_")) continue;
            String[] p = parseUiButtonAction(uiActionFromUrl(it.url));
            if (p == null || p[2].isEmpty()) continue;
            Integer n = keyCount.get(p[0]);
            keyCount.put(p[0], n == null ? 1 : n + 1);
            candidates.add(new String[]{p[0], p[1], p[2]});
        }
        if (candidates.size() < 2) return null;
        String mainKey = "";
        int best = 1;
        for (Map.Entry<String, Integer> e : keyCount.entrySet()) {
            if (e.getValue() >= best) { best = e.getValue(); mainKey = e.getKey(); }
        }
        if (mainKey.isEmpty() || best < 2) return null;
        Map<String, String> saved = saveUiVars("");
        boolean hit = false;
        int probes = 0;
        long t0 = System.currentTimeMillis();
        HikerHttp.setProbeTimeoutMs(1500);
        try {
            for (String[] c : candidates) {
                if (!c[0].equals(mainKey)) continue;
                if (++probes > 3 || System.currentTimeMillis() - t0 > 5000L) break;
                restoreUiVars(saved);
                try {
                    runJsRule(c[2], detailRunUrl, "home", 1, "", "", "", paramsJson, "", 1800);
                    List<HikerItem> rendered = rerenderDetailItems(detailMode, detailCode,
                        detailRunUrl, detailInput, paramsJson);
                    if (rendered != null && selectDetailPlayItems(rendered, "").size() >= 1) {
                        hit = true;
                        return rendered;
                    }
                } catch (Exception ignored) {
                }
            }
            return null;
        } finally {
            HikerHttp.setProbeTimeoutMs(null);
            if (!hit) restoreUiVars(saved);
        }
    }

    private List<HikerItem> rerenderDetailItems(int mode, String code, String runUrl,
            String input, String paramsJson) {
        if (mode == 1 || mode == 2) {
            return runJsRule(code, runUrl, "home", 1, "", "", "", paramsJson,
                mode == 1 ? input : "", 3500);
        }
        if (mode == 3) return runPageRule(code, runUrl, paramsJson, 1, 3500);
        if (mode == 4) return runDetailRule(code, runUrl, paramsJson);
        return new ArrayList<HikerItem>();
    }

    /**
     * 执行 hiker://page/<name> 子页脚本并从渲染结果中提取首个真实可播载荷。
     * 通用语义，不依赖具体规则名或页面名；优先取条目 url，其次取 extra.url。
     */
    private String playFromPage(String pageUrl, String paramsJson) {
        List<HikerItem> items;
        try {
            items = runPageRule(pageUrl, "", paramsJson);
        } catch (Exception e) {
            return errorPlay("子页播放解析失败: " + e.getMessage());
        }
        if (items != null) {
            for (int pass = 0; pass < 2; pass++) {
                for (HikerItem it : items) {
                    if (it == null) continue;
                    String u;
                    if (pass == 0) {
                        u = it.url == null ? "" : it.url.trim();
                    } else {
                        if (it.extra == null) continue;
                        Map<String, Object> ex = HikerSession.asExtraMap(it.extra);
                        u = ex == null ? "" : strOf(ex.get("url")).trim();
                    }
                    u = HikerUrl.clearTag(u);
                    if (u.isEmpty() || u.startsWith("hiker://page/")) continue;
                    if (isDirectPlayPayload(u) || u.startsWith("{")
                        || HikerProtocol.HTTP.equals(HikerProtocol.classify(HikerHttp.parseUrl(u).url))
                            && HikerUrl.isVideoOrMusic(HikerHttp.parseUrl(u).url)) {
                        String out = playJson(u);
                        if (!out.contains("\"error\"")) return out;
                    }
                }
            }
        }
        return errorPlay("子页未解析出可播地址: " + pageUrl);
    }

    /**
     * 票根/会话失效时，仅清理当前规则命名空间下的 MINO 会话与备选线路/详情索引缓存，
     * 使下次详情页重拉与 ECDH 握手拿到新鲜票根；不影响其它规则或全局存储（D3 边界不变）。
     */
    private void resetTicketSessionCaches(String msg) {
        if (msg == null || model == null) return;
        if (!msg.contains("票根") && !msg.contains("4805") &&
            !msg.contains("诊断 MINO") && !msg.contains("诊断 DSX")) return;
        String title = getName();
        if (title == null || title.isEmpty() || "HikerRule".equals(title)) return;
        HikerStore.clearItem(title, "mino_s");
        HikerStore.clearItem(title, "ay_items_v1");
        HikerStore.clearItemPrefix(title, "dx_backup_v4_");
        CATEGORY_SCHEMAS.remove(navActionKey());
    }

    /** 部分规则的选集 token 是「直链@parser_id@片名@集号」，play() 对已是直链的 token 会整串返回；
     *  这里剥离尾部 @数字@...@数字 后缀，还原真正的可播直链，避免把 @12@片名@1 拼进播放地址。 */
    private static final java.util.regex.Pattern RULE_DIRECT_URL_AT_SUFFIX =
        java.util.regex.Pattern.compile("^(https?://[^@]+?\\.(?:m3u8|mp4|mkv|flv|ts))@\\d+@[^@]*@\\d+$",
            java.util.regex.Pattern.CASE_INSENSITIVE);

    private static String sanitizeRuleDirectUrl(String url) {
        if (url == null || url.indexOf('@') < 0) return url;
        java.util.regex.Matcher m = RULE_DIRECT_URL_AT_SUFFIX.matcher(url);
        return m.matches() ? m.group(1) : url;
    }

    /** 把 lazyRule 的最终结果（直链 / ;{headers} / toast:// / JSON 多线路 / #concat# 分段）转为 playerContent JSON */
    private String playJson(String resolved) {
        String s = HikerUrl.clearTag(resolved.trim());
        // 手册 §21：JSON {urls/headers} 与 {url/header} 先解出地址与 header，再统一走下方归一化链
        Map<String, String> jsonHeaders = new LinkedHashMap<String, String>();
        if (s.startsWith("{")) {
            try {
                Map<?, ?> obj = GSON.fromJson(s, Map.class);
                Object urls = obj == null ? null : obj.get("urls");
                Object headers = obj == null ? null : obj.get("headers");
                if (urls instanceof List && !((List<?>) urls).isEmpty()) {
                    s = String.valueOf(((List<?>) urls).get(0));
                    if (headers instanceof List && !((List<?>) headers).isEmpty()) {
                        Object h0 = ((List<?>) headers).get(0);
                        if (h0 instanceof Map) putStringHeaders(jsonHeaders, (Map<?, ?>) h0);
                    }
                } else if (obj != null && obj.get("url") != null) {
                    s = String.valueOf(obj.get("url"));
                    Object h1 = obj.get("header");
                    if (h1 instanceof Map) putStringHeaders(jsonHeaders, (Map<?, ?>) h1);
                }
            } catch (Exception ignored) {
            }
        }
        HikerHttp.UrlSpec spec = HikerHttp.parseUrl(s);
        // 网页嗅探类路由：x5Rule:// / webRule:// / x5WebView:// 需要 WebView 执行 js 段，
        // 宿主先做静态降级——剥离嗅探脚本后抓页面源码（含 iframe 下钻）找真实直链；
        // 找不到仍明确报错，绝不把伪地址交给 mpv；javascript: 无目标页直接拒绝。
        if (s.startsWith("webRule://") || s.startsWith("x5Rule://") || s.startsWith("x5WebView://")
            || s.startsWith("javascript:")) {
            String target = extractSniffTarget(s);
            if (!target.isEmpty() && isPlayableUrl(target)) {
                if (isSniffMediaUrl(target)) {
                    s = target; // 已是真实媒体直链，走常规输出
                } else {
                    Map<String, String> sniffHeaders = new LinkedHashMap<String, String>(spec.headers);
                    sniffHeaders.putAll(jsonHeaders);
                    SniffResult sniff = sniffVideoFromPage(target, sniffHeaders);
                    if (sniff != null) {
                        Map<String, Object> sniffOut = new LinkedHashMap<String, Object>();
                        sniffOut.put("parse", 0);
                        sniffOut.put("url", sniff.url);
                        sniffOut.put("header", sniff.headers);
                        return GSON.toJson(sniffOut);
                    }
                }
            }
            return errorPlay("当前不支持网页嗅探播放：" + s.substring(0, Math.min(40, s.length())));
        }
        if (s.startsWith("toast://")) {
            String msg = HikerProtocol.payload(s);
            resetTicketSessionCaches(msg);
            return errorPlay(msg);
        }
        // 手册 §21：#concat# 连接的多个分段视频，落盘为可播 m3u8 索引
        if (s.contains(HikerUrl.CONCAT_DELIM)) return playConcat(s, jsonHeaders);
        String url = HikerUrl.clearTag(spec.url);
        url = sanitizeRuleDirectUrl(url);
        if (url.startsWith("x5Play://")) url = url.substring("x5Play://".length());
        if (url.startsWith("hiker://files/")) {
            String local = HikerStore.getPath(url);
            if (local.isEmpty() || !local.startsWith("file://")
                || !new File(local.substring("file://".length())).isFile()) {
                return errorPlay("本地文件不存在：" + url);
            }
            url = local;
        }
        if (url.startsWith("file://")) {
            int marker = url.indexOf("##");
            if (marker > 0) url = url.substring(0, marker);
        }
        Map<String, String> headers = new LinkedHashMap<String, String>(spec.headers);
        headers.putAll(jsonHeaders);
        if (url.startsWith("video://")) {
            SniffResult sniff = sniffVideoFromPage(url.substring("video://".length()), headers);
            if (sniff == null) return errorPlay("video:// 网页嗅探未找到可播直链，请换线路");
            Map<String, Object> sniffOut = new LinkedHashMap<String, Object>();
            sniffOut.put("parse", 0);
            sniffOut.put("url", sniff.url);
            sniffOut.put("header", sniff.headers);
            return GSON.toJson(sniffOut);
        }
        if (url.isEmpty() || url.startsWith("hiker://empty")) return errorPlay("播放解析失败：未获取到直链");
        if (url.startsWith("toast://")) return errorPlay(HikerProtocol.payload(url));
        // 工具型规则（磁力搜索/口令提取等）以 copy:// 或 magnet:/thunder:/ed2k: 输出可复制内容。
        // 归一化到协议载荷并标记 copy=true，由应用侧弹「复制链接」交由下载工具，绝不喂给播放器。
        if (url.startsWith("copy://") || isCopyableLink(url)) {
            String payload = url.startsWith("copy://") ? HikerProtocol.payload(url) : url;
            if (payload.isEmpty()) return errorPlay("复制内容为空");
            Map<String, Object> out = new LinkedHashMap<String, Object>();
            out.put("parse", 0);
            out.put("url", payload);
            out.put("header", new LinkedHashMap<String, String>());
            out.put("copy", true);
            return GSON.toJson(out);
        }
        if (!isPlayableUrl(url)) {
            return errorPlay("播放解析结果不是可播放地址：" + url.substring(0, Math.min(40, url.length())));
        }
        if (isHtmlPageUrl(url)) {
            return errorPlay("该线路返回网页而非视频直链，请切换其他线路：" + url.substring(0, Math.min(80, url.length())));
        }
        Map<String, Object> out = new LinkedHashMap<String, Object>();
        out.put("parse", 0);
        out.put("url", url);
        out.put("header", headers);
        return GSON.toJson(out);
    }

    private static void putStringHeaders(Map<String, String> out, Map<?, ?> src) {
        for (Map.Entry<?, ?> e : src.entrySet()) {
            if (e.getKey() != null && e.getValue() != null) {
                out.put(String.valueOf(e.getKey()), String.valueOf(e.getValue()));
            }
        }
    }

    private static boolean isPlayableUrl(String url) {
        if (url == null) return false;
        String u = url.toLowerCase(Locale.ROOT);
        return u.startsWith("http://") || u.startsWith("https://") || u.startsWith("rtmp://")
            || u.startsWith("rtsp://") || u.startsWith("file://");
    }

    /** 规则播放函数兜底常误返回 .html 播放页或门户视频网页，这类网页地址绝不能交给播放器 */
    private static boolean isHtmlPageUrl(String url) {
        if (url == null) return false;
        String raw = url.toLowerCase(Locale.ROOT);
        // 常见视频门户播放页（聚合线路未解码直链时的兜底返回）
        if (raw.contains("://v.youku.com/v_show/")
            || raw.contains("://v.qq.com/x/page/") || raw.contains("://v.qq.com/x/cover/")
            || raw.contains("://www.bilibili.com/video/") || raw.contains("://www.bilibili.com/bangumi/play/")
            || raw.contains("://b23.tv/") || raw.contains("://www.iqiyi.com/v_") || raw.contains("://m.iqiyi.com/v_")
            || raw.contains("://www.mgtv.com/b/") || raw.contains("://www.mgtv.com/v/")
            || raw.contains("://www.le.com/ptv/vplay/") || raw.contains("://v.pptv.com/show/")) {
            return true;
        }
        String p = raw;
        int cut = p.indexOf('?');
        if (cut >= 0) p = p.substring(0, cut);
        cut = p.indexOf('#');
        if (cut >= 0) p = p.substring(0, cut);
        return p.endsWith(".html") || p.endsWith(".htm") || p.endsWith(".shtml");
    }

    /** 手册 §21：把 #concat# 分段视频写成 m3u8 索引，返回 file:// 可播路径 */
    private String playConcat(String s, Map<String, String> baseHeaders) {
        String[] segs = s.split(java.util.regex.Pattern.quote(HikerUrl.CONCAT_DELIM), -1);
        StringBuilder m3u8 = new StringBuilder("#EXTM3U\n");
        Map<String, String> firstHeaders = null;
        for (int i = 0; i < segs.length; i++) {
            HikerHttp.UrlSpec sp = HikerHttp.parseUrl(segs[i].trim());
            String u = HikerUrl.clearTag(sp.url);
            if (u.startsWith("x5Play://")) u = u.substring("x5Play://".length());
            if (!isPlayableUrl(u) || isHtmlPageUrl(u)) {
                return errorPlay("分段拼接地址不可播放：" + u.substring(0, Math.min(40, u.length())));
            }
            if (firstHeaders == null && !sp.headers.isEmpty()) firstHeaders = sp.headers;
            m3u8.append(u).append('\n');
        }
        String name = "concat_" + Math.abs(s.hashCode()) + ".m3u8";
        HikerStore.saveFile("hiker://files/cache/" + name, m3u8.toString(), "");
        String local = HikerStore.getPath("hiker://files/cache/" + name);
        if (local.isEmpty()) return errorPlay("分段拼接索引写入失败");
        Map<String, String> headers = new LinkedHashMap<String, String>();
        if (firstHeaders != null) headers.putAll(firstHeaders);
        if (baseHeaders != null) headers.putAll(baseHeaders);
        Map<String, Object> out = new LinkedHashMap<String, Object>();
        out.put("parse", 0);
        out.put("url", local);
        out.put("header", headers);
        return GSON.toJson(out);
    }

    /** video:// 网页嗅探结果：真实媒体直链 + 继承的请求头 */
    private static final class SniffResult {
        final String url;
        final Map<String, String> headers;

        SniffResult(String url, Map<String, String> headers) {
            this.url = url;
            this.headers = headers;
        }
    }

    private static final Pattern SNIFF_UNICODE = Pattern.compile("\\\\u([0-9a-fA-F]{4})");
    private static final Pattern SNIFF_JSON_FIELD = Pattern.compile(
        "\"(?:url|play_url|video_url|m3u8|src|file)\"\\s*:\\s*\"([^\"]{8,2048})\"",
        Pattern.CASE_INSENSITIVE);
    private static final Pattern SNIFF_HLS_CALL = Pattern.compile(
        "(?:loadSource|setSrc|playUrl|videoUrl|hlsUrl|streamUrl)\\s*\\(?\\s*[\"']([^\"']{8,2048})[\"']",
        Pattern.CASE_INSENSITIVE);
    private static final Pattern SNIFF_ABS_MEDIA = Pattern.compile(
        "https?://[^\\s\"'<>\\\\]+?\\.(?:m3u8|mp4|flv|mkv|ts|mpd)(?:\\?[^\\s\"'<>\\\\]*)?",
        Pattern.CASE_INSENSITIVE);
    private static final Pattern SNIFF_REL_MEDIA = Pattern.compile(
        "[\"']([^\"'<>\\\\]{3,1024}?\\.(?:m3u8|mp4|flv|mkv|ts)(?:\\?[^\"'<>\\\\]*)?)[\"']",
        Pattern.CASE_INSENSITIVE);
    private static final Pattern SNIFF_MEDIA_EXT = Pattern.compile(
        "(?:\\.m3u8|\\.mp4|\\.flv|\\.mkv|\\.ts|\\.mpd)(?:\\?|#|$)", Pattern.CASE_INSENSITIVE);
    private static final Pattern SNIFF_BASE = Pattern.compile("^(https?://[^/]+)", Pattern.CASE_INSENSITIVE);
    private static final Pattern SNIFF_IFRAME = Pattern.compile(
        "<iframe[^>]+src\\s*=\\s*[\"']([^\"']+)[\"']", Pattern.CASE_INSENSITIVE);
    private static final Pattern SNIFF_PLAY_HREF = Pattern.compile(
        "(?:data-href|href)\\s*=\\s*[\"']([^\"']*(?:vodplay|/play/|player|play\\.html)[^\"']*)[\"']",
        Pattern.CASE_INSENSITIVE);
    private static final Pattern SNIFF_LOCATION = Pattern.compile(
        "(?:window\\.)?location(?:\\.href)?\\s*=\\s*[\"']([^\"']+)[\"']", Pattern.CASE_INSENSITIVE);
    private static final int SNIFF_MAX_DEPTH = 2;
    private static final int SNIFF_MAX_LINKS = 8;

    /** 解码页面里的 JS/JSON 转义与常见 HTML 实体，使 \/、\u002F、&amp; 包裹的直链可匹配 */
    private static String decodeForSniff(String s) {
        if (s == null) return "";
        String out = s.replace("\\/", "/")
            .replace("\\u002F", "/").replace("\\u002f", "/")
            .replace("&amp;", "&").replace("&quot;", "\"").replace("&#39;", "'")
            .replace("\\\"", "\"");
        Matcher m = SNIFF_UNICODE.matcher(out);
        StringBuffer sb = new StringBuffer();
        while (m.find()) {
            try {
                m.appendReplacement(sb,
                    Matcher.quoteReplacement(String.valueOf((char) Integer.parseInt(m.group(1), 16))));
            } catch (Exception ignored) {
                m.appendReplacement(sb, Matcher.quoteReplacement(m.group(0)));
            }
        }
        m.appendTail(sb);
        return sb.toString();
    }

    private static String absForSniff(String base, String ref) {
        if (ref == null || ref.trim().isEmpty()) return "";
        String u = ref.trim();
        Matcher bm = SNIFF_BASE.matcher(base);
        String origin = bm.find() ? bm.group(1) : "";
        if (u.startsWith("//")) {
            return (base.toLowerCase(Locale.ROOT).startsWith("https://") ? "https:" : "http:") + u;
        }
        if (u.startsWith("http://") || u.startsWith("https://")) return u;
        if (origin.isEmpty()) return "";
        if (u.startsWith("/")) return origin + u;
        int slash = base.lastIndexOf('/');
        if (slash <= origin.length()) return origin + "/" + u;
        return base.substring(0, slash + 1) + u;
    }

    private static boolean isSniffMediaUrl(String u) {
        if (u == null) return false;
        String s = u.trim();
        if (!s.startsWith("http://") && !s.startsWith("https://")) return false;
        if (isHtmlPageUrl(s)) return false;
        String path = s.split("[?#]")[0].toLowerCase(Locale.ROOT);
        if (path.endsWith(".js") || path.endsWith(".css") || path.endsWith(".jpg")
            || path.endsWith(".png") || path.endsWith(".gif") || path.endsWith(".webp")) return false;
        return SNIFF_MEDIA_EXT.matcher(s).find();
    }

    /** 手册 §43 增强：按 JSON 字段 → 绝对直链 → 相对直链优先级提取媒体地址 */
    private static String extractSniffMedia(String html, String baseUrl) {
        String text = decodeForSniff(html);
        Matcher jf = SNIFF_JSON_FIELD.matcher(text);
        while (jf.find()) {
            String cand = absForSniff(baseUrl, jf.group(1).trim());
            if (isSniffMediaUrl(cand)) return cand;
        }
        Matcher hc = SNIFF_HLS_CALL.matcher(text);
        while (hc.find()) {
            String cand = absForSniff(baseUrl, hc.group(1).trim());
            if (isSniffMediaUrl(cand)) return cand;
        }
        Matcher abs = SNIFF_ABS_MEDIA.matcher(text);
        while (abs.find()) {
            String cand = HikerUrl.clearTag(abs.group(0).trim());
            if (isSniffMediaUrl(cand)) return cand;
        }
        Matcher rel = SNIFF_REL_MEDIA.matcher(text);
        while (rel.find()) {
            String cand = absForSniff(baseUrl, rel.group(1).trim());
            if (isSniffMediaUrl(cand)) return cand;
        }
        return null;
    }

    private static void collectSniffLinks(Set<String> out, Matcher m, String baseUrl) {
        int count = 0;
        while (m.find() && count < SNIFF_MAX_LINKS) {
            String u = absForSniff(baseUrl, m.group(1).trim());
            String low = u.toLowerCase(Locale.ROOT);
            if (low.startsWith("javascript:") || isSniffMediaUrl(u)) continue;
            if (low.endsWith(".js") || low.endsWith(".css") || low.endsWith(".jpg")
                || low.endsWith(".png") || low.endsWith(".gif") || low.endsWith(".webp")) continue;
            if (out.add(u)) count++;
        }
    }

    /** 详情页往往只给播放页链接，继续跟进 iframe / data-href / location 跳转 */
    private static List<String> extractSniffNextPages(String html, String baseUrl) {
        String text = decodeForSniff(html);
        Set<String> out = new LinkedHashSet<String>();
        collectSniffLinks(out, SNIFF_IFRAME.matcher(text), baseUrl);
        collectSniffLinks(out, SNIFF_PLAY_HREF.matcher(text), baseUrl);
        collectSniffLinks(out, SNIFF_LOCATION.matcher(text), baseUrl);
        return new ArrayList<String>(out);
    }

    /** 从 x5Rule:// / webRule:// / x5WebView:// 嗅探路由中剥离 js 段，取目标网页 URL */
    private static String extractSniffTarget(String s) {
        if (s == null) return "";
        String t = decodeForSniff(s.trim());
        String[] prefixes = { "x5Rule://", "webRule://", "x5WebView://", "x5://", "web://" };
        for (String p : prefixes) {
            if (t.toLowerCase(Locale.ROOT).startsWith(p.toLowerCase(Locale.ROOT))) {
                t = t.substring(p.length());
                break;
            }
        }
        // $.x5Rule 产出 x5WebView://<url>javascript:var input=...；$.x5Lazy 产出 x5Rule://<url>@<js>
        int cut = t.length();
        int jsIdx = lower(t).indexOf("javascript:");
        if (jsIdx >= 0) cut = Math.min(cut, jsIdx);
        int atIdx = t.indexOf('@');
        if (atIdx >= 0) cut = Math.min(cut, atIdx);
        String url = t.substring(0, cut);
        if (url.startsWith("\"") || url.startsWith("'")) {
            int q = url.charAt(0);
            int end = url.indexOf(q, 1);
            if (end > 1) url = url.substring(1, end);
        }
        url = HikerUrl.clearTag(url.trim());
        if (!url.toLowerCase(Locale.ROOT).startsWith("http://")
            && !url.toLowerCase(Locale.ROOT).startsWith("https://")) return "";
        return url;
    }

    /** 手册 §43：video:// 指向网页时嗅探真实音视频直链（支持转义 JSON、播放页下钻与 iframe） */
    private static SniffResult sniffVideoFromPage(String pageUrl, Map<String, String> headers) {
        if (!isPlayableUrl(pageUrl)) return null;
        return sniffVideoRecursive(pageUrl, headers, 0, new HashSet<String>());
    }

    private static SniffResult sniffVideoRecursive(String pageUrl, Map<String, String> headers,
                                                   int depth, Set<String> visited) {
        if (depth > SNIFF_MAX_DEPTH || !visited.add(pageUrl)) return null;
        Map<String, String> fetchHeaders = new LinkedHashMap<String, String>();
        if (headers != null) fetchHeaders.putAll(headers);
        if (depth > 0 && !fetchHeaders.containsKey("Referer")) fetchHeaders.put("Referer", pageUrl);
        Map<String, Object> opts = new HashMap<String, Object>();
        if (!fetchHeaders.isEmpty()) opts.put("headers", fetchHeaders);
        String html = HikerHttp.fetch(pageUrl, opts);
        if (html == null || html.isEmpty()) return null;
        String media = extractSniffMedia(html, pageUrl);
        if (media != null) {
            Map<String, String> outHeaders = new LinkedHashMap<String, String>();
            if (headers != null) outHeaders.putAll(headers);
            return new SniffResult(media, outHeaders);
        }
        if (depth >= SNIFF_MAX_DEPTH) return null;
        for (String next : extractSniffNextPages(html, pageUrl)) {
            SniffResult r = sniffVideoRecursive(next, headers, depth + 1, visited);
            if (r != null) return r;
        }
        return null;
    }

    // ---------- 规则执行辅助 ----------

    private void runPreRule(String url, String type) {
        try {
            String pre = model.getPreRule();
            if (pre == null || pre.trim().isEmpty()) return;
            HikerRuleParser.runPreRule(ruleJson, url, type, paramsJson());
        } catch (Exception ignored) {
        }
    }

    private List<HikerItem> runListRule(String ruleStr, String url, String type, int page, String keyword,
                                        String className, String classUrl, String paramsJson) {
        String rule = ruleStr == null ? "" : ruleStr.trim();
        if (rule.isEmpty()) return new ArrayList<HikerItem>();
        if (rule.startsWith("js:")) {
            return runJsRule(rule.substring(3), url, type, page, keyword, className, classUrl, paramsJson);
        }
        String html = fetchPageHtml(url);
        if ("search".equals(type)) {
            return HikerRuleParser.parseSearch(rule, html, url, ruleJson, page, keyword, paramsJson);
        }
        return HikerRuleParser.parseList(rule, html, url, ruleJson, type, page, keyword,
            className, classUrl, paramsJson, model.getColType(), false);
    }

    /** 列表/分类/详情规则脚本默认预算：大型内置库规则解释执行可能超过 10s，低于宿主 22s 调用超时 */
    private static final int DEFAULT_RULE_JS_TIMEOUT_MS =
        Integer.getInteger("hiker.ruleTimeoutMs", 20000).intValue();

    private List<HikerItem> runJsRule(String js, String url, String type, int page, String keyword,
                                      String className, String classUrl, String paramsJson) {
        return runJsRule(js, url, type, page, keyword, className, classUrl, paramsJson, "");
    }

    private List<HikerItem> runJsRule(String js, String url, String type, int page, String keyword,
                                      String className, String classUrl, String paramsJson, String input) {
        return runJsRule(js, url, type, page, keyword, className, classUrl, paramsJson, input, 0);
    }

    private List<HikerItem> runJsRule(String js, String url, String type, int page, String keyword,
                                      String className, String classUrl, String paramsJson, String input, int timeoutMs) {
        String html = fetchPageHtml(url);
        HikerRuntime rt = HikerRuleParser.runtime(ruleJson, url, type, String.valueOf(page), keyword,
            className, classUrl, paramsJson, null);
        rt.setTimeoutMs(timeoutMs > 0 ? timeoutMs : DEFAULT_RULE_JS_TIMEOUT_MS);
        rt.setRuleLookup(lookup);
        rt.setResCode(html);
        if (input != null && !input.isEmpty()) rt.setInput(input);
        HikerSession session = rt.runScript(js);
        if (Boolean.getBoolean("hiker.debugLog")) {
            for (String line : session.getLogs()) System.err.println("[hiker] " + line);
        }
        if (session.hasError()) throw new IllegalStateException(session.getError());
        List<Map<String, Object>> raw = new ArrayList<Map<String, Object>>();
        List<Map<String, Object>> pre = HikerSession.normalizeItems(session.getPreResult(), "search".equals(type));
        if (pre != null) raw.addAll(pre);
        raw.addAll("search".equals(type) ? session.getSearchResults() : session.getHomeResults());
        List<HikerItem> out = new ArrayList<HikerItem>();
        for (Map<String, Object> m : raw) out.add(HikerItem.fromMap(m));
        return out;
    }

    private List<HikerItem> runDetailRule(String rule, String url, String paramsJson) {
        if (rule == null || rule.trim().isEmpty()) return new ArrayList<HikerItem>();
        String r = rule.trim();
        if (r.startsWith("js:")) {
            return runJsRule(r.substring(3), url, "home", 1, "", "", "", paramsJson);
        }
        String html = fetchPageHtml(url);
        return HikerRuleParser.parseDetail(r, html, url, ruleJson, paramsJson, model.getDetailColType());
    }

    private List<HikerItem> runPageRule(String pageUrl, String fallbackUrl, String paramsJson) {
        return runPageRule(pageUrl, fallbackUrl, paramsJson, 1);
    }

    private List<HikerItem> runPageRule(String pageUrl, String fallbackUrl, String paramsJson, int page) {
        return runPageRule(pageUrl, fallbackUrl, paramsJson, page, 0);
    }

    private List<HikerItem> runPageRule(String pageUrl, String fallbackUrl, String paramsJson, int page, int timeoutMs) {
        HikerRuleParser.PageResult pr = HikerRuleParser.parsePage(ruleJson, pageUrl, lookup);
        String url = pr.decodedUrl == null || pr.decodedUrl.isEmpty() ? pr.url : pr.decodedUrl;
        if (url == null || url.isEmpty()) url = fallbackUrl;
        String rule = pr.rule == null ? "" : pr.rule.trim();
        if (rule.startsWith("js:")) {
            return runJsRule(rule.substring(3), url, "home", page, "", "", "", paramsJson, pr.input, timeoutMs);
        }
        if (rule.isEmpty()) return new ArrayList<HikerItem>();
        String html = fetchPageHtml(url);
        return HikerRuleParser.parseDetail(rule, html, url, ruleJson, paramsJson,
            pr.colType.isEmpty() ? model.getDetailColType() : pr.colType);
    }

    private static String fetchPageHtml(String url) {
        if (url == null || url.trim().isEmpty()) return "";
        String u = url.trim();
        String c = HikerProtocol.classify(u);
        if (!HikerProtocol.HTTP.equals(c) && !HikerProtocol.FILES.equals(c) && !HikerProtocol.ASSETS.equals(c)) {
            return "";
        }
        try {
            String html = HikerHttp.fetch(u, null);
            return html == null ? "" : html;
        } catch (Exception e) {
            return "";
        }
    }

    // ---------- TVBox JSON 映射 ----------

    private String[][] classEntries() {
        String[] names = splitClasses(getString("class_name"));
        String[] urls = splitClasses(getString("class_url"));
        int n = Math.max(names.length, urls.length);
        String[][] out = new String[n][2];
        for (int i = 0; i < n; i++) {
            out[i][0] = i < names.length ? names[i] : (i < urls.length ? urls[i] : String.valueOf(i + 1));
            out[i][1] = i < urls.length ? urls[i] : out[i][0];
        }
        return out;
    }

    private static String[] splitClasses(String raw) {
        if (raw == null || raw.trim().isEmpty()) return new String[0];
        String[] parts = raw.split("&", -1);
        List<String> out = new ArrayList<String>();
        for (String p : parts) {
            String t = p.trim();
            if (!t.isEmpty()) out.add(t);
        }
        return out.toArray(new String[0]);
    }

    /** 直播规则不做内容类型过滤（央视/卫视/购物等均为直播频道分类） */
    private boolean isLiveRuleModel() {
        if (model == null) return false;
        if ("live".equalsIgnoreCase(model.getType())) return true;
        String j = ruleJson.toLowerCase(Locale.ROOT);
        if (j.contains("livesource") || j.contains("get_channel.php") || j.contains("kdsvod://")) return true;
        String cls = getString("class_name") + getString("class_url");
        return cls.contains("央视") && cls.contains("卫视");
    }

    private boolean shouldHideNonVideoCategories() {
        return hideNonVideo && !isLiveRuleModel();
    }

    /** 规则标题自身就是非音视频内容且无音视频语义时，隐藏其全部分类（例如「XX听书」不隐藏） */
    private boolean isNonVideoRuleByTitle() {
        if (model == null) return false;
        String title = getName();
        if (title == null || title.isEmpty() || "HikerRule".equals(title)) return false;
        String t = title.toLowerCase(Locale.ROOT);
        return NON_VIDEO_RULE_TITLE.matcher(t).find() && !POSITIVE_VIDEO_CATEGORY.matcher(t).find();
    }

    private static boolean isNonVideoCategory(String name, String id) {
        String n = name == null ? "" : name.trim();
        String u = id == null ? "" : id.trim().toLowerCase(Locale.ROOT);
        // 明确音视频/直播语义优先保留（如「小说改编剧」「音乐MV」「听书」）
        if (POSITIVE_VIDEO_CATEGORY.matcher(n).find()) return false;
        if (NON_VIDEO_CATEGORY_NAME.matcher(n).find()) return true;
        return NON_VIDEO_CATEGORY_ID.matcher(u).find();
    }

    /** 在分类解析阶段剔除小说/图片/听书等非视频类；不修改规则自身，仅影响 TVBox 分类输出 */
    private String[][] filterVideoClasses(String[][] classes) {
        if (classes == null || classes.length == 0 || !shouldHideNonVideoCategories()) return classes;
        boolean ruleNonVideo = isNonVideoRuleByTitle();
        List<String[]> out = new ArrayList<String[]>();
        for (String[] c : classes) {
            if (c == null || c.length < 2) continue;
            if (ruleNonVideo) continue;
            if (isNonVideoCategory(c[0], c[1])) continue;
            out.add(c);
        }
        return out.toArray(new String[out.size()][2]);
    }

    /** 同步剔除筛选选项中与分类同语义的非视频项，并丢弃已隐藏分类的 filters */
    @SuppressWarnings("unchecked")
    private Map<String, Object> filterNonVideoFilterOptions(Map<String, Object> filters, String[][] classes) {
        if (filters == null || filters.isEmpty()) return new LinkedHashMap<String, Object>();
        if (!shouldHideNonVideoCategories()) return filters;
        Set<String> validIds = new HashSet<String>();
        for (String[] c : classes) validIds.add(c[1]);
        boolean ruleNonVideo = isNonVideoRuleByTitle();
        Map<String, Object> out = new LinkedHashMap<String, Object>();
        for (Map.Entry<String, Object> e : filters.entrySet()) {
            if (!validIds.contains(e.getKey())) continue;
            Object v = e.getValue();
            if (!(v instanceof List)) {
                out.put(e.getKey(), v);
                continue;
            }
            List<Object> groups = new ArrayList<Object>();
            for (Object g : (List<Object>) v) {
                if (!(g instanceof Map)) continue;
                Map<String, Object> gm = (Map<String, Object>) g;
                Object rawVals = gm.get("value");
                if (rawVals instanceof List) {
                    List<Object> kept = new ArrayList<Object>();
                    for (Object opt : (List<Object>) rawVals) {
                        if (!(opt instanceof Map)) continue;
                        String n = String.valueOf(((Map<?, ?>) opt).get("n"));
                        String ov = String.valueOf(((Map<?, ?>) opt).get("v"));
                        if (!ruleNonVideo && !isNonVideoCategory(n, ov)) kept.add(opt);
                    }
                    Map<String, Object> copy = new LinkedHashMap<String, Object>(gm);
                    copy.put("value", kept);
                    groups.add(copy);
                } else {
                    groups.add(g);
                }
            }
            out.put(e.getKey(), groups);
        }
        return out;
    }

    private static List<Map<String, Object>> classList(String[][] classes) {
        List<Map<String, Object>> out = new ArrayList<Map<String, Object>>();
        for (String[] c : classes) {
            Map<String, Object> m = new LinkedHashMap<String, Object>();
            m.put("type_id", c[1]);
            m.put("type_name", c[0]);
            out.add(m);
        }
        return out;
    }

    private List<Map<String, Object>> toVodList(List<HikerItem> items) {
        List<Map<String, Object>> out = new ArrayList<Map<String, Object>>();
        if (items == null) return out;
        for (HikerItem it : items) {
            if (it == null) continue;
            String id = it.url == null ? "" : it.url.trim();
            if (id.isEmpty()) continue;
            // 仅剔除无图且标题为搜索/清理/历史等纯功能控件，保留带业务标题的分类切换按钮；
            // 配置页、确认协议、纯刷新提示等控件即使带图标也不应作为内容条目进入详情
            boolean noPic = it.pic == null || it.pic.isEmpty() || "*".equals(it.pic);
            String cleanTitle = cleanNavTitle(it.title);
            String cleanId = HikerUrl.clearTag(id);
            if ((noPic || isControlAction(id) || cleanId.startsWith("hiker://page/"))
                && isMeaninglessNavTitle(cleanTitle)) continue;
            // 纯协议/提示确认动作（如「以下数据源于网络，请支持官方！」）不承载播放内容
            if (noPic && isControlAction(id)
                && actionOf(id, "@lazyRule=").contains("toast://")) continue;
            // 规则配置页入口、搜索输入框不是内容条目，避免作为首页首个 vod_id 进入详情
            if (cleanId.startsWith("hiker://page/Config?") || id.startsWith("input://")) continue;
            String listId = encodePageExtraId(id, it);
            Map<String, Object> m = new LinkedHashMap<String, Object>();
            m.put("vod_id", listId);
            m.put("vod_name", cleanSingleLineTitle(it.title));
            String pic = HikerHandbook.resolveImageUrl(it.pic, ruleJson, model == null ? "" : model.getUrl());
            m.put("vod_pic", "*".equals(pic) ? "" : pic);
            m.put("vod_remarks", it.desc == null ? "" : it.desc);
            // 保留海阔显示样式与 extra 语义（extra.longClick / pageTitle / inheritTitle / newWindow / cls 等）
            m.put("hiker_col_type", it.colType == null ? "" : it.colType);
            if (it.extra != null) m.put("hiker_extra", it.extra);
            out.add(m);
        }
        return out;
    }

    /** 把海阔详情页的多组件列表映射为单条 TVBox detail VOD（含线路与集数） */
    private Map<String, Object> toDetailVod(List<HikerItem> items, String baseId, String rawId) {
        return toDetailVod(items, baseId, rawId, null);
    }

    private Map<String, Object> toDetailVod(List<HikerItem> items, String baseId, String rawId, DetailLines detailLines) {
        String urlTitle = "";
        String urlPic = "";
        try {
            Map<String, String> q = HikerApi.parseParams(HikerUrl.clearTag(rawId));
            if (q != null) {
                urlTitle = urlDecode(firstNonEmpty(q.get("title"), q.get("name")));
                urlPic = urlDecode(firstNonEmpty(q.get("pic"), q.get("cover")));
            }
        } catch (Exception ignored) {
        }
        String name = urlTitle;
        String pic = urlPic;
        String content = "";
        String remarks = "";
        for (HikerItem it : items) {
            if (it == null) continue;
            String ct = lower(it.colType);
            Map<String, Object> extra = HikerSession.asExtraMap(it.extra);
            if (extra != null && extra.get("nativeView") != null) {
                Map<String, Object> nv = HikerSession.asExtraMap(extra.get("nativeView"));
                if (nv != null) {
                    Map<String, Object> nvItem = HikerSession.asExtraMap(nv.get("item"));
                    if (nvItem != null) {
                        String kind = lower(String.valueOf(nv.get("kind")));
                        if (kind.contains("header") || kind.contains("detail")) {
                            if (name.isEmpty()) name = strOf(nvItem.get("title"));
                            if (pic.isEmpty()) pic = firstNonEmpty(strOf(nvItem.get("cover")),
                                strOf(nvItem.get("coverUrl")), strOf(nvItem.get("pic")));
                            if (remarks.isEmpty()) remarks = firstNonEmpty(strOf(nvItem.get("meta")),
                                strOf(nvItem.get("subTitle")));
                        } else if (kind.contains("intro") || kind.contains("desc")) {
                            if (content.isEmpty()) content = strOf(nvItem.get("text"));
                        }
                    }
                }
            }
            // rich_text 常被规则用于展示真实片名（URL 为 hiker://empty），不能当纯 UI 控件忽略
            if (name.isEmpty() && (ct.startsWith("movie_") || ct.equals("rich_text"))
                && !it.title.trim().isEmpty()) {
                String candidate = cleanSingleLineTitle(it.title);
                if (!isStatusLikeTitle(candidate)) {
                    name = candidate;
                    pic = "*".equals(it.pic) ? "" : it.pic;
                    remarks = it.desc;
                    content = it.content.isEmpty() ? it.desc : it.content;
                }
            }
        }
        if (name.isEmpty()) {
            for (HikerItem it : items) {
                if (it == null || it.title == null || it.title.trim().isEmpty()) continue;
                String ct = lower(it.colType);
                if (isUiControlItem(ct, it.title, it.url)) continue;
                String candidate = cleanSingleLineTitle(it.title);
                // 工具型规则详情页常把 "Size: 2.16 GB" 等状态行排在结果前面，
                // 不能拿状态行当详情标题；优先取首个可播结果的文件名。
                if (isStatusLikeTitle(candidate)) continue;
                name = candidate;
                pic = "*".equals(it.pic) ? "" : it.pic;
                remarks = it.desc;
                content = it.content.isEmpty() ? it.desc : it.content;
                break;
            }
        }
        if (name.isEmpty()) {
            List<HikerItem> plays = selectDetailPlayItems(items, baseId);
            for (HikerItem it : plays) {
                String candidate = cleanSingleLineTitle(it.title);
                if (candidate.isEmpty() || isStatusLikeTitle(candidate)) continue;
                name = candidate;
                pic = "*".equals(it.pic) ? "" : it.pic;
                remarks = it.desc;
                content = it.content.isEmpty() ? it.desc : it.content;
                break;
            }
        }
        if (name.isEmpty() && model != null) name = getName();

        StringBuilder playFrom = new StringBuilder();
        StringBuilder playUrl = new StringBuilder();
        // 线路重放可能识别到切换按钮但未产出有效选集；此时回退用当前页 items，避免 vod_play_url 为空
        boolean useLines = false;
        if (detailLines != null && detailLines.names.size() >= 2) {
            for (int i = 0; i < detailLines.names.size(); i++) {
                if (!selectDetailPlayItems(detailLines.itemsList.get(i), baseId).isEmpty()) {
                    useLines = true;
                    break;
                }
            }
        }
        if (useLines) {
            for (int i = 0; i < detailLines.names.size(); i++) {
                List<HikerItem> chosen = selectDetailPlayItems(detailLines.itemsList.get(i), baseId);
                if (chosen.isEmpty()) continue;
                String flag = detailLines.names.get(i).replace("$", " ").replace("#", " ").replace("$$$", " ").trim();
                if (flag.isEmpty()) flag = "线路" + (i + 1);
                StringBuilder groupUrl = new StringBuilder();
                int count = 0;
                for (HikerItem it : chosen) {
                    String u = it.url == null ? "" : HikerUrl.clearTag(it.url.trim());
                    if (u.isEmpty()) continue;
                    String title = cleanSingleLineTitle(it.title).replace("$", " ").replace("#", " ").trim();
                    if (title.isEmpty()) title = "第" + (count + 1) + "集";
                    if (groupUrl.length() > 0) groupUrl.append('#');
                    groupUrl.append(title).append('$').append(u.replace("#", "%23"));
                    count++;
                }
                if (count == 0) continue;
                if (playFrom.length() > 0) playFrom.append("$$$");
                playFrom.append(flag);
                if (playUrl.length() > 0) playUrl.append("$$$");
                playUrl.append(groupUrl);
            }
        } else {
            List<HikerItem> chosen = selectDetailPlayItems(items, baseId);
            // 小程序式目录页（如 hiker://page/audio → hiker://page/aplay）把章节写进 extra.url，
            // 常规选集识别为空或其数量少于目录项时，把子页目录项提升为标准选集。
            if (chosen.size() < 2) {
                List<HikerItem> navEps = pageNavEpisodeItems(items);
                if (navEps.size() > chosen.size()) chosen = navEps;
            }
            int count = 0;
            for (HikerItem it : chosen) {
                String u = it.url == null ? "" : HikerUrl.clearTag(it.url.trim());
                if (u.isEmpty()) continue;
                String title = cleanSingleLineTitle(it.title).replace("$", " ").replace("#", " ").trim();
                if (title.isEmpty()) title = "第" + (count + 1) + "集";
                // 裸 # 是 TVBox vod_play_url 的分集分隔符；选集动作内的 # 统一编码，playerContent 按需还原
                String safeU = u.replace("#", "%23");
                if (count > 0) playUrl.append('#');
                playUrl.append(title).append('$').append(safeU);
                count++;
            }
            // 无选集但详情 id 本身可播时提供单集，避免 TVBox 详情页空播放
            if (count == 0 && isPlayable(baseId)) {
                playUrl.append("播放$").append(rawId);
                count = 1;
            }
            if (count > 0) playFrom.append("默认");
        }

        Map<String, Object> vod = new LinkedHashMap<String, Object>();
        vod.put("vod_id", rawId);
        vod.put("vod_name", name);
        vod.put("vod_pic", HikerHandbook.resolveImageUrl(pic, ruleJson, model == null ? "" : model.getUrl()));
        vod.put("vod_content", content);
        vod.put("vod_remarks", remarks);
        vod.put("vod_play_from", playFrom.toString());
        vod.put("vod_play_url", playUrl.toString());
        return vod;
    }

    /** 从详情组件中挑出选集条目：排除 UI 控件并优先取同一 extra.cls 下数量最多的一组 */
    private List<HikerItem> selectDetailPlayItems(List<HikerItem> items, String baseId) {
        List<HikerItem> playCandidates = new ArrayList<HikerItem>();
        if (items == null) return playCandidates;
        for (HikerItem it : items) {
            if (it == null) continue;
            String ct = lower(it.colType);
            String u = it.url == null ? "" : it.url.trim();
            if (u.isEmpty() || "hiker://empty".equals(HikerUrl.clearTag(u))) continue;
            // 纯说明文本行（如 "BTSOW · 17 on this page"）即使带网页链接也不是选集
            if ((ct.startsWith("text_") || ct.equals("rich_text") || ct.startsWith("blank"))
                && (u.startsWith("http://") || u.startsWith("https://"))
                && !u.contains("@rule=") && !u.contains("@lazyRule=")
                && !isDirectPlayPayload(u)) continue;
            if (isUiControlItem(ct, it.title, u)) continue;
            if (ct.contains("vertical_pic_blur") || ct.contains("detail_header")
                || ct.equals("avatar") || ct.startsWith("line")
                || u.equals(baseId) || u.startsWith(baseId + "#")) continue;
            if (u.contains("@lazyRule=") || u.contains("@rule=")
                || HikerUrl.isVideoOrMusic(u) || isCopyableLink(u)
                || u.trim().startsWith("{")
                || HikerProtocol.HTTP.equals(HikerProtocol.classify(u))) {
                playCandidates.add(it);
            }
        }
        Map<String, List<HikerItem>> byCls = new LinkedHashMap<String, List<HikerItem>>();
        for (HikerItem it : playCandidates) {
            String cls = HikerSession.itemCls(it.toMap());
            if (cls.isEmpty()) continue;
            List<HikerItem> g = byCls.get(cls);
            if (g == null) {
                g = new ArrayList<HikerItem>();
                byCls.put(cls, g);
            }
            g.add(it);
        }
        List<HikerItem> chosen = null;
        int best = 1;
        for (List<HikerItem> g : byCls.values()) {
            if (g.size() >= best) {
                chosen = g;
                best = g.size();
            }
        }
        if (chosen == null) chosen = playCandidates;
        return chosen;
    }

    /**
     * 小程序式子页目录选集提取：某些规则（如红果听书）把章节列表渲染成 UI 项，
     * 真实章节动作写在 extra.url（hiker://page/<playPage>?...），按目标子页路径分组，
     * 取数量最多的一组提升为 TVBox 标准选集；至少 2 集才认定，避免误把单个按钮当选集。
     */
    private List<HikerItem> pageNavEpisodeItems(List<HikerItem> items) {
        List<HikerItem> out = new ArrayList<HikerItem>();
        if (items == null) return out;
        Map<String, List<HikerItem>> groups = new LinkedHashMap<String, List<HikerItem>>();
        for (HikerItem it : items) {
            if (it == null || it.extra == null) continue;
            Map<String, Object> extra = HikerSession.asExtraMap(it.extra);
            if (extra == null) continue;
            String eu = strOf(extra.get("url")).trim();
            if (!eu.startsWith("hiker://page/")) continue;
            String ct = lower(it.colType);
            // 封面/详情头卡（movie_* 或带图）不是章节行，排除以免与第 1 集重复
            if (ct.startsWith("movie_") || (it.pic != null && !it.pic.isEmpty() && !"*".equals(it.pic))) continue;
            if (ct.equals("flex_button") || ct.equals("scroll_button") || ct.startsWith("line")
                || ct.startsWith("icon_") || ct.startsWith("blank")) continue;
            if (isUiControlItem(ct, it.title, eu)) continue;
            int q = eu.indexOf('?');
            String path = q >= 0 ? eu.substring(0, q) : eu;
            if (path.length() <= "hiker://page/".length()) continue;
            List<HikerItem> g = groups.get(path);
            if (g == null) {
                g = new ArrayList<HikerItem>();
                groups.put(path, g);
            }
            g.add(it);
        }
        List<HikerItem> best = null;
        for (List<HikerItem> g : groups.values()) {
            if (best == null || g.size() > best.size()) best = g;
        }
        if (best == null || best.size() < 2) return out;
        for (HikerItem it : best) {
            Map<String, Object> extra = HikerSession.asExtraMap(it.extra);
            HikerItem ep = new HikerItem();
            ep.title = cleanSingleLineTitle(it.title);
            ep.url = strOf(extra.get("url")).trim();
            ep.colType = it.colType;
            ep.pic = it.pic;
            ep.desc = it.desc;
            out.add(ep);
        }
        return out;
    }

    private static final class DetailLines {
        final List<String> names = new ArrayList<String>();
        final List<List<HikerItem>> itemsList = new ArrayList<List<HikerItem>>();
    }

    private static final class DetailLineOpt {
        String label = "";
        String key = "";
        String value = "";
        boolean current = false;
    }

    private static boolean isLineSwitchKey(String key) {
        if (key == null || key.isEmpty()) return false;
        String k = key.toLowerCase(Locale.ROOT);
        if (k.contains("sort") || k.contains("order") || k.contains("filter") || k.contains("page")
            || k.contains("type") || k.contains("cate") || k.contains("class") || k.contains("area")
            || k.contains("year") || k.contains("lang") || k.contains("size")) return false;
        return k.contains("line") || k.contains("route") || k.contains("luxian")
            || k.contains("线路") || k.contains("線路")
            || k.contains("index") || k.contains("idx");
    }

    /** 识别详情页连续按钮行中由 putMyVar 驱动的线路切换组（当前选中项常为无动作的 hiker://empty 按钮） */
    private static List<DetailLineOpt> findDetailLineOptions(List<HikerItem> items) {
        if (items == null) return new ArrayList<DetailLineOpt>();
        int i = 0;
        while (i < items.size()) {
            if (items.get(i) == null || !isSwitchButtonCol(items.get(i).colType)) { i++; continue; }
            int j = i;
            while (j < items.size() && items.get(j) != null && isSwitchButtonCol(items.get(j).colType)) j++;
            if (j - i >= 2) {
                Map<String, Integer> counts = new LinkedHashMap<String, Integer>();
                Map<String, String[]> parsed = new LinkedHashMap<String, String[]>();
                for (int k = i; k < j; k++) {
                    HikerItem it = items.get(k);
                    String u = it.url == null ? "" : it.url.trim();
                    String act = firstNonEmpty(actionOf(u, "@lazyRule="), actionOf(u, "@rule="));
                    String[] pa = (isControlAction(u) && !act.isEmpty()) ? parseUiButtonAction(act) : null;
                    parsed.put(String.valueOf(k), pa);
                    if (pa != null && isLineSwitchKey(pa[0])) {
                        Integer c = counts.get(pa[0]);
                        counts.put(pa[0], c == null ? 1 : c + 1);
                    }
                }
                String bestKey = "";
                int bestCount = 0;
                for (Map.Entry<String, Integer> e : counts.entrySet()) {
                    if (e.getValue() > bestCount) { bestKey = e.getKey(); bestCount = e.getValue(); }
                }
                if (!bestKey.isEmpty()) {
                    List<DetailLineOpt> opts = new ArrayList<DetailLineOpt>();
                    Set<String> seenLabels = new HashSet<String>();
                    boolean currentTaken = false;
                    for (int k = i; k < j; k++) {
                        String[] pa = parsed.get(String.valueOf(k));
                        DetailLineOpt opt = new DetailLineOpt();
                        opt.label = cleanSingleLineTitle(items.get(k).title == null ? "" : items.get(k).title)
                            .replaceFirst("^[“\"'●•·✓✔√\\s]+", "")
                            .replace("$", " ").replace("#", " ").trim();
                        if (opt.label.isEmpty() || seenLabels.contains(opt.label)) continue;
                        opt.key = bestKey;
                        if (pa != null && bestKey.equals(pa[0])) {
                            opt.value = pa[1];
                        } else {
                            if (currentTaken) continue;
                            currentTaken = true;
                            opt.value = "__current__";
                            opt.current = true;
                        }
                        seenLabels.add(opt.label);
                        opts.add(opt);
                    }
                    Set<String> vals = new HashSet<String>();
                    for (DetailLineOpt o : opts) vals.add(o.value);
                    if (opts.size() >= 2 && vals.size() >= 2) return opts;
                }
            }
            i = j;
        }
        return new ArrayList<DetailLineOpt>();
    }

    private static boolean isSwitchButtonCol(String colType) {
        String ct = lower(colType);
        return ct.equals("scroll_button") || ct.equals("flex_button");
    }

    private List<HikerItem> rerunDetailItems(int mode, String code, String runUrl, String base,
                                             String paramsJson, String input) {
        String u = runUrl == null || runUrl.trim().isEmpty() ? base : runUrl;
        if (mode == 1) return runJsRule(code, u, "home", 1, "", "", "", paramsJson, input);
        if (mode == 2) return runJsRule(code, u, "home", 1, "", "", "", paramsJson);
        if (mode == 3) return runPageRule(code, base, paramsJson);
        if (mode == 4) return runDetailRule(code, u, paramsJson);
        return new ArrayList<HikerItem>();
    }

    /**
     * 小程序式详情页常只渲染当前线路，切线按钮通过 putMyVar(线路键, 值) + refreshPage 重绘。
     * 这里在进程变量快照隔离下重放其它线路选项并重新执行详情渲染，映射为 TVBox 多播放源分组；
     * 各集播放地址自身携带 lazyRule 参数，播放时不依赖当前线路变量。
     */
    private static final long DETAIL_LINES_BUDGET_MS = 8000L;
    private static final long DETAIL_LINES_CACHE_TTL_MS = 60000L;
    private static final Map<String, Object[]> DETAIL_LINES_CACHE = Collections.synchronizedMap(
        new LinkedHashMap<String, Object[]>(8, 0.75f, true) {
            @Override
            protected boolean removeEldestEntry(Map.Entry<String, Object[]> eldest) {
                return size() > 8;
            }
        });

    private DetailLines expandDetailLines(List<HikerItem> currentItems, String base, String paramsJson,
                                          int mode, String code, String runUrl, String input, String rawId) {
        List<DetailLineOpt> opts = findDetailLineOptions(currentItems);
        if (opts.size() < 2) return null;
        if (opts.size() > 8) opts = opts.subList(0, 8);
        // 缓存键必须包含原始详情入口：小程序式规则常把多个影片的 base 写成同一个 hiker://empty#page=fypage，
        // 仅按 base+paramsJson 会串台，把上一部影片的线路剧集套给下一部。
        String cacheKey = ruleTitleNamespace() + "|" + base + "|" + paramsJson + "|" + input
            + "|" + rawId + "|" + code;
        Object[] cached = DETAIL_LINES_CACHE.get(cacheKey);
        if (cached != null && System.currentTimeMillis() - (Long) cached[0] < DETAIL_LINES_CACHE_TTL_MS
            && !((DetailLines) cached[1]).names.isEmpty()
            && ((DetailLines) cached[1]).itemsList.get(0).size() == currentItems.size()) {
            return (DetailLines) cached[1];
        }
        DetailLines out = new DetailLines();
        Map<String, String> savedVars = HikerSession.snapshotProcessVars();
        String ns = ruleTitleNamespace() + "@";
        long t0 = System.currentTimeMillis();
        HikerHttp.beginWindowCache();
        try {
            for (DetailLineOpt opt : opts) {
                if (opt.current) {
                    out.names.add(opt.label);
                    out.itemsList.add(currentItems);
                } else {
                    // 硬性时间预算：慢网/慢机下宁可少展开几条线路，也绝不拖垮详情页 22s 宿主超时
                    if (System.currentTimeMillis() - t0 > DETAIL_LINES_BUDGET_MS) break;
                    HikerSession.restoreProcessVars(savedVars);
                    HikerSession.putProcessVar(ns + opt.key, opt.value);
                    long replayStart = System.currentTimeMillis();
                    boolean slowReplay = false;
                    try {
                        List<HikerItem> rendered = rerunDetailItems(mode, code, runUrl, base, paramsJson, input);
                        slowReplay = System.currentTimeMillis() - replayStart > 2500L;
                        if (selectDetailPlayItems(rendered, base).isEmpty()) { if (slowReplay) break; continue; }
                        out.names.add(opt.label);
                        out.itemsList.add(rendered);
                    } catch (Exception ignored) {
                    }
                    // 单条线路重放就很慢的规则（重放需重新握手/boot）只多展开一条，避免相乘超时
                    if (slowReplay) break;
                }
            }
        } finally {
            HikerHttp.endWindowCache();
            HikerSession.restoreProcessVars(savedVars);
        }
        DetailLines result = out.names.size() >= 2 ? out : null;
        if (result != null) {
            DETAIL_LINES_CACHE.put(cacheKey, new Object[]{System.currentTimeMillis(), result});
        }
        return result;
    }

    /** 与 HikerApi.ruleTitle 保持一致的过程变量命名空间：优先 displayName，其次 title */
    private String ruleTitleNamespace() {
        try {
            com.google.gson.JsonObject o = GSON.fromJson(ruleJson, com.google.gson.JsonObject.class);
            if (o != null) {
                if (o.has("displayName") && !o.get("displayName").isJsonNull()
                    && !o.get("displayName").getAsString().isEmpty()) return o.get("displayName").getAsString();
                if (o.has("title") && !o.get("title").isJsonNull()) return o.get("title").getAsString();
            }
        } catch (Exception ignored) {
        }
        return getName() == null ? "" : getName();
    }

    // ---------- helpers ----------

    private String getString(String key) {
        return model == null ? "" : model.getString(key, "");
    }

    /** lazyRule 直接产出可播载荷（直链 / JSON urls / video:// 等）时，无需再走详情页 */
    private static boolean isPlayableResolvedPayload(String s) {
        if (s == null || s.isEmpty()) return false;
        if (s.startsWith("toast://") || s.startsWith("rule://") || s.startsWith("hiker://")) return false;
        if (isDirectPlayPayload(s)) return true;
        if (s.startsWith("{") && (s.contains("\"urls\"") || s.contains("\"url\""))) return true;
        HikerHttp.UrlSpec spec = HikerHttp.parseUrl(s);
        return HikerProtocol.HTTP.equals(HikerProtocol.classify(spec.url))
            && HikerUrl.isVideoOrMusic(spec.url);
    }

    private static String paramsOfUrl(String url) {
        Map<String, String> p = HikerApi.parseParams(url);
        return p.isEmpty() ? "" : GSON.toJson(p);
    }

    /** 统一语义判定：按标题与 @lazyRule/@rule 动作语义区分 UI 控件/描述行与真实播放项，不依赖规则专属 col_type 枚举 */
    /** 直播/多线路规则常把真实播放直链命名为「线路1」「线路2」，按标题判定控件前先放行真实播放载荷 */
    private static boolean isDirectPlayPayload(String u) {
        if (u == null || u.isEmpty()) return false;
        String s = HikerUrl.clearTag(u.trim());
        if (s.startsWith("{") && s.contains("\"urls\"")) return true;
        if (s.startsWith("video://") || s.startsWith("kdsvod://") || s.startsWith("htmlplay://")) return true;
        if (isCopyableLink(s)) return true;
        return HikerUrl.isVideoOrMusic(s);
    }

    /** 工具型规则产出的可复制链接/口令（copy:// 与常见下载协议），不是 UI 控件也不是媒体直链 */
    private static boolean isCopyableLink(String u) {
        if (u == null) return false;
        String s = u.trim().toLowerCase(Locale.ROOT);
        return s.startsWith("copy://") || s.startsWith("magnet:")
            || s.startsWith("thunder:") || s.startsWith("ed2k:");
    }

    private static boolean isUiControlItem(String ct, String title, String url) {
        String u = url == null ? "" : url.trim();
        if (isDirectPlayPayload(u)) return false;
        // 横向滚动按钮/弹性按钮（如 275听书的 1-50、51-100 区间切换按钮、线路切换按钮）通常是 UI 控件；
        // 但部分小程序式规则把可播选集也渲染为 flex_button/scroll_button（如 action 含 playOf/$.require），
        // 因此先按动作语义判断，仅纯状态切换/刷新动作才一律视为控件。
        String buttonCt = lower(ct);
        boolean isButtonCt = buttonCt.equals("scroll_button") || buttonCt.equals("flex_button");
        String t = cleanNavTitle(title).replaceAll("\\s+", "");
        // 1) 描述/入口/控件文字（繁简兼容），不承载播放链接
        if (t.matches(".*(收藏|搜索|歷史|历史|播放记录|播放記錄|观看记录|下载|下載|设置|設置|诊断|診斷"
            + "|清除缓存|清理缓存|清空缓存|清除数据|清理数据|清空数据|清除记录|清理记录|清空记录|缓存管理"
            + "|简介|簡介|剧情|劇情|声明|聲明|免责|免責|猜你喜欢|猜你喜歡|热播榜|熱播榜"
            + "|正序|倒序|切换|切換|更多|选集|選集|播放源|分享|展开|展開|收起|返回|刷新|排序|线路|線路).*")) {
            return true;
        }
        // 2) 按动作语义判定：取链型动作一律视为播放候选；纯状态刷新/提示动作视为控件
        String action = firstNonEmpty(actionOf(u, "@lazyRule="), actionOf(u, "@rule="));
        if (!action.isEmpty()) {
            if (isFetchAction(action)) return false;
            if (isButtonCt) return true;
            return isControlAction(u) && !HikerUrl.isVideoOrMusic(u);
        }
        if (isButtonCt) return true;
        if (HikerUrl.isVideoOrMusic(u)) return false;
        String c = lower(ct);
        if (c.startsWith("blank") || c.startsWith("line") || c.equals("rich_text")
            || c.startsWith("icon_") || c.equals("pic_1_full") || c.equals("x5_webview_single")) return true;
        return u.contains("yzFavToggle") || u.contains("deleteItemByCls")
            || u.contains("addItemBefore(footerId") || u.contains("updateItem({extra:");
    }

    /** 动作是否包含取链/请求信号（跨规则通用，用于区分播放项与状态控件） */
    private static boolean isFetchAction(String action) {
        return action.contains("api(") || action.contains("request(") || action.contains("$.require(")
            || action.contains("fetch(") || action.contains("episode") || action.contains("playUrl")
            || action.contains("playOf") || action.contains("m3u8") || action.contains("_epMark")
            || action.contains("getResCode") || action.contains("return \"http") || action.contains("return 'http")
            || action.contains("play_last") || action.contains("hgPlay") || action.contains("hgStream")
            || action.contains("resolvePlay") || action.contains("doPlay");
    }

    /** 动作是否仅为状态切换/页面刷新/弹提示，不产出播放内容 */
    private static boolean isControlAction(String u) {
        String action = firstNonEmpty(actionOf(u, "@lazyRule="), actionOf(u, "@rule="));
        if (action.isEmpty() || isFetchAction(action)) return false;
        // 播放解析脚本常含大段逻辑与兜底错误提示（如 toast://...）；仅短小的纯 UI 动作才算控件
        // 区间分页按钮常把长书名 URL 编码进参数，action 总长会超 500，但含 refreshPage+empty 返回仍是纯控件
        if (action.length() > 500
            && !(action.contains("refreshPage(") && action.contains("hiker://empty"))) return false;
        return action.contains("refreshPage(") || action.contains("toast://")
            || action.contains("putMyVar(") || action.contains("putVar(")
            || action.contains("setItem(") || action.contains("txToggleFav") || action.contains("yzFavToggle");
    }

    /** 提取 @lazyRule= / @rule= 之后的动作代码，供统一语义判定使用 */
    private static String actionOf(String url, String marker) {
        int i = url == null ? -1 : url.indexOf(marker);
        return i < 0 ? "" : url.substring(i + marker.length()).trim();
    }

    private static String strOf(Object o) {
        return o == null ? "" : String.valueOf(o).trim();
    }

    private static String firstLine(String s) {
        if (s == null) return "";
        String[] lines = s.split("\\r?\\n", -1);
        for (String line : lines) {
            if (!line.trim().isEmpty()) return line.trim();
        }
        return "";
    }

    private static boolean isPlayable(String url) {
        if (url == null || url.isEmpty()) return false;
        String c = HikerProtocol.classify(url);
        return HikerProtocol.HTTP.equals(c) && HikerUrl.isVideoOrMusic(url);
    }

    private static String urlEncode(String s) {
        try {
            return URLEncoder.encode(s, "UTF-8").replace("+", "%20");
        } catch (Exception e) {
            return s;
        }
    }

    private static int parseInt(String s, int def) {
        if (s == null) return def;
        try {
            int v = Integer.parseInt(s.trim());
            return v > 0 ? v : def;
        } catch (Exception e) {
            return def;
        }
    }

    /** 从 classEntries() 的行式 [name,url] 中按 type_id（url 或名称/序号）定位分类下标 */
    private static int findClassIndex(String[][] classes, String tid) {
        if (classes == null || tid == null) return -1;
        String t = tid.trim();
        if (t.isEmpty()) return -1;
        for (int i = 0; i < classes.length; i++) {
            if (classes[i] != null && classes[i].length > 1 && t.equals(classes[i][1])) return i;
        }
        for (int i = 0; i < classes.length; i++) {
            if (classes[i] != null && t.equals(classes[i][0])) return i;
        }
        if (t.matches("\\d+")) {
            int numeric = parseInt(t, -1);
            if (numeric >= 0 && numeric < classes.length) return numeric;
        }
        return -1;
    }

    /**
     * 点击 hiker://page/... 列表项进入详情时，海阔语义会把条目 extra（如 url/pageTitle/pic）透传给子页。
     * TVBox 只传 vod_id，故把 extra.url 等编入子页 query（parsePage 已优先取 url= 作为子页 MY_URL）。
     */
    private static String encodePageExtraId(String id, HikerItem it) {
        if (id == null) return id;
        if (id.startsWith("hiker://empty")) return appendEmptyExtraParams(id, it);
        if (!id.startsWith("hiker://page/")) return id;
        Map<String, Object> extra = it == null ? null : HikerSession.asExtraMap(it.extra);
        if (extra == null) return id;
        String extraUrl = strOf(extra.get("url"));
        String searchTerms = strOf(extra.get("searchTerms"));
        String hideSetting = strOf(extra.get("hideSetting"));
        if (extraUrl.isEmpty() && searchTerms.isEmpty() && hideSetting.isEmpty()) return id;
        String head = id, tag = "";
        int hash = id.indexOf('#');
        if (hash >= 0) { head = id.substring(0, hash); tag = id.substring(hash); }
        if (head.contains("url=") || head.contains("url？") || head.contains("url＆")) return id;
        StringBuilder sb = new StringBuilder(head);
        // 标签里可能藏着真正的 query（如 hiker://page/sou#noHistory#?p=fypage），先并入 head 的 query，
        // 避免 clearTag 后出现两个 ? 把后续参数粘到上一个值上
        if (!tag.isEmpty()) {
            int qm = tag.indexOf('?');
            if (qm >= 0) {
                String tagQuery = tag.substring(qm + 1).trim();
                tag = tag.substring(0, qm);
                if (!tagQuery.isEmpty()) {
                    sb.append(sb.indexOf("?") >= 0 ? "&" : "?").append(tagQuery);
                }
            }
        }
        if (!extraUrl.isEmpty()) {
            sb.append(sb.indexOf("?") >= 0 ? "&" : "?").append("url=").append(encodeQueryValue(extraUrl));
        }
        String title = strOf(extra.get("pageTitle"));
        if (title.isEmpty() && it != null) title = strOf(it.title);
        if (!title.isEmpty()) sb.append("&title=").append(encodeQueryValue(title));
        // 工具型聚合搜索入口（如磁力君.简）：extra.searchTerms / hideSetting 需要透传给子页
        if (!searchTerms.isEmpty()) sb.append("&searchTerms=").append(encodeQueryValue(searchTerms));
        if (!hideSetting.isEmpty()) sb.append("&hideSetting=").append(encodeQueryValue(hideSetting));
        if (it != null && it.pic != null && !it.pic.trim().isEmpty() && !"*".equals(it.pic.trim())) {
            String pic = it.pic.trim();
            int at = pic.indexOf('@');
            if (at > 0) pic = pic.substring(0, at);
            if (!pic.isEmpty()) sb.append("&pic=").append(encodeQueryValue(pic));
        }
        if (!tag.isEmpty()) sb.append(tag);
        return sb.toString();
    }

    /**
     * hiker://empty... 列表项的 extra 是海阔打开详情页时的 MY_PARAMS（如 extra.vid）。
     * TVBox 只回传 vod_id，这里把标量 extra 并入 URL query，详情脚本即可从 MY_PARAMS/getParam 读取。
     */
    private static String appendEmptyExtraParams(String id, HikerItem it) {
        Map<String, Object> extra = it == null ? null : HikerSession.asExtraMap(it.extra);
        if (extra == null || extra.isEmpty()) return id;
        String head = id, tag = "";
        int hash = id.indexOf('#');
        if (hash >= 0) { head = id.substring(0, hash); tag = id.substring(hash); }
        int q = head.indexOf('?');
        String existQuery = q >= 0 ? head.substring(q + 1) : "";
        StringBuilder sb = new StringBuilder(head);
        boolean changed = false;
        for (Map.Entry<String, Object> e : extra.entrySet()) {
            String k = e.getKey();
            if (k == null || k.isEmpty()) continue;
            if (k.equals("lineVisible") || k.equals("background") || k.equals("nativeView")) continue;
            Object v = e.getValue();
            if (v == null || v instanceof Map || v instanceof List || v.getClass().isArray()) continue;
            String sv = scalarText(v);
            if (sv.isEmpty()) continue;
            if (existQuery.matches("(^|.*&)" + java.util.regex.Pattern.quote(k) + "=.*")) continue;
            sb.append(sb.indexOf("?") >= 0 ? "&" : "?").append(k).append("=").append(encodeQueryValue(sv));
            changed = true;
        }
        if (!changed) return id;
        if (!tag.isEmpty()) sb.append(tag);
        return sb.toString();
    }

    /** 标量 extra 转文本：JSON 数值经 GSON 解析成 Double，整数不能带出 ".0"（规则按正整数校验 vid） */
    private static String scalarText(Object v) {
        if (v == null) return "";
        if (v instanceof Double || v instanceof Float || v instanceof java.math.BigDecimal) {
            double d = ((Number) v).doubleValue();
            if (d == Math.rint(d) && !Double.isInfinite(d) && Math.abs(d) < 9.0e15) {
                return String.valueOf((long) d);
            }
            return String.valueOf(d);
        }
        return String.valueOf(v);
    }

    /** 子页 query 值转义：避免 ? & ; , # + 空格 破坏 hiker 链接解析，parsePage 取 url= 时还原 */
    private static String encodeQueryValue(String v) {
        if (v == null) return "";
        return v.replace("%", "%25").replace("+", "%2B").replace(" ", "%20")
            .replace("#", "%23").replace("?", "？？").replace("&", "＆＆")
            .replace(";", "；；").replace(",", "，，");
    }

    private static int indexOfColumn(String[] arr, String value) {
        if (arr == null || value == null) return -1;
        for (int i = 0; i < arr.length; i++) {
            if (value.equals(arr[i])) return i;
        }
        return -1;
    }

    private static String firstNonEmpty(String... vals) {
        for (String v : vals) {
            if (v != null && !v.trim().isEmpty()) return v.trim();
        }
        return "";
    }

    private static String lower(String s) {
        return s == null ? "" : s.toLowerCase(Locale.ROOT);
    }

    private static String emptyHome() {
        return "{\"class\":[],\"filters\":{},\"list\":[]}";
    }

    private static String emptyList(int page) {
        return "{\"page\":" + page + ",\"pagecount\":0,\"limit\":20,\"total\":0,\"list\":[]}";
    }

    private String listJson(List<HikerItem> items, int page) {
        Map<String, Object> out = new LinkedHashMap<String, Object>();
        List<Map<String, Object>> list = toVodList(items);
        out.put("page", page);
        out.put("pagecount", list.isEmpty() ? 0 : 9999);
        out.put("limit", 20);
        out.put("total", list.size());
        out.put("list", list);
        return GSON.toJson(out);
    }

    private static String emptyDetail() {
        return "{\"list\":[]}";
    }

    private static String errorPlay(String msg) {
        String text = msg == null ? "播放解析失败" : msg;
        if (text.length() > 300) text = text.substring(0, 300);
        Map<String, Object> out = new LinkedHashMap<String, Object>();
        // 必须带 ok:false：JvmSpider.call 据此把真实解析错误抛给上层，
        // 否则 playerContent 会把空 url 回退成原始 @lazyRule 交给播放器当本地文件打开。
        out.put("ok", false);
        out.put("parse", 0);
        out.put("url", "");
        out.put("error", text);
        return GSON.toJson(out);
    }
}

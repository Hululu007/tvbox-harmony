package hiker;

import hiker.model.HikerRuleModel;
import org.jsoup.Jsoup;
import org.jsoup.nodes.Document;
import org.jsoup.nodes.Element;
import org.jsoup.select.Elements;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/**
 * C6: Hiker 规则流程解析（HomeParser / SearchParser / PageParser / LazyRuleParser 的纯 JVM 移植）。
 *
 * 支持：
 * - `find_rule` / `searchFind` / `detail_find_rule` 选择器语法（`列表;标题;图片;描述;链接`）
 *   与 `js:` 全 JS 规则（走 HikerRuntime + 结果 API）
 * - `==>` 详情规则、`fyIndex` 替换、`*` 继承、`@rule` / `@lazyRule` 解析
 * - `hiker://page/<path>` 子页面规则（兼容 pages 为 JSON 字符串）
 * - `preRule` 预处理与 `last_chapter_rule` 最新章节
 */
public final class HikerRuleParser {
    private HikerRuleParser() {}

    /** 跨规则引用（hiker://page/...?rule=规则名）时按标题查找规则 JSON */
    public interface RuleLookup {
        String findRuleJsonByTitle(String title);
    }

    // ---------- runtime helpers ----------

    /** 规则脚本默认预算：与 HikerRule.DEFAULT_RULE_JS_TIMEOUT_MS 对齐（低于宿主调用超时） */
    private static final int RULE_JS_TIMEOUT_MS =
        Integer.getInteger("hiker.ruleTimeoutMs", 20000).intValue();

    public static HikerRuntime runtime(String ruleJson, String url, String type, String page, String keyword,
                                       String className, String classUrl, String paramsJson, String input) {
        HikerRuntime rt = new HikerRuntime()
            .setRuleJson(ruleJson)
            .setTimeoutMs(RULE_JS_TIMEOUT_MS)
            .setUrl(url == null ? "" : url)
            .setType(type == null ? "" : type)
            .setPage(page == null ? "" : page)
            .setKeyword(keyword == null ? "" : keyword)
            .setClassName(className == null ? "" : className)
            .setClassUrl(classUrl == null ? "" : classUrl);
        if (paramsJson != null && !paramsJson.trim().isEmpty()) rt.setParamsJson(paramsJson);
        if (input != null) rt.setInput(input);
        return rt;
    }

    private static String ruleParams(String ruleJson) {
        try {
            return new HikerRuleModel(ruleJson).getString("params", "");
        } catch (Exception e) {
            return "";
        }
    }

    private static String ruleTitle(String ruleJson) {
        try {
            HikerRuleModel m = new HikerRuleModel(ruleJson);
            String dn = m.getString("displayName", "");
            return dn.isEmpty() ? m.getTitle() : dn;
        } catch (Exception e) {
            return "";
        }
    }

    private static HikerSelector.JsEval selectorJsEval(final String ruleJson, final String pageUrl, final String paramsJson) {
        return new HikerSelector.JsEval() {
            @Override
            public String eval(String js, String input) {
                HikerRuntime rt = new HikerRuntime()
                    .setRuleJson(ruleJson)
                    .setTimeoutMs(RULE_JS_TIMEOUT_MS)
                    .setUrl(pageUrl == null ? "" : pageUrl)
                    .setType("eval")
                    .setInput(input == null ? "" : input);
                if (paramsJson != null && !paramsJson.trim().isEmpty()) rt.setParamsJson(paramsJson);
                return rt.evalJs(js);
            }
        };
    }

    // ---------- home / category / detail list ----------

    public static List<HikerItem> parseList(String ruleStr, String html, String pageUrl, String ruleJson,
                                            String type, int page, String keyword, String className,
                                            String classUrl, String paramsJson, String defaultColType,
                                            boolean sixthColType) {
        List<HikerItem> out = new ArrayList<HikerItem>();
        if (ruleStr == null || ruleStr.trim().isEmpty()) return out;
        String rule = ruleStr.trim();
        String colType = defaultColType == null || defaultColType.isEmpty() ? "movie_3" : defaultColType;
        if (rule.startsWith("js:")) {
            String script = rule.substring(3);
            HikerRuntime rt = runtime(ruleJson, pageUrl, type, String.valueOf(page), keyword, className, classUrl,
                paramsJson, html);
            HikerSession session = rt.runScript(script);
            if (session.hasError()) throw new IllegalStateException(session.getError());
            List<Map<String, Object>> raw = "search".equals(type)
                ? session.getSearchResults() : session.getHomeResults();
            for (Map<String, Object> m : raw) {
                HikerItem it = HikerItem.fromMap(m);
                if (it.colType == null || it.colType.isEmpty() || "movie_3".equals(it.colType)) {
                    if (defaultColType != null && !defaultColType.isEmpty()) it.colType = defaultColType;
                }
                out.add(it);
            }
            return out;
        }

        String[] parts = rule.split("==>", -1);
        String listRule = parts[0];
        String moreRule = parts.length > 1 ? join(parts, 1, "==>") : "";
        String[] ss = listRule.split(";", -1);
        if (ss.length < 2) throw new IllegalArgumentException("find_rule 格式错误: " + listRule);

        String urlRule;
        if (ss.length == 6 || (sixthColType && ss.length > 5)) {
            // 手册《二级列表规则》：列表;标题;图片;描述;链接;显示样式
            // 首页、二级与深层嵌套均可带第 6 段显示样式；省略或 * 时继承上一级
            String ct = ss[5] == null ? "" : ss[5].trim();
            if (!ct.isEmpty() && !"*".equals(ct)) colType = ct;
            urlRule = ss[4];
        } else if (ss.length > 4) {
            urlRule = join(ss, 4, "&&");
        } else {
            urlRule = "";
        }

        HikerSelector.JsEval jsEval = selectorJsEval(ruleJson, pageUrl, paramsJson);
        Document doc = Jsoup.parse(html == null ? "" : html);
        Elements elements = selectListElements(doc, ss[0]);

        int fyIndex = 0;
        for (Element el : elements) {
            try {
                HikerItem item = new HikerItem();
                item.colType = colType;
                item.title = HikerSelector.getTextByRule(el, ss[1], jsEval);
                if (ss.length > 2) {
                    String picRule = ss[2].trim();
                    item.pic = "*".equals(picRule) ? "*" : HikerSelector.getUrlByRule(pageUrl, el, ss[2], jsEval);
                }
                if (ss.length > 3) {
                    item.desc = HikerSelector.getTextByRule(el, ss[3], jsEval);
                }
                item.descMore = item.desc;
                if (!urlRule.trim().isEmpty()) {
                    item.url = HikerSelector.getUrlByRule(pageUrl, el, urlRule, jsEval);
                    if (!moreRule.isEmpty()) {
                        item.url = item.url + "@rule=" + moreRule.replace("fyIndex", String.valueOf(fyIndex));
                    }
                }
                out.add(item);
            } catch (Exception ignored) {
                // 单个条目解析失败不影响整页（与海阔一致）
            }
            fyIndex++;
        }
        return out;
    }

    /** 详情页解析（@rule= 或 detail_find_rule），规则格式与列表一致，可带第 6 段 col_type */
    public static List<HikerItem> parseDetail(String ruleStr, String html, String pageUrl, String ruleJson,
                                              String paramsJson, String detailColType) {
        return parseList(ruleStr, html, pageUrl, ruleJson, "home", 1, "", "", "", paramsJson,
            detailColType, true);
    }

    private static Elements selectListElements(Document doc, String listChain) {
        String[] ss2 = listChain.split("&&", -1);
        if (ss2.length == 1) {
            return HikerSelector.selectElements(doc, ss2[0]);
        }
        Element element = HikerSelector.getTrueElement(ss2[0], doc);
        for (int i = 1; i < ss2.length - 1; i++) {
            element = HikerSelector.getTrueElement(ss2[i], element);
        }
        return HikerSelector.selectElements(element, ss2[ss2.length - 1]);
    }

    // ---------- search ----------

    public static List<HikerItem> parseSearch(String findRule, String html, String pageUrl, String ruleJson,
                                              int page, String keyword, String paramsJson) {
        List<HikerItem> out = new ArrayList<HikerItem>();
        if (findRule == null || findRule.trim().isEmpty()) {
            throw new IllegalArgumentException("搜索解析规则不能为空");
        }
        String rule = findRule.trim();
        String title = ruleTitle(ruleJson);
        if (rule.startsWith("js:")) {
            String script = rule.substring(3);
            HikerRuntime rt = runtime(ruleJson, pageUrl, "search", String.valueOf(page), keyword, "", "", paramsJson, html);
            HikerSession session = rt.runScript(script);
            if (session.hasError()) throw new IllegalStateException(session.getError());
            for (Map<String, Object> m : session.getSearchResults()) {
                HikerItem it = HikerItem.fromMap(m);
                it.colType = "video";
                if (it.desc.isEmpty()) it.desc = title;
                out.add(it);
            }
            return out;
        }

        String[] parts = rule.split("==>", -1);
        String listRule = parts[0];
        String moreRule = parts.length > 1 ? join(parts, 1, "==>").trim() : "";
        String[] ss = listRule.split(";", -1);
        if (ss.length < 3) throw new IllegalArgumentException("searchFind 格式错误: " + listRule);
        HikerSelector.JsEval jsEval = selectorJsEval(ruleJson, pageUrl, paramsJson);
        Document doc = Jsoup.parse(html == null ? "" : html);
        Elements elements = selectListElements(doc, ss[0]);
        for (Element el : elements) {
            try {
                HikerItem item = new HikerItem();
                item.colType = "video";
                item.title = HikerSelector.getTextByRule(el, ss[1], jsEval);
                item.url = HikerSelector.getUrlByRule(pageUrl, el, ss[2], jsEval);
                // 手册《搜索规则的二级列表规则》：搜索规则可写 ==>二级规则，写 * 时继承首页二级规则
                if (!moreRule.isEmpty() && !item.url.isEmpty()) {
                    item.url = item.url + "@rule=" + moreRule;
                }
                item.desc = title;
                if (ss.length > 3 && !ss[3].trim().isEmpty() && !"*".equals(ss[3].trim())) {
                    item.descMore = HikerSelector.getTextByRule(el, ss[3], jsEval);
                }
                if (ss.length > 4 && !ss[4].trim().isEmpty() && !"*".equals(ss[4].trim())) {
                    item.content = HikerSelector.getTextByRule(el, ss[4], jsEval);
                }
                if (ss.length > 5 && !ss[5].trim().isEmpty() && !"*".equals(ss[5].trim())) {
                    item.pic = HikerSelector.getUrlByRule(pageUrl, el, ss[5], jsEval);
                }
                out.add(item);
            } catch (Exception ignored) {
            }
        }
        return out;
    }

    // ---------- lazy rule ----------

    /**
     * 解析 `url@lazyRule=<rule>`：`js:` / `.js:` 走 JS，其余抓取 url 后按选择器取链接。
     */
    public static String resolveLazyRule(String lazyRule, String realUrl, String ruleJson, String paramsJson) {
        if (lazyRule == null) return "";
        String rule = lazyRule.trim();
        if (rule.startsWith(".js:")) rule = rule.substring(4);
        else if (rule.startsWith("js:")) rule = rule.substring(3);
        else {
            // 手册约定：@lazyRule 的选择器规则里 && 写作中文 ＆＆＆＆，; 写作中文 ；；
            rule = rule.replace("＆＆＆＆", "&&").replace("＆＆", "&&")
                .replace("；；", ";").replace("；", ";");
            rule = HikerUrl.clearTag(rule);
            // 手册 §5：支持「选择器.js:JS代码」混合形式，如 iframe&&src.js:setError(input)
            int jsIdx = rule.indexOf(".js:");
            String selector = jsIdx > 0 ? rule.substring(0, jsIdx) : rule;
            String jsTail = jsIdx > 0 ? rule.substring(jsIdx + 4) : "";
            String html = HikerHttp.fetch(realUrl, null);
            if (html == null || html.isEmpty()) return "";
            Document doc = Jsoup.parse(html);
            String[] chain = selector.split("&&", -1);
            Element el = chain.length == 1 ? doc : HikerSelector.getTrueElement(chain[0], doc);
            for (int i = 1; i < chain.length - 1; i++) {
                el = HikerSelector.getTrueElement(chain[i], el);
            }
            String picked = HikerSelector.getUrl(el, chain[chain.length - 1], realUrl,
                selectorJsEval(ruleJson, realUrl, paramsJson));
            if (jsIdx <= 0) return picked;
            HikerRuntime rt = new HikerRuntime()
                .setRuleJson(ruleJson)
                .setTimeoutMs(RULE_JS_TIMEOUT_MS)
                .setUrl(realUrl == null ? "" : realUrl)
                .setType("eval")
                .setInput(picked == null ? "" : picked);
            if (paramsJson != null && !paramsJson.trim().isEmpty()) rt.setParamsJson(paramsJson);
            return rt.evalJs(jsTail);
        }
        HikerRuntime rt = new HikerRuntime()
            .setRuleJson(ruleJson)
            .setTimeoutMs(RULE_JS_TIMEOUT_MS)
            .setUrl(realUrl == null ? "" : realUrl)
            .setType("eval")
            .setInput(realUrl == null ? "" : realUrl);
        if (paramsJson != null && !paramsJson.trim().isEmpty()) rt.setParamsJson(paramsJson);
        return rt.evalJs(HikerHttp.decodeConflict(rule));
    }

    // ---------- page rule ----------

    public static final class PageResult {
        public String rule = "";
        public String url = "";
        public String colType = "";
        public String paramsJson = "";
        public String preRule = "";
        public String lastChapterRule = "";
        public String title = "";
        /** 子页地址的 percent-decode 形式（供规则运行时 MY_URL 使用；url 保持原始 query 值不变） */
        public String decodedUrl = "";
        /** C9: 页面路径/名称与原始页面 JSON（request("hiker://page/xxx") 返回） */
        public String path = "";
        public String name = "";
        public String rawJson = "";
        /** 手册 §09：danmu# / intent#js# 子页面注入的 input（片名或外部 js 文件路径） */
        public String input = "";
    }

    /** 解析 hiker://page/<path>?rule=...&url=... */
    public static PageResult parsePage(String ruleJson, String pageUrl, RuleLookup lookup) {
        if (pageUrl == null || !pageUrl.startsWith("hiker://page/")) {
            throw new IllegalArgumentException("不是子页面链接: " + pageUrl);
        }
        String parentJson = ruleJson;
        Map<String, String> params = HikerApi.parseParams(pageUrl);
        String ruleParam = params.get("rule");
        if (ruleParam != null && !ruleParam.isEmpty() && lookup != null) {
            String found = lookup.findRuleJsonByTitle(ruleParam);
            if (found != null && !found.isEmpty()) parentJson = found;
        }
        HikerRuleModel model = new HikerRuleModel(parentJson);
        String first = pageUrl.split(";", -1)[0];
        int q = first.indexOf('?');
        String path = (q >= 0 ? first.substring(0, q) : first);
        path = path.substring("hiker://page/".length());
        path = HikerUrl.clearTag(path);
        HikerRuleModel.HikerPage page = model.findPage(path);
        if (page == null) page = model.findSpecialPage(path);
        if (page == null) throw new IllegalStateException("找不到“" + path + "”这个页面");
        PageResult res = new PageResult();
        res.rule = page.rule;
        res.colType = page.type;
        res.url = params.containsKey("url") ? params.get("url") : pageUrl;
        res.decodedUrl = params.containsKey("url") ? decodeQueryValue(params.get("url")) : pageUrl;
        res.preRule = model.getPreRule();
        res.lastChapterRule = model.getLastChapterRule();
        res.title = model.getTitle();
        res.paramsJson = model.getString("params", "");
        res.path = page.path;
        res.name = page.name;
        res.rawJson = page.obj == null ? "" : page.obj.toString();
        res.input = params.containsKey("input") ? params.get("input") : "";
        return res;
    }

    /** 还原 encodePageExtraId 的 query 值转义（percent-decode） */
    private static String decodeQueryValue(String s) {
        if (s == null || s.isEmpty() || s.indexOf('%') < 0) return s;
        try {
            return java.net.URLDecoder.decode(s, "UTF-8");
        } catch (Exception e) {
            return s;
        }
    }

    // ---------- preRule / lastChapter ----------

    /** 执行 preRule（无需 js: 前缀），用于提前获取 cookie/变量 */
    public static HikerSession runPreRule(String ruleJson, String url, String type, String paramsJson) {
        String pre = "";
        try {
            pre = new HikerRuleModel(ruleJson).getPreRule();
        } catch (Exception ignored) {
        }
        HikerRuntime rt = runtime(ruleJson, url, type == null ? "preHome" : type, "1", "", "", "", paramsJson, null);
        if (pre == null || pre.trim().isEmpty()) return new HikerSession();
        return rt.runScript(pre);
    }

    public static String parseLastChapter(String ruleStr, String html, String pageUrl, String ruleJson,
                                          String paramsJson) {
        if (ruleStr == null || ruleStr.trim().isEmpty()) return "";
        String rule = ruleStr.trim();
        if (rule.startsWith("js:")) {
            HikerRuntime rt = runtime(ruleJson, pageUrl, "lastChapter", "1", "", "", "", paramsJson, html);
            HikerSession s = rt.runScript(rule.substring(3));
            if (s.hasError()) return "";
            String str = s.getStrResult();
            return str == null ? "" : str;
        }
        Document doc = Jsoup.parse(html == null ? "" : html);
        try {
            return HikerSelector.getTextByRule(doc, rule, selectorJsEval(ruleJson, pageUrl, paramsJson));
        } catch (Exception e) {
            return "";
        }
    }

    private static String join(String[] parts, int from, String sep) {
        StringBuilder sb = new StringBuilder();
        for (int i = from; i < parts.length; i++) {
            if (i > from) sb.append(sep);
            sb.append(parts[i]);
        }
        return sb.toString();
    }
}

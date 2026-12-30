import com.github.catvod.spider.HikerRule;
import hiker.HikerRuntime;
import hiker.HikerSession;
import hiker.HikerStore;

import java.io.File;
import java.lang.reflect.Method;
import java.nio.file.Files;

/** 真实规则探测暴露问题的离线回归（缓存 API、按钮语义、lazyRule 直播载荷、配置页控件过滤） */
public class HikerCacheFixTest {
    private static final String RULE = "{\"title\":\"缓存修复测试\",\"version\":1,\"type\":\"3\"}";

    public static void main(String[] args) throws Exception {
        File root = Files.createTempDirectory("hiker-cache-fix").toFile();
        HikerStore.setRootDir(root.getAbsolutePath());
        HikerStore.install();
        cacheApiTest();
        buttonSemanticsTest();
        lazyRulePlayPayloadTest();
        configNavFilterTest();
        System.out.println("HikerCacheFixTest: ALL PASS");
    }

    private static HikerSession run(String js) {
        return new HikerRuntime().setRuleJson(RULE).setUrl("https://e.com/list")
            .setType("home").runScript(js);
    }

    private static void cacheApiTest() {
        HikerSession s = run(
            "setItem('__hiker_rc_aaa', '1'); setItem('__hiker_rc_aaa_t', '1'); setItem('__hiker_rc_aaa_u', 'https://a.com');\n"
            + "setItem('__hiker_fc_bbb', '2'); setItem('__hiker_fc_bbb_t', '2'); setItem('__hiker_fc_bbb_u', 'https://b.com');\n"
            + "setItem('keep', '3');\n"
            + "deleteCache('https://a.com');\n"
            + "setStrResult(listItemKeys().sort().join(','));");
        check("deleteCache error", s.getError(), null);
        check("deleteCache(url) 只清目标 URL 缓存", s.getStrResult(),
            "__hiker_fc_bbb,__hiker_fc_bbb_t,__hiker_fc_bbb_u,keep");

        HikerSession s2 = run(
            "setItem('__hiker_rc_ccc', '1'); setItem('__hiker_rc_ccc_t', '1');\n"
            + "setItem('__hiker_fc_ddd', '2'); setItem('__hiker_fc_ddd_t', '2');\n"
            + "setItem('keep', '3');\n"
            + "deleteCache();\n"
            + "setStrResult(listItemKeys().sort().join(','));");
        check("deleteCache() error", s2.getError(), null);
        check("deleteCache() 清理 rc/fc 但保留普通键", s2.getStrResult(), "keep");

        HikerSession s3 = run(
            "saveFile('hiker://files/cachefix.js', 'var z = 7; z;');\n"
            + "setStrResult(String(requireCache('hiker://files/cachefix.js', 1, 'v1', {})));");
        check("requireCache(options) error", s3.getError(), null);
        check("requireCache 读取本地 JS 并执行", s3.getStrResult(), "7");

        HikerSession s4 = run(
            "deleteCache('hiker://files/cachefix.js');\n"
            + "setStrResult(String(requireCache('hiker://files/cachefix.js', 1, 'v1', {})));");
        check("deleteCache 后 requireCache 重读错误", s4.getError(), null);
        check("deleteCache 后 requireCache 重读成功", s4.getStrResult(), "7");
    }

    private static void buttonSemanticsTest() throws Exception {
        Method m = Class.forName("com.github.catvod.spider.HikerRule")
            .getDeclaredMethod("isUiControlItem", String.class, String.class, String.class);
        m.setAccessible(true);
        boolean play = (Boolean) m.invoke(null, "flex_button", "正片",
            "hiker://empty@lazyRule=.js:(function(a,b,c){return $.require('FRH').playOf(a,b,c);})('126866',1,1)");
        boolean ctrl = (Boolean) m.invoke(null, "flex_button", "1-50",
            "#noLoading#@lazyRule=.js:(function(){putMyVar('range','1-50');refreshPage(false);return 'hiker://empty';})()");
        check("flex_button 承载取链动作应放行", play, false);
        check("flex_button 纯状态切换应过滤", ctrl, true);
    }

    private static void lazyRulePlayPayloadTest() {
        String rule = "{\"title\":\"直播载荷测试\",\"version\":1,\"type\":\"3\","
            + "\"find_rule\":\"js:setHomeResult({data:[{title:'直播A',url:'#noLoading#@lazyRule=.js:(\\\"{\\\\\\\"urls\\\\\\\":[\\\\\\\"https://e.com/a.m3u8\\\\\\\"]}\\\")'}]});\"}";
        HikerRule hr = new HikerRule();
        hr.init(null, rule);
        String home = hr.homeContent(true);
        com.google.gson.JsonArray list = com.google.gson.JsonParser.parseString(home).getAsJsonObject().getAsJsonArray("list");
        check("lazyRule 直播样本首页条目", list.size(), 1);
        String id = list.get(0).getAsJsonObject().get("vod_id").getAsString();
        String detail = hr.detailContent(java.util.Collections.singletonList(id));
        check("lazyRule 直播样本详情可播", detail.contains("https://e.com/a.m3u8"), true);
        String play = hr.playerContent("默认", "https://e.com/a.m3u8", null);
        check("lazyRule 直播样本播放解析", play.contains("https://e.com/a.m3u8"), true);
    }

    private static void configNavFilterTest() {
        String rule = "{\"title\":\"配置页过滤测试\",\"version\":1,\"type\":\"3\","
            + "\"find_rule\":\"js:setHomeResult({data:["
            + "{title:'规则 &nbsp ⚙ 规则设置 ⚙',url:'hiker://page/Config?rule=规则&#noRecordHistory#'},"
            + "{title:'',url:'hiker://page/Main.view?rule=本地资源管理'},"
            + "{title:'以下数据源于网络，请支持官方！',url:'#noHistory#@lazyRule=.js:(function(){setItem(\\\"read_policy\\\",\\\"1\\\");refreshPage(false);return \\\"toast://ok\\\";})()'},"
            + "{title:'真实内容',url:'https://e.com/v/1'}"
            + "]});\"}";
        HikerRule hr = new HikerRule();
        hr.init(null, rule);
        String home = hr.homeContent(true);
        com.google.gson.JsonArray list = com.google.gson.JsonParser.parseString(home).getAsJsonObject().getAsJsonArray("list");
        check("配置页/协议/无标题控件过滤后仅剩真实内容", list.size(), 1);
        check("保留真实内容标题", list.get(0).getAsJsonObject().get("vod_name").getAsString(), "真实内容");
    }

    private static void check(String name, Object actual, Object expected) {
        boolean ok = expected == null ? actual == null : expected.equals(actual);
        if (!ok) throw new AssertionError(name + ": expected=" + expected + ", actual=" + actual);
    }
}

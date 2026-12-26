import com.github.catvod.spider.HikerRule;
import com.google.gson.Gson;
import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import hiker.HikerStore;

import java.io.File;
import java.util.Collections;

/**
 * 离线回归：通用工具型规则（磁力搜索等）的「全局搜索 → 状态按钮探测 → 结果 → 复制」链路。
 * 不依赖具体规则名与外网，全部使用合成规则 fixtures。
 */
public class MagnetToolFlowTest {
    private static final Gson G = new Gson();
    private static int passed = 0;

    public static void main(String[] args) throws Exception {
        String root = System.getProperty("java.io.tmpdir") + "/hiker-magnet-tool-test-" + System.currentTimeMillis();
        new File(root, "storage").mkdirs();
        HikerStore.setRootDir(root);
        HikerStore.install();

        // 1) 全局搜索注入 KEY，放行「🔍 + 关键词」入口，仍过滤纯「搜索」控件
        String searchFind = "js:setResult(["
            + "{title:'🔍 ' + KEY, url:'hiker://empty@rule=js:setResult([]);', col_type:'text_1'},"
            + "{title:'搜索', url:'hiker://empty', col_type:'text_1'},"
            + "{title:'🔍', url:'hiker://empty', col_type:'text_1'}"
            + "]);";
        HikerRule r1 = rule("工具搜索", searchFind, "js:setResult([]);");
        JsonObject so = G.fromJson(r1.searchContent("庆余年", false, "1"), JsonObject.class);
        JsonArray list = so.getAsJsonArray("list");
        check(list.size() == 1, "搜索结果仅保留 🔍 + 关键词入口，实际=" + list.size());
        check("🔍 庆余年".equals(list.get(0).getAsJsonObject().get("vod_name").getAsString()),
            "KEY 注入并放行业务搜索入口，实际=" + list.get(0));

        // 2) copy:// 与 magnet: 播放载荷统一转为 copy=true 的复制内容，不交给播放器
        HikerRule r2 = rule("复制载荷", "js:setResult([]);", "js:setResult([]);");
        JsonObject p1 = G.fromJson(r2.playerContent("默认", "copy://magnet:?xt=urn:btih:abcdef", null), JsonObject.class);
        check(p1.has("copy") && p1.get("copy").getAsBoolean(), "copy:// 标记 copy=true");
        check("magnet:?xt=urn:btih:abcdef".equals(p1.get("url").getAsString()),
            "copy:// 归一化为 magnet 载荷");
        check(!p1.has("error"), "copy:// 不返回解析错误");

        JsonObject p2 = G.fromJson(r2.playerContent("默认", "magnet:?xt=urn:btih:123456", null), JsonObject.class);
        check(p2.has("copy") && p2.get("copy").getAsBoolean(), "magnet: 标记 copy=true");
        check("magnet:?xt=urn:btih:123456".equals(p2.get("url").getAsString()), "magnet: 原样保留");

        // 3) 详情页仅有对象实参 IIFE 的 putMyVar 状态按钮组：自动探测首个产出结果的按钮
        String sitesJs = "var sites=[{title:'S1',id:'s1'},{title:'S2',id:'s2'}];"
            + "var d=[];"
            + "for(var i=0;i<sites.length;i++){"
            + "  d.push({title:sites[i].title,col_type:'scroll_button',"
            + "    url:'hiker://empty@lazyRule=.js:(function(item){"
            + "      putMyVar(\\\"TOOL.src\\\", item.id); refreshPage(true); return \\\"hiker://empty\\\";"
            + "    })(' + JSON.stringify(sites[i]) + ')'});"
            + "}"
            + "if(getMyVar('TOOL.src','')==='s2'){"
            + "  d.push({title:'结果1',url:'copy://magnet:?xt=urn:btih:abcdef',col_type:'text_2'});"
            + "}"
            + "setResult(d);";
        String entryUrl = "hiker://empty@rule=js:" + sitesJs;
        String detailFind = "js:setResult([{title:'进入',url:'" + entryUrl + "',col_type:'text_1'}]);";
        HikerRule r3 = rule("工具站点探测", "js:setResult([]);", detailFind);

        // 站点清单快通道：仅抽取 __sites，不做状态探测/重绘，供搜索页秒级展开站点栏
        JsonObject sitesOnly = G.fromJson(r3.detailContent(Collections.singletonList(entryUrl + "#__sitesonly=1")), JsonObject.class);
        check(sitesOnly.getAsJsonArray("list").size() == 0, "站点清单快通道不返回详情条目");
        JsonArray siteOpts = sitesOnly.getAsJsonArray("__sites");
        check(siteOpts != null && siteOpts.size() == 2, "站点清单快通道返回 2 个站点，实际=" + siteOpts);
        check("s1".equals(siteOpts.get(0).getAsJsonObject().get("value").getAsString()),
            "站点清单保持声明顺序，实际=" + siteOpts.get(0));

        JsonObject dobj = G.fromJson(r3.detailContent(Collections.singletonList(entryUrl)), JsonObject.class);
        JsonObject vod = dobj.getAsJsonArray("list").get(0).getAsJsonObject();
        String playUrl = vod.get("vod_play_url").getAsString();
        check(playUrl.contains("copy://magnet:?xt=urn:btih:abcdef"),
            "自动选中可用站点并产出磁力结果，实际=" + playUrl);
        check(playUrl.split("#").length == 1, "站点状态行未混入选集，实际=" + playUrl);

        String epUrl = playUrl.substring(playUrl.indexOf('$') + 1);
        JsonObject p3 = G.fromJson(r3.playerContent("默认", epUrl, null), JsonObject.class);
        check(p3.has("copy") && p3.get("copy").getAsBoolean()
            && "magnet:?xt=urn:btih:abcdef".equals(p3.get("url").getAsString()),
            "结果条目解析为可复制磁力，实际=" + p3);

        // 4) 详情页状态行（如 "Size: 2.16 GB" / "Hash: ..."）不能抢占详情标题，
        //    rich_text 展示的真实文件名优先，其次回退到首个可播结果名
        String statusJs = "var d=[];"
            + "d.push({title:'凡人修仙传合集.1080p', url:'hiker://empty', col_type:'rich_text'});"
            + "d.push({title:'Size: 2.16 GB', url:'hiker://empty', col_type:'text_1'});"
            + "d.push({title:'Hash: cd59b1f9163c7815477c1cc9340389ab0d82c934', url:'hiker://empty', col_type:'text_1'});"
            + "d.push({title:'Copy Magnet', url:'copy://magnet:?xt=urn:btih:abcdef', col_type:'text_2'});"
            + "setResult(d);";
        String statusEntry = "hiker://empty@rule=js:" + statusJs;
        HikerRule r4 = rule("状态行标题兜底", "js:setResult([]);",
            "js:setResult([{title:'进入',url:'" + statusEntry + "',col_type:'text_1'}]);");
        JsonObject s4 = G.fromJson(r4.detailContent(Collections.singletonList(statusEntry)), JsonObject.class);
        JsonObject v4 = s4.getAsJsonArray("list").get(0).getAsJsonObject();
        check("凡人修仙传合集.1080p".equals(v4.get("vod_name").getAsString()),
            "详情标题取首个可播结果名而非 Size 状态行，实际=" + v4.get("vod_name"));

        System.out.println("MagnetToolFlowTest ALL PASS (" + passed + ")");
    }

    private static HikerRule rule(String title, String searchFind, String detailFind) {
        JsonObject o = new JsonObject();
        o.addProperty("title", title);
        o.addProperty("type", "video");
        o.addProperty("url", "hiker://empty##fypage");
        o.addProperty("search_url", "hiker://empty");
        o.addProperty("searchFind", searchFind);
        o.addProperty("find_rule", "js:setResult([]);");
        o.addProperty("detail_find_rule", detailFind);
        HikerRule r = new HikerRule();
        try {
            r.init(null, G.toJson(o));
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
        return r;
    }

    private static void check(boolean ok, String msg) {
        if (!ok) throw new AssertionError("FAIL: " + msg);
        passed++;
    }
}

import com.github.catvod.spider.HikerRule;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.sun.net.httpserver.HttpServer;

import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import java.util.Collections;

/** 嵌套 WebView 嗅探路由的宿主级静态降级 + rule://<base64> 内嵌规则解码离线测试 */
public class HikerNestedSniffTest {
    private static final String RULE = "{\"title\":\"嵌套嗅探测试\",\"version\":1,\"type\":\"3\"}";
    private static String base;

    public static void main(String[] args) throws Exception {
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        base = "http://127.0.0.1:" + server.getAddress().getPort();
        server.createContext("/escaped", ex -> send(ex,
            "<script>var cfg={\"url\":\"https:\\/\\/cdn.example.com\\/v\\/a\\/index.m3u8\"};</script>"));
        server.createContext("/hls", ex -> send(ex,
            "<script>Hls.loadSource('https://media.example.com/live/stream.m3u8?k=1');</script>"));
        server.createContext("/list", ex -> send(ex, "<html>list</html>"));
        server.start();
        try {
            sniffRouteTest();
            nestedRuleTest();
            System.out.println("HikerNestedSniffTest: ALL PASS");
        } finally {
            server.stop(0);
        }
    }

    private static HikerRule spider() {
        HikerRule hr = new HikerRule();
        hr.init(null, RULE);
        return hr;
    }

    private static JsonObject play(String id) {
        return JsonParser.parseString(spider().playerContent("", id, Collections.<String>emptyList()))
            .getAsJsonObject();
    }

    private static void check(boolean cond, String msg) {
        if (!cond) throw new AssertionError(msg);
    }

    private static void sniffRouteTest() {
        JsonObject o1 = play("x5Rule://" + base + "/escaped@js:var input='" + base + "/escaped';");
        check("https://cdn.example.com/v/a/index.m3u8".equals(o1.get("url").getAsString()),
            "x5Rule 静态降级: " + o1);

        JsonObject o2 = play("x5WebView://" + base + "/hlsjavascript:var input=\"" + base + "/hls\";");
        check("https://media.example.com/live/stream.m3u8?k=1".equals(o2.get("url").getAsString()),
            "x5WebView Hls.loadSource 提取: " + o2);

        JsonObject o3 = play("webRule://" + base + "/escaped@js:return '';");
        check("https://cdn.example.com/v/a/index.m3u8".equals(o3.get("url").getAsString()),
            "webRule 静态降级: " + o3);

        JsonObject o4 = play("javascript:var input=\"https://e.com/x\";");
        check(o4.get("url").getAsString().isEmpty() && o4.has("error"),
            "无目标 javascript: 嗅探路由必须报错: " + o4);

        JsonObject o5 = play("x5Rule://" + base + "/list@js:return '';");
        check(o5.get("url").getAsString().isEmpty() && o5.has("error"),
            "页面无媒体直链必须报错而非吐伪地址: " + o5);
    }

    private static void nestedRuleTest() {
        String nested = "{\"title\":\"内嵌规则\",\"version\":1,\"type\":\"3\",\"url\":\"" + base + "/list\","
            + "\"find_rule\":\"js:setHomeResult({data:[{title:'内嵌影片',url:'" + base + "/play.m3u8'}]});\"}";
        String encoded = Base64.getEncoder().encodeToString(nested.getBytes(StandardCharsets.UTF_8));
        JsonObject o = JsonParser.parseString(spider()
            .detailContent(Collections.singletonList("rule://" + encoded))).getAsJsonObject();
        check(o.has("list") && o.getAsJsonArray("list").size() == 1,
            "rule://<base64> 内嵌规则列表: " + o);
        String title = o.getAsJsonArray("list").get(0).getAsJsonObject().get("vod_name").getAsString();
        check("内嵌影片".equals(title), "内嵌规则条目标题: " + title);

        JsonObject bad = JsonParser.parseString(spider()
            .detailContent(Collections.singletonList("rule://@@@not-base64@@@"))).getAsJsonObject();
        check(bad.getAsJsonArray("list").size() == 0, "非法 rule:// 载荷应返回空列表: " + bad);
    }

    private static void send(com.sun.net.httpserver.HttpExchange ex, String html) throws java.io.IOException {
        byte[] b = html.getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().add("Content-Type", "text/html; charset=utf-8");
        ex.sendResponseHeaders(200, b.length);
        ex.getResponseBody().write(b);
        ex.close();
    }
}

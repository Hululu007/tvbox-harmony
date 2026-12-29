import hiker.HikerRuntime;
import hiker.HikerSession;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** 官方 8.83 规格 P1/P2 对齐后的离线验收测试（无外网依赖） */
public class P1P2SpecTest {
    private static final String RULE =
        "{\"title\":\"P1P2规格对齐测试\",\"version\":1,\"type\":\"3\"}";

    public static void main(String[] args) {
        fileModeTest();
        storageSplitTest();
        pluginExportsAndBindingsTest();
        myIndexTest();
        assetsWhitelistTest();
        preLineTest();
        System.out.println("P1P2SpecTest: ALL PASS");
    }

    private static HikerSession run(String js) {
        return new HikerRuntime().setRuleJson(RULE).setUrl("https://e.com/list")
            .setType("home").runScript(js);
    }

    private static void fileModeTest() {
        HikerSession s = run(
            "saveFile('p1p2_enc.dat', 'secret');\n"
            + "var raw = readFile('p1p2_enc.dat', 0);\n"
            + "saveFile('p1p2_plain.dat', 'plain', 0);\n"
            + "saveFile('hiker://files/p1p2/pub.txt', 'hello', 1);\n"
            + "setStrResult(["
            + "raw.indexOf('secret') < 0,"
            + "readFile('p1p2_enc.dat') === 'secret',"
            + "readFile('p1p2_enc.dat', 1) === 'secret',"
            + "readFile('p1p2_plain.dat', 0) === 'plain',"
            + "readFile('hiker://files/p1p2/pub.txt', 0) === 'hello',"
            + "getItem('i--', '').length > 0"
            + "].join('|'));");
        check("fileMode error", s.getError(), null);
        check("fileMode AES/plaintext", s.getStrResult(), "true|true|true|true|true|true");
    }

    private static void storageSplitTest() {
        HikerSession s = run(
            "setStrResult(["
            + "Object.keys(storage0).length,"
            + "typeof storage0.hasVar,"
            + "typeof storage0.clearVar,"
            + "Object.keys(globalMap0).length,"
            + "typeof globalMap0.hasVar,"
            + "typeof globalMap0.clearVar,"
            + "typeof globalMap0.hasMyVar,"
            + "typeof globalMap0.clearMyVar,"
            + "typeof _globalMap.containsKey,"
            + "typeof _globalMap.get,"
            + "typeof _globalMap.put,"
            + "typeof _globalMap.remove"
            + "].join('|'));");
        check("storage split error", s.getError(), null);
        check("storage0 8 / globalMap0 8",
            s.getStrResult(), "8|undefined|undefined|8|function|function|function|function|function|function|function|function");

        HikerSession s2 = run(
            "_globalMap.put('p1p2_raw', 123); globalMap0.putVar('p1p2_shared', {a:7});"
            + "globalMap0.putMyVar('p1p2_my', 'v'); globalMap0.putVar('p1p2_undef', undefined);"
            + "setStrResult([_globalMap.get('p1p2_raw'), _globalMap.containsKey('p1p2_raw')].join('|'));");
        check("globalMap write error", s2.getError(), null);
        check("globalMap direct", s2.getStrResult(), "123|true");

        HikerSession s3 = run(
            "setStrResult(["
            + "JSON.stringify(globalMap0.getVar('p1p2_shared')),"
            + "globalMap0.hasVar('p1p2_shared'),"
            + "globalMap0.getMyVar('p1p2_my'),"
            + "globalMap0.hasMyVar('p1p2_my'),"
            + "globalMap0.hasVar('p1p2_undef'),"
            + "_globalMap.containsKey('P1P2规格对齐测试@p1p2_my')"
            + "].join('|'));");
        check("globalMap cross-run error", s3.getError(), null);
        check("globalMap process-shared", s3.getStrResult(), "{\"a\":7}|true|v|true|false|true");
    }

    private static void pluginExportsAndBindingsTest() {
        HikerSession s = run(
            "initConfig({a:1}); initConfig({b:2});\n"
            + "$.extend({p1p2Ext: 42});\n"
            + "setStrResult(["
            + "typeof console.log, typeof console.info, typeof console.warn,"
            + "typeof console.error, typeof console.debug, typeof console.clear,"
            + "config.a === 1 && config.b === 2,"
            + "config0 === config,"
            + "isFromHistoryPage() === false,"
            + "typeof cacheCode, typeof cacheCode0,"
            + "typeof getEpubContent, typeof getEpubContent0,"
            + "$.p1p2Ext,"
            + "getMyVar('$:extend', '').indexOf('p1p2Ext') >= 0,"
            + "addListener.toString().indexOf('$.toString') >= 0,"
            + "confirm.toString().indexOf('$.toString') >= 0,"
            + "requirejs.toString().indexOf('fetchCache') >= 0,"
            + "require.toString().indexOf('requirejs') >= 0,"
            + "typeof window0.btoa, typeof window0.atob,"
            + "typeof http.fetch, typeof http.post, typeof http.request,"
            + "typeof findReachableIP, typeof clearM3u8Ad, typeof isPageReversed"
            + "].join('|'));");
        check("plugin exports error", s.getError(), null);
        List<String> exp = new ArrayList<String>(Arrays.asList(
            "function", "function", "function", "function", "function", "function",
            "true", "true", "true", "function", "function", "function", "function",
            "42", "true", "true", "true", "true", "true",
            "function", "function", "function", "function", "function",
            "function", "function", "function"));
        check("plugin exports count", s.getStrResult().split("\\|").length, exp.size());
        for (int i = 0; i < exp.size(); i++) {
            check("plugin exports[" + i + "]", s.getStrResult().split("\\|")[i], exp.get(i));
        }

        HikerSession s2 = run(
            "addListener('p1p2_event', function() {});"
            + "confirm({confirm: function() { return 1; }, cancel: function() { return 0; }});"
            + "var m = require('p1p2_no_such_module');"
            + "setStrResult(typeof m + '|' + (typeof m === 'object'));");
        check("binding rewrites runtime error", s2.getError(), null);
        check("binding rewrites runtime", s2.getStrResult(), "object|true");
    }

    private static void myIndexTest() {
        HikerSession s = run(
            "showSelectOptions({title:'选', options:['甲','乙'], js:\"setStrResult('idx=' + MY_INDEX + '|in=' + input);\"});"
            + "__hikerRunSelectCallback(2, '乙');");
        check("MY_INDEX error", s.getError(), null);
        check("MY_INDEX callback", s.getStrResult(), "idx=2|in=乙");
    }

    private static void assetsWhitelistTest() {
        HikerSession s = run(
            "setStrResult(["
            + "fetch('hiker://assets/crypto-java.js').indexOf('CryptoJS') >= 0,"
            + "fetch('hiker://assets/home.js') === '',"
            + "fetch('hiker://assets/foo.txt') === '',"
            + "fetch('hiker://assets/../../etc/passwd') === '',"
            + "fetch('hiker://assets/translate/en.js') === ''"
            + "].join('|'));");
        check("assets whitelist error", s.getError(), null);
        check("assets whitelist", s.getStrResult(), "true|true|true|true|true");
    }

    private static void preLineTest() {
        HikerSession s = run(
            "setStrResult([typeof MY_PRE_LINE, MY_PRE_LINE > 0, typeof MY_INDEX, MY_INDEX].join('|'));");
        check("preline vars error", s.getError(), null);
        check("preline vars", s.getStrResult(), "number|true|number|-1");

        // 行号使用真实 Rhino 异常 e.lineNumber（宿主前导行数会随能力补齐增长，硬编码常量会失效）
        HikerSession s2 = run(
            "try { noSuchFunctionForPreLine(); } catch (e) {"
            + "setError({message: 'boom', lineNumber: e.lineNumber, sourceName: 'hiker-rule'}); }");
        check("preline convert error", s2.getError() == null, false);
        check("preline convert", s2.getError().contains("(第 1 行)"), true);
    }

    private static void check(String label, Object actual, Object expected) {
        if (expected == null ? actual != null : !expected.equals(actual)) {
            throw new AssertionError(label + ": expected=" + expected + " actual=" + actual);
        }
    }
}

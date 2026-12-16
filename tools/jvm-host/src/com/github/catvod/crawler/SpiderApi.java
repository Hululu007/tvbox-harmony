package com.github.catvod.crawler;

import com.google.gson.JsonArray;

/**
 * 兼容旧版 catvod spider 的 SpiderApi（部分站点 jar 如 jinenge.jar 内 Panda 等类引用）。
 * 仅提供加载所需的最小实现，避免 ClassNotFoundException 阻断整个 spider 初始化。
 */
public class SpiderApi {
    public String getAddress(boolean local) { return ""; }
    public String getPort() { return ""; }
    public void log(String msg) {}
    public String multiReq(JsonArray req) { return ""; }
    public String webParse(String html, String url) { return ""; }
}

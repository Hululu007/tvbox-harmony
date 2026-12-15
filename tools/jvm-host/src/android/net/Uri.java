package android.net;

public class Uri {
    private final java.net.URI uri;
    private Uri(java.net.URI u) { this.uri = u; }

    public static Uri parse(String s) {
        try { return new Uri(new java.net.URI(s)); }
        catch (Exception e) { return new Uri(null); }
    }

    public String getQueryParameter(String key) {
        if (uri == null || uri.getQuery() == null) return null;
        for (String kv : uri.getQuery().split("&")) {
            int i = kv.indexOf('=');
            if (i > 0 && kv.substring(0, i).equals(key))
                return java.net.URLDecoder.decode(kv.substring(i + 1), java.nio.charset.StandardCharsets.UTF_8);
        }
        return null;
    }

    public String toString() { return uri == null ? "" : uri.toString(); }
    public java.lang.String getHost() { return null; }
    public static java.lang.String decode(java.lang.String p0) { return null; }
    public java.lang.String getLastPathSegment() { return null; }
    public android.net.Uri$Builder buildUpon() { return null; }
    public java.lang.String getPath() { return null; }
    public java.lang.String getScheme() { return null; }
    public int getPort() { return 0; }
    public java.lang.String getUserInfo() { return null; }
    public static android.net.Uri fromFile(java.io.File p0) { return null; }
    public static java.lang.String encode(java.lang.String p0) { return null; }
    public static java.lang.String encode(java.lang.String p0, java.lang.String p1) { return null; }
}

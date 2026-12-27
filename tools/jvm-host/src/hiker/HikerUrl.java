package hiker;

/**
 * C6/C9: Hiker 链接增强与标签处理。
 *
 * - `url@rule=<详情规则>`、`url@lazyRule=<动态解析规则>` 拆分
 * - `#noLoading#` 等标记清理
 * - 简单音视频/图片识别
 */
public final class HikerUrl {
    private static final String[] TAGS = {
        "#ignoreVideo=true#", "#isVideo=true#", "#ignoreImg=true#", "#immersiveTheme#",
        "#noRecordHistory#", "#noHistory#", "#noLoading#", "#isMusic=true#",
        "#ignoreMusic=true#", "#autoPage#", "#autoReader#", "#pre#", "#noPre#", "#fullTheme#",
        "#readTheme#", "#gameTheme#", "#noRefresh#", "#background#", "#autoCache#",
        "#cacheOnly#", "#ignoreM3U8#", "#originalSize#", "#memoryPage#",
        "#fastPlayMode#", "#checkMetadata=false#", "#noCookie#", "#noCache#", "#m3u8#", "#isM3u8#"
    };
    /** 手册 §21：#concat# 是分段视频分隔符，不是可删除的页面标识 */
    public static final String CONCAT_DELIM = "#concat#";
    private static final java.util.regex.Pattern THREADS_TAG =
        java.util.regex.Pattern.compile("#threads=\\d{1,2}#");

    private static final String[] VIDEO_EXTS = {
        ".mp4", ".m3u8", ".flv", ".avi", ".3gp", ".mpeg", ".wmv", ".mov", ".rmvb", ".dat", ".mkv",
        "qqbfdownload", "mime=video%2f"
    };
    private static final String[] AUDIO_EXTS = {".mp3", ".wav", ".ogg", ".flac", ".m4a"};
    private static final String[] IMAGE_EXTS = {".ico", ".png", ".jpg", ".jpeg", ".gif", ".webp"};

    private HikerUrl() {}

    public static String clearTag(String url) {
        if (url == null || url.isEmpty()) return url;
        if (url.startsWith("x5Play://")) url = url.substring("x5Play://".length());
        for (String tag : TAGS) {
            int i;
            while ((i = url.indexOf(tag)) >= 0) {
                url = url.substring(0, i) + url.substring(i + tag.length());
            }
        }
        url = THREADS_TAG.matcher(url).replaceAll("");
        return url;
    }

    public static final class RuleSplit {
        public String url = "";
        public String rule = "";
        public String lazyRule = "";
        /** @rule= 6 段选择器形式（非 js:）时，第 6 段为 col_type（spec §4.1） */
        public String colType = "";
    }

    /** 中文双写冲突字符还原（INV-08）：？？/＆＆/；；/，， */
    public static String decodeConflict(String s) {
        if (s == null) return null;
        return s.replace("？？", "?").replace("＆＆", "&")
            .replace("；；", ";").replace("，，", ",");
    }

    /** 分发第 3 步：base64:// 解码一次，不递归 */
    private static String decodeBase64Once(String raw) {
        if (raw == null || !raw.startsWith("base64://")) return raw;
        String payload = raw.substring("base64://".length()).trim();
        try {
            byte[] bytes = java.util.Base64.getDecoder().decode(payload);
            return new String(bytes, "UTF-8");
        } catch (Exception ignored) {
            try {
                byte[] bytes = java.util.Base64.getUrlDecoder().decode(payload);
                return new String(bytes, "UTF-8");
            } catch (Exception e2) {
                return raw;
            }
        }
    }

    /** 拆分条目链接中的 @rule= 与 @lazyRule=（严格先 @rule 后 @lazyRule，INV-06） */
    public static RuleSplit split(String raw) {
        RuleSplit out = new RuleSplit();
        if (raw == null) return out;
        String decoded = decodeBase64Once(raw.trim());
        String baseAndLazy = decoded;
        int ri = decoded.indexOf("@rule=");
        if (ri >= 0) {
            baseAndLazy = decoded.substring(0, ri);
            out.rule = decoded.substring(ri + "@rule=".length());
            // 6 段选择器规则：列表;标题;图片;描述;链接;col_type
            if (!out.rule.startsWith("js:") && !out.rule.startsWith(".js:")) {
                String[] seg = out.rule.split(";", -1);
                if (seg.length == 6 && !seg[5].trim().isEmpty()) {
                    out.colType = seg[5].trim();
                    StringBuilder sb = new StringBuilder();
                    for (int i = 0; i < 5; i++) {
                        if (i > 0) sb.append(';');
                        sb.append(seg[i]);
                    }
                    out.rule = sb.toString();
                }
            }
        }
        int li = baseAndLazy.indexOf("@lazyRule=");
        if (li >= 0) {
            out.url = baseAndLazy.substring(0, li);
            out.lazyRule = baseAndLazy.substring(li + "@lazyRule=".length());
        } else {
            out.url = baseAndLazy;
        }
        return out;
    }

    /**
     * 剥离资源请求修饰段（@headers={...} / @Referer= / @User-Agent= / @Cookie= / @js=），
     * 得到用于协议判定的纯 URL；不触碰 @rule= / @lazyRule=（它们由 split 单独处理）。
     */
    public static String stripModifiers(String url) {
        if (url == null || url.isEmpty()) return url;
        String s = url;
        int i = 0;
        while (i < s.length()) {
            int at = s.indexOf('@', i);
            if (at < 0) break;
            String tail = s.substring(at + 1);
            int end;
            if (tail.startsWith("headers={")) {
                int brace = tail.indexOf('}');
                end = brace >= 0 ? at + 1 + brace + 1 : s.length();
            } else if (tail.startsWith("Referer=") || tail.startsWith("User-Agent=")
                || tail.startsWith("Cookie=") || tail.startsWith("js=")) {
                // 修饰段直到下一个 @ 标记或末尾；@js= 后通常是一段 JS，故仅在有后续 @ 时截断
                int next = tail.indexOf('@', 1);
                end = next >= 0 ? at + 1 + next : s.length();
            } else {
                i = at + 1;
                continue;
            }
            s = s.substring(0, at) + s.substring(end);
            i = at;
        }
        return s;
    }

    /** 返回链接中 `;...` 后缀（codeAndHeader），无则空串 */
    public static String codeAndHeader(String urlWithUa) {
        if (urlWithUa == null) return "";
        int i = urlWithUa.indexOf(';');
        return i >= 0 ? urlWithUa.substring(i) : "";
    }

    public static String stripHeaders(String url) {
        if (url == null) return "";
        int i = url.indexOf(';');
        return i >= 0 ? url.substring(0, i) : url;
    }

    public static boolean isVideoOrMusic(String url) {
        if (url == null || url.isEmpty()) return false;
        if (url.contains("ignoreVideo=true") || url.contains("ignoreMusic=true")) return false;
        if (url.contains("isVideo=true") || url.contains("isMusic=true")) return true;
        String path = stripHeaders(clearTag(url)).split("\\?")[0]
            .toLowerCase(java.util.Locale.ROOT);
        for (String ext : VIDEO_EXTS) {
            if (path.contains(ext)) return true;
        }
        for (String ext : AUDIO_EXTS) {
            if (path.contains(ext)) return true;
        }
        return false;
    }

    public static boolean isImage(String url) {
        if (url == null || url.isEmpty()) return false;
        if (url.startsWith("x5Play://") || url.contains("ignoreImg=true")) return false;
        String path = stripHeaders(clearTag(url)).split("\\?")[0]
            .toLowerCase(java.util.Locale.ROOT);
        for (String ext : IMAGE_EXTS) {
            if (path.toLowerCase(java.util.Locale.ROOT).contains(ext)) return true;
        }
        return false;
    }
}

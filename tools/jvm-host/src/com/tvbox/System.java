package com.tvbox;

import java.io.File;

/**
 * NativeAmns 写出的 awdm-v8.so 在 filesDir 里会被 Harmony 的 dlopen namespace 拒绝
 * （errno=22）。这里把加载路径改到 HAP 的 libs/arm64-v8a/libawdm-v8.so。
 */
public final class System {
    private System() {}

    public static void load(String path) {
        String original = path;
        String dir = java.lang.System.getProperty("tvbox.nativeLibDir", "<unset>");
        // native 侧算出的目录可能不是 ArkTS 的 nativeLibraryDir，优先读 JvmBoot 写出的真实路径
        try {
            String real = new java.io.File(java.lang.System.getProperty("user.home", ""), "native_lib_dir.txt") .getAbsolutePath();
            byte[] b = java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(real));
            String fromFile = new String(b, java.nio.charset.StandardCharsets.UTF_8).trim();
            if (fromFile.length() > 0) dir = fromFile;
        } catch (Throwable ignore) {}
        try {
            if (dir.length() > 0 && !dir.equals("<unset>") && path != null && path.indexOf(".aowu") >= 0) {
                File candidate = new File(dir, "libawdm-v8.so");
                if (candidate.isFile()) path = candidate.getAbsolutePath();
                else {
                    candidate = new File(dir, "awdm-v8.so");
                    if (candidate.isFile()) path = candidate.getAbsolutePath();
                }
            }
            File f = new File(path);
            f.setReadable(true, false);
            f.setExecutable(true, false);
        } catch (Throwable ignore) {}
        try {
            java.lang.System.load(path);
        } catch (Throwable t) {
            throw new RuntimeException("[patched] dir=" + dir + " " + original + " -> " + path + " " + t, t);
        }
    }
}

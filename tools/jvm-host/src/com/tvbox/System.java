package com.tvbox;

import java.io.File;

/**
 * NativeAmns 写出的 awdm-v8.so 只有可读权限，Harmony 上 System.load 会报
 * "Error loading shared library ... Invalid argument"。这里补一次 chmod +x 再加载。
 */
public final class System {
    private System() {}

    public static void load(String path) {
        try {
            File f = new File(path);
            f.setReadable(true, false);
            f.setExecutable(true, false);
            java.lang.System.err.println("[tvbox.System.load] exec=" + f.canExecute() + " path=" + path);
        } catch (Throwable ignore) {}
        java.lang.System.load(path);
    }
}

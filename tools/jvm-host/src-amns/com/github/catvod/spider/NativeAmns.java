package com.github.catvod.spider;

import java.io.File;
import java.io.InputStream;

/**
 * 替换 Amns jar 里原始 NativeAmns：原版 <clinit> 每次都会联网下载 woshinidie.jar 再解压 awdm-v8.so，
 * 在受限网络/超时场景下会卡死 22s 以上。HAP 已经内置 libawdm-v8.so，这里直接加载。
 */
public class NativeAmns {
    static {
        String dir = java.lang.System.getProperty("tvbox.nativeLibDir", "");
        Throwable first = null;
        try {
            File f = new File(dir, "libawdm-v8.so");
            if (!f.isFile()) f = new File(dir, "awdm-v8.so");
            java.lang.System.load(f.getAbsolutePath());
        } catch (Throwable t) {
            first = t;
            try {
                java.lang.System.load("awdm-v8");
            } catch (Throwable t2) {
                throw new RuntimeException("[NativeAmns shim] dir=" + dir + " " + first + " / " + t2, t2);
            }
        }
    }

    public static native void getDanmu(Object a, String b, String c, String d);

    public static native Object getLoader(Object a, InputStream b);

    public static native Object getSpider(Object a, String b);

    public static native Object[] proxyInvoke(Object a, Object b);
}

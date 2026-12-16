package com.tvboxhost;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.Enumeration;
import java.util.HashSet;
import java.util.Set;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.util.zip.ZipOutputStream;

/**
 * dex2jar 2.4 对 R8 产物的 invoke-super 处理有缺陷：
 * com.github.catvod.spider.Pan.init(Context,String) 会被编译成 invokespecial Pan.init，
 * 运行时无限递归 StackOverflowError（所有继承 Pan 的网盘 spider 直接失效）。
 * 这里把该 Methodref 的 class_index 改回真正的父类 com.github.catvod.crawler.Spider，
 * 与原始 dex 语义一致。
 */
public final class ClassFilePatcher {
    private static final Set<String> PATCHED = new HashSet<String>();
    private static final String PAN_CLASS = "com/github/catvod/spider/Pan";
    private static final String SPIDER_CLASS = "com/github/catvod/crawler/Spider";
    private static final String PAN_ENTRY = "com/github/catvod/spider/Pan.class";

    private ClassFilePatcher() {}

    public static synchronized void patchPanInit(String jarPath) {
        if (jarPath == null || jarPath.length() == 0) return;
        if (PATCHED.contains(jarPath)) return;
        File file = new File(jarPath);
        if (!file.isFile() || file.length() <= 0) return;
        ZipFile zf = null;
        try {
            zf = new ZipFile(file);
            ZipEntry panEntry = zf.getEntry(PAN_ENTRY);
            if (panEntry == null) { PATCHED.add(jarPath); return; }
            byte[] panBytes = readAll(zf.getInputStream(panEntry));
            byte[] patched = patchPanBytes(panBytes);
            if (patched == null) { PATCHED.add(jarPath); return; }
            File tmp = new File(jarPath + ".panpatch");
            ZipOutputStream out = new ZipOutputStream(new FileOutputStream(tmp));
            try {
                Enumeration<? extends ZipEntry> en = zf.entries();
                while (en.hasMoreElements()) {
                    ZipEntry e = en.nextElement();
                    ZipEntry ne = new ZipEntry(e.getName());
                    if (e.getTime() >= 0) ne.setTime(e.getTime());
                    out.putNextEntry(ne);
                    if (PAN_ENTRY.equals(e.getName())) {
                        out.write(patched);
                    } else if (!e.isDirectory()) {
                        InputStream in = zf.getInputStream(e);
                        try { copy(in, out); } finally { in.close(); }
                    }
                    out.closeEntry();
                }
            } finally { out.close(); }
            zf.close(); zf = null;
            try {
                Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING);
            } catch (Throwable t) {
                if (tmp.exists() && !tmp.delete()) { /* ignore */ }
                return;
            }
            PATCHED.add(jarPath);
        } catch (Throwable t) {
            // 补丁失败不能影响正常加载：继续用原 jar
        } finally {
            if (zf != null) { try { zf.close(); } catch (Throwable ignore) {} }
        }
    }

    private static byte[] readAll(InputStream in) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        copy(in, out);
        return out.toByteArray();
    }

    private static void copy(InputStream in, java.io.OutputStream out) throws IOException {
        byte[] buf = new byte[16384];
        int n;
        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
    }

    /** 返回 null 表示无需修改 */
    private static byte[] patchPanBytes(byte[] data) {
        if (data == null || data.length < 10) return null;
        if ((data[0] & 0xFF) != 0xCA || (data[1] & 0xFF) != 0xFE ||
            (data[2] & 0xFF) != 0xBA || (data[3] & 0xFF) != 0xBE) return null;
        byte[] out = data.clone();
        int count = u2(out, 8);
        int pos = 10;
        int[] tags = new int[count];
        int[] offsets = new int[count];
        int[] a = new int[count];
        int[] b = new int[count];
        String[] utf8 = new String[count];
        int i = 1;
        while (i < count) {
            int off = pos;
            int tag = out[pos] & 0xFF;
            tags[i] = tag; offsets[i] = off; pos++;
            switch (tag) {
                case 1: { int len = u2(out, pos); pos += 2; utf8[i] = new String(out, pos, len, StandardCharsets.UTF_8); pos += len; break; }
                case 3: case 4: pos += 4; break;
                case 5: case 6: pos += 8; i++; break;
                case 7: case 8: case 16: case 19: case 20: a[i] = u2(out, pos); pos += 2; break;
                case 9: case 10: case 11: case 12: case 17: case 18: a[i] = u2(out, pos); b[i] = u2(out, pos + 2); pos += 4; break;
                case 15: a[i] = out[pos] & 0xFF; b[i] = u2(out, pos + 1); pos += 3; break;
                default: return null;
            }
            i++;
        }
        int panClassIdx = -1;
        int spiderClassIdx = -1;
        for (i = 1; i < count; i++) {
            if (tags[i] == 7) {
                String name = utf8[a[i]];
                if (PAN_CLASS.equals(name)) panClassIdx = i;
                else if (SPIDER_CLASS.equals(name)) spiderClassIdx = i;
            }
        }
        if (panClassIdx < 0 || spiderClassIdx < 0) return null;
        boolean changed = false;
        for (i = 1; i < count; i++) {
            if (tags[i] != 10) continue;
            if (a[i] != panClassIdx) continue;
            int nt = b[i];
            if (nt <= 0 || nt >= count || tags[nt] != 12) continue;
            String name = utf8[a[nt]];
            String desc = utf8[b[nt]];
            if ("init".equals(name) && "(Landroid/content/Context;Ljava/lang/String;)V".equals(desc)) {
                int off = offsets[i] + 1;
                out[off] = (byte) ((spiderClassIdx >> 8) & 0xFF);
                out[off + 1] = (byte) (spiderClassIdx & 0xFF);
                changed = true;
            }
        }
        return changed ? out : null;
    }

    private static int u2(byte[] d, int p) {
        return ((d[p] & 0xFF) << 8) | (d[p + 1] & 0xFF);
    }

    private static final String NATIVE_AMNS_ENTRY = "com/github/catvod/spider/NativeAmns.class";
    private static final byte[] FROM = bytes("java/lang/System");
    private static final byte[] TO = bytes("com/tvbox/System");

    private static byte[] bytes(String s) {
        return s.getBytes(StandardCharsets.US_ASCII);
    }

    /**
     * Amns 系 NativeAmns.<clinit> 把 awdm-v8.so 写到 cacheDir 后直接 System.load，
     * 但只设了 readable、没设 executable，Harmony 上 dlopen 报 Invalid argument。
     * 把该类对 java/lang/System 的引用改成同长度的 com/tvbox/System，
     * 后者先 chmod +x 再交给真正的 java.lang.System.load。
     */
    public static synchronized void patchNativeAmnsLoad(String jarPath) {
        if (jarPath == null || jarPath.length() == 0) return;
        File file = new File(jarPath);
        if (!file.isFile() || file.length() <= 0) return;
        ZipFile zf = null;
        try {
            zf = new ZipFile(file);
            ZipEntry e = zf.getEntry(NATIVE_AMNS_ENTRY);
            if (e == null) return;
            byte[] raw = readAll(zf.getInputStream(e));
            byte[] shimClass = null;
            InputStream shimStream = ClassLoader.getSystemResourceAsStream("amns/NativeAmns.class");
            if (shimStream != null) {
                try { shimClass = readAll(shimStream); } finally { shimStream.close(); }
            }
            // 优先用 HAP 内置 shim：静态块直接加载 libawdm-v8.so，不再联网下载 woshinidie.jar
            byte[] patched = shimClass != null ? shimClass : replaceOnce(raw, FROM, TO);
            if (patched == null && contains(raw, TO)) patched = raw;  // 已 patch 过也要补 shim 类
            if (patched == null) return;
            File tmp = new File(jarPath + ".amnspatch");
            ZipOutputStream out = new ZipOutputStream(new FileOutputStream(tmp));
            try {
                Enumeration<? extends ZipEntry> en = zf.entries();
                while (en.hasMoreElements()) {
                    ZipEntry ze = en.nextElement();
                    // 用 jar 内版本覆盖系统 classpath 的 com.tvbox.System：
                    // JNI_OnLoad 的 FindClass 用加载 System.load 调用者的 classloader，
                    // 必须是加载 NativeAmns 的 child-first loader，否则找不到 NativeAmns。
                    if ("com/tvbox/System.class".equals(ze.getName())) continue;
                    ZipEntry ne = new ZipEntry(ze.getName());
                    if (ze.getTime() >= 0) ne.setTime(ze.getTime());
                    out.putNextEntry(ne);
                    if (NATIVE_AMNS_ENTRY.equals(ze.getName())) out.write(patched);
                    else if (!ze.isDirectory()) {
                        InputStream in = zf.getInputStream(ze);
                        try { copy(in, out); } finally { in.close(); }
                    }
                    out.closeEntry();
                }
                InputStream shim = ClassLoader.getSystemResourceAsStream("com/tvbox/System.class");
                if (shim != null) {
                    try {
                        out.putNextEntry(new ZipEntry("com/tvbox/System.class"));
                        copy(shim, out);
                        out.closeEntry();
                    } finally { shim.close(); }
                }
            } finally { out.close(); }
            zf.close(); zf = null;
            try { Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING); }
            catch (Throwable t) { if (tmp.exists() && !tmp.delete()) { /* ignore */ } }
        } catch (Throwable ignore) {
            // 补丁失败不影响原 jar
        } finally {
            if (zf != null) { try { zf.close(); } catch (Throwable ignore) {} }
        }
    }

    private static boolean contains(byte[] src, byte[] needle) {
        outer:
        for (int i = 0; i <= src.length - needle.length; i++) {
            for (int j = 0; j < needle.length; j++) if (src[i + j] != needle[j]) continue outer;
            return true;
        }
        return false;
    }

    private static byte[] replaceOnce(byte[] src, byte[] from, byte[] to) {
        if (from.length != to.length) return null;
        outer:
        for (int i = 0; i <= src.length - from.length; i++) {
            for (int j = 0; j < from.length; j++) if (src[i + j] != from[j]) continue outer;
            byte[] out = src.clone();
            System.arraycopy(to, 0, out, i, to.length);
            return out;
        }
        return null;
    }
}

package com.github.catvod.spider;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.Enumeration;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.util.zip.ZipOutputStream;

/**
 * 修复 dex2jar（Go javajive / Java d2j FailureRecover）产出的 class 常量池损坏。
 *
 * 典型症状：ctyl.jar 转换后 com/github/catvod/js/ۢۦۣۦ.class 的 CONSTANT_Utf8 多出
 * 一个孤立 0x01 标签字节，使后续长度被读成 0x0100(256)，JVM 报
 * "Illegal UTF8 string in constant pool in class file ..."，所有继承它的 spider 类
 * 全部 ClassFormatError。此处做通用单字节错位修复：仅当删除某 1 字节后整份 class
 * 的常量池、字段/方法/属性结构全部对齐且所有 Utf8 均为合法 MUTF-8 时才写回。
 */
public final class FixJarUtf8 {

    private FixJarUtf8() {}

    public static String repair(String jarPath) {
        File src = new File(jarPath);
        long t0 = System.currentTimeMillis();
        int total = 0, badCount = 0, fixed = 0, left = 0;
        File tmp = new File(jarPath + ".utf8fix.tmp");
        try (ZipFile zin = new ZipFile(src)) {
            Enumeration<? extends ZipEntry> en = zin.entries();
            while (en.hasMoreElements()) {
                ZipEntry e = en.nextElement();
                if (!e.getName().endsWith(".class")) continue;
                total++;
                if (checkClass(readAll(zin.getInputStream(e))) >= 0) badCount++;
            }
        } catch (Throwable t) {
            return "{\"ok\":false,\"error\":\"" + escape(String.valueOf(t)) + "\"}";
        }
        if (badCount == 0) {
            return "{\"ok\":true,\"total\":" + total + ",\"fixed\":0,\"left\":0,\"ms\":"
                + (System.currentTimeMillis() - t0) + "}";
        }
        try (ZipFile zin = new ZipFile(src);
             ZipOutputStream zout = new ZipOutputStream(new FileOutputStream(tmp))) {
            Enumeration<? extends ZipEntry> en = zin.entries();
            while (en.hasMoreElements()) {
                ZipEntry e = en.nextElement();
                byte[] data = readAll(zin.getInputStream(e));
                if (e.getName().endsWith(".class")) {
                    byte[] repaired = fixClass(data);
                    if (repaired != null) {
                        data = repaired;
                        fixed++;
                    } else if (checkClass(data) >= 0) {
                        left++;
                    }
                }
                ZipEntry ne = new ZipEntry(e.getName());
                ne.setMethod(ZipEntry.DEFLATED);
                zout.putNextEntry(ne);
                zout.write(data);
                zout.closeEntry();
            }
        } catch (Throwable t) {
            try { tmp.delete(); } catch (Throwable ignore) {}
            return "{\"ok\":false,\"error\":\"" + escape(String.valueOf(t)) + "\"}";
        }
        if (!src.delete() || !tmp.renameTo(src)) {
            try { tmp.delete(); } catch (Throwable ignore) {}
            return "{\"ok\":false,\"error\":\"replace jar failed\"}";
        }
        return "{\"ok\":true,\"total\":" + total + ",\"fixed\":" + fixed
            + ",\"left\":" + left + ",\"ms\":" + (System.currentTimeMillis() - t0) + "}";
    }

    /** 返回 null 表示无需修复或无法安全修复 */
    static byte[] fixClass(byte[] b) {
        int bad = checkClass(b);
        if (bad < 0) return null;
        int lo = Math.max(10, bad - 48);
        int hi = Math.min(b.length - 1, bad + 8);
        for (int pos = lo; pos <= hi; pos++) {
            byte[] candidate = deleteAt(b, pos);
            if (checkClass(candidate) < 0) return candidate;
        }
        return null;
    }

    private static byte[] deleteAt(byte[] b, int pos) {
        byte[] out = new byte[b.length - 1];
        System.arraycopy(b, 0, out, 0, pos);
        System.arraycopy(b, pos + 1, out, pos, b.length - pos - 1);
        return out;
    }

    /** 返回 -1 表示 class 结构及全部 Utf8 合法；否则返回首个可疑偏移 */
    static int checkClass(byte[] b) {
        int len = b.length;
        if (len < 10 || u4(b, 0) != 0xCAFEBABEL) return 0;
        int cpCount = u2(b, 8);
        int p = 10;
        for (int i = 1; i < cpCount; i++) {
            if (p >= len) return p;
            int tag = b[p] & 0xff;
            p++;
            switch (tag) {
                case 1: {
                    if (p + 2 > len) return p;
                    int n = u2(b, p);
                    p += 2;
                    if (p + n > len) return p;
                    int badUtf8 = checkMutf8(b, p, n);
                    if (badUtf8 >= 0) return badUtf8;
                    p += n;
                    break;
                }
                case 3: case 4: p += 4; break;
                case 5: case 6: p += 8; i++; break;
                case 7: case 8: case 16: case 19: case 20: p += 2; break;
                case 9: case 10: case 11: case 12: case 17: case 18: p += 4; break;
                case 15: p += 3; break;
                default: return p - 1;
            }
            if (p > len) return p;
        }
        if (p + 6 > len) return p;
        p += 6; // access_flags, this_class, super_class
        if (p + 2 > len) return p;
        int interfaces = u2(b, p);
        p += 2 + 2 * interfaces;
        if (p + 2 > len) return p;
        int fields = u2(b, p);
        p += 2;
        for (int i = 0; i < fields; i++) {
            if (p + 8 > len) return p;
            int attrs = u2(b, p + 6);
            p += 8;
            p = skipAttrs(b, p, attrs);
            if (p < 0) return len;
        }
        if (p + 2 > len) return p;
        int methods = u2(b, p);
        p += 2;
        for (int i = 0; i < methods; i++) {
            if (p + 8 > len) return p;
            int attrs = u2(b, p + 6);
            p += 8;
            p = skipAttrs(b, p, attrs);
            if (p < 0) return len;
        }
        if (p + 2 > len) return p;
        int classAttrs = u2(b, p);
        p += 2;
        p = skipAttrs(b, p, classAttrs);
        if (p < 0) return len;
        return -1;
    }

    private static int skipAttrs(byte[] b, int p, int count) {
        int len = b.length;
        for (int i = 0; i < count; i++) {
            if (p + 6 > len) return -1;
            long size = u4(b, p + 2) & 0xffffffffL;
            p += 6;
            if (size > len - p) return -1;
            p += (int) size;
        }
        return p;
    }

    /** JVM 常量池 MUTF-8 严格校验：禁裸 0x00、4 字节 UTF-8、超长编码；允许 CESU-8 代理对 */
    private static int checkMutf8(byte[] b, int off, int n) {
        int i = 0;
        while (i < n) {
            int c = b[off + i] & 0xff;
            if (c >= 0x01 && c <= 0x7f) { i++; continue; }
            if (c >= 0xc2 && c <= 0xdf) {
                if (i + 1 < n && (b[off + i + 1] & 0xc0) == 0x80) { i += 2; continue; }
                return off + i;
            }
            if (c >= 0xe0 && c <= 0xef) {
                if (i + 2 < n && (b[off + i + 1] & 0xc0) == 0x80 && (b[off + i + 2] & 0xc0) == 0x80) {
                    int cp = ((c & 0x0f) << 12) | ((b[off + i + 1] & 0x3f) << 6) | (b[off + i + 2] & 0x3f);
                    if (cp >= 0x800) { i += 3; continue; }
                }
                return off + i;
            }
            return off + i;
        }
        return -1;
    }

    private static int u2(byte[] b, int p) {
        return ((b[p] & 0xff) << 8) | (b[p + 1] & 0xff);
    }

    private static long u4(byte[] b, int p) {
        return ((long) (b[p] & 0xff) << 24) | ((long) (b[p + 1] & 0xff) << 16)
            | ((long) (b[p + 2] & 0xff) << 8) | (b[p + 3] & 0xff);
    }

    private static byte[] readAll(InputStream in) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
        return out.toByteArray();
    }

    private static String escape(String s) {
        return s.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", " ");
    }
}

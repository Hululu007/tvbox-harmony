package android.os;

// 手写补充：guard payload 的配置中心 (b0.f.p) 用到 SystemClock.elapsedRealtime() 等（原自动生成 stub 缺 static 方法）
public class SystemClock {
    public static long elapsedRealtime() { return System.currentTimeMillis(); }
    public static long elapsedRealtimeNanos() { return System.nanoTime(); }
    public static long uptimeMillis() { return System.currentTimeMillis(); }
    public static long currentThreadTimeMillis() { return 0L; }
    public static void sleep(long ms) {
        try { Thread.sleep(ms); } catch (InterruptedException ignore) {}
    }
    public SystemClock() {}
}

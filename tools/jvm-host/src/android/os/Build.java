package android.os;

public class Build {
    public static final String MODEL = "PC";
    public static final String BRAND = "generic";
    public static final String MANUFACTURER = "generic";
    public static final String DEVICE = "generic";
    public static final String CPU_ABI = "arm64-v8a";
    public static final String CPU_ABI2 = "";
    public static final String[] SUPPORTED_ABIS = new String[]{"arm64-v8a", "armeabi-v7a"};
    public static final String[] SUPPORTED_32_BIT_ABIS = new String[]{"armeabi-v7a"};
    public static final String[] SUPPORTED_64_BIT_ABIS = new String[]{"arm64-v8a"};
    public static final String BOARD = "generic";
    public static final String BOOTLOADER = "unknown";
    public static final String DISPLAY = "generic";
    public static final String FINGERPRINT = "generic";
    public static final String HARDWARE = "generic";
    public static final String HOST = "generic";
    public static final String ID = "generic";
    public static final String PRODUCT = "generic";
    public static final String RADIO = "unknown";
    public static final String SERIAL = "unknown";
    public static final String TAGS = "release-keys";
    public static final long TIME = 0L;
    public static final String TYPE = "user";
    public static final String USER = "generic";

    public static class VERSION {
        public static final int SDK_INT = 33;
        public static final String RELEASE = "13";
    }

    public static class VERSION_CODES {
        public static final int LOLLIPOP = 21;
        public static final int M = 23;
        public static final int N = 24;
        public static final int O = 26;
        public static final int P = 28;
        public static final int Q = 29;
        public static final int R = 30;
        public static final int S = 31;
        public static final int TIRAMISU = 33;
    }
}
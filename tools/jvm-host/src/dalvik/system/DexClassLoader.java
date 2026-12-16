package dalvik.system;

/**
 * 最小宿主 stub：Amns/Guard 系 Init 类里声明了 DexClassLoader 类型的字段，
 * 反射 getDeclaredFields() 时需要能解析这个类型，否则会抛 NoClassDefFoundError
 * 导致 Init.context() 注入失败（表现为 getCacheDir() NPE）。
 * 真正的类加载由 SpiderRunner.ChildFirstLoader 完成，这里只提供类型占位。
 */
public class DexClassLoader extends ClassLoader {
    public DexClassLoader(String dexPath, String optimizedDirectory, String libraryPath, ClassLoader parent) {
        super(parent);
    }
}

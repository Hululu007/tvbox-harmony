import org.objectweb.asm.*;
import java.nio.file.*;

/**
 * 修复 dex2jar 产物的非法 class：
 * 1) Init.v 字段的 ConstantValue 属性残缺（"Bad string initial value"）——删掉该属性
 * 2) merge/wvwv/f 接口里的方法 z 带 Code（flags 0x1 非法）——转 abstract 无 Code
 *
 * 用法: java -cp asm.jar FixDex2jarClass <input.class> <output.class> <mode:init|iface>
 */
public class FixDex2jarClass {
  public static void main(String[] args) throws Exception {
    byte[] in = Files.readAllBytes(Paths.get(args[0]));
    String mode = args[2];
    ClassReader cr = new ClassReader(in);
    ClassWriter cw = new ClassWriter(0); // 不自动计算，保留原栈帧
    ClassVisitor cv = new ClassVisitor(Opcodes.ASM9, cw) {
      @Override
      public FieldVisitor visitField(int access, String name, String desc, String sig, Object value) {
        // mode=init: 删掉所有 ConstantValue（残缺的 String 常量）
        if ("init".equals(mode)) {
          System.out.println("  field " + name + " ConstantValue=" + value + " -> removed");
          value = null;
        }
        return super.visitField(access, name, desc, sig, value);
      }
      @Override
      public MethodVisitor visitMethod(int access, String name, String desc, String sig, String[] ex) {
        // mode=iface: 接口里的非 abstract 方法（带 Code）强制 abstract 且丢掉 Code
        if ("iface".equals(mode) && (access & Opcodes.ACC_ABSTRACT) == 0
            && (access & Opcodes.ACC_STATIC) == 0) {
          access |= Opcodes.ACC_ABSTRACT;
          System.out.println("  method " + name + " -> ACC_ABSTRACT, Code dropped");
          return null; // 返回 null = 丢弃该方法体（Code 属性）
        }
        return super.visitMethod(access, name, desc, sig, ex);
      }
    };
    cr.accept(cv, 0);
    Files.write(Paths.get(args[1]), cw.toByteArray());
    System.out.println("written " + args[1]);
  }
}

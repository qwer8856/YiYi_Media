import org.springframework.asm.Attribute;
import org.springframework.asm.ClassReader;
import org.springframework.asm.ClassVisitor;
import org.springframework.asm.ClassWriter;
import org.springframework.asm.MethodVisitor;
import org.springframework.asm.Opcodes;

import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;

/**
 * 两个类的定向字节码改写 —— 适配 2026.12.15-133017（旧版 2026.12.10-132140 亦可）。
 *
 * 1) com/YiYi/license/core/xf27100fc84eedcdca228  —— 真正的校验器
 *      (String,String,String,Instant,Duration)              -> StubClaims.active(null)
 *      (String,String,String,Instant,Duration,String)       -> StubClaims.active(operation)
 *      这两个签名在该类里各有多个同名/异名重载（混淆器把一堆方法改成同一个名字），
 *      所以这里**只按描述符匹配**，不看方法名，保证全部命中。
 *      1206 里这个类叫 xa54b03725f00f0195ad1，1203 叫 x190f769c4892f2f6c243，
 *      1210 是 x7d545182cf872605bf0a，1215 重新混淆成 xf27100fc84eedcdca228 —— 换版本只改 VERIF 常量。
 *
 * 2) com/YiYi/license/core/FileLicenseRuntime  —— 运行时包装
 *      x2b8038bc24e7c2be15da(LicenseValidation, Instant)    -> 直接 aload_1 / areturn
 *      这是「本地授权代理持钥身份」绑定层，原本会 HTTP 打 license-agent 要 Ed25519 证明。
 *      改成恒等返回即可整体摘掉 agent 依赖。
 *
 * 用法: java PatchCore <in.class> <out.class>
 * 类名不认识 / 目标方法一个都没命中 -> 抛错退出，绝不静默产出坏包。
 */
public final class PatchCore {

    private static final String STUB    = "com/YiYi/license/core/StubClaims";
    private static final String RET     = "Lcom/YiYi/license/core/LicenseValidation;";
    private static final String VERIF   = "com/YiYi/license/core/xf27100fc84eedcdca228";
    private static final String RUNTIME = "com/YiYi/license/core/FileLicenseRuntime";

    private static final String M5 =
            "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;"
            + "Ljava/time/Instant;Ljava/time/Duration;)" + RET;
    private static final String M6 =
            "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;"
            + "Ljava/time/Instant;Ljava/time/Duration;Ljava/lang/String;)" + RET;
    private static final String MBIND =
            "(Lcom/YiYi/license/core/LicenseValidation;Ljava/time/Instant;)" + RET;

    public static void main(String[] args) throws Exception {
        if (args.length < 2 || args.length > 3) {
            System.err.println("用法: PatchCore <in.class> <out.class> [校验器类名]");
            System.err.println("  不给类名时用内置默认值（VERIF 常量）；给类名可适配重新混淆后的版本。");
            System.exit(2);
        }
        Path in = Paths.get(args[0]);
        Path out = Paths.get(args[1]);
        // 允许 "com/YiYi/license/core/X.class" / "com.YiYi.license.core.X" / "com/YiYi/license/core/X"
        String norm = args.length == 3 ? args[2].trim() : "";
        if (norm.endsWith(".class")) {
            norm = norm.substring(0, norm.length() - ".class".length());
        }
        final String expected = norm.isEmpty() ? VERIF : norm.replace('.', '/');

        ClassReader cr = new ClassReader(Files.readAllBytes(in));
        final String cn = cr.getClassName();
        final int mode;
        if (expected.equals(cn)) {
            mode = 0;
        } else if (RUNTIME.equals(cn)) {
            mode = 1;
        } else {
            throw new IllegalArgumentException("不认识的类: " + cn + "（期望 " + expected + " 或 " + RUNTIME + "）");
        }

        final int[] hits = new int[3];
        ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);

        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String sig, String[] ex) {
                final MethodVisitor w = super.visitMethod(access, name, desc, sig, ex);
                final int which;
                if (mode == 0) {
                    if (M5.equals(desc)) {
                        which = 0;                       // 5 参
                    } else if (M6.equals(desc)) {
                        which = 1;                       // 6 参（带 operation）
                    } else {
                        return w;
                    }
                } else {
                    if (MBIND.equals(desc)) {
                        which = 2;                       // 绑定层
                    } else {
                        return w;
                    }
                }
                hits[which]++;
                return new MethodVisitor(Opcodes.ASM9) {
                    @Override
                    public void visitCode() {
                        w.visitCode();
                        if (which == 2) {                 // 绑定层: return validation;
                            w.visitVarInsn(Opcodes.ALOAD, 1);
                            w.visitInsn(Opcodes.ARETURN);
                        } else {
                            if (which == 1) {             // 6 参: 把 operation 名传进去
                                w.visitVarInsn(Opcodes.ALOAD, 5);
                            } else {                      // 5 参
                                w.visitInsn(Opcodes.ACONST_NULL);
                            }
                            w.visitMethodInsn(Opcodes.INVOKESTATIC, STUB, "active",
                                    "(Ljava/lang/String;)" + RET, false);
                            w.visitInsn(Opcodes.ARETURN);
                        }
                        w.visitMaxs(0, 0);
                        w.visitEnd();
                    }

                    @Override public void visitMaxs(int a, int b) { }
                    @Override public void visitEnd() { }
                    @Override public void visitAttribute(Attribute a) { }
                };
            }
        }, 0);

        Files.write(out, cw.toByteArray());
        System.out.println("patched " + cn
                + "  5arg=" + hits[0] + " 6arg=" + hits[1] + " bind=" + hits[2]
                + "  -> " + out);

        int expect0 = (mode == 0) ? 1 : 0;
        int expect1 = (mode == 0) ? 1 : 0;
        int expect2 = (mode == 1) ? 1 : 0;
        if (hits[0] < expect0 || hits[1] < expect1 || hits[2] < expect2) {
            throw new IllegalStateException("入口方法没按预期命中，类结构变了 —— 已中止");
        }
    }
}

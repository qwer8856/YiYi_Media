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
 * 2026.12.29-150025 适配。
 *
 * 校验器 com/YiYi/license/core/xa745e64b9a7c2533d914：
 *   5 参 (String,String,String,Instant,Duration)              -> StubClaims.active(null)
 *   6 参 (String,...,Duration,String)                         -> StubClaims.active(operation)
 *   8 参 (String×6,Instant,Duration) —— 1218 新增，nodeLease 凭证校验 -> StubClaims.receiptOk()
 *
 * FileLicenseRuntime：
 *   (LicenseValidation,Instant,boolean) 绑定层 -> aload_1; areturn（1218 起多了一个 boolean 参数）
 *   isProtectedBuild()Z  -> 1218 新增，官方恒 true；改成 iconst_0 以免强制要求 nodeLease
 */
public final class PatchCore {

    private static final String STUB    = "com/YiYi/license/core/StubClaims";
    private static final String RET     = "Lcom/YiYi/license/core/LicenseValidation;";
    private static final String VERIF   = "com/YiYi/license/core/xa745e64b9a7c2533d914";
    private static final String RUNTIME = "com/YiYi/license/core/FileLicenseRuntime";

    private static final String M5 =
            "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;"
            + "Ljava/time/Instant;Ljava/time/Duration;)" + RET;
    private static final String M6 =
            "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;"
            + "Ljava/time/Instant;Ljava/time/Duration;Ljava/lang/String;)" + RET;
    private static final String M8 =
            "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;"
            + "Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;"
            + "Ljava/time/Instant;Ljava/time/Duration;)" + RET;
    private static final String MBIND =
            "(Lcom/YiYi/license/core/LicenseValidation;Ljava/time/Instant;Z)" + RET;

    public static void main(String[] args) throws Exception {
        if (args.length < 2 || args.length > 3) {
            System.err.println("用法: PatchCore <in.class> <out.class> [校验器类名]");
            System.exit(2);
        }
        Path in = Paths.get(args[0]);
        Path out = Paths.get(args[1]);
        String norm = args.length == 3 ? args[2].trim() : "";
        if (norm.endsWith(".class")) norm = norm.substring(0, norm.length() - ".class".length());
        final String expected = norm.isEmpty() ? VERIF : norm.replace('.', '/');

        ClassReader cr = new ClassReader(Files.readAllBytes(in));
        final String cn = cr.getClassName();
        final int mode;
        if (expected.equals(cn)) mode = 0;
        else if (RUNTIME.equals(cn)) mode = 1;
        else throw new IllegalArgumentException("不认识的类: " + cn + "（期望 " + expected + " 或 " + RUNTIME + "）");

        final int[] hits = new int[5];
        ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);

        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String sig, String[] ex) {
                final MethodVisitor w = super.visitMethod(access, name, desc, sig, ex);
                final int which;
                if (mode == 0) {
                    if (M5.equals(desc)) which = 0;
                    else if (M6.equals(desc)) which = 1;
                    else if (M8.equals(desc)) which = 2;
                    else return w;
                } else {
                    if (MBIND.equals(desc)) which = 3;
                    else if ("isProtectedBuild".equals(name) && "()Z".equals(desc)) which = 4;
                    else return w;
                }
                hits[which]++;
                return new MethodVisitor(Opcodes.ASM9) {
                    @Override
                    public void visitCode() {
                        w.visitCode();
                        switch (which) {
                            case 0:
                                w.visitInsn(Opcodes.ACONST_NULL);
                                w.visitMethodInsn(Opcodes.INVOKESTATIC, STUB, "active",
                                        "(Ljava/lang/String;)" + RET, false);
                                w.visitInsn(Opcodes.ARETURN);
                                break;
                            case 1:
                                w.visitVarInsn(Opcodes.ALOAD, 5);
                                w.visitMethodInsn(Opcodes.INVOKESTATIC, STUB, "active",
                                        "(Ljava/lang/String;)" + RET, false);
                                w.visitInsn(Opcodes.ARETURN);
                                break;
                            case 2:
                                w.visitMethodInsn(Opcodes.INVOKESTATIC, STUB, "receiptOk",
                                        "()" + RET, false);
                                w.visitInsn(Opcodes.ARETURN);
                                break;
                            case 3:
                                w.visitVarInsn(Opcodes.ALOAD, 1);
                                w.visitInsn(Opcodes.ARETURN);
                                break;
                            default:
                                w.visitInsn(Opcodes.ICONST_0);
                                w.visitInsn(Opcodes.IRETURN);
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
                + "  5arg=" + hits[0] + " 6arg=" + hits[1] + " m8=" + hits[2]
                + " bind=" + hits[3] + " prot=" + hits[4] + "  -> " + out);

        if (mode == 0 && (hits[0] < 1 || hits[1] < 1 || hits[2] < 1))
            throw new IllegalStateException("校验器入口没按预期命中");
        if (mode == 1 && (hits[3] < 1 || hits[4] < 1))
            throw new IllegalStateException("运行时入口没按预期命中");
    }
}

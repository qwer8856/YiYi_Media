#!/usr/bin/env bash
# fix-v2 一键构建（Linux / macOS）—— 与 build.ps1 等价
#
#   bash build.sh                      # 用本目录 stub/ 里的 LicenseVerifier 桩
#   SRC=/path/app.orig.jar bash build.sh
#   OUT=/path/app.v2.jar   bash build.sh
#
# 需要 docker，本机不需要 JDK / Python。
# 改三类东西 + 新增一个类（都在内层 YiYi-license-core-*.jar 里）：
#   1. LicenseVerifier.class                整体换成返回 ACTIVE 的桩
#   2. <校验器类>.class                      5 参 + 6 参两个校验入口 -> StubClaims.active(...)
#      (1218 为 x72f50bf1ac23add24dc2；build.sh 按描述符自动定位，不写死类名)
#   3. FileLicenseRuntime.class             绑定层 x1fa3b(LicenseValidation,Instant) -> 恒等返回
#   4. StubClaims.class                     新增
set -euo pipefail
cd "$(dirname "$0")"

SRC="${SRC:-../patch/config-app.orig.jar}"
OUT="${OUT:-out/app.v2.jar}"
JDK_IMAGE="${JDK_IMAGE:-eclipse-temurin:21-jdk}"
PY_IMAGE="${PY_IMAGE:-python:3.11-slim}"

[[ -f "$SRC" ]] || { echo "!! 找不到原始包: $SRC（用 SRC=... 指定）" >&2; exit 1; }
[[ -f "stub/LicenseVerifier.java" ]] \
  || { echo "!! 缺 stub/LicenseVerifier.java" >&2; exit 1; }

rm -rf work
mkdir -p out work/src/com/YiYi/license/core work/build work/corepatch \
         work/override/com/YiYi/license/core
cp src/StubClaims.java work/src/com/YiYi/license/core/StubClaims.java
cp src/PatchCore.java   work/src/PatchCore.java

SRC_ABS="$(cd "$(dirname "$SRC")" && pwd)/$(basename "$SRC")"
OUT_DIR="$(cd "$(dirname "$OUT")" && pwd)"
mkdir -p "$OUT_DIR"

echo "== 1/5 从原始包取内层 jar / spring-core / 待改写类"
# 注意：必须带 -i，否则 docker 不转发 stdin，python3 - 读到 EOF 直接退出，
#       inner.jar / spring-core.jar 一个都不会生成（javac 会报满屏 Opcodes 找不到）。
# 校验器类名每版重新混淆（1203 x190f769c… / 1206 xa54b03725f00f0195ad1 / 1210 x7d545182cf872605bf0a /
# 1218 x72f50bf1ac23add24dc2），所以这里**不写死类名**，按方法描述符在常量池里现找，并把找到的名字交给 PatchCore。
docker run --rm -i -v "$SRC_ABS:/in/app.jar:ro" -v "$PWD/work:/w" "$PY_IMAGE" python3 - <<'PY'
import zipfile
zf = zipfile.ZipFile("/in/app.jar")
inner = next(n for n in zf.namelist()
             if n.startswith("BOOT-INF/lib/") and "YiYi-license-core" in n and n.endswith(".jar"))
open("/w/inner.jar", "wb").write(zf.read(inner))
print("inner jar:", inner)

zi = zipfile.ZipFile("/w/inner.jar")
M5 = (b"(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;"
      b"Ljava/time/Instant;Ljava/time/Duration;)"
      b"Lcom/YiYi/license/core/LicenseValidation;")
M6 = M5.replace(b")L", b"Ljava/lang/String;)L")

ver = None
for n in zi.namelist():
    if not n.endswith(".class") or n.endswith("LicenseVerifier.class"):
        continue
    d = zi.read(n)
    # 同时含 5 参 + 6 参入口，且不是带 withAgentBinding 的运行时包装类
    if M5 in d and M6 in d and b"withAgentBinding" not in d:
        ver = n
        break
if not ver:
    raise SystemExit("ERROR: 内层 jar 里找不到 5/6 参校验入口类（类结构又变了）")
print("verifier class:", ver)
open("/w/verifier-name.txt", "w").write(ver)
open("/w/corepatch_src.class", "wb").write(zi.read(ver))

rt = "com/YiYi/license/core/FileLicenseRuntime.class"
if rt not in zi.namelist():
    raise SystemExit("ERROR: 内层 jar 里没有 FileLicenseRuntime.class")
open("/w/runtime_src.class", "wb").write(zi.read(rt))
print("extracted", rt)

n_core = 0
for n in zf.namelist():
    if n.startswith("BOOT-INF/lib/") and "spring-core" in n:
        open("/w/spring-core.jar", "wb").write(zf.read(n))
        print("spring-core:", n)
        n_core += 1
if not n_core:
    raise SystemExit("ERROR: 包内没找到 spring-core jar")
PY

for f in inner.jar spring-core.jar corepatch_src.class runtime_src.class verifier-name.txt; do
  [[ -s "work/$f" ]] || { echo "!! 抽取失败：work/$f 不存在或是空文件" >&2; exit 1; }
done
VERIFIER_CLASS="$(tr -d '\r\n' < work/verifier-name.txt)"
echo "   抽取完成：inner.jar / spring-core.jar / corepatch_src.class / runtime_src.class"
echo "   校验器类：${VERIFIER_CLASS}"

echo "== 2/5 编译 StubClaims + LicenseVerifier 桩 + PatchCore"
# LicenseVerifier 桩从源码编（而不是拷 stub/ 里的预编译 class）：
# 它的签名可能随版本变（例如 LicenseValidation 构造器变），源码编译能立刻暴露不匹配。
docker run --rm -v "$PWD/work:/w" -v "$PWD/stub:/stub:ro" "$JDK_IMAGE" sh -c '
  set -e
  cd /w
  javac -cp inner.jar:spring-core.jar -d build \
        src/com/YiYi/license/core/StubClaims.java /stub/LicenseVerifier.java src/PatchCore.java
  echo "javac ok"
  ls -l build/com/YiYi/license/core/
'

echo "== 3/5 改写校验入口 + 绑定层"
docker run --rm -v "$PWD/work:/w" "$JDK_IMAGE" sh -c '
  set -e
  cd /w
  VC=$(tr -d "\r\n" < verifier-name.txt)          # 形如 com/YiYi/license/core/x72f50bf1ac23add24dc2.class
  VB=$(basename "$VC")                            # x72f50bf1ac23add24dc2.class
  java -cp build:spring-core.jar PatchCore corepatch_src.class "corepatch/$VB" "$VC"
  java -cp build:spring-core.jar PatchCore runtime_src.class   corepatch/FileLicenseRuntime.class
  cp build/com/YiYi/license/core/StubClaims.class override/com/YiYi/license/core/
  cp "corepatch/$VB"                  override/com/YiYi/license/core/
  cp corepatch/FileLicenseRuntime.class override/com/YiYi/license/core/
  ls -la override/com/YiYi/license/core/
'

cp work/build/com/YiYi/license/core/LicenseVerifier.class work/override/com/YiYi/license/core/

echo "== 4/5 注入内层 jar（内层 jar 强制 ZIP_STORED）"
# 注意：目标文件不存在时 docker 会把 -v 的源当成目录建出来，所以挂目录再改名
docker run --rm \
  -v "$SRC_ABS:/in/app.jar:ro" \
  -v "$OUT_DIR:/out" \
  -v "$PWD/work:/w" \
  -v "$PWD/patch_jar2.py:/patch_jar2.py:ro" \
  "$PY_IMAGE" python3 /patch_jar2.py /in/app.jar /out/app.jar /w/override
mv -f "$OUT_DIR/app.jar" "$OUT"

echo "== 5/5 结构校验（应只有内层 license jar 变化）"
docker run --rm \
  -v "$SRC_ABS:/in/app.jar:ro" \
  -v "$OUT_DIR:/out:ro" \
  -v "$PWD/verify_patch.py:/verify_patch.py:ro" \
  -v "$PWD/work:/w:ro" \
  "$PY_IMAGE" python3 /verify_patch.py /in/app.jar "/out/$(basename "$OUT")" \
      /w/override/com/YiYi/license/core/LicenseVerifier.class > "$OUT_DIR/verify.json"

# 不依赖宿主机 python3：直接 grep 关键字段
grep -E '"(check|pass)"|"orig_count"|"patched_count"|"compress_method_changes"' \
  "$OUT_DIR/verify.json" | head -30
if grep -q '"pass": false' "$OUT_DIR/verify.json"; then
  echo "!! 结构校验有失败项，见 $OUT_DIR/verify.json" >&2
  exit 1
fi
echo "   结构校验通过"

echo
echo "== 完成: $OUT"
echo "   部署见 README.md / 部署教程.md"

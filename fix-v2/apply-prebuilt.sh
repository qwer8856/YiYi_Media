#!/usr/bin/env bash
# apply-prebuilt.sh —— 用 out/ 里已经打好的 jar 直接构建镜像
#
# 相比 build.sh，这条路完全不需要 JDK / Python / ASM：
#   服务器只做 docker build + COPY，不会出现 javac 找不到 Opcodes 这类问题。
#
#   bash apply-prebuilt.sh                     # 用同目录 out/ 下的四个 jar
#   JARDIR=/root/jars bash apply-prebuilt.sh
#   SERVICES="config" bash apply-prebuilt.sh
#
# 依赖：docker、官方 1206 基础镜像（本地没有会自动 pull）
set -euo pipefail
cd "$(dirname "$0")"

JARDIR="${JARDIR:-$PWD/out}"
TAG="${TAG:-2026.12.06-191922}"
PREFIX="${PREFIX:-gongjuren8856}"
SERVICES="${SERVICES:-config user media gateway}"

say() { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()  { printf '   \033[32m%s\033[0m\n' "$*"; }
die() { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

command -v docker >/dev/null || die "没有 docker"

say "0/3 检查 jar"
for s in $SERVICES; do
  [[ -f "$JARDIR/$s.jar" ]] || die "缺 $JARDIR/$s.jar（把 fix-v2/out 里的 jar 传上来）"
  printf '   %-8s %s  %s\n' "$s" "$(du -h "$JARDIR/$s.jar" | cut -f1)" \
    "$(sha256sum "$JARDIR/$s.jar" | cut -d' ' -f1)"
done

say "1/3 确保基础镜像就位"
for s in $SERVICES; do
  img="ghcr.io/yiyi-product/yiyi-media-$s:$TAG"
  if docker image inspect "$img" >/dev/null 2>&1; then
    ok "$img （本地已有）"
  else
    docker pull -q "$img" >/dev/null && ok "$img （已拉取）" || die "拉取失败: $img"
  fi
done

say "2/3 构建补丁镜像（只做 COPY，不编译）"
for s in $SERVICES; do
  img="ghcr.io/yiyi-product/yiyi-media-$s:$TAG"
  buser=$(docker inspect --format '{{.Config.User}}' "$img" | tr -d '\r')
  tmp=$(mktemp -d)
  cp "$JARDIR/$s.jar" "$tmp/app.jar"
  if [[ -n "$buser" ]]; then
    printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\nRUN chown -R %s /app/app.jar\nUSER %s\n' \
      "$img" "$buser" "$buser" > "$tmp/Dockerfile"
  else
    printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\n' "$img" > "$tmp/Dockerfile"
  fi
  docker build -q -t "$PREFIX/$s:1206" -f "$tmp/Dockerfile" "$tmp" >/dev/null
  rm -rf "$tmp"

  # 断言镜像里的 jar 就是我们要的那份
  h1=$(sha256sum "$JARDIR/$s.jar" | cut -d' ' -f1)
  h2=$(docker run --rm --entrypoint sh "$PREFIX/$s:1206" -c 'sha256sum /app/app.jar' | cut -d' ' -f1)
  [[ "$h1" == "$h2" ]] || die "$s 镜像内 jar 校验不符（期望 $h1，实际 $h2）"
  ok "$PREFIX/$s:1206   内层 jar sha256=${h2:0:16}…"
done

say "3/3 完成"
cat <<EOF

镜像已就绪（用 docker image ls 可核对）：
$(for s in $SERVICES; do printf '  %s/%s:1206\n' "$PREFIX" "$s"; done)

下一步（在部署目录执行）：
  cat > docker-compose.override.yml <<'YAML'
services:
$(for s in $SERVICES; do printf '  %s:\n    image: %s/%s:1206\n    pull_policy: never\n' "$s" "$PREFIX" "$s"; done)
  license-center:
    profiles: ["_disabled"]
  license-agent:
    profiles: ["_disabled"]
YAML

  docker compose up -d --no-deps --no-build $SERVICES

  # 验收
  for p in 18085 18082 18083 18086; do curl -s http://127.0.0.1:\$p/api/license/status; echo; done

注意：
  * pull_policy: never 是为了让「镜像没建好」立刻报 No such image，
    而不是去 Docker Hub 拉 gongjuren8856/xxx（那个仓库不存在，会报 pull access denied）
  * 必须带 --no-build，否则 compose 会按 docker-compose.yml 的 build: 段重建
EOF

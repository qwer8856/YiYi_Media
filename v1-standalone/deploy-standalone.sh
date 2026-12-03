#!/usr/bin/env bash
# deploy-standalone.sh —— 给单机版（v1-standalone）打授权绕过补丁
#
#   sudo ./deploy-standalone.sh /opt/yiyi_media
#   sudo ./deploy-standalone.sh /opt/yiyi_media --tag 2026.12.03-140711
#   sudo ./deploy-standalone.sh /opt/yiyi_media --rebuild     # 从官方镜像现取 jar 重打
#
# 做的事：拉官方 standalone 镜像 -> 构建 yiyi-free/standalone:1203（只换 4 个 jar，
# storage.jar 原样保留）-> 放占位 lease/jwk -> 写 override -> 重启 -> 验收
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

VERSION="2026-12-03.1"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="${1:-/opt/yiyi_media}"
[[ "$BASE" == --* ]] && BASE="/opt/yiyi_media"
TAG="2026.12.03-140711"
REBUILD=0
shift || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)     TAG="$2"; shift 2 ;;
    --rebuild) REBUILD=1; shift ;;
    *) printf '未知参数: %s\n' "$1" >&2; exit 2 ;;
  esac
done

IMG="ghcr.io/yiyi-product/yiyi-media-standalone:$TAG"
PATCHED="yiyi-free/standalone:1203"
FIXDIR="$HERE/../fix-v2"
SERVICES4="config gateway media user"

say() { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()  { printf '   \033[32m%s\033[0m\n' "$*"; }
warn(){ printf '   \033[33m%s\033[0m\n' "$*"; }
die() { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

DC() { docker compose --project-directory "$BASE" -f "$BASE/compose.yaml" "$@"; }

say "0/6 环境检查  [deploy-standalone.sh $VERSION]"
command -v docker >/dev/null || die "没有 docker"
docker compose version >/dev/null 2>&1 || die "没有 docker compose v2"
docker info >/dev/null 2>&1 || die "docker daemon 不可用"
[[ -d "$BASE" ]] || die "部署目录不存在: $BASE"
[[ -f "$BASE/compose.yaml" ]] || die "$BASE 下没有 compose.yaml（官方单机版目录）"
[[ -d "$FIXDIR" ]] || die "缺补丁包: $FIXDIR"
ok "部署目录 $BASE"
ok "补丁包   $FIXDIR"

say "1/6 拉官方单机版镜像"
if docker image inspect "$IMG" >/dev/null 2>&1; then
  ok "$IMG （本地已有）"
else
  for i in 1 2 3; do
    if docker pull -q "$IMG" >/dev/null 2>&1; then ok "$IMG （已拉取）"; break; fi
    warn "拉取失败（第 $i/3 次），8 秒后重试"; sleep 8
    [[ $i -eq 3 ]] && die "拉取失败: $IMG
 重试：for i in 1 2 3 4 5; do docker pull $IMG && break; sleep 10; done
 加速：docker pull ghcr.m.daocloud.io/yiyi-product/yiyi-media-standalone:$TAG && \\
       docker tag ghcr.m.daocloud.io/yiyi-product/yiyi-media-standalone:$TAG $IMG"
  done
fi

say "2/6 准备四个 jar"
JARDIR="$FIXDIR/out"
if [[ $REBUILD -eq 1 ]]; then
  warn "--rebuild：从官方镜像现取 jar 重打补丁（需要能拉 eclipse-temurin / python 镜像）"
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  cid=$(docker create "$IMG")
  for s in $SERVICES4; do docker cp "$cid:/opt/yiyi/services/$s.jar" "$tmp/$s.orig.jar" >/dev/null; done
  docker rm "$cid" >/dev/null
  for s in $SERVICES4; do
    ( cd "$FIXDIR" && SRC="$tmp/$s.orig.jar" OUT="$tmp/$s.jar" bash build.sh >"$tmp/$s.log" 2>&1 ) \
      || { tail -20 "$tmp/$s.log"; die "$s 打补丁失败"; }
    grep -q '5arg=1 6arg=1' "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 校验入口没命中"; }
    grep -q 'bind=1'        "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 绑定层没命中"; }
    ok "$s 补丁完成"
  done
  JARDIR="$tmp"
else
  for s in $SERVICES4; do
    [[ -f "$FIXDIR/out/$s.jar" ]] || die "缺 $FIXDIR/out/$s.jar（或用 --rebuild）"
  done
  ok "使用 $FIXDIR/out 里的成品 jar"
fi

say "3/6 构建补丁镜像 $PATCHED"
ctx=$(mktemp -d)
for s in $SERVICES4; do cp "$JARDIR/$s.jar" "$ctx/$s.jar"; done
cat > "$ctx/Dockerfile" <<EOF
FROM $IMG
USER root
COPY config.jar gateway.jar media.jar user.jar /opt/yiyi/services/
RUN chown yiyi:yiyi /opt/yiyi/services/*.jar
EOF
docker build -q -t "$PATCHED" -f "$ctx/Dockerfile" "$ctx" >/dev/null
rm -rf "$ctx"

for s in $SERVICES4; do
  h1=$(sha256sum "$JARDIR/$s.jar" | cut -d' ' -f1)
  h2=$(docker run --rm --entrypoint sh "$PATCHED" -c "sha256sum /opt/yiyi/services/$s.jar" | cut -d' ' -f1)
  [[ "$h1" == "$h2" ]] || die "$s 镜像内 jar 与预期不符"
  ok "$s  内层 sha256=${h1:0:16}…"
done
# storage.jar 必须原样
h_orig=$(docker run --rm --entrypoint sh "$IMG" -c 'sha256sum /opt/yiyi/services/storage.jar' | cut -d' ' -f1)
h_new=$(docker run --rm --entrypoint sh "$PATCHED" -c 'sha256sum /opt/yiyi/services/storage.jar' | cut -d' ' -f1)
[[ "$h_orig" == "$h_new" ]] || die "storage.jar 被意外改动"
ok "storage.jar 未改动"

say "4/6 前置文件（lease.jwt / jwk）"
mkdir -p "$BASE/data/license/lease" "$BASE/data/license/identity" "$BASE/config"
[[ -f "$BASE/data/license/lease/lease.jwt" ]] || {
  printf 'eyJhbGciOiJFZERTQSJ9.ZHVtbXk.c2ln' > "$BASE/data/license/lease/lease.jwt"
  warn "已补占位 lease.jwt"; }
[[ -f "$BASE/config/license-public.runtime.jwk" ]] || {
  printf '{"kty":"OKP","crv":"Ed25519","x":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}' \
    > "$BASE/config/license-public.runtime.jwk"
  warn "已补占位 jwk"; }
if [[ $EUID -eq 0 ]]; then
  chown -R 10001:999 "$BASE/data/license" 2>/dev/null || chown -R 10001:10001 "$BASE/data/license"
  chown 10001:999 "$BASE/config/license-public.runtime.jwk" 2>/dev/null || true
fi
chmod 700 "$BASE/data/license/lease" "$BASE/data/license/identity"
chmod 644 "$BASE/data/license/lease/lease.jwt" "$BASE/config/license-public.runtime.jwk"
ok "lease 目录属主 $(stat -c '%u:%g %a' "$BASE/data/license/lease")，期望 10001:*"

say "5/6 写 override 并重启"
OV="$BASE/docker-compose.override.yml"
[[ -f "$OV" ]] && { cp -a "$OV" "$OV.bak.$(date +%s)"; warn "原 override 已备份"; }
cat > "$OV" <<YAML
services:
  yiyi-media:
    image: $PATCHED
    pull_policy: never
YAML
cat "$OV"
DC up -d --no-deps --no-build yiyi-media
ok "已重启，等待就绪（最多 300 秒，单机版要顺序起 8 个服务）"

say "6/6 验收"
port=$(grep -E '^\s*-\s*"?[^"]*:\$\{YIYI_APP_PORT:-18080\}' "$BASE/compose.yaml" >/dev/null 2>&1 && echo 18080 || echo 18080)
ready=0
for i in $(seq 1 100); do
  r=$(curl -s --max-time 5 "http://127.0.0.1:${port}/api/license/status" 2>/dev/null || true)
  echo "$r" | grep -q '"state"' && { ready=1; break; }
  printf '.'; sleep 3
done
echo
if [[ $ready -eq 1 ]]; then
  echo "   $r"
  echo "$r" | grep -q '"state":"ACTIVE"' && ok "授权已放行" || die "状态不是 ACTIVE"
  echo "$r" | grep -q '"edition":"STANDALONE"' && ok "edition=STANDALONE（单机版正确）" \
    || warn "edition 不是 STANDALONE，检查 YIYI_DEPLOYMENT_MODE"
else
  DC logs --tail 50 yiyi-media
  die "300 秒内没起来，看上面的日志"
fi

cat <<EOF

──────────── 完成 ────────────
网页   http://<服务器IP>:18080
授权   http://127.0.0.1:18080/api/license/status
回滚   mv $OV $OV.off && docker compose up -d --no-deps yiyi-media
EOF

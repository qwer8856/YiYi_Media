#!/usr/bin/env bash
# deploy.sh —— YiYi Media 单机版（v1-standalone）自包含部署
#
#   ./deploy.sh                 全流程：检查 -> 生成 .env -> 建补丁镜像 -> 起栈 -> 验收
#   ./deploy.sh images          只构建补丁镜像
#   ./deploy.sh up              只起服务
#   ./deploy.sh verify          只验收
#   ./deploy.sh down            停栈（保留数据）
#   ./deploy.sh reset           停栈并清空数据（含数据库）
#
# 可选参数：
#   --dir <路径>        部署根目录（默认本脚本所在目录）
#   --tag <镜像tag>     默认 2026.12.06-191922
#   --ip <本机IP>       对外地址（默认自动探测，也可事后改 .env 的 YIYI_PUBLIC_HOST）
#   --app-port <端口>   网页端口，默认 18080
#   --play-port <端口>  播放代理端口，默认 19090
#   --rebuild           不用 out/ 里的成品 jar，改用 fix-v2/build.sh 对镜像现打
#
# 依赖：docker（含 compose v2）、curl
set -euo pipefail

VERSION="2026-12-03.1"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="$HERE"
TAG="2026.12.10-132140"
PUBLIC_IP=""
APP_PORT="18080"
PLAY_PORT="19090"
REBUILD=0
NOBUILD=0
REGISTRY=""
INFRA_ON_REG=0
SAVEDIR=""
LOADDIR=""
WITH_INFRA=0
PRUNE_OLD=0
CMD="all"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)       BASE="$(cd "$2" && pwd 2>/dev/null || echo "$2")"; shift 2 ;;
    --tag)       TAG="$2"; shift 2 ;;
    --ip)        PUBLIC_IP="$2"; shift 2 ;;
    --app-port)  APP_PORT="$2"; shift 2 ;;
    --play-port) PLAY_PORT="$2"; shift 2 ;;
    --rebuild)   REBUILD=1; shift ;;
    --no-build)  NOBUILD=1; shift ;;
    --registry)  REGISTRY="${2%/}"; shift 2 ;;
    --registry-all) REGISTRY="${2%/}"; INFRA_ON_REG=1; shift 2 ;;
    --with-infra) WITH_INFRA=1; shift ;;
    --prune-old)  PRUNE_OLD=1; shift ;;
    push)         CMD="push"; shift ;;
    save)        CMD="save"; shift ;;
    load)        CMD="load"; shift ;;
    images|up|verify|down|reset|all) CMD="$1"; shift ;;
    -h|--help)   sed -n '2,22p' "$0"; exit 0 ;;
    *) printf '未知参数: %s\n' "$1" >&2; exit 2 ;;
  esac
done

# 从已有 .env 读一个值（没有就返回空）
env_get() {
  [[ -f "$BASE/.env" ]] || return 0
  sed -n "s/^$1=//p" "$BASE/.env" 2>/dev/null | head -1
}

# save/load 的目录作为位置参数
if [[ "$CMD" == "save" ]]; then SAVEDIR="${1:-$BASE/../yiyi-images-$TAG}"; shift || true; fi
if [[ "$CMD" == "load" ]]; then LOADDIR="${1:-}"; [[ -n "$LOADDIR" ]] || { printf '用法: %s load <目录>\n' "$0" >&2; exit 2; }; shift || true; fi

IMG="ghcr.io/yiyi-product/yiyi-media-standalone:$TAG"

# 补丁镜像前缀：默认 gongjuren8856，--registry 换成自己的仓库；已有 .env 优先沿用
OUT_PREFIX="${REGISTRY:-$(env_get YIYI_IMAGE_PREFIX)}"
[[ -n "$OUT_PREFIX" ]] || OUT_PREFIX="gongjuren8856"
IMG_SUFFIX="$(env_get YIYI_IMAGE_SUFFIX)"
[[ -n "$IMG_SUFFIX" ]] || IMG_SUFFIX="$TAG"
PATCHED="$OUT_PREFIX/standalone:$IMG_SUFFIX"

# 两个基础镜像也可以换成自己的
POSTGRES_IMAGE="${YIYI_POSTGRES_IMAGE:-$(env_get YIYI_POSTGRES_IMAGE)}"
[[ -n "$POSTGRES_IMAGE" ]] || POSTGRES_IMAGE="postgres:16.4"
REDIS_IMAGE="${YIYI_REDIS_IMAGE:-$(env_get YIYI_REDIS_IMAGE)}"
[[ -n "$REDIS_IMAGE" ]] || REDIS_IMAGE="redis:7.4-alpine"
if [[ "${INFRA_ON_REG:-0}" == "1" ]]; then
  [[ -n "${YIYI_POSTGRES_IMAGE:-}" ]] || POSTGRES_IMAGE="$OUT_PREFIX/${POSTGRES_IMAGE##*/}"
  [[ -n "${YIYI_REDIS_IMAGE:-}"    ]] || REDIS_IMAGE="$OUT_PREFIX/${REDIS_IMAGE##*/}"
fi
INFRA_IMAGES="$POSTGRES_IMAGE $REDIS_IMAGE"

FIXDIR="$HERE/fix-v2"
SERVICES4="config gateway media user"

say() { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()  { printf '   \033[32m%s\033[0m\n' "$*"; }
warn(){ printf '   \033[33m%s\033[0m\n' "$*"; }
die() { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

# 主 compose + install 时生成的额外 override（本地磁盘 / FUSE）
compose_files() {
  COMPOSE_ARGS=(-f "$BASE/compose.yaml")
  [[ -f "$BASE/compose.local-disks.yaml" ]] && COMPOSE_ARGS+=(-f "$BASE/compose.local-disks.yaml")
  [[ -f "$BASE/compose.fuse.yaml" ]]        && COMPOSE_ARGS+=(-f "$BASE/compose.fuse.yaml")
  return 0
}
DC() { compose_files; docker compose --project-directory "$BASE" "${COMPOSE_ARGS[@]}" "$@"; }
rand_hex()    { openssl rand -hex "${1:-24}" 2>/dev/null || head -c "${1:-24}" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rand_b64_32() { openssl rand -base64 32 2>/dev/null | tr -d '\n'; }

# ------------------------------------------------------------------ preflight
preflight() {
  say "0/6 环境检查  [deploy.sh $VERSION / 单机版]"
  command -v docker >/dev/null || die "没有 docker"
  docker compose version >/dev/null 2>&1 || die "没有 docker compose v2"
  docker info >/dev/null 2>&1 || die "docker daemon 不可用"

  local free
  free=$(df -Pk "$BASE" | awk 'NR==2{print int($4/1024/1024)}')
  [[ "$free" -ge 20 ]] && ok "磁盘剩余 ${free}G" || warn "磁盘剩余 ${free}G，建议 ≥20G（单机版镜像 1.9G + 数据）"

  local used=() p
  for p in "$APP_PORT" "$PLAY_PORT"; do
    if grep -q ":$p " <<<"$(ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null || true)"; then used+=("$p"); fi
  done
  if [[ ${#used[@]} -gt 0 ]]; then
    die "端口被占用: ${used[*]}  —— 用 --app-port / --play-port 换端口"
  fi
  ok "端口 ${APP_PORT} / ${PLAY_PORT} 空闲"

  [[ -f "$BASE/compose.yaml" ]] || die "缺 compose.yaml"
  [[ -d "$FIXDIR" ]] || die "缺补丁包 $FIXDIR"
  ok "部署目录 $BASE"
}

# --------------------------------------------------------------------- .env
gen_env() {
  [[ -f "$BASE/.env" ]] && { ok ".env 已存在，沿用"; return; }
  say "1/6 生成 .env（密钥类只生成一次，务必备份）"
  [[ -n "$PUBLIC_IP" ]] || PUBLIC_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
  [[ -n "$PUBLIC_IP" ]] || warn "探测不到本机 IP，YIYI_PUBLIC_HOST 留空（可事后改 .env）"
  cat > "$BASE/.env" <<EOF
# 由 deploy.sh 于 $(date '+%F %T') 生成 —— 这些值一旦确定不要再改
YIYI_PUBLIC_HOST=$PUBLIC_IP
YIYI_SERVER_HOST=$PUBLIC_IP
YIYI_APP_PORT=$APP_PORT
YIYI_PLAY_AGENT_PORT=$PLAY_PORT

YIYI_DB_USER=yiyi
YIYI_DB_PASSWORD=$(rand_hex 24)
YIYI_REDIS_PASSWORD=

YIYI_SERVICE_TOKEN=$(rand_hex 32)
YIYI_NODE_TOKEN=$(rand_hex 32)
YIYI_SETUP_TOKEN=$(rand_hex 32)

# MFA 加密密钥（32 字节 base64）：丢了所有 TOTP 绑定的用户要重绑
YIYI_MFA_SECRET_KEY=$(rand_b64_32)
# 云盘凭据主密钥（32 字节 base64）：丢了已保存的网盘账号凭据永远解不开
YIYI_CREDENTIAL_MASTER_KEY=$(rand_b64_32)

# 第三方登录（留空即关闭）
YIYI_TELEGRAM_BOT_TOKEN=
YIYI_TELEGRAM_BOT_USERNAME=
YIYI_TELEGRAM_MINIAPP_URL=
YIYI_TELEGRAM_WEBHOOK_SECRET=
YIYI_TELEGRAM_WEBHOOK_URL=
YIYI_GOOGLE_CLIENT_ID=

# 官方授权服务器（不依赖，补丁已在 Java 层短路）
YIYI_LICENSE_SERVER_URL=https://license.invalid.example

# 前置反代（Caddy / Cloudflare）的出口地址，逗号分隔；不填则审计日志里的客户端 IP 是代理地址
YIYI_TRUSTED_PROXY_ADDRESSES=

# 两个大目录可单独放到别的盘；留空即用 data/ 下的默认位置
YIYI_STORAGE_MOUNT_DIR=
YIYI_PLAY_AGENT_VFS_CACHE_DIR=

# 额外本地磁盘（宿主绝对路径，空格分隔，"源:目标:ro" 可选）
YIYI_LOCAL_DISK_MOUNTS=

# 宿主 FUSE 挂载（仅原生 Linux Docker 支持，需 /dev/fuse 与 shared 传播目录）
YIYI_FUSE_ENABLED=false
YIYI_FUSE_MOUNT_DIR=/mnt/yiyi

YIYI_IMAGE_TAG=$TAG
YIYI_IMAGE_PREFIX=$OUT_PREFIX
YIYI_IMAGE_SUFFIX=$IMG_SUFFIX

# 两个基础镜像：想换成自己仓库里的，改这两行
YIYI_POSTGRES_IMAGE=$POSTGRES_IMAGE
YIYI_REDIS_IMAGE=$REDIS_IMAGE
EOF
  chmod 600 "$BASE/.env"
  ok ".env 已生成（权限 600）"
  ok "网页端口 $APP_PORT，播放端口 $PLAY_PORT"
}

# ------------------------------------------------ 本地磁盘 / FUSE 的 override
# 对应官方 install.sh 生成的 compose.local-disks.yaml 与 compose.fuse.yaml。
# 两者都是「按 .env 生成的派生文件」，不放仓库（.gitignore 已排除）。

# YIYI_LOCAL_DISK_MOUNTS：把宿主已有目录挂进容器，容器内保留相同路径（或 "源:目标[:ro]"）
gen_local_disks() {
  local mounts out
  mounts="${YIYI_LOCAL_DISK_MOUNTS:-$(env_get YIYI_LOCAL_DISK_MOUNTS)}"
  out="$BASE/compose.local-disks.yaml"
  if [[ -z "$mounts" ]]; then rm -f "$out"; return 0; fi

  local tmp; tmp=$(mktemp)
  {
    echo "# 由 deploy.sh 根据 YIYI_LOCAL_DISK_MOUNTS 生成，不要手工改"
    echo "services:"
    echo "  yiyi-media:"
    echo "    volumes:"
  } > "$tmp"

  local m src tgt ro
  for m in $mounts; do
    src="$m"; tgt="$m"; ro=false
    if [[ "$m" == *:* ]]; then src="${m%%:*}"; tgt="${m#*:}"; fi
    if [[ "$tgt" == *:ro ]]; then ro=true; tgt="${tgt%:ro}"; fi
    [[ "$src" = /* ]] || { rm -f "$tmp"; die "YIYI_LOCAL_DISK_MOUNTS 里的路径必须是绝对路径: $src"; }
    [[ -d "$src" ]]  || { rm -f "$tmp"; die "YIYI_LOCAL_DISK_MOUNTS 里的目录不存在: $src"; }
    printf '      - type: bind\n        source: %s\n        target: %s\n        read_only: %s\n' \
      "$src" "$tgt" "$ro" >> "$tmp"
  done
  mv "$tmp" "$out"
  ok "已生成 compose.local-disks.yaml（$(printf '%s\n' $mounts | wc -l) 个挂载）"
}

# YIYI_FUSE_ENABLED：开启后聚合容器拿到 SYS_ADMIN + /dev/fuse，并把宿主共享目录挂到 /mnt/yiyi
gen_fuse() {
  local on mnt out
  on="${YIYI_FUSE_ENABLED:-$(env_get YIYI_FUSE_ENABLED)}"
  out="$BASE/compose.fuse.yaml"
  if [[ "$on" != "true" ]]; then rm -f "$out"; return 0; fi

  mnt="${YIYI_FUSE_MOUNT_DIR:-$(env_get YIYI_FUSE_MOUNT_DIR)}"
  mnt="${mnt:-/mnt/yiyi}"
  [[ -d "$mnt" ]] || die "YIYI_FUSE_MOUNT_DIR 不存在: $mnt（需先 mkdir 并设 shared 传播）"
  [[ -e /dev/fuse ]] || die "宿主没有 /dev/fuse，无法启用 YIYI_FUSE_ENABLED"

  cat > "$out" <<EOF
# 由 deploy.sh 根据 YIYI_FUSE_ENABLED=true 生成，不要手工改
services:
  yiyi-media:
    cap_add:
      - SYS_ADMIN
    devices:
      - /dev/fuse
    volumes:
      - type: bind
        source: $mnt
        target: /mnt/yiyi
        bind:
          propagation: rshared
    environment:
      YIYI_FUSE_ENABLED: "true"
      YIYI_FUSE_MOUNT_DIR: /mnt/yiyi
EOF
  ok "已生成 compose.fuse.yaml（/dev/fuse + SYS_ADMIN + $mnt）"
}

# ----------------------------------------------------------------- 目录/文件
prepare_files() {
  say "2/6 建目录与前置文件"
  local D="$BASE/data" L="$BASE/data/license"
  mkdir -p "$D"/{postgres,redis,logs,config/uploads,storage/mount-data,play-agent/vfs-cache} \
           "$L"/{lease,identity}
  mkdir -p "$BASE/files"

  [[ -f "$BASE/files/lease.jwt" ]] || printf 'eyJhbGciOiJFZERTQSJ9.ZHVtbXk.c2ln' > "$BASE/files/lease.jwt"
  [[ -f "$BASE/files/license-public.jwk" ]] || \
    printf '{"kty":"OKP","crv":"Ed25519","x":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}' > "$BASE/files/license-public.jwk"

  [[ -f "$L/lease/lease.jwt" ]] || cp "$BASE/files/lease.jwt" "$L/lease/lease.jwt"

  # config 以 uid=10001(yiyi) 运行，其余服务 root。不交属主它会报
  # LICENSE_UNACTIVATED「许可证租约文件不存在」（目录进不去，isRegularFile 返回 false）。
  if [[ $EUID -eq 0 ]]; then
    chown -R 10001:999 "$L" 2>/dev/null || chown -R 10001:10001 "$L"
    chown 10001:999 "$BASE/files/license-public.jwk" 2>/dev/null || true
  else
    warn "非 root：若状态报「许可证租约文件不存在」，执行 sudo chown -R 10001:999 $L"
  fi
  chmod 700 "$L/lease" "$L/identity"
  chmod 644 "$L/lease/lease.jwt" "$BASE/files/license-public.jwk"

  ok "lease 目录 $(stat -c '%u:%g %a' "$L/lease" 2>/dev/null || echo '?')，期望 10001:*"
  warn "lease.jwt / jwk 是占位文件：补丁只看「文件存在」，不验内容"

  # 按 .env 生成两个 override（本地磁盘 / FUSE）；没配就删掉旧文件
  gen_local_disks
  gen_fuse
}

# --------------------------------------------------------------------- 镜像
pull_image() {
  local img="$1" try
  for try in 1 2 3; do
    if docker pull -q "$img" >/dev/null 2>&1; then return 0; fi
    warn "拉取失败（第 $try/3 次）: $img"
    [[ $try -lt 3 ]] && sleep 8
  done
  if [[ -n "${GHCR_MIRROR:-}" ]]; then
    local m="${GHCR_MIRROR%/}/${img#ghcr.io/}"
    warn "改走加速器: $m"
    if docker pull -q "$m" >/dev/null 2>&1; then docker tag "$m" "$img" && return 0; fi
  fi
  return 1
}

ensure_base_image() {
  say "3/6 确保官方单机版镜像"
  if docker image inspect "$IMG" >/dev/null 2>&1; then
    ok "$IMG （本地已有）"
  elif pull_image "$IMG"; then
    ok "$IMG （已拉取）"
  else
    die "拉取失败: $IMG
 重试：for i in 1 2 3 4 5; do docker pull $IMG && break; sleep 10; done
 加速：GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh"
  fi
}

build_image() {
  say "4/6 构建补丁镜像 $PATCHED"
  local JARDIR="$FIXDIR/out"

  if [[ $REBUILD -eq 1 ]]; then
    warn "--rebuild：从官方镜像现取 jar 重打补丁（需要能拉 eclipse-temurin / python 镜像）"
    local tmp cid
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    cid=$(docker create "$IMG")
    local s
    for s in $SERVICES4; do docker cp "$cid:/opt/yiyi/services/$s.jar" "$tmp/$s.orig.jar" >/dev/null; done
    docker rm "$cid" >/dev/null
    for s in $SERVICES4; do
      ( cd "$FIXDIR" && SRC="$tmp/$s.orig.jar" OUT="$tmp/$s.jar" bash build.sh >"$tmp/$s.log" 2>&1 ) \
        || { tail -20 "$tmp/$s.log"; die "$s 打补丁失败"; }
      grep -Eq '5arg=[1-9]' "$tmp/$s.log" && grep -q '6arg=1' "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 校验入口没命中"; }
      grep -q 'bind=1'        "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 绑定层没命中"; }
      ok "$s 补丁完成"
    done
    JARDIR="$tmp"
  else
    local s
    for s in $SERVICES4; do
      [[ -f "$FIXDIR/out/$s.jar" ]] || die "缺 $FIXDIR/out/$s.jar（或用 --rebuild）"
    done
    ok "使用 fix-v2/out 里的成品 jar"
  fi

  local ctx s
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
    local h1 h2
    h1=$(sha256sum "$JARDIR/$s.jar" | cut -d' ' -f1)
    h2=$(docker run --rm --entrypoint sh "$PATCHED" -c "sha256sum /opt/yiyi/services/$s.jar" | cut -d' ' -f1)
    [[ "$h1" == "$h2" ]] || die "$s 镜像内 jar 与预期不符"
    ok "$s  内层 sha256=${h1:0:16}…"
  done
  local ho hn
  ho=$(docker run --rm --entrypoint sh "$IMG" -c 'sha256sum /opt/yiyi/services/storage.jar' | cut -d' ' -f1)
  hn=$(docker run --rm --entrypoint sh "$PATCHED" -c 'sha256sum /opt/yiyi/services/storage.jar' | cut -d' ' -f1)
  [[ "$ho" == "$hn" ]] || die "storage.jar 被意外改动（它不参与授权判定，不该动）"
  ok "storage.jar 未改动（${ho:0:16}…）"
}

# ---------------------------------------------------------------------- 起
bring_up() {
  say "5/6 启动"
  docker image inspect "$PATCHED" >/dev/null 2>&1 || die "镜像不存在，先跑 ./deploy.sh images"
  DC up -d

  local port
  port=$(sed -n 's/^YIYI_APP_PORT=//p' "$BASE/.env" 2>/dev/null | head -1)
  port="${port:-$APP_PORT}"
  ok "已启动，等待就绪（单机版要顺序起 8 个服务，最多 300 秒）"
  local i ready=0
  for ((i = 1; i <= 100; i++)); do
    if grep -q '"state"' <<<"$(curl -s --max-time 4 "http://127.0.0.1:$port/api/license/status" 2>/dev/null || true)"; then
      ready=1; break
    fi
    printf '.'; sleep 3
  done
  echo
  [[ $ready -eq 1 ]] || { DC logs --tail 60 yiyi-media; die "300 秒内没起来，看上面的日志"; }
  ok "服务已响应"
}

# --------------------------------------------------------------------- 验收
verify() {
  say "6/6 验收"
  local port
  port=$(sed -n 's/^YIYI_APP_PORT=//p' "$BASE/.env" 2>/dev/null | head -1)
  port="${port:-$APP_PORT}"

  local r bad=0 i
  r=""
  for ((i = 1; i <= 20; i++)); do
    r=$(curl -s --max-time 5 "http://127.0.0.1:$port/api/license/status" 2>/dev/null || true)
    grep -q '"state"' <<<"$r" && break
    sleep 3
  done
  echo "   $r"
  grep -q '"state":"ACTIVE"' <<<"$r" || { warn "状态不是 ACTIVE"; bad=1; }
  grep -q '"edition":"STANDALONE"' <<<"$r" || { warn "edition 不是 STANDALONE，检查 YIYI_DEPLOYMENT_MODE"; bad=1; }
  [[ $bad -eq 0 ]] && ok "授权放行，edition=STANDALONE"

  local init
  init=$(curl -s --max-time 5 "http://127.0.0.1:$port/api/auth/setup/status" || true)
  echo "   初始化状态: ${init:-<无响应>}"

  cat <<EOF

──────────── 完成 ────────────
网页       http://${PUBLIC_IP:-<本机IP>}:${port}
播放代理   ${PLAY_PORT}
授权状态   http://127.0.0.1:${port}/api/license/status
配置       $BASE/.env

若 setup/status 返回 {"initialized":false}，建管理员：
  TOKEN=\$(grep '^YIYI_SETUP_TOKEN=' $BASE/.env | cut -d= -f2)
  curl -s -X POST http://127.0.0.1:${port}/api/auth/setup/init \\
    -H 'Content-Type: application/json' -H "X-YiYi-Setup-Token: \$TOKEN" \\
    -d '{"username":"admin","password":"<你的密码>","email":"admin@local","remark":"","avatarUrl":"",
         "enabled":true,"isAdmin":true,"allowDownload":true,"expiresAt":null,"mediaLibraries":[],
         "bandwidthLimitKbps":0,"maxConcurrentStreams":0,"webPlayerEnabled":true,
         "oneOneFivePlaybackMode":"DIRECT","cloudPlaybackModes":{},"cloudPlaybackPolicy":{}}'

备份（丢了不可恢复）：$BASE/.env 与 $BASE/data
EOF
}

cmd_down()  { DC down; ok "已停止，数据保留在 $BASE/data"; }
cmd_reset() {
  warn "reset 会删除容器和全部数据（数据库、上传、日志）"
  read -r -p "   确认？输入 yes: " a
  [[ "$a" == "yes" ]] || die "已取消"
  DC down -v 2>/dev/null || DC down
  rm -rf "$BASE/data"
  ok "已清空，重新 ./deploy.sh 即可"
}

# ----------------------------------------------------------- 离线包 save / load
# 导出「跑起来需要的最小集合」：补丁镜像 1 个 + 基础镜像 2 个。
# 不含官方 ghcr 原镜像——目标机用 --no-build 起，用不到。
# ---------------------------------------------------------------- 推送 / 清理
cmd_push() {
  say "推送镜像到 $OUT_PREFIX"
  local list="$PATCHED"
  [[ "${WITH_INFRA:-0}" == "1" ]] && list="$list $INFRA_IMAGES"

  local i missing=0
  for i in $list; do
    docker image inspect "$i" >/dev/null 2>&1 || { warn "本地没有 $i"; missing=1; }
  done
  [[ $missing -eq 0 ]] || die "镜像不全，先跑 ./deploy.sh images --registry $OUT_PREFIX"

  for i in $list; do
    if docker push -q "$i" >/dev/null 2>&1; then ok "pushed $i"
    else die "push 失败: $i（私有仓库请先 docker login）"; fi
  done

  if [[ "${PRUNE_OLD:-0}" == "1" ]]; then
    prune_old_images
  else
    warn "旧版本镜像仍在本地；清掉用：./deploy.sh push --prune-old"
  fi
}

# 只保留当前版本的本地镜像
prune_old_images() {
  say "清理本地旧版本镜像（保留 :$IMG_SUFFIX）"
  local line tag
  docker images --format '{{.Repository}}:{{.Tag}}' \
    | grep -E "^${OUT_PREFIX}/(config|user|media|gateway|frontend|standalone):" \
    | tr -d '\r' \
    | while read -r line; do
        tag="${line##*:}"
        [[ "$tag" == "$IMG_SUFFIX" ]] && continue
        docker rmi "$line" >/dev/null 2>&1 && ok "已删 $line" || warn "删不掉 $line（可能被容器占用）"
      done
  ok "本地只剩 :$IMG_SUFFIX"
  cat <<EOF

远端仓库的旧 tag 也要删（Docker Hub / Harbor / GHCR 各有界面或 API）。
EOF
}
image_list() {
  printf '%s\n' $INFRA_IMAGES "$PATCHED"
}

cmd_save() {
  say "导出镜像包 -> $SAVEDIR"
  local missing=0 i
  for i in $(image_list); do
    docker image inspect "$i" >/dev/null 2>&1 || { warn "本地没有 $i"; missing=1; }
  done
  [[ $missing -eq 0 ]] || die "缺镜像。先在能联网的机器上跑 ./deploy.sh images"

  mkdir -p "$SAVEDIR"
  local tar="$SAVEDIR/yiyi-standalone-images-$TAG.tar"
  # shellcheck disable=SC2046
  docker save $(image_list) -o "$tar"
  gzip -f "$tar"
  ( cd "$SAVEDIR" && sha256sum "$(basename "$tar").gz" > "$(basename "$tar").gz.sha256" )
  ok "已导出 $(du -h "$tar.gz" | cut -f1)  $tar.gz"
  cat <<EOF

拷到目标机后：
  scp $tar.gz 目标主机:/tmp/
  cd /opt/yiyi_media
  ./deploy.sh load /tmp
  ./deploy.sh up --no-build
EOF
}

cmd_load() {
  say "从 $LOADDIR 导入镜像"
  local f
  f=$(find "$LOADDIR" -maxdepth 1 -name 'yiyi-standalone-images-*.tar.gz' | head -1)
  [[ -n "$f" ]] || die "$LOADDIR 下没有 yiyi-standalone-images-*.tar.gz"
  if [[ -f "$f.sha256" ]]; then
    ( cd "$LOADDIR" && sha256sum -c "$(basename "$f").sha256" ) || die "校验失败，包可能损坏"
    ok "sha256 校验通过"
  else
    warn "没有 .sha256 文件，跳过校验"
  fi
  gunzip -c "$f" | docker load
  ok "导入完成"
  for i in $(image_list); do docker image inspect "$i" >/dev/null 2>&1 && printf '   %s\n' "$i"; done
}

case "$CMD" in
  all)    preflight; gen_env; prepare_files
          if [[ $NOBUILD -eq 1 ]]; then warn "--no-build：跳过拉取与构建"; else ensure_base_image; build_image; fi
          bring_up; verify ;;
  images) preflight; gen_env; prepare_files; ensure_base_image; build_image ;;
  up)     preflight; gen_env; prepare_files
          if [[ $NOBUILD -eq 1 ]]; then warn "--no-build：跳过拉取与构建"; else ensure_base_image; build_image; fi
          bring_up; verify ;;
  verify) verify ;;
  down)   cmd_down ;;
  reset)  cmd_reset ;;
  save)   cmd_save ;;
  load)   preflight; cmd_load ;;
  push)   preflight; gen_env; cmd_push ;;
esac

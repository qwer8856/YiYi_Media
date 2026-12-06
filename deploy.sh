#!/usr/bin/env bash
# deploy.sh —— YiYi Media v2 分布式（控制面同机）全新服务器一键部署
#
#   ./deploy.sh                 全流程：检查 -> 生成 .env -> 建镜像 -> 起服务 -> 验收
#   ./deploy.sh images          只构建补丁镜像
#   ./deploy.sh up              只起服务
#   ./deploy.sh verify          只验收
#   ./deploy.sh down            停服务（保留数据）
#
# 可选参数：
#   --dir <路径>        部署根目录（默认本脚本所在目录）
#   --tag <镜像tag>     默认 2026.12.06-191922
#   --ip <本机内网IP>   工作节点要访问的地址（默认自动探测）
#   --rebuild           不用 out/ 里的成品 jar，改用 build.sh 对当前 tag 重打补丁
#
# 依赖：docker（含 compose v2）、curl、tar；--rebuild 另需能拉 eclipse-temurin / python 镜像
set -euo pipefail

VERSION="2026-12-03.1"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="$HERE"
TAG="2026.12.06-191922"
ADVERTISE_IP=""
REBUILD=0
CMD="all"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)     BASE="$(cd "$2" && pwd 2>/dev/null || echo "$2")"; shift 2 ;;
    --tag)     TAG="$2"; shift 2 ;;
    --ip)      ADVERTISE_IP="$2"; shift 2 ;;
    --rebuild) REBUILD=1; shift ;;
    images|up|verify|down|all) CMD="$1"; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) printf '未知参数: %s\n' "$1" >&2; exit 2 ;;
  esac
done

say() { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()  { printf '   \033[32m%s\033[0m\n' "$*"; }
warn(){ printf '   \033[33m%s\033[0m\n' "$*"; }
die() { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

DC() { docker compose --project-directory "$BASE" -f "$BASE/compose.yaml" "$@"; }

rand_hex()   { openssl rand -hex "${1:-24}" 2>/dev/null || head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rand_b64_32(){ openssl rand -base64 32 2>/dev/null | tr -d '\n'; }

# ------------------------------------------------------------------ preflight
preflight() {
  say "0/6 环境检查  [deploy.sh $VERSION]"
  [[ $EUID -eq 0 ]] || warn "不是 root，若端口/目录权限报错请加 sudo"
  command -v docker >/dev/null || die "没有 docker"
  docker compose version >/dev/null 2>&1 || die "没有 docker compose v2"
  docker info >/dev/null 2>&1 || die "docker daemon 不可用"
  ok "docker 正常"

  local free
  free=$(df -Pk "$BASE" | awk 'NR==2{print int($4/1024/1024)}')
  [[ "$free" -ge 15 ]] && ok "磁盘剩余 ${free}G" || warn "磁盘剩余 ${free}G，建议 ≥15G"

  local used=()
  for p in 18080 18082 18083 18085 18086 18088 5432 6379; do
    if grep -q ":$p " <<<"$(ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null || true)"; then used+=("$p"); fi
  done
  if [[ ${#used[@]} -gt 0 ]]; then
    die "端口被占用: ${used[*]}  —— 先腾出来，或改 compose.yaml 里的端口"
  fi
  ok "端口 1808x / 5432 / 6379 空闲"

  [[ -f "$BASE/fix-v2/patch_jar2.py" ]] || die "缺 fix-v2/ 目录（补丁包）"
  ok "补丁包在 $BASE/fix-v2"
}

# --------------------------------------------------------------------- .env
gen_env() {
  [[ -f "$BASE/.env" ]] && { ok ".env 已存在，沿用"; return; }
  say "1/6 生成 .env（密钥类只生成一次，务必备份）"
  [[ -n "$ADVERTISE_IP" ]] || ADVERTISE_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
  [[ -n "$ADVERTISE_IP" ]] || die "探测不到本机 IP，用 --ip <地址> 指定"
  cat > "$BASE/.env" <<EOF
# 由 deploy.sh 于 $(date '+%F %T') 生成 —— 这些值一旦确定不要再改
YIYI_BASE=$BASE
YIYI_ADVERTISE_HOST=$ADVERTISE_IP

YIYI_DB_USER=yiyi
YIYI_DB_PASSWORD=$(rand_hex 24)

YIYI_SERVICE_TOKEN=$(rand_hex 32)
YIYI_NODE_TOKEN=$(rand_hex 32)
YIYI_SETUP_TOKEN=$(rand_hex 32)

# MFA 加密密钥（32 字节 base64）：丢了所有 TOTP 绑定的用户要重绑
YIYI_MFA_SECRET_KEY=$(rand_b64_32)
# 云盘凭据主密钥（32 字节 base64）：丢了已保存的网盘账号凭据永远解不开
YIYI_CREDENTIAL_MASTER_KEY=$(rand_b64_32)

YIYI_IMAGE_PREFIX=yiyi-free
YIYI_IMAGE_SUFFIX=1206
YIYI_BASE_TAG=$TAG
EOF
  chmod 600 "$BASE/.env"
  ok ".env 已生成（权限 600）"
  ok "ADVERTISE_HOST = $ADVERTISE_IP"
}

# ------------------------------------------------------------------- 目录/文件
prepare_files() {
  say "2/6 建目录与前置文件"
  local L="$BASE/data/license"
  mkdir -p "$BASE"/data/{postgres,redis,logs/{config,user,media,gateway},config/uploads,license/{lease,identity}}

  [[ -f "$L/lease/lease.jwt" ]] || cp "$BASE/files/lease.jwt" "$L/lease/lease.jwt"
  [[ -f "$BASE/files/license-public.jwk" ]] || die "缺 files/license-public.jwk"

  # config 镜像以 uid=10001(yiyi) 运行，其余三个服务是 root。
  # 本脚本以 root 建出来的目录默认归 root，10001 连目录都进不去，
  # config 就会报 LICENSE_UNACTIVATED「许可证租约文件不存在」。必须交属主。
  if [[ $EUID -eq 0 ]]; then
    chown -R 10001:999 "$L" 2>/dev/null || chown -R 10001:10001 "$L"
    chown 10001:999 "$BASE/files/license-public.jwk" 2>/dev/null || true
  else
    warn "非 root 运行：若 config 报「许可证租约文件不存在」，执行 sudo chown -R 10001:999 $L"
  fi
  chmod 700 "$L/lease" "$L/identity"
  chmod 644 "$L/lease/lease.jwt" "$BASE/files/license-public.jwk"

  local own
  own=$(stat -c '%u:%g %a' "$L/lease" 2>/dev/null || echo '?')
  ok "lease.jwt / license-public.jwk 就位（lease 目录 $own，期望 10001:*）"
  warn "这两个是占位文件：补丁只看「文件存在」，不验内容"
}

# --------------------------------------------------------------------- 镜像
# 拉镜像：3 次重试 + 可选镜像加速器兜底
#   GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh      # 走加速器
#   PULL_PLATFORM=linux/amd64 ./deploy.sh           # 强制平台（多架构清单解析失败时用）
pull_image() {
  local img="$1" try
  [[ -n "${PULL_PLATFORM:-}" ]] && set -- "$img" "--platform=${PULL_PLATFORM}" || set -- "$img"
  for try in 1 2 3; do
    if docker pull -q "$@" >/dev/null 2>&1; then return 0; fi
    warn "拉取失败（第 $try/3 次）: $img"
    [[ $try -lt 3 ]] && sleep 8
  done
  if [[ -n "${GHCR_MIRROR:-}" ]]; then
    local m="${GHCR_MIRROR%/}/${img#ghcr.io/}"
    warn "改走加速器: $m"
    if docker pull -q "$m" >/dev/null 2>&1; then
      docker tag "$m" "$img" && { ok "加速器拉取成功并已重打 tag"; return 0; }
    fi
  fi
  return 1
}

ensure_base_images() {
  say "3/6 确保 1203 基础镜像"
  for s in config user media gateway; do
    local img="ghcr.io/yiyi-product/yiyi-media-$s:$TAG"
    if docker image inspect "$img" >/dev/null 2>&1; then
      ok "$img （本地已有）"
    elif pull_image "$img"; then
      ok "$img （已拉取）"
    else
      die "拉取失败: $img
   网络不稳可重试，或走加速器：
     GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh
   单镜像手工拉：
     for i in 1 2 3 4 5; do docker pull $img && break; sleep 10; done"
    fi
  done
  local fe="ghcr.io/yiyi-product/yiyi-media-frontend:$TAG"
  if docker image inspect "$fe" >/dev/null 2>&1; then
    ok "$fe （本地已有）"
  elif pull_image "$fe"; then
    ok "$fe （已拉取）"
  else
    die "拉取失败: $fe"
  fi
}

build_images() {
  say "4/6 构建补丁镜像"
  local services="config user media gateway"

  if [[ $REBUILD -eq 1 ]]; then
    warn "--rebuild：用 build.sh 对 $TAG 现场打补丁"
    local tmp; tmp=$(mktemp -d)
    for s in $services; do
      local img="ghcr.io/yiyi-product/yiyi-media-$s:$TAG" cid
      cid=$(docker create "$img"); docker cp "$cid:/app/app.jar" "$tmp/$s.orig.jar" >/dev/null; docker rm "$cid" >/dev/null
      ( cd "$BASE/fix-v2" && SRC="$tmp/$s.orig.jar" OUT="$tmp/$s.jar" bash build.sh >"$tmp/$s.log" 2>&1 ) \
        || { tail -20 "$tmp/$s.log"; die "$s 打补丁失败"; }
      grep -Eq '5arg=[1-9]' "$tmp/$s.log" && grep -q '6arg=1' "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 校验入口没命中"; }
      grep -q 'bind=1'        "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 绑定层没命中"; }
      cp "$tmp/$s.jar" "$BASE/fix-v2/out/$s.jar"
      ok "$s 补丁完成"
    done
    rm -rf "$tmp"
  else
    for s in $services; do
      [[ -f "$BASE/fix-v2/out/$s.jar" ]] || die "缺 fix-v2/out/$s.jar（或用 --rebuild）"
    done
    ok "使用 fix-v2/out 里的成品 jar"
  fi

  local ctx; ctx=$(mktemp -d)
  for s in $services; do
    local img="ghcr.io/yiyi-product/yiyi-media-$s:$TAG" buser
    buser=$(docker inspect --format '{{.Config.User}}' "$img" | tr -d '\r')
    cp "$BASE/fix-v2/out/$s.jar" "$ctx/app.jar"
    if [[ -n "$buser" ]]; then
      printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\nRUN chown -R %s /app/app.jar\nUSER %s\n' \
        "$img" "$buser" "$buser" > "$ctx/Dockerfile"
    else
      printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\n' "$img" > "$ctx/Dockerfile"
    fi
    docker build -q -t "yiyi-free/$s:1206" -f "$ctx/Dockerfile" "$ctx" >/dev/null
    local h1 h2
    h1=$(sha256sum "$BASE/fix-v2/out/$s.jar" | cut -d' ' -f1)
    h2=$(docker run --rm --entrypoint sh "yiyi-free/$s:1206" -c 'sha256sum /app/app.jar' | cut -d' ' -f1)
    [[ "$h1" == "$h2" ]] || die "$s 镜像内 jar 与预期不符"
    ok "yiyi-free/$s:1206"
  done
  rm -rf "$ctx"

  # 前端：1203 官方 nginx 反代写死 127.0.0.1:18086，本方案是 host 网络，正好对上
  docker tag "ghcr.io/yiyi-product/yiyi-media-frontend:$TAG" "yiyi-free/frontend:1206"
  ok "yiyi-free/frontend:1206（官方镜像改 tag，host 网络下不需改写 nginx）"
}

# ---------------------------------------------------------------------- 起
bring_up() {
  say "5/6 启动"
  DC pull --ignore-buildable 2>/dev/null || true
  local missing=0
  for img in yiyi-free/config:1206 yiyi-free/user:1206 yiyi-free/media:1206 \
             yiyi-free/gateway:1206 yiyi-free/frontend:1206; do
    docker image inspect "$img" >/dev/null 2>&1 || { warn "缺镜像 $img"; missing=1; }
  done
  [[ $missing -eq 0 ]] || die "镜像不全，先跑 ./deploy.sh images"

  DC up -d
  ok "已启动，逐个等待四个 Java 服务就绪（每个最多 180 秒）"
  local p i got
  for p in 18085 18082 18083 18086; do
    printf '   %-6s ' "$p"
    got=0
    for ((i = 1; i <= 60; i++)); do
      if grep -q '"state"' <<<"$(curl -s --max-time 3 "http://127.0.0.1:$p/api/license/status" 2>/dev/null || true)"; then
        got=1; break
      fi
      printf '.'; sleep 3
    done
    if [[ $got -eq 1 ]]; then echo " 就绪"; else echo " 超时"; fi
  done
  [[ $got -eq 1 ]] || { DC logs --tail 40 config; die "服务未就绪，看上面的日志"; }
  ok "四个服务均已响应"
}

# --------------------------------------------------------------------- 验收
verify() {
  say "6/6 验收"
  local bad=0 p r i
  for p in 18085 18082 18083 18086; do
    printf '   %-6s ' "$p"
    r=""
    for ((i = 1; i <= 20; i++)); do
      r=$(curl -s --max-time 5 "http://127.0.0.1:$p/api/license/status" 2>/dev/null || true)
      grep -q '"state"' <<<"$r" && break
      sleep 3
    done
    echo "${r:0:150}"
    grep -q '"state":"ACTIVE"' <<<"$r" || bad=1
  done
  [[ $bad -eq 0 ]] && ok "四个服务全部 ACTIVE" || die "有服务不是 ACTIVE，见上"

  local rid
  rid=$(docker inspect yiyi-config --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n 's/^YIYI_RELEASE_ID=//p')
  echo "   YIYI_RELEASE_ID = ${rid:-<未知>}"
  [[ "$rid" == "$TAG" ]] && ok "版本正确" || warn "期望 $TAG"

  local init
  init=$(curl -s --max-time 5 http://127.0.0.1:18082/api/auth/setup/status || true)
  echo "   初始化状态: ${init:-<无响应>}"

  cat <<EOF

──────────── 完成 ────────────
网页入口   http://${ADVERTISE_HOST:-<本机IP>}:18080
授权状态   http://127.0.0.1:18085/api/license/status
初始化令牌 (cat $BASE/.env | grep SETUP_TOKEN)

若 setup/status 返回 {"initialized":false}，建管理员：
  TOKEN=\$(grep '^YIYI_SETUP_TOKEN=' $BASE/.env | cut -d= -f2)
  curl -s -X POST http://127.0.0.1:18082/api/auth/setup/init \\
    -H 'Content-Type: application/json' -H "X-YiYi-Setup-Token: \$TOKEN" \\
    -d '{"username":"admin","password":"<你的密码>","email":"admin@local","remark":"","avatarUrl":"",
         "enabled":true,"isAdmin":true,"allowDownload":true,"expiresAt":null,"mediaLibraries":[],
         "bandwidthLimitKbps":0,"maxConcurrentStreams":0,"webPlayerEnabled":true,
         "oneOneFivePlaybackMode":"DIRECT","cloudPlaybackModes":{},"cloudPlaybackPolicy":{}}'

备份（务必做，这三个丢了不可恢复）：
  $BASE/.env            MFA 密钥 / 云盘主密钥 / 服务令牌
  $BASE/data/postgres   数据库
  $BASE/data/config/uploads  用户上传
EOF
}

cmd_down() {
  DC down
  ok "已停止（数据保留在 $BASE/data）"
}

case "$CMD" in
  all)    preflight; gen_env; prepare_files; ensure_base_images; build_images; bring_up; verify ;;
  images) preflight; gen_env; prepare_files; ensure_base_images; build_images ;;
  up)     preflight; ensure_base_images; build_images; bring_up; verify ;;
  verify) verify ;;
  down)   cmd_down ;;
esac

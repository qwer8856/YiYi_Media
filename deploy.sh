#!/usr/bin/env bash
# deploy.sh —— YiYi Media v2 分布式（控制面同机）全新服务器一键部署
#
#   ./deploy.sh                 全流程：检查 -> 生成 .env -> 建镜像 -> 起服务 -> 验收
#   ./deploy.sh images          只构建补丁镜像
#   ./deploy.sh up              只起服务
#   ./deploy.sh verify          只验收
#   ./deploy.sh down            停服务（保留数据）
#   ./deploy.sh save <目录>     把本次部署要用的全部镜像导出成 tar.gz（离线包）
#   ./deploy.sh load <目录>     在目标机导入离线包里的镜像
#
# 可选参数：
#   --dir <路径>        部署根目录（默认本脚本所在目录）
#   --tag <镜像tag>     默认 2026.12.06-191922
#   --ip <本机内网IP>   工作节点要访问的地址（默认自动探测）
#   --rebuild           不用 out/ 里的成品 jar，改用 build.sh 对当前 tag 重打补丁
#   --registry <前缀>   补丁镜像改用自己的仓库/前缀，例如 registry.example.com/yiyi
#                       （默认 gongjuren8856，等价于 .env 里的 YIYI_IMAGE_PREFIX）
#   --no-build          不构建补丁镜像，直接用本地已有的（配合 save/load 离线部署）
#
# 依赖：docker（含 compose v2）、curl、tar；--rebuild 另需能拉 eclipse-temurin / python 镜像
set -euo pipefail

VERSION="2026-12-03.1"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="$HERE"
TAG="2026.12.10-132140"
ADVERTISE_IP=""
REBUILD=0
PREBUILT=""
NOBUILD=0
REGISTRY=""
SAVEDIR=""
LOADDIR=""
WITH_INFRA=0
PRUNE_OLD=0
CMD="all"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)      BASE="$(cd "$2" && pwd 2>/dev/null || echo "$2")"; shift 2 ;;
    --tag)      TAG="$2"; shift 2 ;;
    --ip)       ADVERTISE_IP="$2"; shift 2 ;;
    --rebuild)  REBUILD=1; shift ;;
    --prebuilt) PREBUILT="${2:-}"; [[ -n "$PREBUILT" ]] || { printf '!! --prebuilt 需要一个命名空间，例：--prebuilt gongjuren8856\n' >&2; exit 2; }; REGISTRY="$PREBUILT"; shift 2 ;;
    --prebuilt=*) PREBUILT="${1#*=}"; REGISTRY="$PREBUILT"; shift ;;
    --no-build) NOBUILD=1; shift ;;
    --registry) REGISTRY="${2%/}"; shift 2 ;;
    --registry-all) REGISTRY="${2%/}"; INFRA_ON_REG=1; shift 2 ;;
    --with-infra) WITH_INFRA=1; shift ;;
    --prune-old)  PRUNE_OLD=1; shift ;;
    save)       CMD="save"; shift ;;
    load)       CMD="load"; shift ;;
    push)       CMD="push"; shift ;;
    images|up|verify|down|all) CMD="$1"; shift ;;
    -h|--help)  sed -n '2,24p' "$0"; exit 0 ;;
    *) printf '未知参数: %s\n' "$1" >&2; exit 2 ;;
  esac
done

# save/load 的目录作为位置参数给
if [[ "$CMD" == "save" ]]; then SAVEDIR="${1:-$BASE/../yiyi-images-$TAG}"; shift || true; fi
if [[ "$CMD" == "load" ]]; then LOADDIR="${1:-}"; [[ -n "$LOADDIR" ]] || { printf '用法: %s load <目录>\n' "$0" >&2; exit 2; }; shift || true; fi

# 从已有 .env 读一个值（没有就返回空）
env_get() {
  [[ -f "$BASE/.env" ]] || return 0
  sed -n "s/^$1=//p" "$BASE/.env" 2>/dev/null | head -1
}

# 补丁镜像的前缀：默认 gongjuren8856，可用 --registry 换成自己的仓库。
# 已有 .env 时优先沿用里面的值，避免 save/load 与实际部署对不上。
IMG="${REGISTRY:-$(env_get YIYI_IMAGE_PREFIX)}"
[[ -n "$IMG" ]] || IMG="yiyi-crack"
IMG_SUFFIX="$(env_get YIYI_IMAGE_SUFFIX)"
# 镜像 tag 直接用官方 tag（2026.12.10-132140），避免「短版本号 vs 完整 tag」记混
[[ -n "$IMG_SUFFIX" ]] || IMG_SUFFIX="$TAG"
OFFICIAL="ghcr.io/yiyi-product"

# 三个基础镜像也可以换成自己的（镜像仓库不可达 / 完全离线时）
POSTGRES_IMAGE="${YIYI_POSTGRES_IMAGE:-$(env_get YIYI_POSTGRES_IMAGE)}"
[[ -n "$POSTGRES_IMAGE" ]] || POSTGRES_IMAGE="postgres:16.4"
REDIS_IMAGE="${YIYI_REDIS_IMAGE:-$(env_get YIYI_REDIS_IMAGE)}"
[[ -n "$REDIS_IMAGE" ]] || REDIS_IMAGE="redis:7.4-alpine"
AGENT_IMAGE="${YIYI_AGENT_IMAGE:-$(env_get YIYI_AGENT_IMAGE)}"
[[ -n "$AGENT_IMAGE" ]] || AGENT_IMAGE="python:3.11-slim"

# --registry-all：把三个基础镜像也指到同一个仓库前缀下
# （目标机连 docker.io 都不通时用这个；记得先把它们也 push 上去）
if [[ "${INFRA_ON_REG:-0}" == "1" ]]; then
  [[ -n "${YIYI_POSTGRES_IMAGE:-}" ]] || POSTGRES_IMAGE="$IMG/${POSTGRES_IMAGE##*/}"
  [[ -n "${YIYI_REDIS_IMAGE:-}"    ]] || REDIS_IMAGE="$IMG/${REDIS_IMAGE##*/}"
  [[ -n "${YIYI_AGENT_IMAGE:-}"    ]] || AGENT_IMAGE="$IMG/${AGENT_IMAGE##*/}"
fi

INFRA_IMAGES="$POSTGRES_IMAGE $REDIS_IMAGE $AGENT_IMAGE"

say() { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()  { printf '   \033[32m%s\033[0m\n' "$*"; }
warn(){ printf '   \033[33m%s\033[0m\n' "$*"; }
die() { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

# ==== 进度显示 begin ========================================================
# 拉镜像/建镜像以前是 `docker pull -q ... >/dev/null`，几分钟零输出。这里统一显示
# 「耗时 + 当前层进度」，失败才把日志打出来。
TTY=0; [[ -t 1 ]] && TTY=1
SECONDS=0
run_progress() {
  local label="$1"; shift
  local log; log="$(mktemp)"
  local t0=$SECONDS pid rc=0 last
  "$@" >"$log" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    last="$(tail -n 1 "$log" 2>/dev/null | tr -d '\r' | cut -c1-64)"
    if [[ $TTY -eq 1 ]]; then
      printf '\r   %-34s %3ds  %-64s' "$label" $((SECONDS-t0)) "$last"
    elif [[ $(( (SECONDS-t0) % 10 )) -eq 0 && $((SECONDS-t0)) -gt 0 ]]; then
      printf '   %s ... %ds %s\n' "$label" $((SECONDS-t0)) "$last"
    fi
    sleep 1
  done
  wait "$pid" || rc=$?
  [[ $TTY -eq 1 ]] && printf '\r\033[K'
  if [[ $rc -ne 0 ]]; then
    printf '   \033[31m%s\033[0m\n' "✗ $label 失败（$((SECONDS-t0))s）"
    sed -n '1,15p' "$log" | sed 's/^/      /'
    rm -f "$log"; return "$rc"
  fi
  rm -f "$log"
}
# ==== 进度显示 end ==========================================================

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

# 第三方登录（留空即关闭）
YIYI_TELEGRAM_BOT_TOKEN=
YIYI_TELEGRAM_BOT_USERNAME=
YIYI_TELEGRAM_MINIAPP_URL=
YIYI_TELEGRAM_WEBHOOK_SECRET=
YIYI_TELEGRAM_WEBHOOK_URL=
YIYI_GOOGLE_CLIENT_ID=

YIYI_IMAGE_PREFIX=$IMG
YIYI_IMAGE_SUFFIX=$IMG_SUFFIX
YIYI_BASE_TAG=$TAG

# 三个基础镜像：想换成自己仓库里的，改这三行（或部署时用环境变量覆盖）
YIYI_POSTGRES_IMAGE=$POSTGRES_IMAGE
YIYI_REDIS_IMAGE=$REDIS_IMAGE
YIYI_AGENT_IMAGE=$AGENT_IMAGE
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
  local img="$1" try short
  short="$(echo "$img" | sed 's#.*yiyi-media-##; s#.*/##')"
  [[ -n "${PULL_PLATFORM:-}" ]] && set -- "$img" "--platform=${PULL_PLATFORM}" || set -- "$img"
  for try in 1 2 3; do
    if run_progress "拉取 $short（$try/3）" docker pull "$@"; then return 0; fi
    warn "拉取失败（第 $try/3 次）: $img"
    [[ $try -lt 3 ]] && sleep 8
  done
  if [[ -n "${GHCR_MIRROR:-}" ]]; then
    local m="${GHCR_MIRROR%/}/${img#ghcr.io/}"
    warn "改走加速器: $m"
    if run_progress "镜像加速器 $short" docker pull "$m"; then
      docker tag "$m" "$img" && { ok "加速器拉取成功并已重打 tag"; return 0; }
    fi
  fi
  return 1
}

ensure_base_images() {
  say "3/6 确保 1203 基础镜像"
  for s in config user media gateway; do
    local img="$OFFICIAL/yiyi-media-$s:$TAG"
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
  local fe="$OFFICIAL/yiyi-media-frontend:$TAG"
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

  # --prebuilt <ns>：直接拉别人推好的补丁镜像，本机不打补丁（省 3 GB 拉取 + 构建时间）
  if [[ -n "${PREBUILT:-}" ]]; then
    say "4/6 使用预构建补丁镜像（$PREBUILT），跳过本地打补丁"
    for s in $services frontend; do
      local pimg="$IMG/$s:$IMG_SUFFIX"
      if run_progress "拉取 $s" docker pull "$pimg"; then ok "$pimg"; else die "拉取失败: $pimg（容器私有需先 docker login）"; fi
      if [[ "$s" != "frontend" && -f "$BASE/fix-v2/out/$s.jar" ]]; then
        local h1 h2
        h1=$(sha256sum "$BASE/fix-v2/out/$s.jar" | cut -d' ' -f1)
        h2=$(docker run --rm --entrypoint sh "$pimg" -c 'sha256sum /app/app.jar' | cut -d' ' -f1)
        [[ "$h1" == "$h2" ]] && ok "  $s 镜像内 app.jar 与 fix-v2/out 一致（${h1:0:12}）" \
                            || die "  $s 镜像内 app.jar 与 fix-v2/out 不一致（local=${h1:0:12} img=${h2:0:12}）"
      fi
    done
    return 0
  fi

  if [[ $REBUILD -eq 1 ]]; then
    warn "--rebuild：用 build.sh 对 $TAG 现场打补丁"
    local tmp; tmp=$(mktemp -d)
    for s in $services; do
      local img="$OFFICIAL/yiyi-media-$s:$TAG" cid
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
    local img="$OFFICIAL/yiyi-media-$s:$TAG" buser
    buser=$(docker inspect --format '{{.Config.User}}' "$img" | tr -d '\r')
    cp "$BASE/fix-v2/out/$s.jar" "$ctx/app.jar"
    if [[ -n "$buser" ]]; then
      printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\nRUN chown -R %s /app/app.jar\nUSER %s\n' \
        "$img" "$buser" "$buser" > "$ctx/Dockerfile"
    else
      printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\n' "$img" > "$ctx/Dockerfile"
    fi
    docker build -q -t "$IMG/$s:$IMG_SUFFIX" -f "$ctx/Dockerfile" "$ctx" >/dev/null
    local h1 h2
    h1=$(sha256sum "$BASE/fix-v2/out/$s.jar" | cut -d' ' -f1)
    h2=$(docker run --rm --entrypoint sh "$IMG/$s:$IMG_SUFFIX" -c 'sha256sum /app/app.jar' | cut -d' ' -f1)
    [[ "$h1" == "$h2" ]] || die "$s 镜像内 jar 与预期不符"
    ok "$IMG/$s:$IMG_SUFFIX"
  done
  rm -rf "$ctx"

  # 前端：官方 nginx 反代写死 127.0.0.1:18086（host 网络下正好对上，不用改）；
  # 但 1210 的 location / 会代理到 gateway 的 /_internal/portal，没配门户时 gateway 返 404，
  # 而 nginx 只把 502/503/504 回落官方 SPA —— 根路径会 404、健康检查失败。把 404 一并纳入回落。
  local fctx; fctx=$(mktemp -d)
  cat > "$fctx/Dockerfile" <<'FE'
ARG BASE
FROM ${BASE}
RUN sed -i 's|error_page 502 503 504 = @official_spa;|error_page 404 502 503 504 = @official_spa;|' /etc/nginx/conf.d/default.conf
FE
  docker build -q --build-arg BASE="$OFFICIAL/yiyi-media-frontend:$TAG" \
    -t "$IMG/frontend:$IMG_SUFFIX" -f "$fctx/Dockerfile" "$fctx" >/dev/null
  rm -rf "$fctx"
  ok "$IMG/frontend:$IMG_SUFFIX（官方镜像 + 404 回落官方 SPA）"
}

# ---------------------------------------------------------------------- 起
bring_up() {
  say "5/6 启动"
  # --no-build 时目标是完全离线：不碰仓库，镜像必须已在本地（load 进来的）
  if [[ $NOBUILD -eq 1 ]]; then
    warn "--no-build：跳过 pull，只用本地镜像"
  else
    DC pull --ignore-buildable 2>/dev/null || true
  fi
  local missing=0
  for img in $IMG/config:$IMG_SUFFIX $IMG/user:$IMG_SUFFIX $IMG/media:$IMG_SUFFIX \
             $IMG/gateway:$IMG_SUFFIX $IMG/frontend:$IMG_SUFFIX; do
    docker image inspect "$img" >/dev/null 2>&1 || { warn "缺镜像 $img"; missing=1; }
  done
  [[ $missing -eq 0 ]] || die "镜像不全，先跑 ./deploy.sh images   或   ./deploy.sh load <目录>"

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

# ----------------------------------------------------------- 离线包 save / load
# 导出的是「跑起来需要的最小集合」：
#   补丁镜像 5 个（config/user/media/gateway/frontend）
#   基础镜像 3 个（postgres / redis / python 桩）
# 不含官方 ghcr 原镜像——目标机用 --no-build 起，才不需要它们。
image_list() {
  local s out="$INFRA_IMAGES"
  for s in config user media gateway frontend; do out="$out $IMG/$s:$IMG_SUFFIX"; done
  printf '%s\n' $out
}

# ---------------------------------------------------------------- 推送 / 清理
# 只推「自己的」镜像（5 个补丁镜像），基础镜像通常已在公共仓库，不必重推；
# 要一起推就加 --with-infra
cmd_push() {
  say "推送镜像到 $IMG"
  local list=""
  local s
  for s in config user media gateway frontend; do list="$list $IMG/$s:$IMG_SUFFIX"; done
  [[ "${WITH_INFRA:-0}" == "1" ]] && list="$list $INFRA_IMAGES"

  local i missing=0
  for i in $list; do
    docker image inspect "$i" >/dev/null 2>&1 || { warn "本地没有 $i"; missing=1; }
  done
  [[ $missing -eq 0 ]] || die "镜像不全，先跑 ./deploy.sh images --registry $IMG"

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

# 只保留当前版本的本地镜像，其余同前缀的旧 tag 全删
prune_old_images() {
  say "清理本地旧版本镜像（保留 :$IMG_SUFFIX）"
  local line tag
  docker images --format '{{.Repository}}:{{.Tag}}' \
    | grep -E "^${IMG}/(config|user|media|gateway|frontend|standalone):" \
    | tr -d '\r' \
    | while read -r line; do
        tag="${line##*:}"
        [[ "$tag" == "$IMG_SUFFIX" ]] && continue
        docker rmi "$line" >/dev/null 2>&1 && ok "已删 $line" || warn "删不掉 $line（可能被容器占用）"
      done
  ok "本地只剩 :$IMG_SUFFIX"
  cat <<EOF

远端仓库的旧 tag 也要删（Docker Hub / Harbor / GHCR 都有各自的界面或 API），
例如 GHCR：
  gh api -X DELETE /user/packages/container/<包名>/versions/<版本id>
EOF
}

cmd_save() {
  say "导出镜像包 -> $SAVEDIR"
  local missing=0 i
  for i in $(image_list); do
    if ! docker image inspect "$i" >/dev/null 2>&1; then warn "本地没有 $i"; missing=1; fi
  done
  [[ $missing -eq 0 ]] || die "缺镜像。先在能联网的机器上跑 ./deploy.sh images"

  mkdir -p "$SAVEDIR"
  local tar="$SAVEDIR/yiyi-images-$TAG.tar"
  ok "共 $(image_list | wc -l) 个镜像"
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
  f=$(find "$LOADDIR" -maxdepth 1 -name 'yiyi-images-*.tar.gz' | head -1)
  [[ -n "$f" ]] || die "$LOADDIR 下没有 yiyi-images-*.tar.gz"

  if [[ -f "$f.sha256" ]]; then
    ( cd "$LOADDIR" && sha256sum -c "$(basename "$f").sha256" ) || die "校验失败，包可能损坏"
    ok "sha256 校验通过"
  else
    warn "没有 .sha256 文件，跳过校验"
  fi

  gunzip -c "$f" | docker load
  ok "导入完成，共 $(image_list | wc -l) 个镜像"
  docker images --format '{{.Repository}}:{{.Tag}}' | grep -E "^($(echo "$IMG" | sed 's/[./]/\\&/g')|postgres|redis|python)" | sort | sed 's/^/   /'
}

case "$CMD" in
  all)    preflight; gen_env; prepare_files
          if [[ $NOBUILD -eq 1 ]]; then warn "--no-build：跳过拉取与构建"; else ensure_base_images; build_images; fi
          bring_up; verify ;;
  images) preflight; gen_env; prepare_files; ensure_base_images; build_images ;;
  up)     preflight; gen_env; prepare_files
          if [[ $NOBUILD -eq 1 ]]; then warn "--no-build：跳过拉取与构建"; else ensure_base_images; build_images; fi
          bring_up; verify ;;
  verify) verify ;;
  down)   cmd_down ;;
  save)   cmd_save ;;
  load)   preflight; cmd_load ;;
  push)   preflight; gen_env; cmd_push ;;
esac

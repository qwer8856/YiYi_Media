#!/usr/bin/env bash
# deploy.sh —— YiYi Media v3-multi-host（按角色多机）自包含部署
#
# 每台机器跑一个角色，四台凑成一套：
#   control : postgres / redis / config / license-agent(桩)
#   user    : user / license-sync(桩)
#   media   : media / license-sync(桩)
#   edge    : gateway / frontend / license-sync(桩)
#
# 第一台（control）生成 .env，其它主机用 --import-env 复用同一份，保证密钥一致。
#
#   # 控制面
#   sudo ./deploy.sh --role control
#   # 其它三台（把 control 的 .env 拷过来）
#   sudo ./deploy.sh --role user  --import-env ./control.env --config-host 10.0.0.10
#   sudo ./deploy.sh --role media --import-env ./control.env --config-host 10.0.0.10
#   sudo ./deploy.sh --role edge  --import-env ./control.env --config-host 10.0.0.10
#
# 单机验证（四个角色同机）：
#   sudo ./deploy.sh --role all
#
# 子命令：images / up / verify / down
set -euo pipefail

VERSION="2026-12-03.1"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="$HERE"
ROLE="control"
IMPORT_ENV=""
SELF_IP=""
CONFIG_HOST=""
USER_HOST=""
TAG="2026.12.03-140711"
REBUILD=0
CMD="all"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --role)         ROLE="$2"; shift 2 ;;
    --import-env)   IMPORT_ENV="$2"; shift 2 ;;
    --self-ip)      SELF_IP="$2"; shift 2 ;;
    --config-host)  CONFIG_HOST="$2"; shift 2 ;;
    --user-host)    USER_HOST="$2"; shift 2 ;;
    --tag)          TAG="$2"; shift 2 ;;
    --rebuild)      REBUILD=1; shift ;;
    images|up|verify|down|all) CMD="$1"; shift ;;
    -h|--help)      sed -n '2,24p' "$0"; exit 0 ;;
    *) printf '未知参数: %s\n' "$1" >&2; exit 2 ;;
  esac
done

FIXDIR="$HERE/fix-v2"
case "$ROLE" in
  control) IMGS="config";              PORTS="18085 18088 5432 6379" ;;
  user)    IMGS="user";                PORTS="18082 18088" ;;
  media)   IMGS="media";               PORTS="18083 18088" ;;
  edge)    IMGS="gateway frontend";    PORTS="18080 18086 18088" ;;
  all)     IMGS="config user media gateway frontend"; PORTS="18080 18082 18083 18085 18086 18088 5432 6379" ;;
  *) printf '未知角色: %s（control|user|media|edge|all）\n' "$ROLE" >&2; exit 2 ;;
esac

# docker compose 只认重复的 --profile，不认逗号串
case "$ROLE" in
  all) PROFILE_ARGS="--profile control --profile user --profile media --profile edge" ;;
  *)   PROFILE_ARGS="--profile $ROLE" ;;
esac

say() { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()  { printf '   \033[32m%s\033[0m\n' "$*"; }
warn(){ printf '   \033[33m%s\033[0m\n' "$*"; }
die() { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

DC() { docker compose --project-directory "$BASE" -f "$BASE/compose.yaml" $PROFILE_ARGS "$@"; }
rand_hex()    { openssl rand -hex "${1:-24}" 2>/dev/null || head -c "${1:-24}" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rand_b64_32() { openssl rand -base64 32 2>/dev/null | tr -d '\n'; }

preflight() {
  say "0/6 环境检查  [deploy.sh $VERSION / v3-multi-host / 角色 $ROLE]"
  command -v docker >/dev/null || die "没有 docker"
  docker compose version >/dev/null 2>&1 || die "没有 docker compose v2"
  docker info >/dev/null 2>&1 || die "docker daemon 不可用"
  [[ -f "$BASE/compose.yaml" ]] || die "缺 compose.yaml"
  [[ -d "$FIXDIR" ]] || die "缺补丁包 $FIXDIR"

  local used=() p
  for p in $PORTS; do
    if ss -ltn 2>/dev/null | grep -q ":$p " || netstat -ltn 2>/dev/null | grep -q ":$p "; then used+=("$p"); fi
  done
  [[ ${#used[@]} -eq 0 ]] && ok "端口 $PORTS 空闲" || warn "端口被占用: ${used[*]}（同机跑多角色时正常）"

  [[ "$ROLE" == "control" || "$ROLE" == "all" ]] && ok "control 角色：将初始化数据库" || true
  ok "部署目录 $BASE"
}

gen_env() {
  if [[ -f "$BASE/.env" ]]; then
    ok ".env 已存在，沿用（如需重生成先删掉它）"; return
  fi
  say "1/6 生成 .env"
  [[ -n "$SELF_IP" ]] || SELF_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
  [[ -n "$SELF_IP" ]] || die "探测不到本机 IP，用 --self-ip <地址> 指定"

  if [[ -n "$IMPORT_ENV" ]]; then
    [[ -f "$IMPORT_ENV" ]] || die "找不到 --import-env 指定的文件: $IMPORT_ENV"
    cp "$IMPORT_ENV" "$BASE/.env"
    warn "已从 $IMPORT_ENV 导入密钥（保证与 control 一致）"
    # 覆盖本机相关项
    sed -i "s|^YIYI_DEPLOY_ROLE=.*|YIYI_DEPLOY_ROLE=$ROLE|" "$BASE/.env" 2>/dev/null || true
    grep -q '^YIYI_DEPLOY_ROLE=' "$BASE/.env" || echo "YIYI_DEPLOY_ROLE=$ROLE" >> "$BASE/.env"
  else
    [[ "$ROLE" == "control" || "$ROLE" == "all" ]] || \
      warn "本机不是 control 却未用 --import-env：密钥将与 control 不一致，服务间鉴权会失败"
    cat > "$BASE/.env" <<EOF
# 由 deploy.sh 于 $(date '+%F %T') 生成 —— 这些值一旦确定不要再改
# 其它主机请用 --import-env $BASE/.env 复用同一份
YIYI_DEPLOY_ROLE=$ROLE
YIYI_DEPLOYMENT_MODE=DISTRIBUTED

YIYI_DB_USER=yiyi
YIYI_DB_PASSWORD=$(rand_hex 24)
YIYI_DB_MODE=bundled
YIYI_DB_PORT=5432
YIYI_REDIS_MODE=bundled
YIYI_REDIS_PORT=6379
YIYI_REDIS_PASSWORD=

YIYI_SERVICE_TOKEN=$(rand_hex 32)
YIYI_NODE_TOKEN=$(rand_hex 32)
YIYI_SETUP_TOKEN=$(rand_hex 32)
YIYI_LICENSE_CLUSTER_TOKEN=$(rand_hex 32)

YIYI_MFA_SECRET_KEY=$(rand_b64_32)
YIYI_CREDENTIAL_MASTER_KEY=$(rand_b64_32)

YIYI_LICENSE_SERVER_URL=https://license.invalid.example
YIYI_IMAGE_TAG=$TAG
YIYI_IMAGE_PREFIX=yiyi-free
YIYI_IMAGE_SUFFIX=1203
EOF
  fi

  # 本机相关项（每次按实际值覆盖）
  local profiles="$ROLE"
  [[ "$ROLE" == "all" ]] && profiles="control,user,media,edge"
  {
    grep -v -E '^(YIYI_DEPLOY_ROLE|YIYI_ADVERTISE_HOST|YIYI_SERVER_HOST|YIYI_INFRA_BIND_HOST|COMPOSE_PROFILES|COMPOSE_FILE|YIYI_CONFIG_HOST|YIYI_USER_HOST|YIYI_IMAGE_PREFIX|YIYI_IMAGE_SUFFIX|YIYI_IMAGE_TAG)=' "$BASE/.env" || true
    echo "YIYI_DEPLOY_ROLE=$ROLE"
    echo "YIYI_SERVER_HOST=$SELF_IP"
    echo "YIYI_ADVERTISE_HOST=$SELF_IP"
    echo "YIYI_INFRA_BIND_HOST=$SELF_IP"
    echo "YIYI_CONFIG_HOST=${CONFIG_HOST:-$SELF_IP}"
    echo "YIYI_USER_HOST=${USER_HOST:-${CONFIG_HOST:-$SELF_IP}}"
    echo "COMPOSE_PROFILES=$profiles"
    echo "COMPOSE_FILE=compose.yaml"
    echo "YIYI_IMAGE_PREFIX=yiyi-free"
    echo "YIYI_IMAGE_SUFFIX=1203"
    echo "YIYI_IMAGE_TAG=$TAG"
  } > "$BASE/.env.tmp"
  mv "$BASE/.env.tmp" "$BASE/.env"
  chmod 600 "$BASE/.env"
  ok "本机地址 $SELF_IP，角色 $ROLE"
  ok ".env 已就绪（权限 600）"
  [[ "$ROLE" == "control" || "$ROLE" == "all" ]] && \
    warn "把 $BASE/.env 拷到其它主机，用 --import-env 复用"
}

prepare_files() {
  say "2/6 建目录与前置文件（角色 $ROLE）"
  local D="$BASE/data" L="$BASE/data/license"
  mkdir -p "$BASE/files" "$D/logs" "$L/lease"
  case "$ROLE" in
    control|all) mkdir -p "$D/postgres" "$D/redis" "$D/license/identity" "$D/config/uploads" ;;
  esac
  case "$ROLE" in
    user|media|edge|all) mkdir -p "$D/license/sync-state" ;;
  esac

  [[ -f "$BASE/files/lease.jwt" ]] || printf 'eyJhbGciOiJFZERTQSJ9.ZHVtbXk.c2ln' > "$BASE/files/lease.jwt"
  [[ -f "$BASE/files/license-public.jwk" ]] || \
    printf '{"kty":"OKP","crv":"Ed25519","x":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}' > "$BASE/files/license-public.jwk"
  [[ -f "$L/lease/lease.jwt" ]] || cp "$BASE/files/lease.jwt" "$L/lease/lease.jwt"

  if [[ $EUID -eq 0 ]]; then
    chown -R 10001:999 "$L" 2>/dev/null || chown -R 10001:10001 "$L"
    chown 10001:999 "$BASE/files/license-public.jwk" 2>/dev/null || true
  else
    warn "非 root：若状态报「许可证租约文件不存在」，执行 sudo chown -R 10001:999 $L"
  fi
  chmod 700 "$L/lease" 2>/dev/null || true
  chmod 644 "$L/lease/lease.jwt" "$BASE/files/license-public.jwk"
  ok "lease 目录 $(stat -c '%u:%g %a' "$L/lease" 2>/dev/null || echo '?')"
}

pull_image() {
  local img="$1" try
  for try in 1 2 3; do
    docker pull -q "$img" >/dev/null 2>&1 && return 0
    warn "拉取失败（第 $try/3 次）: $img"; [[ $try -lt 3 ]] && sleep 8
  done
  if [[ -n "${GHCR_MIRROR:-}" ]]; then
    local m="${GHCR_MIRROR%/}/${img#ghcr.io/}"
    warn "改走加速器: $m"
    docker pull -q "$m" >/dev/null 2>&1 && { docker tag "$m" "$img"; return 0; }
  fi
  return 1
}

build_images() {
  say "3/6 构建本角色需要的补丁镜像: $IMGS"
  local s img jar h1 h2 ctx JARDIR cid tmp=""
  JARDIR="$FIXDIR/out"

  if [[ $REBUILD -eq 1 ]]; then
    warn "--rebuild：从官方镜像现取 jar 重打补丁（需要能拉 ${JDK:-eclipse-temurin:21-jdk} / python 镜像）"
    tmp=$(mktemp -d)
    for s in $IMGS; do
      [[ "$s" == "frontend" ]] && continue
      img="ghcr.io/yiyi-product/yiyi-media-$s:$TAG"
      docker image inspect "$img" >/dev/null 2>&1 || pull_image "$img" || die "拉取失败: $img"
      cid=$(docker create "$img")
      docker cp "$cid:/app/app.jar" "$tmp/$s.orig.jar" >/dev/null
      docker rm "$cid" >/dev/null
      ( cd "$FIXDIR" && SRC="$tmp/$s.orig.jar" OUT="$tmp/$s.jar" bash build.sh >"$tmp/$s.log" 2>&1 ) \
        || { tail -20 "$tmp/$s.log"; die "$s 打补丁失败"; }
      grep -q '5arg=1 6arg=1' "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 校验入口没命中"; }
      grep -q 'bind=1'        "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 绑定层没命中"; }
      ok "$s 补丁完成"
    done
    JARDIR="$tmp"
  fi

  for s in $IMGS; do
    img="ghcr.io/yiyi-product/yiyi-media-$s:$TAG"
    if ! docker image inspect "$img" >/dev/null 2>&1; then
      pull_image "$img" || die "拉取失败: $img （重试或 GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh ...）"
    fi
    if [[ "$s" == "frontend" ]]; then
      docker tag "$img" "yiyi-free/frontend:1203"
      ok "frontend:1203（官方镜像改 tag，无授权判定）"
      continue
    fi
    jar="$JARDIR/$s.jar"
    [[ -f "$jar" ]] || die "缺 $jar（用 --rebuild 现打）"
    h1=$(sha256sum "$jar" | cut -d' ' -f1)
    ctx=$(mktemp -d)
    cp "$jar" "$ctx/app.jar"
    local buser; buser=$(docker inspect --format '{{.Config.User}}' "$img")
    if [[ -n "$buser" ]]; then
      printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\nRUN chown -R %s /app/app.jar\nUSER %s\n' "$img" "$buser" "$buser" > "$ctx/Dockerfile"
    else
      printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\n' "$img" > "$ctx/Dockerfile"
    fi
    docker build -q -t "yiyi-free/$s:1203" -f "$ctx/Dockerfile" "$ctx" >/dev/null
    rm -rf "$ctx"
    h2=$(docker run --rm --entrypoint sh "yiyi-free/$s:1203" -c 'sha256sum /app/app.jar' | cut -d' ' -f1)
    [[ "$h1" == "$h2" ]] || die "$s 镜像内 jar 与预期不符"
    ok "yiyi-free/$s:1203   内层 sha256=${h1:0:16}…"
  done
  [[ -n "$tmp" ]] && rm -rf "$tmp"
  docker image inspect python:3.11-slim >/dev/null 2>&1 || docker pull -q python:3.11-slim >/dev/null
  ok "license-agent/license-sync 用 python:3.11-slim 桩（已就位）"
}

bring_up() {
  say "4/6 启动（profile=$ROLE）"
  DC up -d
  ok "已启动"
}

verify() {
  say "5/6 验收（角色 $ROLE）"
  local port
  case "$ROLE" in
    control) port=18085 ;;
    user)    port=18082 ;;
    media)   port=18083 ;;
    edge|all|*) port=18080 ;;
  esac
  local r="" i
  for ((i = 1; i <= 60; i++)); do
    r=$(curl -s --max-time 5 "http://127.0.0.1:$port/api/license/status" 2>/dev/null || true)
    echo "$r" | grep -q '"state"' && break
    printf '.'; sleep 3
  done
  echo
  if echo "$r" | grep -q '"state":"ACTIVE"'; then
    ok "$r"
  else
    warn "状态: ${r:-<无响应>}"
    echo "   control 角色先起，user/media/edge 才能连上库与 config"
  fi

  say "6/6 各角色服务状态"
  DC ps --format 'table {{.Name}}\t{{.Image}}\t{{.Status}}' || true

  cat <<EOF

──────────── 完成（角色 $ROLE）────────────
control : 配置 http://<control-ip>:18085   数据库 5432 / Redis 6379
user    : http://<user-ip>:18082
media   : http://<media-ip>:18083
edge    : 网页 http://<edge-ip>:18080   网关 18086

授权状态：curl -s http://127.0.0.1:$port/api/license/status
EOF
}

cmd_down() { DC down; ok "已停止（profile=$ROLE）"; }

case "$CMD" in
  all)    preflight; gen_env; prepare_files; build_images; bring_up; verify ;;
  images) preflight; gen_env; prepare_files; build_images ;;
  up)     preflight; gen_env; prepare_files; build_images; bring_up; verify ;;
  verify) verify ;;
  down)   cmd_down ;;
esac

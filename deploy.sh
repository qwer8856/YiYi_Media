#!/usr/bin/env bash
# deploy.sh —— YiYi Media v3-multi-host（按角色多机）自包含部署
#
# 每台机器跑一个角色，四台凑成一套：
#   control : postgres / redis / config / license-agent(桩)
#   user    : user
#   media   : media
#   edge    : gateway / frontend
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
# 子命令：images / up / verify / down / upgrade
#
# 升级（每台角色主机分别执行；先 control，再 user / media / edge）：
#   sudo ./deploy.sh upgrade --role control --tag 2026.12.29-150025
#   sudo ./deploy.sh upgrade --role user    --tag 2026.12.29-150025
#   sudo ./deploy.sh upgrade --role media   --tag 2026.12.29-150025
#   sudo ./deploy.sh upgrade --role edge    --tag 2026.12.29-150025
# 回滚（镜像级；数据库不倒退）：
#   sudo ./deploy.sh upgrade --role control --rollback
# 跳过备份（--no-backup；回滚只能回镜像，Flyway 单向）：
#   sudo ./deploy.sh upgrade --role control --no-backup --tag 2026.12.29-150025
# 一条命令（自动探测最新正式版 tag，按 .env 的 YIYI_DEPLOY_ROLE）：
#   sudo ./install.sh [--fast|--no-backup|--force|--rollback|--role <角色>|<tag>]
set -euo pipefail

VERSION="2026-12-16.1"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="$HERE"
ROLE="control"
IMPORT_ENV=""
SELF_IP=""
CONFIG_HOST=""
USER_HOST=""
TAG="2026.12.29-150025"
REBUILD=0
NOBUILD=0
NO_BACKUP=0
REGISTRY=""
INFRA_ON_REG=0
SAVEDIR=""
LOADDIR=""
WITH_INFRA=0
PRUNE_OLD=0
ROLLBACK=0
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
    --no-build)     NOBUILD=1; shift ;;
    --registry)     REGISTRY="${2%/}"; shift 2 ;;
    --registry-all) REGISTRY="${2%/}"; INFRA_ON_REG=1; shift 2 ;;
    --with-infra)   WITH_INFRA=1; shift ;;
    --prune-old)    PRUNE_OLD=1; shift ;;
    --rollback)     ROLLBACK=1; shift ;;
    --no-backup)    NO_BACKUP=1; shift ;;
    push)           CMD="push"; shift ;;
    save)           CMD="save"; shift ;;
    load)           CMD="load"; shift ;;
    images|up|verify|down|upgrade|all) CMD="$1"; shift ;;
    -h|--help)      sed -n '2,30p' "$0"; exit 0 ;;
    *) printf '未知参数: %s\n' "$1" >&2; exit 2 ;;
  esac
done

# 从已有 .env 读一个值（没有就返回空）
env_get() {
  [[ -f "$BASE/.env" ]] || return 0
  # awk 取第一行后立刻退出：不用 sed | head，避免 pipefail 下 head 提前关闭管道、
  # sed 收到 SIGPIPE(141) 触发 set -e 把整个脚本中止（.env 有重复键时会到这一步）。
  awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$BASE/.env" 2>/dev/null
}
env_set() {
  local k="$1" v="$2"
  if grep -qE "^$k=" "$BASE/.env"; then
    sed -i.bak "s|^$k=.*|$k=$v|" "$BASE/.env" && rm -f "$BASE/.env.bak"
  else
    printf '%s=%s\n' "$k" "$v" >> "$BASE/.env"
  fi
}
# 2026.12.29-150025 -> 1229（短后缀，镜像名用）
derive_suffix() {
  local tag="$1"
  if [[ "$tag" =~ ^[0-9]{4}\.([0-9]{2})\.([0-9]{2})-[0-9]+$ ]]; then
    printf '%02d%02d' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))"
  else
    printf '%s' "$tag"
  fi
}

if [[ "$CMD" == "save" ]]; then SAVEDIR="${1:-$BASE/../yiyi-v3-images-$TAG}"; shift || true; fi
if [[ "$CMD" == "load" ]]; then LOADDIR="${1:-}"; [[ -n "$LOADDIR" ]] || { printf '用法: %s load <目录>\n' "$0" >&2; exit 2; }; shift || true; fi

OFFICIAL="ghcr.io/yiyi-product"

# 补丁镜像前缀：默认 gongjuren8856，--registry 换成自己的仓库；已有 .env 优先沿用
OUT_PREFIX="${REGISTRY:-$(env_get YIYI_IMAGE_PREFIX)}"
[[ -n "$OUT_PREFIX" ]] || OUT_PREFIX="gongjuren8856"
IMG_SUFFIX="$(env_get YIYI_IMAGE_SUFFIX)"
[[ -n "$IMG_SUFFIX" ]] || IMG_SUFFIX="1229"

# 三个基础镜像也可以换成自己的
POSTGRES_IMAGE="${YIYI_POSTGRES_IMAGE:-$(env_get YIYI_POSTGRES_IMAGE)}"
[[ -n "$POSTGRES_IMAGE" ]] || POSTGRES_IMAGE="postgres:16.4"
REDIS_IMAGE="${YIYI_REDIS_IMAGE:-$(env_get YIYI_REDIS_IMAGE)}"
[[ -n "$REDIS_IMAGE" ]] || REDIS_IMAGE="redis:7.4-alpine"
AGENT_IMAGE="${YIYI_AGENT_IMAGE:-$(env_get YIYI_AGENT_IMAGE)}"
[[ -n "$AGENT_IMAGE" ]] || AGENT_IMAGE="python:3.11-slim"
if [[ "${INFRA_ON_REG:-0}" == "1" ]]; then
  [[ -n "${YIYI_POSTGRES_IMAGE:-}" ]] || POSTGRES_IMAGE="$OUT_PREFIX/${POSTGRES_IMAGE##*/}"
  [[ -n "${YIYI_REDIS_IMAGE:-}"    ]] || REDIS_IMAGE="$OUT_PREFIX/${REDIS_IMAGE##*/}"
  [[ -n "${YIYI_AGENT_IMAGE:-}"    ]] || AGENT_IMAGE="$OUT_PREFIX/${AGENT_IMAGE##*/}"
fi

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
    # 用 here-string 而不是管道：pipefail 下 `ss | grep -q` 会因 grep 提前退出触发
    # SIGPIPE，把「已匹配」误判成失败（shellcheck SC2337）。
    if grep -q ":$p " <<<"$(ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null || true)"; then
      used+=("$p")
    fi
  done
  [[ ${#used[@]} -eq 0 ]] && ok "端口 $PORTS 空闲" || warn "端口被占用: ${used[*]}（同机跑多角色时正常）"

  [[ "$ROLE" == "control" || "$ROLE" == "all" ]] && ok "control 角色：将初始化数据库" || true
  ok "部署目录 $BASE"
}

gen_env() {
  say "1/6 准备 .env"
  [[ -n "$SELF_IP" ]] || SELF_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
  [[ -n "$SELF_IP" ]] || die "探测不到本机 IP，用 --self-ip <地址> 指定"

  # 三种情况：全新生成 / --import-env 覆盖 / 已有则沿用。
  # 注意：不管哪种情况，下面的「本机相关项」都会重写——否则把 control 的 .env
  # 直接 scp 到本机再跑 --role user，角色会停在 control，起错服务。
  if [[ -f "$BASE/.env" ]]; then
    local prev
    prev=$(awk -v k="YIYI_DEPLOY_ROLE" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$BASE/.env")
    ok ".env 已存在，沿用密钥（原角色 ${prev:-未知}）"
    [[ "$prev" == "$ROLE" ]] || warn "角色由 ${prev:-未知} 改为 $ROLE，将重写本机相关项"
  elif [[ -n "$IMPORT_ENV" ]]; then
    [[ -f "$IMPORT_ENV" ]] || die "找不到 --import-env 指定的文件: $IMPORT_ENV"
    cp "$IMPORT_ENV" "$BASE/.env"
    ok "已从 $IMPORT_ENV 导入密钥（保证与 control 一致）"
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
YIYI_IMAGE_PREFIX=$OUT_PREFIX
YIYI_IMAGE_SUFFIX=$IMG_SUFFIX
YIYI_POSTGRES_IMAGE=$POSTGRES_IMAGE
YIYI_REDIS_IMAGE=$REDIS_IMAGE
YIYI_AGENT_IMAGE=$AGENT_IMAGE
EOF
    ok ".env 已生成"
  fi

  # 本机相关项（每次按实际值覆盖）
  local profiles="$ROLE" dbhost
  [[ "$ROLE" == "all" ]] && profiles="control,user,media,edge"
  # postgres/redis 只发布在 YIYI_INFRA_BIND_HOST（本机内网地址）上，
  # 连 127.0.0.1 是连不通的——这也是官方 compose 里 ${YIYI_DB_HOST:-127.0.0.1}
  # 默认值在 host 网络下不可用的原因。必须显式给出可达地址。
  if [[ "$ROLE" == "control" || "$ROLE" == "all" ]]; then
    dbhost="$SELF_IP"
  else
    [[ -n "$CONFIG_HOST" ]] || warn "非 control 角色建议传 --config-host <control-ip>，否则默认连 $SELF_IP"
    dbhost="${CONFIG_HOST:-$SELF_IP}"
  fi
  {
    grep -v -E '^(YIYI_DEPLOY_ROLE|YIYI_ADVERTISE_HOST|YIYI_SERVER_HOST|YIYI_INFRA_BIND_HOST|YIYI_DB_HOST|YIYI_REDIS_HOST|COMPOSE_PROFILES|COMPOSE_FILE|YIYI_CONFIG_HOST|YIYI_USER_HOST|YIYI_IMAGE_PREFIX|YIYI_IMAGE_SUFFIX|YIYI_IMAGE_TAG|YIYI_POSTGRES_IMAGE|YIYI_REDIS_IMAGE|YIYI_AGENT_IMAGE)=' "$BASE/.env" || true
    echo "YIYI_DEPLOY_ROLE=$ROLE"
    echo "YIYI_SERVER_HOST=$SELF_IP"
    echo "YIYI_ADVERTISE_HOST=$SELF_IP"
    echo "YIYI_INFRA_BIND_HOST=$SELF_IP"
    echo "YIYI_DB_HOST=$dbhost"
    echo "YIYI_REDIS_HOST=$dbhost"
    echo "YIYI_CONFIG_HOST=${CONFIG_HOST:-$SELF_IP}"
    echo "YIYI_USER_HOST=${USER_HOST:-${CONFIG_HOST:-$SELF_IP}}"
    echo "COMPOSE_PROFILES=$profiles"
    echo "COMPOSE_FILE=compose.yaml"
    echo "YIYI_IMAGE_PREFIX=$OUT_PREFIX"
    echo "YIYI_IMAGE_SUFFIX=$IMG_SUFFIX"
    echo "YIYI_IMAGE_TAG=$TAG"
    echo "YIYI_POSTGRES_IMAGE=$POSTGRES_IMAGE"
    echo "YIYI_REDIS_IMAGE=$REDIS_IMAGE"
    echo "YIYI_AGENT_IMAGE=$AGENT_IMAGE"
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
  mkdir -p "$BASE/files" "$BASE/config" "$L/lease"

  # 日志目录必须预先建好并交属主：Docker 会自动建，但建成 root:root 755，
  # 而 config 以 uid 10001 运行，写不进去就会起不来。
  local lg d
  case "$ROLE" in
    control) lg="config" ;;
    user)    lg="user" ;;
    media)   lg="media" ;;
    edge)    lg="gateway" ;;
    all)     lg="config user media gateway" ;;
  esac
  for d in $lg; do mkdir -p "$D/logs/$d"; done

  case "$ROLE" in
    control|all) mkdir -p "$D/postgres" "$D/redis" "$D/license/identity" "$D/config/uploads" ;;
  esac

  [[ -f "$BASE/files/lease.jwt" ]] || printf 'eyJhbGciOiJFZERTQSJ9.ZHVtbXk.c2ln' > "$BASE/files/lease.jwt"
  [[ -f "$BASE/files/license-public.jwk" ]] || \
    printf '{"kty":"OKP","crv":"Ed25519","x":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}' > "$BASE/files/license-public.jwk"

  # compose 挂的是 ./config/license-public.runtime.jwk（官方 v3 布局）。
  # 这个文件不存在时 Docker 会把源路径建成**目录**，挂到
  # /etc/yiyi/license-public.jwk 后 Files.isRegularFile() 为 false。
  [[ -f "$BASE/config/license-public.runtime.jwk" ]] || \
    cp "$BASE/files/license-public.jwk" "$BASE/config/license-public.runtime.jwk"

  [[ -f "$L/lease/lease.jwt" ]] || cp "$BASE/files/lease.jwt" "$L/lease/lease.jwt"

  if [[ $EUID -eq 0 ]]; then
    chown -R 10001:999 "$L" 2>/dev/null || chown -R 10001:10001 "$L"
    chown -R 10001:999 "$D/logs" 2>/dev/null || chown -R 10001:10001 "$D/logs"
    chown -R 10001:999 "$D/config/uploads" 2>/dev/null || true
    chown 10001:999 "$BASE/config/license-public.runtime.jwk" 2>/dev/null || true
  else
    warn "非 root：若状态报「许可证租约文件不存在」，执行 sudo chown -R 10001:999 $L"
  fi
  chmod 700 "$L/lease" 2>/dev/null || true
  chmod 644 "$L/lease/lease.jwt" "$BASE/config/license-public.runtime.jwk"

  ok "lease 目录 $(stat -c '%u:%g %a' "$L/lease" 2>/dev/null || echo '?')"
  ok "日志目录 $D/logs/{$lg}"
  ok "jwk $BASE/config/license-public.runtime.jwk"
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
  local s img jar h1 h2 ctx JARDIR cid tmp="" built_for=""
  JARDIR="$FIXDIR/out"

  # 预构建 jar 只在 BUILT_FOR 与目标 tag 一致时使用，否则自动改为现打补丁
  [[ -f "$FIXDIR/out/BUILT_FOR" ]] && built_for="$(tr -d '\r\n' < "$FIXDIR/out/BUILT_FOR")"
  if [[ $REBUILD -eq 0 && "$built_for" != "$TAG" ]]; then
    warn "fix-v2/out 版本=${built_for:-<无>} 与目标 $TAG 不一致 → 改为从官方镜像现打补丁"
    REBUILD=1
  fi

  if [[ $REBUILD -eq 1 ]]; then
    warn "--rebuild：从官方镜像现取 jar 重打补丁（需要能拉 ${JDK:-eclipse-temurin:21-jdk} / python 镜像）"
    tmp=$(mktemp -d)
    for s in $IMGS; do
      [[ "$s" == "frontend" ]] && continue
      img="$OFFICIAL/yiyi-media-$s:$TAG"
      docker image inspect "$img" >/dev/null 2>&1 || pull_image "$img" || die "拉取失败: $img"
      cid=$(docker create "$img")
      docker cp "$cid:/app/app.jar" "$tmp/$s.orig.jar" >/dev/null
      docker rm "$cid" >/dev/null
      ( cd "$FIXDIR" && SRC="$tmp/$s.orig.jar" OUT="$tmp/$s.jar" bash build.sh >"$tmp/$s.log" 2>&1 ) \
        || { tail -20 "$tmp/$s.log"; die "$s 打补丁失败"; }
      grep -Eq '5arg=[1-9]' "$tmp/$s.log" && grep -q '6arg=1' "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 校验入口没命中"; }
      grep -q 'bind=1'        "$tmp/$s.log" || { tail -20 "$tmp/$s.log"; die "$s 绑定层没命中"; }
      ok "$s 补丁完成"
    done
    JARDIR="$tmp"
  fi

  for s in $IMGS; do
    img="$OFFICIAL/yiyi-media-$s:$TAG"
    if ! docker image inspect "$img" >/dev/null 2>&1; then
      pull_image "$img" || die "拉取失败: $img （重试或 GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh ...）"
    fi
    if [[ "$s" == "frontend" ]]; then
      # 官方 nginx 的 location / 会代理到 gateway 的 /_internal/portal，未配门户时
      # gateway 返回 404，而 nginx 只把 502/503/504 回落官方 SPA —— 根路径会 404、
      # 健康检查失败。这里把 404 一并纳入回落。
      local fctx
      fctx=$(mktemp -d)
      cat > "$fctx/Dockerfile" <<'FE'
ARG BASE
FROM ${BASE}
RUN sed -i 's|error_page 502 503 504 = @official_spa;|error_page 404 502 503 504 = @official_spa;|' /etc/nginx/conf.d/default.conf
FE
      docker build -q --build-arg BASE="$img" -t "$OUT_PREFIX/frontend:$IMG_SUFFIX" -f "$fctx/Dockerfile" "$fctx" >/dev/null \
        || { rm -rf "$fctx"; die "构建 frontend 失败"; }
      rm -rf "$fctx"
      ok "$OUT_PREFIX/frontend:$IMG_SUFFIX（官方镜像 + 404 回落官方 SPA）"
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
    docker build -q -t "$OUT_PREFIX/$s:$IMG_SUFFIX" -f "$ctx/Dockerfile" "$ctx" >/dev/null
    rm -rf "$ctx"
    h2=$(docker run --rm --entrypoint sh "$OUT_PREFIX/$s:$IMG_SUFFIX" -c 'sha256sum /app/app.jar' | cut -d' ' -f1)
    [[ "$h1" == "$h2" ]] || die "$s 镜像内 jar 与预期不符"
    ok "$OUT_PREFIX/$s:$IMG_SUFFIX   内层 sha256=${h1:0:16}…"
  done
  [[ -n "$tmp" ]] && rm -rf "$tmp"
  docker image inspect "$AGENT_IMAGE" >/dev/null 2>&1 || docker pull -q "$AGENT_IMAGE" >/dev/null
  ok "license-agent 用 $AGENT_IMAGE 桩（已就位）"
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
    grep -q '"state"' <<<"$r" && break
    printf '.'; sleep 3
  done
  echo
  if grep -q '"state":"ACTIVE"' <<<"$r"; then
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

# ----------------------------------------------------------- 离线包 save / load
# 本角色要的东西：角色对应的补丁镜像 + 该角色会用到的基础镜像
# ---------------------------------------------------------------- 推送 / 清理
# 只推本角色需要的应用镜像；--with-infra 连基础镜像一起推
cmd_push() {
  say "推送镜像到 $OUT_PREFIX（角色 $ROLE）"
  local s list=""
  for s in $IMGS; do list="$list $OUT_PREFIX/$s:$IMG_SUFFIX"; done
  if [[ "${WITH_INFRA:-0}" == "1" ]]; then
    case "$ROLE" in
      control|all) list="$list $POSTGRES_IMAGE $REDIS_IMAGE" ;;
    esac
    list="$list $AGENT_IMAGE"
  fi

  local i missing=0
  for i in $list; do
    docker image inspect "$i" >/dev/null 2>&1 || { warn "本地没有 $i"; missing=1; }
  done
  [[ $missing -eq 0 ]] || die "镜像不全，先跑 ./deploy.sh images --registry $OUT_PREFIX --role $ROLE"

  for i in $list; do
    if docker push -q "$i" >/dev/null 2>&1; then ok "pushed $i"
    else die "push 失败: $i（私有仓库请先 docker login）"; fi
  done

  if [[ "${PRUNE_OLD:-0}" == "1" ]]; then
    prune_old_images
  else
    warn "旧版本镜像仍在本地；清掉用：./deploy.sh push --prune-old --role $ROLE"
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
  local s out=""
  for s in $IMGS; do out="$out $OUT_PREFIX/$s:$IMG_SUFFIX"; done
  case "$ROLE" in
    control|all) out="$out $POSTGRES_IMAGE $REDIS_IMAGE" ;;
  esac
  out="$out $AGENT_IMAGE"
  printf '%s\n' $out
}

cmd_save() {
  say "导出镜像包 -> $SAVEDIR  （角色 $ROLE）"
  local missing=0 i
  for i in $(image_list); do
    docker image inspect "$i" >/dev/null 2>&1 || { warn "本地没有 $i"; missing=1; }
  done
  [[ $missing -eq 0 ]] || die "缺镜像。先在能联网的机器上跑 ./deploy.sh images"

  mkdir -p "$SAVEDIR"
  local tar="$SAVEDIR/yiyi-v3-$ROLE-images-$TAG.tar"
  # shellcheck disable=SC2046
  docker save $(image_list) -o "$tar"
  gzip -f "$tar"
  ( cd "$SAVEDIR" && sha256sum "$(basename "$tar").gz" > "$(basename "$tar").gz.sha256" )
  ok "已导出 $(du -h "$tar.gz" | cut -f1)  $tar.gz"
  cat <<EOF

目标机（同角色 $ROLE）：
  ./deploy.sh load /tmp --role $ROLE
  ./deploy.sh up --role $ROLE --no-build

注意：每个角色导出的包不一样，要按角色分别导出。
EOF
}

cmd_load() {
  say "从 $LOADDIR 导入镜像（角色 $ROLE）"
  local f
  f=$(find "$LOADDIR" -maxdepth 1 -name "yiyi-v3-$ROLE-images-*.tar.gz" | head -1)
  [[ -n "$f" ]] || f=$(find "$LOADDIR" -maxdepth 1 -name 'yiyi-v3-*-images-*.tar.gz' | head -1)
  [[ -n "$f" ]] || die "$LOADDIR 下没有 yiyi-v3-*-images-*.tar.gz"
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

# ---------------------------------------------------------------- 升级 / 回滚
cmd_upgrade() {
  [[ -f "$BASE/.env" ]] || die "缺 .env（全新部署请用 ./deploy.sh --role ...）"
  local CUR_TAG CUR_SUFFIX PREV_TAG PREV_SUFFIX STAMP BAK DBU s
  CUR_TAG="$(env_get YIYI_IMAGE_TAG)"; CUR_TAG="${CUR_TAG:-$(env_get YIYI_IMAGE_SUFFIX)}"
  CUR_SUFFIX="$(env_get YIYI_IMAGE_SUFFIX)"

  if [[ "$ROLLBACK" -eq 1 ]]; then
    say "回滚（角色 $ROLE）"
    [[ -f "$BASE/data/upgrade-state.env" ]] || die "缺 data/upgrade-state.env（没做过 upgrade？）"
    PREV_TAG="$(awk -v k="PREV_TAG" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$BASE/data/upgrade-state.env")"
    PREV_SUFFIX="$(awk -v k="PREV_SUFFIX" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$BASE/data/upgrade-state.env")"
    [[ -n "$PREV_TAG" && -n "$PREV_SUFFIX" ]] || die "state 里没有 PREV_TAG/PREV_SUFFIX"
    for s in $IMGS; do
      docker image inspect "$OUT_PREFIX/$s:rollback-$PREV_TAG" >/dev/null 2>&1 \
        || die "缺回滚镜像 $OUT_PREFIX/$s:rollback-$PREV_TAG"
      docker tag "$OUT_PREFIX/$s:rollback-$PREV_TAG" "$OUT_PREFIX/$s:$PREV_SUFFIX"
      ok "回滚镜像 $OUT_PREFIX/$s:$PREV_SUFFIX（来自 rollback-$PREV_TAG）"
    done
    env_set YIYI_IMAGE_TAG "$PREV_TAG"
    env_set YIYI_IMAGE_SUFFIX "$PREV_SUFFIX"
    DC up -d
    ok "已切回 $PREV_TAG（数据未动；Flyway 不倒退）"
    return 0
  fi

  say "升级（角色 $ROLE）：${CUR_TAG:-<未知>} -> $TAG"
  [[ -n "$CUR_TAG" && -n "$CUR_SUFFIX" ]] || die ".env 缺少 YIYI_IMAGE_TAG / YIYI_IMAGE_SUFFIX"
  IMG_SUFFIX="$(derive_suffix "$TAG")"
  if [[ "$NO_BACKUP" == "1" ]]; then
    say "备份（--no-backup：跳过）"
    warn "按 --no-backup 跳过 env/license/pg.sql 备份 —— 回滚只能回镜像；Flyway 单向，数据库回退需自行提前备份"
    STAMP="nobackup-$(date +%Y%m%d-%H%M%S)"
  else
  STAMP="$(date +%Y%m%d-%H%M%S)"; BAK="$BASE/backups/$STAMP"
  mkdir -p "$BAK"
  cp "$BASE/.env" "$BAK/env.bak"; chmod 600 "$BAK/env.bak"
  if [[ -d "$BASE/data/license" ]]; then
    tar czf "$BAK/license.tar.gz" -C "$BASE/data" license 2>/dev/null || true
  fi
  if [[ "$ROLE" == "control" || "$ROLE" == "all" ]]; then
    DBU="$(env_get YIYI_DB_USER)"; DBU="${DBU:-yiyi}"
    if [[ -n "$(DC ps -q postgres 2>/dev/null || true)" ]]; then
      DC exec -T postgres pg_dumpall -U "$DBU" > "$BAK/pg.sql" \
        || die "pg_dumpall 失败 —— 已中止，线上未改动"
      ok "备份 pg.sql + env.bak + license.tar.gz -> backups/$STAMP"
    else
      warn "postgres 未运行，跳过数据库 dump（备份在 backups/$STAMP）"
    fi
  else
    ok "备份 env.bak + license.tar.gz -> backups/$STAMP（数据库备份在 control 上做）"
  fi
  fi

  # 旧镜像留回滚标签
  for s in $IMGS; do
    if docker image inspect "$OUT_PREFIX/$s:$CUR_SUFFIX" >/dev/null 2>&1; then
      docker tag "$OUT_PREFIX/$s:$CUR_SUFFIX" "$OUT_PREFIX/$s:rollback-$CUR_TAG"
      ok "回滚镜像 $OUT_PREFIX/$s:rollback-$CUR_TAG"
    else
      warn "本地没有旧镜像 $OUT_PREFIX/$s:$CUR_SUFFIX（跳过回滚标签）"
    fi
  done

  prepare_files
  build_images
  env_set YIYI_IMAGE_TAG "$TAG"
  env_set YIYI_IMAGE_SUFFIX "$IMG_SUFFIX"
  env_set YIYI_IMAGE_PREFIX "$OUT_PREFIX"
  bring_up
  verify
  printf 'PREV_TAG=%s\nPREV_SUFFIX=%s\nCUR_TAG=%s\nCUR_SUFFIX=%s\nSTAMP=%s\n' \
    "$CUR_TAG" "$CUR_SUFFIX" "$TAG" "$IMG_SUFFIX" "$STAMP" > "$BASE/data/upgrade-state.env"
  if [[ "$NO_BACKUP" == "1" ]]; then ok "升级完成：$CUR_TAG -> $TAG（--no-backup：本次未备份）"; else ok "升级完成：$CUR_TAG -> $TAG（备份 backups/$STAMP）"; fi
}

case "$CMD" in
  all)    preflight; gen_env; prepare_files
          if [[ $NOBUILD -eq 1 ]]; then warn "--no-build：跳过拉取与构建"; else build_images; fi
          bring_up; verify ;;
  images) preflight; gen_env; prepare_files; build_images ;;
  up)     preflight; gen_env; prepare_files
          if [[ $NOBUILD -eq 1 ]]; then warn "--no-build：跳过拉取与构建"; else build_images; fi
          bring_up; verify ;;
  verify) verify ;;
  down)   cmd_down ;;
  save)   preflight; cmd_save ;;
  load)   preflight; cmd_load ;;
  push)   preflight; gen_env; cmd_push ;;
  upgrade) preflight; cmd_upgrade ;;
esac

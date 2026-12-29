#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# install.sh —— v3 仿官方 install.sh 的升级脚本：拉新镜像 → 重建本角色容器 → 等健康 → 验收
#
#   sudo ./install.sh                    # 升级到最新：docker pull gongjuren8856/<svc>:latest → up -d（和官方一样用 :latest）
#   sudo ./install.sh 2026.12.27-155100  # 升级到指定版本 tag（必须已发布在 gongjuren8856）
#   sudo ./install.sh --rollback         # 切回上一次 ./install.sh 记录的旧版本（镜像级；数据不动）
#   ./install.sh --role control          # 覆盖角色（默认读 .env 的 YIYI_DEPLOY_ROLE：control|user|media|edge|all）
#   ./install.sh --help
#
# 和官方 install.sh 一样：不备份、不在本机打补丁、不动 data/；只做 pull → 改 .env → docker compose up -d → 等 ACTIVE。
# 多机部署时每台角色主机各跑一次（建议顺序 control → user → media → edge；同机验证用 --role all）。
# 官方发新版本后，需要维护者先同步并把新版本打成 :latest 推到 gongjuren8856；没同步前这里拉到的是上一版补丁镜像。
# 要“体检 / 先备份 / 本机重打补丁”，用 ./deploy.sh upgrade --role <角色> --tag <tag>（本脚本不转发它）。
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
cd "$(dirname "$0")"
BASE="$(pwd)"
HUB="gongjuren8856"
TAG_RE='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}$'

say(){ printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok(){  printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn(){ printf '   \033[33m!\033[0m %s\n' "$*"; }
die(){ printf '\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

[[ -f .env ]] || die "当前目录没有 .env：还没部署过。全新安装请看 README 的 deploy.sh 用法"
[[ -f compose.yaml ]] || die "缺 compose.yaml"
command -v docker >/dev/null 2>&1 || die "找不到 docker"
docker compose version >/dev/null 2>&1 || die "需要 docker compose v2"

env_get(){ awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' .env 2>/dev/null || true; }
env_set(){
  local k="$1" v="$2"
  if grep -qE "^$k=" .env; then sed -i.bak "s|^$k=.*|$k=$v|" .env && rm -f .env.bak
  else printf '%s=%s\n' "$k" "$v" >> .env; fi
}
state_get(){ awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$STATE" 2>/dev/null || true; }

wait_active(){
  local ports="$1" timeout="${2:-240}" deadline p r all
  deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    all=1
    for p in $ports; do
      r="$(curl -s --max-time 4 "http://127.0.0.1:$p/api/license/status" 2>/dev/null || true)"
      if ! grep -q '"state":"ACTIVE"' <<<"$r"; then all=0; break; fi
    done
    if [[ "$all" == "1" ]]; then return 0; fi
    sleep 3
  done
  return 1
}

ROLE="$(env_get YIYI_DEPLOY_ROLE)"; [[ -n "$ROLE" ]] || ROLE="all"
MODE="upgrade"; TARGET="latest"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rollback) MODE="rollback"; shift ;;
    --role) ROLE="${2:-}"; [[ -n "$ROLE" ]] || die "--role 需要一个角色（control|user|media|edge|all）"; shift 2 ;;
    --role=*) ROLE="${1#*=}"; shift ;;
    -h|--help) sed -n '2,16p' "$0" | sed -E 's/^# ?//'; exit 0 ;;
    -*) die "未知参数: $1（用法：./install.sh [tag] | --rollback | --role <角色> | --help）" ;;
    *) if [[ "$1" =~ $TAG_RE ]]; then TARGET="$1"; else die "tag 格式不对: $1（应形如 2026.12.27-155100；不带参数 = latest）"; fi; shift ;;
  esac
done

case "$ROLE" in
  control) SVCS="config";                             PORTS="18085";           PROFILES=(control) ;;
  user)    SVCS="user";                               PORTS="18082";           PROFILES=(user) ;;
  media)   SVCS="media";                              PORTS="18083";           PROFILES=(media) ;;
  edge)    SVCS="gateway frontend";                   PORTS="18080 18086";     PROFILES=(edge) ;;
  all)     SVCS="config user media gateway frontend"; PORTS="18085 18082 18083 18086"; PROFILES=(control user media edge) ;;
  *) die "未知角色: $ROLE（应为 control|user|media|edge|all）" ;;
esac
PROF_ARGS=(); for pr in "${PROFILES[@]}"; do PROF_ARGS+=(--profile "$pr"); done
DC=(docker compose --project-directory "$BASE" -f "$BASE/compose.yaml" --env-file "$BASE/.env")
STATE="$BASE/data/install-state.env"

# ---------------------------------------------------------------- 回滚（镜像级）
if [[ "$MODE" == "rollback" ]]; then
  [[ -f "$STATE" ]] || die "没有 $STATE：还没用 ./install.sh 升级过，没有可回滚的记录"
  P_PREFIX="$(state_get PREV_PREFIX)"; P_SUFFIX="$(state_get PREV_SUFFIX)"; P_TAG="$(state_get PREV_TAG)"
  [[ -n "$P_PREFIX" && -n "$P_SUFFIX" ]] || die "$STATE 内容不完整，无法回滚"
  say "回滚（镜像级，角色 $ROLE）：切回 ${P_PREFIX}/*:${P_SUFFIX}（安装前版本 ${P_TAG}）"
  env_set YIYI_IMAGE_PREFIX "$P_PREFIX"; env_set YIYI_IMAGE_SUFFIX "$P_SUFFIX"; env_set YIYI_IMAGE_TAG "${P_TAG:-$P_SUFFIX}"
  ok ".env 已切回（旧镜像应还在本机；如果被清理过会拉不到，报错即停）"
  "${DC[@]}" "${PROF_ARGS[@]}" up -d || die "docker compose up -d 失败 —— 看 docker compose ps / logs"
  if wait_active "$PORTS" 240; then ok "回滚后角色 $ROLE 的服务 ACTIVE（Flyway 不会倒退，数据未动）"; exit 0
  else die "回滚后等待超时 —— 看 docker compose ps / logs"; fi
fi

# ---------------------------------------------------------------- 升级
CUR_PREFIX_EFF="$(env_get YIYI_IMAGE_PREFIX)"; CUR_PREFIX_EFF="${CUR_PREFIX_EFF:-gongjuren8856}"
CUR_SUFFIX="$(env_get YIYI_IMAGE_SUFFIX)"
CUR_TAG="$(env_get YIYI_IMAGE_TAG)"; [[ -n "$CUR_TAG" ]] || CUR_TAG="${CUR_SUFFIX:-<未知>}"
say "升级模式：直接拉补丁镜像（不备份、不在本机打补丁）"
say "本机角色: $ROLE   当前: ${CUR_PREFIX_EFF}/*:${CUR_SUFFIX:-<未知>}（${CUR_TAG}）   目标: ${HUB}/*:${TARGET}"

say "1/3 拉取本角色需要的补丁镜像"
for s in $SVCS; do
  docker pull "${HUB}/${s}:${TARGET}" >/dev/null 2>&1 || die "拉取失败: ${HUB}/${s}:${TARGET} —— 这个 tag 可能还没发布到 Docker Hub（官方新版本需要先同步并推 :latest）；线上未改动"
  ok "${HUB}/${s}:${TARGET}"
done

say "2/3 记录当前版本并切换 .env"
mkdir -p "$BASE/data"
printf 'PREV_PREFIX=%s\nPREV_SUFFIX=%s\nPREV_TAG=%s\n' "$CUR_PREFIX_EFF" "$CUR_SUFFIX" "$CUR_TAG" > "$STATE"
env_set YIYI_IMAGE_PREFIX "$HUB"
env_set YIYI_IMAGE_TAG "$TARGET"
env_set YIYI_IMAGE_SUFFIX "$TARGET"
ok ".env → YIYI_IMAGE_PREFIX=$HUB  YIYI_IMAGE_TAG=$TARGET  YIYI_IMAGE_SUFFIX=$TARGET"
ok "旧版本记录: data/install-state.env（要切回：./install.sh --rollback）"

say "3/3 重建本角色容器并等待健康（角色 $ROLE；data/ 原地不动）"
"${DC[@]}" "${PROF_ARGS[@]}" up -d || die "docker compose up -d 失败 —— 看 docker compose ps / logs；要切回：./install.sh --rollback"
if wait_active "$PORTS" 240; then
  for p in $PORTS; do r="$(curl -s --max-time 5 "http://127.0.0.1:$p/api/license/status" || true)"; printf '   %s  %s\n' "$p" "${r:0:100}"; done
  ok "角色 $ROLE 的服务 ACTIVE"
  printf '\n   升级完成：%s -> %s（%s/*:%s，角色 %s）\n' "$CUR_TAG" "$TARGET" "$HUB" "$TARGET" "$ROLE"
  printf '   回滚：./install.sh --rollback    需要体检/备份：./deploy.sh upgrade --role %s --tag <tag>\n' "$ROLE"
else
  "${DC[@]}" "${PROF_ARGS[@]}" ps || true
  die "等待超时：服务未全部 ACTIVE。看 docker compose logs；或切回：./install.sh --rollback"
fi

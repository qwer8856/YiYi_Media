#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# install.sh —— 单机版仿官方 install.sh 的升级脚本：拉新镜像 → 重建容器 → 等健康 → 验收
#
#   ./install.sh                      # 升级到最新：docker pull gongjuren8856/standalone:latest → up -d（和官方一样用 :latest）
#   ./install.sh 2026.12.29-150025    # 升级到指定版本 tag（该 tag 必须已发布在 gongjuren8856）
#   ./install.sh --rollback           # 切回上一次 ./install.sh 记录的旧版本（镜像级；数据不动）
#   ./install.sh --help
#
# 和官方 install.sh 一样：不备份、不在本机打补丁、不动 data/；只做 pull → 改 .env → docker compose up -d → 等 ACTIVE。
# 官方拉的是 ghcr.io/yiyi-product/yiyi-media-standalone:latest 官方聚合镜像（授权校验还在，会把补丁部署打回未授权）；
# 这里拉的是我们自己推到 Docker Hub 的补丁聚合镜像 gongjuren8856/standalone:<tag>（4 个业务 jar 已换成补丁版）。
# 官方发新版本后，需要维护者先同步并把新版本打成 :latest 推到 gongjuren8856；没同步前这里拉到的是上一版补丁镜像。
# 要“体检 / 先备份 / 本机重打补丁”，用 ./upgrade-standalone.sh（本脚本不转发它）。
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
cd "$(dirname "$0")"
BASE="$(pwd)"
HUB="gongjuren8856"
IMG="$HUB/standalone"
TAG_RE='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}$'

say(){ printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok(){  printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn(){ printf '   \033[33m!\033[0m %s\n' "$*"; }
die(){ printf '\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

[[ -f .env ]] || die "当前目录没有 .env：全新安装请先跑 ./deploy.sh；升级请在部署目录（有 .env）里运行 ./install.sh"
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

APP_PORT="$(env_get YIYI_APP_PORT)"; APP_PORT="${APP_PORT:-18080}"

wait_active(){
  local timeout r deadline
  timeout="${1:-240}"
  deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    r="$(curl -s --max-time 4 "http://127.0.0.1:${APP_PORT}/api/license/status" 2>/dev/null || true)"
    if grep -q '"state":"ACTIVE"' <<<"$r" && grep -q '"edition":"STANDALONE"' <<<"$r"; then return 0; fi
    sleep 3
  done
  return 1
}

DC=(docker compose -f "$BASE/compose.yaml" --env-file "$BASE/.env")
STATE="$BASE/data/install-state.env"

MODE="upgrade"; TARGET="latest"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rollback) MODE="rollback"; shift ;;
    -h|--help) sed -n '2,14p' "$0" | sed -E 's/^# ?//'; exit 0 ;;
    -*) die "未知参数: $1（用法：./install.sh [tag] | --rollback | --help）" ;;
    *) if [[ "$1" =~ $TAG_RE ]]; then TARGET="$1"; else die "tag 格式不对: $1（应形如 2026.12.29-150025；不带参数 = latest）"; fi; shift ;;
  esac
done

# ---------------------------------------------------------------- 回滚（镜像级）
if [[ "$MODE" == "rollback" ]]; then
  [[ -f "$STATE" ]] || die "没有 $STATE：还没用 ./install.sh 升级过，没有可回滚的记录"
  P_PREFIX="$(state_get PREV_PREFIX)"; P_SUFFIX="$(state_get PREV_SUFFIX)"; P_TAG="$(state_get PREV_TAG)"
  [[ -n "$P_PREFIX" && -n "$P_SUFFIX" ]] || die "$STATE 内容不完整，无法回滚"
  say "回滚（镜像级）：切回 ${P_PREFIX}/standalone:${P_SUFFIX}（安装前版本 ${P_TAG}）"
  env_set YIYI_IMAGE_PREFIX "$P_PREFIX"; env_set YIYI_IMAGE_TAG "${P_TAG:-$P_SUFFIX}"; env_set YIYI_IMAGE_SUFFIX "$P_SUFFIX"
  ok ".env 已切回（旧镜像应还在本机；如果被清理过会拉不到，报错即停）"
  "${DC[@]}" up -d || die "docker compose up -d 失败 —— 看 docker compose ps / logs"
  if wait_active 240; then ok "回滚后 ${APP_PORT} ACTIVE / STANDALONE（Flyway 不会倒退，数据未动）"; exit 0
  else die "回滚后等待超时，服务未就绪 —— 看 docker compose ps / logs"; fi
fi

# ---------------------------------------------------------------- 升级
CUR_PREFIX_EFF="$(env_get YIYI_IMAGE_PREFIX)"; CUR_PREFIX_EFF="${CUR_PREFIX_EFF:-gongjuren8856}"
CUR_SUFFIX="$(env_get YIYI_IMAGE_SUFFIX)"
CUR_TAG="$(env_get YIYI_IMAGE_TAG)"; [[ -n "$CUR_TAG" ]] || CUR_TAG="${CUR_SUFFIX:-<未知>}"
say "升级模式：直接拉补丁镜像（不备份、不在本机打补丁）"
say "当前: ${CUR_PREFIX_EFF}/standalone:${CUR_SUFFIX:-<未知>}（${CUR_TAG}）   目标: ${IMG}:${TARGET}"

say "1/3 拉取补丁镜像"
docker pull "${IMG}:${TARGET}" >/dev/null 2>&1 || die "拉取失败: ${IMG}:${TARGET} —— 这个 tag 可能还没发布到 Docker Hub（官方新版本需要先同步并推 :latest）；线上未改动"
ok "${IMG}:${TARGET}"

say "2/3 记录当前版本并切换 .env"
mkdir -p "$BASE/data"
printf 'PREV_PREFIX=%s\nPREV_SUFFIX=%s\nPREV_TAG=%s\n' "$CUR_PREFIX_EFF" "$CUR_SUFFIX" "$CUR_TAG" > "$STATE"
env_set YIYI_IMAGE_PREFIX "$HUB"
env_set YIYI_IMAGE_TAG "$TARGET"
env_set YIYI_IMAGE_SUFFIX "$TARGET"
ok ".env → YIYI_IMAGE_PREFIX=$HUB  YIYI_IMAGE_TAG=$TARGET  YIYI_IMAGE_SUFFIX=$TARGET"
ok "旧版本记录: data/install-state.env（要切回：./install.sh --rollback）"

say "3/3 重建容器并等待健康（data/ 原地不动）"
"${DC[@]}" up -d || die "docker compose up -d 失败 —— 看 docker compose ps / logs；要切回：./install.sh --rollback"
if wait_active 240; then
  r="$(curl -s --max-time 5 "http://127.0.0.1:${APP_PORT}/api/license/status" || true)"
  printf '   %s  %s\n' "$APP_PORT" "${r:0:100}"
  ok "授权 ACTIVE（edition=STANDALONE）"
  printf '\n   升级完成：%s -> %s（%s:%s）\n' "$CUR_TAG" "$TARGET" "$IMG" "$TARGET"
  printf '   回滚：./install.sh --rollback    需要体检/备份：./upgrade-standalone.sh --check <tag> / ./upgrade-standalone.sh <tag>\n'
else
  "${DC[@]}" ps || true
  die "等待超时：服务未就绪。看 docker compose logs；或切回：./install.sh --rollback"
fi

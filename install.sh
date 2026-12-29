#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# install.sh —— 单机版一条命令升级（对齐官方 `git pull --ff-only && sudo ./install.sh` 的用法）
#
#   ./install.sh                            # 自动探测官方 ghcr 最新「正式版」tag 并升级到它
#   ./install.sh 2026.12.27-155100          # 指定目标 tag
#   ./install.sh --check                    # 只体检（拉官方聚合镜像 + 验补丁 jar），不动线上
#   ./install.sh --force                    # 已经是最新也强制重建一遍（同 tag 幂等）
#   ./install.sh --rollback                 # 回滚到上一版
#   ./install.sh --fast | --no-backup       # 跳过备份（仍从官方聚合镜像重建补丁镜像，约 30 秒）
#
# 只是 upgrade-standalone.sh 的外壳：自动找 tag、对比当前版本、其余参数原样转给它。
# 全新安装（目录里没有 .env）请先跑 ./deploy.sh。
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
cd "$(dirname "$0")"

REPO="yiyi-product/yiyi-media-standalone"
TAG_RE='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}$'

say(){  printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok(){   printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn(){ printf '   \033[33m!\033[0m %s\n' "$*"; }
die(){  printf '\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

[[ -f .env ]] || die "当前目录没有 .env：看起来是仓库目录而不是已部署目录。全新安装请运行 ./deploy.sh；升级请在部署目录（有 .env）里运行 ./install.sh"
[[ -f upgrade-standalone.sh ]] || die "缺 upgrade-standalone.sh"

env_get(){ awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' .env 2>/dev/null || true; }

detect_latest(){
  local tok tags
  tok="$(curl -fsSL --max-time 20 "https://ghcr.io/token?scope=repository:${REPO}:pull&service=ghcr.io" 2>/dev/null | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')" || true
  [[ -n "$tok" ]] || return 1
  tags="$(curl -fsSL --max-time 25 -H "Authorization: Bearer $tok" "https://ghcr.io/v2/${REPO}/tags/list?n=200" 2>/dev/null \
          | grep -oE '"20[0-9]{2}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}"' | tr -d '"' | sort -V | tail -1)" || true
  [[ -n "$tags" ]] || return 1
  printf '%s' "$tags"
}

TARGET=""; FORCE=0; DRY=0; NOBK=0; PASS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)    FORCE=1; shift ;;
    --fast|--no-backup) NOBK=1; shift ;;
    --rollback) exec ./upgrade-standalone.sh --rollback ;;
    --check|--precheck) DRY=1; PASS+=("$1"); shift ;;
    *)
      if [[ "$1" =~ $TAG_RE ]]; then TARGET="$1"; fi
      PASS+=("$1"); shift ;;
  esac
done

if [[ -z "$TARGET" ]]; then
  say "探测官方最新正式版 tag（ghcr ${REPO}，排除 beta）"
  if TARGET="$(detect_latest)"; then
    ok "最新正式版: $TARGET"
  else
    TARGET="$(grep -oE '20[0-9]{2}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}' compose.yaml 2>/dev/null | sort -V | tail -1 || true)"
    [[ -n "$TARGET" ]] || die "在线探测失败（ghcr 不可达），请显式指定：./install.sh <tag>"
    warn "在线探测失败，回退到仓库默认 tag: $TARGET"
  fi
fi

CUR="$(env_get YIYI_IMAGE_TAG)"; [[ -n "$CUR" ]] || CUR="$(env_get YIYI_IMAGE_SUFFIX)"
say "当前 tag: ${CUR:-<未知>}   目标 tag: $TARGET"
if [[ "$CUR" == "$TARGET" && "$FORCE" != "1" && "$DRY" != "1" ]]; then
  ok "已是最新正式版 $TARGET，无需升级（强制重建：./install.sh --force；只体检：./install.sh --check）"
  exit 0
fi
# --no-backup / --fast：跳过备份（单机版脚本仍会从官方聚合镜像重建补丁镜像，约 30 秒）
if [[ "$NOBK" == "1" ]]; then PASS+=("--no-backup"); say "--fast/--no-backup：跳过备份（仍会重建补丁镜像）"; fi
exec ./upgrade-standalone.sh "${PASS[@]}" "$TARGET"

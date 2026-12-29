#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# install.sh —— v3 多机/单机一条命令升级（每台角色主机上跑同一条）
#
#   sudo ./install.sh                      # 自动探测官方 ghcr 最新「正式版」tag，按本机角色升级
#   sudo ./install.sh 2026.12.27-155100    # 指定目标 tag
#   sudo ./install.sh --force              # 已经是最新也强制重建一遍
#   sudo ./install.sh --rollback           # 本机角色回滚到上一版（镜像级）
#   sudo ./install.sh --fast | --no-backup # 跳过备份（env/license/pg.sql；仍本地重建补丁镜像）
#   ./install.sh --role control            # 覆盖角色（默认读 .env 的 YIYI_DEPLOY_ROLE）
#
# 只是 deploy.sh 的外壳：读本机角色 (YIYI_DEPLOY_ROLE)、探测 tag、然后
# `deploy.sh upgrade --role <角色> --tag <tag>`。逐台执行顺序仍建议 control → user → media → edge。
# 全新安装（没有 .env）请先按 README 跑 `sudo ./deploy.sh --role <角色>`（单机验证用 --role all）。
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
cd "$(dirname "$0")"

REPO="yiyi-product/yiyi-media-config"
TAG_RE='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}$'

say(){  printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok(){   printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn(){ printf '   \033[33m!\033[0m %s\n' "$*"; }
die(){  printf '\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

[[ -f .env ]] || die "当前目录没有 .env：还没部署过。全新安装请按 README 跑 sudo ./deploy.sh --role <control|user|media|edge|all>"
[[ -f deploy.sh ]] || die "缺 deploy.sh"
[[ -f compose.yaml ]] || die "缺 compose.yaml"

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

ROLE="$(env_get YIYI_DEPLOY_ROLE)"; [[ -n "$ROLE" ]] || ROLE="control"
TARGET=""; FORCE=0; NOBK=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)    FORCE=1; shift ;;
    --fast|--no-backup) NOBK=1; shift ;;
    --role)     ROLE="$2"; shift 2 ;;
    --role=*)   ROLE="${1#*=}"; shift ;;
    --rollback) exec ./deploy.sh upgrade --role "$ROLE" --rollback ;;
    -*) die "未知参数: $1（v3 install.sh 只支持 --fast / --no-backup / --force / --rollback / --role <角色> / 显式 tag；只体检请用 ./deploy.sh verify）" ;;
    *)
      if [[ "$1" =~ $TAG_RE ]]; then TARGET="$1"; fi
      shift ;;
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

CUR="$(env_get YIYI_IMAGE_TAG)"
say "本机角色: $ROLE   当前 tag: ${CUR:-<未知>}   目标 tag: $TARGET"
if [[ "$CUR" == "$TARGET" && "$FORCE" != "1" ]]; then
  ok "本机角色 $ROLE 已是最新正式版 $TARGET，无需升级（强制重建：./install.sh --force）"
  exit 0
fi
if [[ "$NOBK" == "1" ]]; then exec ./deploy.sh upgrade --role "$ROLE" --tag "$TARGET" --no-backup; fi
exec ./deploy.sh upgrade --role "$ROLE" --tag "$TARGET"

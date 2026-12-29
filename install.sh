#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# install.sh —— 一条命令升级（对齐官方 `git pull --ff-only && sudo ./install.sh` 的用法）
#
#   ./install.sh                            # 自动探测官方 ghcr 最新「正式版」tag 并升级到它
#   ./install.sh 2026.12.27-155100          # 指定目标 tag
#   ./install.sh --check                    # 只体检（拉官方镜像 + 验补丁类结构），不动线上
#   ./install.sh --force                    # 已经是最新也强制重建一遍（同 tag 幂等）
#   ./install.sh --rollback                 # 回滚到上一版
#   ./install.sh --prebuilt gongjuren8856   # 直接用已推送的补丁镜像（透传给 upgrade.sh）
#   ./install.sh --fast                     # = --no-backup + --prebuilt gongjuren8856：不备份、不本机重建，直接拉成品镜像（最接近官方 install.sh）
#   ./install.sh --no-backup                # 只跳过备份（仍本地重建/校验）
#
# 它只是 upgrade.sh 的外壳：自动找 tag、对比当前版本、把其余参数原样转给 upgrade.sh。
# 真正的体检 / 备份 / 建镜像 / 切 tag / 验收 / 回滚都在 upgrade.sh 里。
# 全新安装（目录里没有 .env）请先跑 ./deploy.sh。
#
# 和官方 install.sh 的区别：官方拉官方镜像直接用（授权校验还在，补丁部署会被打回未授权）；
# 这里拉官方镜像后会用 fix-v2/out 的补丁 jar 重建成补丁镜像再切 tag。
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
cd "$(dirname "$0")"

REPO="yiyi-product/yiyi-media-config"      # 六个官方镜像同批发布，用 config 探测正式版 tag
TAG_RE='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}$'

say(){  printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok(){   printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn(){ printf '   \033[33m!\033[0m %s\n' "$*"; }
die(){  printf '\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

[[ -f .env ]] || die "当前目录没有 .env：看起来是仓库目录而不是已部署目录。全新安装请运行 ./deploy.sh；升级请在部署目录（有 .env，如 ~/YiYi_Media）里运行 ./install.sh"
[[ -f upgrade.sh ]] || die "缺 upgrade.sh"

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

TARGET=""; FORCE=0; DRY=0; FAST=0; NOBK=0; PASS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)    FORCE=1; shift ;;
    --fast)     FAST=1; shift ;;
    --no-backup) NOBK=1; shift ;;
    --rollback) exec ./upgrade.sh --rollback ;;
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

CUR="$(env_get YIYI_BASE_TAG)"; [[ -n "$CUR" ]] || CUR="$(env_get YIYI_IMAGE_SUFFIX)"
say "当前 tag: ${CUR:-<未知>}   目标 tag: $TARGET"
if [[ "$CUR" == "$TARGET" && "$FORCE" != "1" && "$DRY" != "1" ]]; then
  ok "已是最新正式版 $TARGET，无需升级（强制重建：./install.sh --force；只体检：./install.sh --check）"
  exit 0
fi
# --no-backup / --fast：跳过备份；--fast 还直接拉 Docker Hub 上 gongjuren8856 的预构建补丁镜像（本机不重建）
if [[ "$NOBK" == "1" || "$FAST" == "1" ]]; then PASS+=("--no-backup"); fi
if [[ "$FAST" == "1" ]]; then
  has_pb=0
  for a in "${PASS[@]}"; do if [[ "$a" == "--prebuilt" || "$a" == --prebuilt=* ]]; then has_pb=1; fi; done
  if [[ "$has_pb" != "1" ]]; then PASS+=(--prebuilt gongjuren8856); fi
  say "--fast：拉 gongjuren8856 预构建补丁镜像 + 跳过备份（等价官方 install.sh 的拉镜像重建）"
fi
exec ./upgrade.sh "${PASS[@]}" "$TARGET"

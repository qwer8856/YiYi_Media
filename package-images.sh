#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# package-images.sh —— 把补丁镜像打包 / 推到镜像仓库 / 离线导入
#
#   ./package-images.sh push  --registry gongjuren8856 --tag 2026.12.10-132140 --alias 1210
#   ./package-images.sh save  --tag 2026.12.10-132140            # 离线包（dist/）
#   ./package-images.sh load  dist/yiyi-images-2026.12.10-132140.tar
#   ./package-images.sh verify --registry gongjuren8856 --tag 2026.12.10-132140
#
# 默认从 .env 读 YIYI_IMAGE_PREFIX / YIYI_IMAGE_SUFFIX 当本地源（如 yiyi-free:2026.12.10-132140），
# 可用 --from <前缀> / --tag <tag> 覆盖。只会处理这五个服务：
#   config user media gateway frontend
#
# push 的 tag 规则：<registry>/<svc>:<完整tag>，另加一个短别名（--alias 1210）方便 compose 里写。
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
BASE="$(cd "$(dirname "$0")" && pwd)"
[ -f "$BASE/.env" ] && { set -a; . "$BASE/.env" 2>/dev/null || true; set +a; }

say()  { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '   \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

# ==== 进度显示 begin ========================================================
TTY=0; [[ -t 1 ]] && TTY=1
SECONDS=0
run_progress() {
  local label="$1"; shift
  local log; log="$(mktemp)"; local t0=$SECONDS pid rc=0 last
  "$@" >"$log" 2>&1 & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    last="$(tail -n 1 "$log" 2>/dev/null | tr -d '\r' | cut -c1-64)"
    if [[ $TTY -eq 1 ]]; then
      printf '\r   %-40s %3ds  %-64s' "$label" $((SECONDS-t0)) "$last"
    elif [[ $(( (SECONDS-t0) % 10 )) -eq 0 && $((SECONDS-t0)) -gt 0 ]]; then
      printf '   %s ... %ds %s\n' "$label" $((SECONDS-t0)) "$last"
    fi
    sleep 1
  done
  wait "$pid" || rc=$?
  [[ $TTY -eq 1 ]] && printf '\r\033[K'
  if [[ $rc -ne 0 ]]; then
    printf '   \033[31m✗\033[0m %s 失败（%ds）\n' "$label" $((SECONDS-t0))
    sed -n '1,15p' "$log" | sed 's/^/      /'
    rm -f "$log"; return "$rc"
  fi
  rm -f "$log"
}
# ==== 进度显示 end ==========================================================

SERVICES="config user media gateway frontend"
MODE="${1:-}"; shift || true

FROM_PREFIX="${YIYI_IMAGE_PREFIX:-yiyi-free}"
TAG="${YIYI_IMAGE_SUFFIX:-2026.12.10-132140}"
REGISTRY=""
ALIAS=""
OUTDIR="$BASE/dist"
TARFILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from)       FROM_PREFIX="$2"; shift 2 ;;
    --registry)   REGISTRY="$2"; shift 2 ;;
    --tag)        TAG="$2"; shift 2 ;;
    --alias)      ALIAS="$2"; shift 2 ;;
    --out)        OUTDIR="$2"; shift 2 ;;
    -*)           die "未知参数: $1" ;;
    *)            TARFILE="$1"; shift ;;
  esac
done

img_local() { echo "$FROM_PREFIX/$1:$TAG"; }

case "$MODE" in

# --------------------------------------------------------------------- push
push)
  [[ -n "$REGISTRY" ]] || die "缺 --registry（例：--registry gongjuren8856）"
  say "推送 $TAG 到 $REGISTRY"
  if ! docker info --format '{{json .RegistryConfig.IndexConfigs}}' 2>/dev/null | grep -q 'docker.io'; then
    warn "看起来没登录 docker（不影响，下面 push 会报错）"
  fi
  total_mb=0
  for s in $SERVICES; do
    src="$(img_local "$s")"
    dst="$REGISTRY/$s:$TAG"
    docker image inspect "$src" >/dev/null 2>&1 || die "本地没有 $src（先用 ./upgrade.sh 或 ./deploy.sh 构建）"
    sz=$(docker image inspect --format '{{.Size}}' "$src" | awk '{printf "%.0f", $1/1048576}')
    total_mb=$((total_mb + sz))
    docker tag "$src" "$dst"
    run_progress "推送 $s（${sz} MB）" docker push "$dst" || die "推送失败: $dst（检查 docker login 与命名空间权限）"
    if [[ -n "$ALIAS" && "$ALIAS" != "$TAG" ]]; then
      docker tag "$src" "$REGISTRY/$s:$ALIAS"
      run_progress "推送 $s（别名 :$ALIAS）" docker push "$REGISTRY/$s:$ALIAS" || die "推送失败: $REGISTRY/$s:$ALIAS"
    fi
    ok "$dst"
  done
  say "完成（本机镜像合计约 $(awk "BEGIN{printf \"%.1f\", $total_mb/1024}") GB）"
  echo "   compose 里用：YIYI_IMAGE_PREFIX=$REGISTRY  YIYI_IMAGE_SUFFIX=$ALIAS 或 $TAG"
  ;;

# --------------------------------------------------------------------- save
save)
  command -v tar >/dev/null || die "缺 tar"
  mkdir -p "$OUTDIR"
  TAR="$OUTDIR/yiyi-images-$TAG.tar"
  say "打包 5 个镜像 -> $TAR"
  for s in $SERVICES; do
    docker image inspect "$(img_local "$s")" >/dev/null 2>&1 || die "本地没有 $(img_local "$s")"
  done
  run_progress "docker save（5 个镜像）" \
    docker save -o "$TAR" $(for s in $SERVICES; do img_local "$s"; done) || die "docker save 失败"
  ( cd "$OUTDIR" && sha256sum "$(basename "$TAR")" > "$(basename "$TAR").sha256" )
  {
    echo "tag=$TAG"
    echo "source_prefix=$FROM_PREFIX"
    echo "created=$(date -Is)"
    for s in $SERVICES; do
      echo "$(docker image inspect --format '{{.Id}}' "$(img_local "$s")")  $s  ($(docker image inspect --format '{{.Size}}' "$(img_local "$s")" | awk '{printf "%.0f MB", $1/1048576}'))"
    done
  } > "$OUTDIR/yiyi-images-$TAG.manifest.txt"
  ok "$TAR（$(du -h "$TAR" | cut -f1)）"
  ok "校验文件 $TAR.sha256"
  ok "清单     $OUTDIR/yiyi-images-$TAG.manifest.txt"
  echo
  echo "   目标机导入："
  echo "     ./package-images.sh load $TAR"
  echo "     # 导入后把 .env 的 YIYI_IMAGE_SUFFIX 设成 $TAG（或 compose 用 ${FROM_PREFIX} 前缀）"
  ;;

# --------------------------------------------------------------------- load
load)
  [[ -n "$TARFILE" ]] || TARFILE="$(ls -1t "$OUTDIR"/yiyi-images-*.tar 2>/dev/null | head -1 || true)"
  [[ -f "$TARFILE" ]] || die "找不到离线包（用法：./package-images.sh load <tar>）"
  say "导入 $TARFILE"
  if [[ -f "$TARFILE.sha256" ]]; then
    ( cd "$(dirname "$TARFILE")" && sha256sum -c "$(basename "$TARFILE").sha256" ) || die "校验失败，包可能损坏"
    ok "sha256 校验通过"
  else
    warn "没有 .sha256，跳过校验"
  fi
  run_progress "docker load" docker load -i "$TARFILE" || die "docker load 失败"
  for s in $SERVICES; do
    docker image inspect "$(img_local "$s")" >/dev/null 2>&1 && ok "$(img_local "$s")" || warn "缺 $(img_local "$s")"
  done
  echo "   起栈：YIYI_IMAGE_SUFFIX=$TAG ./upgrade.sh $TAG   或   docker compose up -d"
  ;;

# ------------------------------------------------------------------- verify
verify)
  [[ -n "$REGISTRY" ]] || die "缺 --registry"
  say "远端校验 $REGISTRY/* :$TAG"
  for s in $SERVICES; do
    ref="$REGISTRY/$s:$TAG"
    if run_progress "inspect $ref" docker manifest inspect "$ref"; then
      ok "$ref 在仓库里"
    else
      warn "$ref 取不到（可能是私有仓库未登录）"
    fi
  done
  ;;

*)
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
  ;;
esac

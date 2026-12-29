#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# upgrade.sh —— 把已部署的 yiyi-media 从旧 tag 升到新 tag（保留数据，可回滚）
#
#   ./upgrade.sh                       # 升到 .env 里的 YIYI_BASE_TAG
#   ./upgrade.sh 2026.12.29-150025     # 升到指定 tag
#   ./upgrade.sh --check 2026.12.29-150025   # 只体检（拉镜像 + 验类结构），不动线上
#   ./upgrade.sh --rollback           # 回滚到上一个 tag（用 backups/ 里记录的镜像名）
#   ./upgrade.sh --no-backup 2026.12.29-150025   # 跳过备份（.env/pg_dumpall/uploads/license）；仍建回滚镜像标签；生产不建议
#   ./upgrade.sh --prebuilt gongjuren8856 2026.12.29-150025  # 不本机打补丁，直接拉 Hub 上的预构建补丁镜像（核对 app.jar 哈希）
#
# 设计原则：
#   1. 先失败，后动手：新 tag 的类结构先验证（补丁命中数不对就退出，线上一点不动）
#   2. 先备份，后升级：.env / pg_dumpall / uploads / license 全量进 backups/<时间戳>/
#   3. 旧镜像保留：旧 tag 的镜像改名成 <prefix>/<svc>:rollback-<旧tag>，回滚是秒级
#   4. 数据库靠 Flyway 自动前进，不手工改表；升完打印各库 flyway 版本变化
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
cd "$(dirname "$0")"

BASE="$(pwd)"
DC="docker compose -f $BASE/compose.yaml --env-file $BASE/.env"
SERVICES="config user media gateway"
STATE="$BASE/data/upgrade-state.env"        # 记录当前 tag / 上一个 tag
BACKUPS="$BASE/backups"

say()  { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '   \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

# ==== 进度显示 begin ========================================================
# 慢操作（拉镜像 / 建镜像 / pg_dumpall / tar）以前是完全静默的，几分钟没有输出。
# 这里统一成：屏幕一行滚动显示「耗时 + 当前位置/体积」，失败时把日志前 20 行打出来。
TTY=0; [[ -t 1 ]] && TTY=1
SECONDS=0

# run_progress <标签> <命令...>       —— 命令的 stdout/stderr 收进日志，屏幕只显示进度
run_progress() {
  local label="$1"; shift
  local log; log="$(mktemp)"
  local t0=$SECONDS pid rc=0 last=""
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
    printf '   \033[31m✗\033[0m %s 失败（%ds）\n' "$label" $((SECONDS-t0))
    sed -n '1,20p' "$log" | sed 's/^/      /'
    rm -f "$log"; return "$rc"
  fi
  rm -f "$log"
  return 0
}

# run_to_file <标签> <文件> <命令...>  —— 命令 stdout 写入 <文件>，进度看文件体积（pg_dumpall）
run_to_file() {
  local label="$1" file="$2"; shift 2
  local t0=$SECONDS pid rc=0 sz
  "$@" >"$file" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sz=$(stat -c%s "$file" 2>/dev/null || echo 0); [ "$sz" -lt 1024 ] && hsz="${sz} B" || hsz="$((sz/1024)) KB"
    [[ $TTY -eq 1 ]] && printf '\r   %-34s %3ds  %9s' "$label" $((SECONDS-t0)) "$hsz"
    sleep 1
  done
  wait "$pid" || rc=$?
  [[ $TTY -eq 1 ]] && printf '\r\033[K'
  sz=$(stat -c%s "$file" 2>/dev/null || echo 0); [ "$sz" -lt 1024 ] && hsz="${sz} B" || hsz="$((sz/1024)) KB"
  if [[ $rc -eq 0 && $sz -gt 0 ]]; then
    printf '   \033[32m✓\033[0m %s（%ds, %9s）\n' "$label" $((SECONDS-t0)) "$hsz"
  else
    printf '   \033[31m✗\033[0m %s（%ds, %9s）\n' "$label" $((SECONDS-t0)) "$hsz"
    return 1
  fi
  return 0
}

# run_watch <标签> <文件> <命令...>    —— 命令自己写 <文件>（tar czf），进度看体积
run_watch() {
  local label="$1" file="$2"; shift 2
  local t0=$SECONDS pid rc=0 sz log; log="$(mktemp)"
  "$@" >"$log" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sz=$(stat -c%s "$file" 2>/dev/null || echo 0); [ "$sz" -lt 1024 ] && hsz="${sz} B" || hsz="$((sz/1024)) KB"
    [[ $TTY -eq 1 ]] && printf '\r   %-34s %3ds  %9s' "$label" $((SECONDS-t0)) "$hsz"
    sleep 1
  done
  wait "$pid" || rc=$?
  [[ $TTY -eq 1 ]] && printf '\r\033[K'
  sz=$(stat -c%s "$file" 2>/dev/null || echo 0); [ "$sz" -lt 1024 ] && hsz="${sz} B" || hsz="$((sz/1024)) KB"
  if [[ $rc -eq 0 ]]; then
    printf '   \033[32m✓\033[0m %s（%ds, %9s）\n' "$label" $((SECONDS-t0)) "$hsz"
  else
    printf '   \033[31m✗\033[0m %s\n' "$label"; sed -n '1,10p' "$log" | sed 's/^/      /'
    rm -f "$log"; return 1
  fi
  rm -f "$log"; return 0
}
# ==== 进度显示 end ==========================================================

env_get() { grep -E "^$1=" "$BASE/.env" 2>/dev/null | tail -1 | cut -d= -f2- || true; }
env_set() {
  local k="$1" v="$2"
  if grep -qE "^$k=" "$BASE/.env"; then
    sed -i.bak "s|^$k=.*|$k=$v|" "$BASE/.env" && rm -f "$BASE/.env.bak"
  else
    printf '%s=%s\n' "$k" "$v" >> "$BASE/.env"
  fi
}

# ------------------------------------------------------------------ 参数
MODE="upgrade"; NEW_TAG=""; PREBUILT=""; NOBK=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)     MODE="check"; shift ;;
    --precheck)  MODE="precheck"; shift ;;
    --rollback)  MODE="rollback"; shift ;;
    --no-backup) NOBK=1; shift ;;
    --prebuilt)  PREBUILT="${2:-}"; [[ -n "$PREBUILT" ]] || die "--prebuilt 需要一个命名空间，例：--prebuilt gongjuren8856"; shift 2 ;;
    --prebuilt=*) PREBUILT="${1#*=}"; shift ;;
    -*)          die "未知参数: $1" ;;
    *)           NEW_TAG="$1"; shift ;;
  esac
done

[[ -f "$BASE/.env" ]] || die "缺 .env（全新部署请用 ./deploy.sh）"
PREV_IMG="${YIYI_IMAGE_PREFIX:-$(env_get YIYI_IMAGE_PREFIX)}"
[[ -n "$PREV_IMG" ]] || PREV_IMG="yiyi-crack"
IMG="$PREV_IMG"
# --prebuilt：直接用别人（或自己）已经推好的补丁镜像，不在本机打补丁
[[ -n "$PREBUILT" ]] && IMG="$PREBUILT"
CUR_TAG="$(env_get YIYI_BASE_TAG)"
[[ -n "$CUR_TAG" ]] || CUR_TAG="$(env_get YIYI_IMAGE_SUFFIX)"
[[ -n "$NEW_TAG" ]] || NEW_TAG="$(env_get YIYI_BASE_TAG)"
[[ -n "$NEW_TAG" ]] || die "没指定目标 tag"
OFFICIAL="ghcr.io/yiyi-product"

pull_img() {
  local img="$1"
  docker image inspect "$img" >/dev/null 2>&1 && { ok "$img（本地已有）"; return 0; }
  local i
  for i in 1 2 3; do
    if run_progress "拉取 $(echo "$img" | sed 's#.*yiyi-media-##; s#.*/##')" docker pull "$img"; then
      ok "$img（已拉取 $(docker image inspect --format '{{.Size}}' "$img" 2>/dev/null | awk '{printf "%.0f MB", $1/1048576}')）"
      return 0
    fi
    warn "拉取失败，5s 后重试（$i/3）"; sleep 5
  done
  die "拉取失败: $img"
}

# ------------------------------------------------------------------ 回滚
if [[ "$MODE" == "rollback" ]]; then
  say "回滚"
  [[ -f "$STATE" ]] || die "缺 $STATE（没做过升级？）"
  PREV="$(grep '^PREV_TAG=' "$STATE" | cut -d= -f2-)"
  [[ -n "$PREV" ]] || die "state 里没有上一版 tag"
  for s in $SERVICES frontend; do
    docker image inspect "$IMG/$s:rollback-$PREV" >/dev/null 2>&1 \
      && docker tag "$IMG/$s:rollback-$PREV" "$IMG/$s:$PREV" \
      || die "缺回滚镜像 $IMG/$s:rollback-$PREV"
  done
  env_set YIYI_IMAGE_SUFFIX "$PREV"
  env_set YIYI_BASE_TAG "$PREV"
  $DC up -d
  ok "已回到 $PREV（数据库若已被新版本 Flyway 前进过，不会自动倒退——见 docs/升级指南.md 的回滚段）"
  exit 0
fi

say "0/6 前置检查"

# ---- 本机自检（不联网、不动线上）：老部署能不能直接吃这套脚本，全在这一步暴露 ----
precheck() {
  local bad=0
  command -v docker >/dev/null 2>&1 || { warn "没有 docker"; bad=1; }
  if docker compose version >/dev/null 2>&1; then ok "docker + compose v2 可用"; else warn "没有 docker compose v2"; bad=1; fi
  [[ -f "$BASE/compose.yaml" ]] || { warn "缺 compose.yaml"; bad=1; }

  # .env 里必须有版本号，否则脚本不知道「当前是哪一版」
  if ! grep -qE '^(YIYI_BASE_TAG|YIYI_IMAGE_SUFFIX)=' "$BASE/.env" 2>/dev/null; then
    warn ".env 里没有 YIYI_BASE_TAG / YIYI_IMAGE_SUFFIX（当前 tag 未知）"
    bad=1
  else
    ok ".env 版本号: tag=$(env_get YIYI_BASE_TAG)  suffix=$(env_get YIYI_IMAGE_SUFFIX)"
  fi

  # 补丁素材：要么有成品的 out/*.jar，要么有能现打的 build.sh + 源码
  local have_out=1
  for s in $SERVICES; do [[ -f "$BASE/fix-v2/out/$s.jar" ]] || have_out=0; done
  local can_build=1
  for f in fix-v2/build.sh fix-v2/src/PatchCore.java fix-v2/src/StubClaims.java \
           fix-v2/stub/LicenseVerifier.java fix-v2/patch_jar2.py fix-v2/verify_patch.py; do
    [[ -f "$BASE/$f" ]] || can_build=0
  done
  if [[ $have_out -eq 1 ]]; then ok "fix-v2/out 四个补丁 jar 齐全"
  elif [[ $can_build -eq 1 ]]; then ok "fix-v2 源码齐全（可对任意 tag 现打）"
  else
    warn "fix-v2 不完整：既没有 out/*.jar，也打不了补丁"
    bad=1
  fi

  # compose 里的镜像必须是变量形式，否则改 .env 不会生效（升级会「看起来成功、其实没换镜像」）
  if [[ -f "$BASE/compose.yaml" ]]; then
    local hard
    hard=$(grep -nE '^\s*image:\s*.*(yiyi-media-)?(config|user|media|gateway|frontend):' "$BASE/compose.yaml" \
           | grep -v 'YIYI_IMAGE' | wc -l | tr -d ' ')
    if [[ "$hard" != "0" ]]; then
      warn "compose.yaml 有 $hard 处镜像 tag 写死（不是 \${YIYI_IMAGE_SUFFIX}）—— 正在改成变量形式"
      cp "$BASE/compose.yaml" "$BASE/compose.yaml.bak-$(date +%Y%m%d-%H%M%S)"
      local s
      for s in $SERVICES frontend; do
        sed -i -E "s|^(\s*image:\s*).*(yiyi-media-)?$s:[^[:space:]]*$|\1\${YIYI_IMAGE_PREFIX:-yiyi-crack}/$s:\${YIYI_IMAGE_SUFFIX:-$NEW_TAG}|" "$BASE/compose.yaml"
      done
      grep -q 'YIYI_IMAGE_SUFFIX' "$BASE/compose.yaml" \
        && ok "已改写为 \${YIYI_IMAGE_PREFIX}/${s}:\${YIYI_IMAGE_SUFFIX}（原文件已备份）" \
        || { warn "改写失败，请手工把 image: 那几行改成变量形式"; bad=1; }
    else
      ok "compose.yaml 的镜像已用 \${YIYI_IMAGE_SUFFIX} 变量"
    fi
  fi

  # 磁盘：备份 + 新镜像大约要 2 GB
  local avail_kb
  avail_kb=$(df -Pk "$BASE" | awk 'NR==2{print $4}')
  if [[ -n "$avail_kb" && "$avail_kb" -lt 2097152 ]]; then
    warn "磁盘剩余 $((avail_kb/1024)) MB，建议 ≥ 2 GB"; bad=1
  else
    ok "磁盘剩余 $((avail_kb/1024/1024)) GB"
  fi

  return $bad
}

if [[ "$MODE" == "precheck" ]]; then
  say "本机自检（不联网、不动线上）"
  if precheck; then ok "自检通过，可以执行 ./upgrade.sh $NEW_TAG"; exit 0; else die "自检有问题，先按上面的提示补齐"; fi
fi

precheck || die "前置检查未通过（修完再跑；或先 ./upgrade.sh --precheck 单独看）"

ok "当前 tag: ${CUR_TAG:-<未知>}   目标 tag: $NEW_TAG   镜像前缀: $IMG"
[[ "$NEW_TAG" == "$CUR_TAG" ]] && warn "目标与当前相同，等于原地重建（幂等，不会动数据）"

# ------------------------------------------------------------------ 1 体检
if [[ -n "$PREBUILT" ]]; then
  say "1/6 体检：直接拉预构建补丁镜像（$PREBUILT），不在本机打补丁"
  for s in $SERVICES frontend; do pull_img "$IMG/$s:$NEW_TAG"; done
  # 完整性：镜像里的 /app/app.jar 必须与仓库 fix-v2/out 的一致（防止拉到别人的包/半成品）
  for s in $SERVICES; do
    if [[ -f "$BASE/fix-v2/out/$s.jar" ]]; then
      h_local=$(sha256sum "$BASE/fix-v2/out/$s.jar" | cut -d' ' -f1)
      h_img=$(docker run --rm --entrypoint sh "$IMG/$s:$NEW_TAG" -c 'sha256sum /app/app.jar' | cut -d' ' -f1)
      if [[ "$h_local" == "$h_img" ]]; then
        ok "$s 镜像内 app.jar 与 fix-v2/out 一致（${h_local:0:12}）"
      else
        die "$s 镜像内 app.jar 与 fix-v2/out 不一致（local=${h_local:0:12} img=${h_img:0:12}）—— 不要用这套镜像"
      fi
    else
      warn "$s 本机没有 fix-v2/out/$s.jar，跳过完整性比对"
    fi
  done
  TMP="$(mktemp -d)"
  [[ "$MODE" == "check" ]] && { say "体检通过（预构建镜像），未改动线上"; rm -rf "$TMP"; exit 0; }
else
say "1/6 体检：拉新镜像 + 验证补丁类结构（不动线上）"
for s in $SERVICES; do pull_img "$OFFICIAL/yiyi-media-$s:$NEW_TAG"; done
pull_img "$OFFICIAL/yiyi-media-frontend:$NEW_TAG"

TMP="$(mktemp -d)"
BUILT_FOR=""
[[ -f "$BASE/fix-v2/out/BUILT_FOR" ]] && BUILT_FOR="$(tr -d '\r\n' < "$BASE/fix-v2/out/BUILT_FOR")"
[[ -n "$BUILT_FOR" ]] && ok "fix-v2/out 预构建版本: $BUILT_FOR"
for s in $SERVICES; do
  cid=$(docker create "$OFFICIAL/yiyi-media-$s:$NEW_TAG")
  docker cp "$cid:/app/app.jar" "$TMP/$s.orig.jar" >/dev/null
  docker rm "$cid" >/dev/null
  # 现成 jar 只有在「就是给目标 tag 打的」时才敢用（BUILT_FOR 标记），否则一律现打
  if [[ -f "$BASE/fix-v2/out/$s.jar" ]] && [[ "$BUILT_FOR" == "$NEW_TAG" ]]; then
    ok "$s 用现成 fix-v2/out/$s.jar（BUILT_FOR=$BUILT_FOR 与目标一致）"
  else
    ( cd "$BASE/fix-v2" && SRC="$TMP/$s.orig.jar" OUT="$TMP/$s.jar" bash build.sh >"$TMP/$s.log" 2>&1 ) \
      || { tail -25 "$TMP/$s.log"; die "$s 打补丁失败（类结构可能又变了：先改 fix-v2/src/PatchCore.java 的 VERIF/M5/M6/MBIND）"; }
    grep -Eq '5arg=[1-9]' "$TMP/$s.log" || { tail -25 "$TMP/$s.log"; die "$s: 5 参入口没命中"; }
    grep -q '6arg=1'      "$TMP/$s.log" || { tail -25 "$TMP/$s.log"; die "$s: 6 参入口没命中"; }
    grep -q 'bind=1'      "$TMP/$s.log" || { tail -25 "$TMP/$s.log"; die "$s: 绑定层没命中"; }
    ok "$s 补丁命中 5arg=$(grep -o '5arg=[0-9]*' "$TMP/$s.log" | head -1 | cut -d= -f2) 6arg=1 bind=1"
  fi
done
[[ "$MODE" == "check" ]] && { say "体检通过，未改动线上"; rm -rf "$TMP"; exit 0; }
fi

# ------------------------------------------------------------------ 2 备份
if [[ "$NOBK" == "1" ]]; then
  say "2/6 备份（--no-backup：跳过）"
  warn "按 --no-backup 跳过了 .env / pg_dumpall / uploads / license 备份 —— 回滚只能回镜像；Flyway 单向，数据库回退需自己提前备份"
  STAMP="nobackup-$(date +%Y%m%d-%H%M%S)"
else
say "2/6 备份（.env / 数据库 / 上传 / license）"
STAMP="$(date +%Y%m%d-%H%M%S)"; BAK="$BACKUPS/$STAMP"; mkdir -p "$BAK"
cp "$BASE/.env" "$BAK/env.bak"; ok ".env -> backups/$STAMP/env.bak"
[[ -f "$BASE/files/license-public.jwk" ]] && cp "$BASE/files/license-public.jwk" "$BAK/" && ok "license-public.jwk"
if [[ -d "$BASE/data/license" ]]; then
  run_watch "打包 data/license" "$BAK/license.tar.gz" \
    tar czf "$BAK/license.tar.gz" -C "$BASE/data" license
fi
if [[ -d "$BASE/data/config/uploads" ]]; then
  run_watch "打包 data/config/uploads" "$BAK/uploads.tar.gz" \
    tar czf "$BAK/uploads.tar.gz" -C "$BASE/data/config" uploads
fi
DBU="$(env_get YIYI_DB_USER)"; DBU="${DBU:-yiyi}"
if docker ps --format '{{.Names}}' | grep -qm1 '^yiyi-postgres$'; then
  run_to_file "pg_dumpall（数据库）" "$BAK/pg.sql" \
    docker exec yiyi-postgres pg_dumpall -U "$DBU" \
    || die "pg_dumpall 失败 —— 已中止，线上未改动（检查容器 yiyi-postgres 与用户 $DBU）"
else
  warn "postgres 未运行，跳过数据库 dump（首次部署可忽略）"
fi
printf 'PREV_TAG=%s\n' "${CUR_TAG}" > "$STATE.cur"
ok "备份目录: backups/$STAMP"
fi

# ------------------------------------------------------------------ 3 建镜像
if [[ -n "$PREBUILT" ]]; then
  say "3/6 跳过构建（用预构建镜像 $PREBUILT）"
  for s in $SERVICES frontend; do ok "$IMG/$s:$NEW_TAG"; done
else
say "3/6 构建新 tag 的补丁镜像"
for s in $SERVICES; do
  # 现打的补丁 jar 在 $TMP/$s.jar；只有本次没有现打（BUILT_FOR 与目标一致走现成 jar）时才回落到 fix-v2/out。
  # 旧逻辑无条件优先 fix-v2/out，会在「fix-v2/out 版本 ≠ 目标 tag」时把旧版补丁 jar 打进新镜像。
  if [[ -f "$TMP/$s.jar" ]]; then src="$TMP/$s.jar"; else src="$BASE/fix-v2/out/$s.jar"; fi
  [[ -s "$src" ]] || die "$s 找不到可用的补丁 jar（$TMP/$s.jar 与 fix-v2/out/$s.jar 都不存在）"
  ctx="$(mktemp -d)"; cp "$src" "$ctx/app.jar"
  buser=$(docker inspect --format '{{.Config.User}}' "$OFFICIAL/yiyi-media-$s:$NEW_TAG" | tr -d '\r')
  if [[ -n "$buser" ]]; then
    printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\nRUN chown -R %s /app/app.jar\nUSER %s\n' \
      "$OFFICIAL/yiyi-media-$s:$NEW_TAG" "$buser" "$buser" > "$ctx/Dockerfile"
  else
    printf 'FROM %s\nUSER root\nCOPY app.jar /app/app.jar\n' "$OFFICIAL/yiyi-media-$s:$NEW_TAG" > "$ctx/Dockerfile"
  fi
  run_progress "构建 $s 镜像" docker build --progress=plain -t "$IMG/$s:$NEW_TAG" -f "$ctx/Dockerfile" "$ctx" \
    || die "构建 $s 失败"
  rm -rf "$ctx"
  ok "$IMG/$s:$NEW_TAG（$(docker image inspect --format '{{.Size}}' "$IMG/$s:$NEW_TAG" | awk '{printf "%.0f MB", $1/1048576}')）"
done
fctx="$(mktemp -d)"
cat > "$fctx/Dockerfile" <<'FE'
ARG BASE
FROM ${BASE}
RUN sed -i 's|error_page 502 503 504 = @official_spa;|error_page 404 502 503 504 = @official_spa;|' /etc/nginx/conf.d/default.conf
FE
run_progress "构建 frontend 镜像" docker build --progress=plain --build-arg BASE="$OFFICIAL/yiyi-media-frontend:$NEW_TAG" \
  -t "$IMG/frontend:$NEW_TAG" -f "$fctx/Dockerfile" "$fctx" || die "构建 frontend 失败"
rm -rf "$fctx"; ok "$IMG/frontend:$NEW_TAG"
fi

# 旧镜像留一条回滚标签
if [[ -n "$CUR_TAG" && "$CUR_TAG" != "$NEW_TAG" ]]; then
  for s in $SERVICES frontend; do
    docker image inspect "$PREV_IMG/$s:$CUR_TAG" >/dev/null 2>&1 \
      && docker tag "$PREV_IMG/$s:$CUR_TAG" "$IMG/$s:rollback-$CUR_TAG" \
      && ok "回滚镜像 $IMG/$s:rollback-$CUR_TAG（源 $PREV_IMG/$s:$CUR_TAG）"
  done
fi

# ------------------------------------------------------------------ 4 起
say "4/6 切到新 tag 并启动（数据库由 Flyway 自动前进）"
[[ -n "$PREBUILT" ]] && env_set YIYI_IMAGE_PREFIX "$IMG"   # compose 里靠这个变量指向仓库命名空间
env_set YIYI_IMAGE_SUFFIX "$NEW_TAG"
env_set YIYI_BASE_TAG "$NEW_TAG"
$DC up -d
for p in 18085 18082 18083 18086; do
  printf '   %-6s ' "$p"
  for i in $(seq 1 60); do
    curl -s --max-time 3 "http://127.0.0.1:$p/api/license/status" 2>/dev/null | grep -q '"state"' && { echo "就绪"; break; }
    printf '.'; sleep 3
  done
done

# ------------------------------------------------------------------ 5 验收
say "5/6 验收"
bad=0
for p in 18085 18082 18083 18086; do
  r="$(curl -s --max-time 5 "http://127.0.0.1:$p/api/license/status" || true)"
  printf '   %-6s %s\n' "$p" "${r:0:120}"
  grep -q '"state":"ACTIVE"' <<<"$r" || bad=1
done
[[ $bad -eq 0 ]] || die "有服务不是 ACTIVE —— 回滚: ./upgrade.sh --rollback"
ok "四个服务 ACTIVE"

if docker ps --format '{{.Names}}' | grep -q '^yiyi-postgres$'; then
  for db in yiyi_config yiyi_user yiyi_media; do
    v="$(docker exec yiyi-postgres psql -U "$(env_get YIYI_DB_USER || echo yiyi)" -d "$db" -tAc \
         'select max(version) from flyway_schema_history' 2>/dev/null | tr -d ' ' || true)"
    echo "   flyway $db = ${v:-<未知>}"
  done
fi

# ------------------------------------------------------------------ 6 收尾
say "6/6 完成"
printf 'PREV_TAG=%s\nCUR_TAG=%s\nSTAMP=%s\n' "${CUR_TAG}" "$NEW_TAG" "$STAMP" > "$STATE"
rm -rf "$TMP"
if [[ "$NOBK" == "1" ]]; then BAKLINE="备份      （--no-backup：本次未备份）"; else BAKLINE="备份      backups/$STAMP/（pg.sql + env.bak + uploads/license tar）"; fi
cat <<EOF

   已升级到 $NEW_TAG
   ${BAKLINE}
   回滚      ./upgrade.sh --rollback
   注意      Flyway 是单向迁移：回滚镜像能起来，但库结构不会倒退；
             要连数据一起回退，用 pg.sql 恢复（见 docs/升级指南.md）
   总耗时    $((SECONDS/60)) 分 $((SECONDS%60)) 秒

EOF

#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# upgrade-standalone.sh —— 单机版（三容器：YiYi-media + postgres + redis）换 tag 升级
#
#   ./upgrade-standalone.sh --precheck 2026.12.27-155100   # 本机条件（不联网/不动线上）
#   ./upgrade-standalone.sh --check    2026.12.27-155100   # 拉镜像 + 验补丁命中（不动线上）
#   ./upgrade-standalone.sh            2026.12.27-155100   # 正式升级：备份 → 建镜像 → 切 tag → 验收
#   ./upgrade-standalone.sh --rollback                     # 回滚到上一版（镜像级）
#   ./upgrade-standalone.sh --no-backup 2026.12.27-155100  # 跳过备份（.env/pg_dumpall/license），仍重建回滚镜像；生产不建议
#
# 只做一件事：把官方聚合镜像 ghcr.io/yiyi-product/yiyi-media-standalone:<tag>
# 里的 config/user/media/gateway 四个 jar 换成打补丁的版本，再让 compose 用新镜像重建容器。
# 数据全在 data/ 里（postgres / license / uploads / play-agent），升级不动它们。
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
cd "$(dirname "$0")"
BASE="$(pwd)"
OFFICIAL="ghcr.io/yiyi-product/yiyi-media-standalone"
SERVICES4="config user media gateway"
STATE="$BASE/data/upgrade-state.env"

say()  { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '   \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

# ==== 进度显示 ==============================================================
TTY=0; [[ -t 1 ]] && TTY=1
SECONDS=0
run_progress() {
  local label="$1"; shift
  local log; log="$(mktemp)"; local t0=$SECONDS pid rc=0 last
  "$@" >"$log" 2>&1 & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    last="$(tail -n 1 "$log" 2>/dev/null | tr -d '\r' | cut -c1-64)"
    if [[ $TTY -eq 1 ]]; then printf '\r   %-36s %3ds  %-64s' "$label" $((SECONDS-t0)) "$last"
    elif [[ $(( (SECONDS-t0) % 10 )) -eq 0 && $((SECONDS-t0)) -gt 0 ]]; then printf '   %s ... %ds %s\n' "$label" $((SECONDS-t0)) "$last"; fi
    sleep 1
  done
  wait "$pid" || rc=$?
  [[ $TTY -eq 1 ]] && printf '\r\033[K'
  if [[ $rc -ne 0 ]]; then printf '   \033[31m✗\033[0m %s 失败（%ds）\n' "$label" $((SECONDS-t0)); sed -n '1,15p' "$log" | sed 's/^/      /'; rm -f "$log"; return "$rc"; fi
  rm -f "$log"
}
run_to_file() {
  local label="$1" file="$2"; shift 2
  local t0=$SECONDS pid rc=0 sz hsz
  "$@" >"$file" 2>/dev/null & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sz=$(stat -c%s "$file" 2>/dev/null || echo 0); [ "$sz" -lt 1024 ] && hsz="${sz} B" || hsz="$((sz/1024)) KB"
    [[ $TTY -eq 1 ]] && printf '\r   %-36s %3ds  %9s' "$label" $((SECONDS-t0)) "$hsz"
    sleep 1
  done
  wait "$pid" || rc=$?
  [[ $TTY -eq 1 ]] && printf '\r\033[K'
  sz=$(stat -c%s "$file" 2>/dev/null || echo 0); [ "$sz" -lt 1024 ] && hsz="${sz} B" || hsz="$((sz/1024)) KB"
  if [[ $rc -eq 0 && $sz -gt 0 ]]; then printf '   \033[32m✓\033[0m %s（%ds, %9s）\n' "$label" $((SECONDS-t0)) "$hsz"; else printf '   \033[31m✗\033[0m %s（%ds, %9s）\n' "$label" $((SECONDS-t0)) "$hsz"; return 1; fi
}
# ============================================================================

env_get() { grep -E "^$1=" "$BASE/.env" 2>/dev/null | tail -1 | cut -d= -f2- || true; }
env_set() {
  local k="$1" v="$2"
  if grep -qE "^$k=" "$BASE/.env"; then sed -i.bak "s|^$k=.*|$k=$v|" "$BASE/.env" && rm -f "$BASE/.env.bak"
  else printf '%s=%s\n' "$k" "$v" >> "$BASE/.env"; fi
}

MODE="upgrade"; NEW_TAG=""; NOBK=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --precheck) MODE="precheck"; shift ;;
    --check)    MODE="check"; shift ;;
    --rollback) MODE="rollback"; shift ;;
    --no-backup) NOBK=1; shift ;;
    -*)         die "未知参数: $1" ;;
    *)          NEW_TAG="$1"; shift ;;
  esac
done

[[ -f "$BASE/.env" ]] || die "缺 .env（这个目录不是部署目录？）"
PREFIX="$(env_get YIYI_IMAGE_PREFIX)"; PREFIX="${PREFIX:-gongjuren8856}"
CUR_TAG="$(env_get YIYI_IMAGE_TAG)"; CUR_TAG="${CUR_TAG:-$(env_get YIYI_IMAGE_SUFFIX)}"
NEW_TAG="${NEW_TAG:-$(env_get YIYI_IMAGE_TAG)}"
[[ -n "$NEW_TAG" ]] || die "没指定目标 tag"
PATCHED="$PREFIX/standalone"

# ------------------------------------------------------------------ 回滚
if [[ "$MODE" == "rollback" ]]; then
  say "回滚"
  [[ -f "$STATE" ]] || die "缺 $STATE（没做过升级？）"
  PREV="$(grep '^PREV_TAG=' "$STATE" | cut -d= -f2-)"
  [[ -n "$PREV" ]] || die "state 里没有上一版 tag"
  docker image inspect "$PATCHED:rollback-$PREV" >/dev/null 2>&1 || die "缺回滚镜像 $PATCHED:rollback-$PREV"
  docker tag "$PATCHED:rollback-$PREV" "$PATCHED:$PREV"
  docker tag "$PATCHED:rollback-$PREV" "$PATCHED:${PREV#2026.}"  2>/dev/null || true
  env_set YIYI_IMAGE_TAG "$PREV"; env_set YIYI_IMAGE_SUFFIX "$PREV"
  docker compose up -d
  ok "已切回 $PREV（数据未动；Flyway 不倒退）"
  exit 0
fi

# ------------------------------------------------------------------ 0 前置
say "0/4 前置检查"
command -v docker >/dev/null || die "没有 docker"
docker compose version >/dev/null 2>&1 || die "没有 docker compose v2"
[[ -f "$BASE/compose.yaml" ]] || die "缺 compose.yaml"
ok "docker + compose v2 可用"
ok "当前 tag: ${CUR_TAG:-<未知>}   目标 tag: $NEW_TAG   补丁镜像: $PATCHED"

BUILT_FOR=""; [[ -f "$BASE/fix-v2/out/BUILT_FOR" ]] && BUILT_FOR="$(tr -d '\r\n' < "$BASE/fix-v2/out/BUILT_FOR")"
if [[ "$BUILT_FOR" == "$NEW_TAG" ]]; then
  ok "fix-v2/out 预构建版本: $BUILT_FOR（与目标一致）"
elif [[ -x "$BASE/fix-v2/build.sh" || -f "$BASE/fix-v2/build.sh" ]]; then
  warn "fix-v2/out 版本 ${BUILT_FOR:-<无>} ≠ 目标 $NEW_TAG，将从官方镜像现打"
else
  die "既没有匹配的 fix-v2/out 也没有 fix-v2/build.sh"
fi
if [[ "$MODE" == "precheck" ]]; then ok "自检通过"; exit 0; fi

# ------------------------------------------------------------------ 1 体检
say "1/4 体检：拉官方聚合镜像 + 验证/生成补丁 jar（不动线上）"
if docker image inspect "$OFFICIAL:$NEW_TAG" >/dev/null 2>&1; then
  ok "$OFFICIAL:$NEW_TAG（本地已有）"
else
  run_progress "拉取 standalone:$NEW_TAG" docker pull "$OFFICIAL:$NEW_TAG" || die "拉取失败"
fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cid=$(docker create "$OFFICIAL:$NEW_TAG")
for s in $SERVICES4; do docker cp "$cid:/opt/yiyi/services/$s.jar" "$TMP/$s.orig.jar" >/dev/null; done
docker rm "$cid" >/dev/null

JARS="$TMP"
if [[ "$BUILT_FOR" == "$NEW_TAG" ]]; then
  JARS="$BASE/fix-v2/out"
  for s in $SERVICES4; do
    [[ -f "$JARS/$s.jar" ]] || die "缺 $JARS/$s.jar"
    h1=$(sha256sum "$BASE/fix-v2/out/$s.jar" | cut -d' ' -f1)
    ok "$s 用现成补丁 jar（${h1:0:12}）"
  done
else
  for s in $SERVICES4; do
    ( cd "$BASE/fix-v2" && SRC="$TMP/$s.orig.jar" OUT="$TMP/$s.patched.jar" bash build.sh >"$TMP/$s.log" 2>&1 ) \
      || { tail -25 "$TMP/$s.log"; die "$s 打补丁失败（类结构可能又变了 → 改 fix-v2/src/PatchCore.java 的 VERIF）"; }
    grep -Eq '5arg=[1-9]' "$TMP/$s.log" || { tail -25 "$TMP/$s.log"; die "$s: 5 参入口没命中"; }
    grep -q '6arg=1'      "$TMP/$s.log" || { tail -25 "$TMP/$s.log"; die "$s: 6 参入口没命中"; }
    grep -q 'bind=1'      "$TMP/$s.log" || { tail -25 "$TMP/$s.log"; die "$s: 绑定层没命中"; }
    ok "$s 补丁命中 5arg=$(grep -o '5arg=[0-9]*' "$TMP/$s.log" | head -1 | cut -d= -f2) 6arg=1 bind=1"
  done
  JARS="$TMP"
fi
[[ "$MODE" == "check" ]] && { say "体检通过，未改动线上"; exit 0; }

# ------------------------------------------------------------------ 2 备份
if [[ "$NOBK" == "1" ]]; then
  say "2/4 备份（--no-backup：跳过）"
  warn "按 --no-backup 跳过了 .env / pg_dumpall / license 备份 —— 回滚只能回镜像；Flyway 单向"
  STAMP="nobackup-$(date +%Y%m%d-%H%M%S)"
else
say "2/4 备份"
STAMP="$(date +%Y%m%d-%H%M%S)"; BAK="$BASE/backups/$STAMP"; mkdir -p "$BAK"
cp "$BASE/.env" "$BAK/env.bak"; chmod 600 "$BAK/env.bak"; ok ".env -> backups/$STAMP/env.bak"
[[ -d "$BASE/data/license" ]] && tar czf "$BAK/license.tar.gz" -C "$BASE/data" license 2>/dev/null && ok "data/license"
DBUSER="$(env_get YIYI_DB_USER)"; DBUSER="${DBUSER:-yiyi}"
if docker ps --format '{{.Names}}' | grep -qm1 'YiYi-media-postgres'; then
  run_to_file "pg_dumpall（数据库）" "$BAK/pg.sql" docker exec YiYi-media-postgres pg_dumpall -U "$DBUSER" \
    || die "pg_dumpall 失败 —— 已中止，线上未改动"
else
  warn "postgres 容器未运行，跳过数据库 dump"
fi
printf 'PREV_TAG=%s\n' "${CUR_TAG:-}" > "$STATE.cur"
fi

# ------------------------------------------------------------------ 3 建镜像
say "3/4 构建补丁镜像 $PATCHED:$NEW_TAG"
CTX="$(mktemp -d)"
for s in $SERVICES4; do cp "$JARS/$s.jar" "$CTX/$s.jar"; done
cat > "$CTX/Dockerfile" <<EOF
FROM $OFFICIAL:$NEW_TAG
USER root
COPY config.jar gateway.jar media.jar user.jar /opt/yiyi/services/
RUN chown yiyi:yiyi /opt/yiyi/services/*.jar
EOF
run_progress "docker build（替换 4 个 jar）" docker build --progress=plain -t "$PATCHED:$NEW_TAG" -f "$CTX/Dockerfile" "$CTX" \
  || die "构建失败"
rm -rf "$CTX"

# 校验：4 个 jar 已替换、storage.jar 未动
for s in $SERVICES4; do
  h_new=$(docker run --rm --entrypoint sh "$PATCHED:$NEW_TAG" -c "sha256sum /opt/yiyi/services/$s.jar" | cut -d' ' -f1)
  h_exp=$(sha256sum "$JARS/$s.jar" | cut -d' ' -f1)
  [[ "$h_new" == "$h_exp" ]] || die "$s 镜像内 jar 与补丁 jar 不一致"
done
h_st_o=$(docker run --rm --entrypoint sh "$OFFICIAL:$NEW_TAG" -c 'sha256sum /opt/yiyi/services/storage.jar' | cut -d' ' -f1)
h_st_n=$(docker run --rm --entrypoint sh "$PATCHED:$NEW_TAG" -c 'sha256sum /opt/yiyi/services/storage.jar' | cut -d' ' -f1)
[[ "$h_st_o" == "$h_st_n" ]] || die "storage.jar 被意外改动"
ok "四个 jar 已替换，storage.jar 未动（${h_st_n:0:12}）"

if [[ -n "$CUR_TAG" && "$CUR_TAG" != "$NEW_TAG" ]] && docker image inspect "$PATCHED:$CUR_TAG" >/dev/null 2>&1; then
  docker tag "$PATCHED:$CUR_TAG" "$PATCHED:rollback-$CUR_TAG"
  ok "回滚镜像 $PATCHED:rollback-$CUR_TAG"
fi

# ------------------------------------------------------------------ 4 起 + 验收
say "4/4 切 tag 并重建容器"
env_set YIYI_IMAGE_TAG "$NEW_TAG"
env_set YIYI_IMAGE_SUFFIX "$NEW_TAG"
docker compose up -d
APP_PORT="$(env_get YIYI_APP_PORT)"; APP_PORT="${APP_PORT:-18080}"
printf '   等待 %s/api/license/status' "$APP_PORT"
for i in $(seq 1 60); do
  r="$(curl -s --max-time 3 "http://127.0.0.1:$APP_PORT/api/license/status" 2>/dev/null || true)"
  grep -q '"state"' <<<"$r" && { echo " 就绪"; break; }
  printf '.'; sleep 3
done
r="$(curl -s --max-time 5 "http://127.0.0.1:$APP_PORT/api/license/status" || true)"
echo "   $r"
grep -q '"state":"ACTIVE"' <<<"$r" || die "不是 ACTIVE —— 回滚：./upgrade-standalone.sh --rollback"
grep -q '"edition":"STANDALONE"' <<<"$r" || warn "edition 不是 STANDALONE（检查 .env 的 YIYI_DEPLOYMENT_MODE）"
ok "单机版授权 ACTIVE（edition=STANDALONE）"
printf 'PREV_TAG=%s\nCUR_TAG=%s\nSTAMP=%s\n' "${CUR_TAG:-}" "$NEW_TAG" "$STAMP" > "$STATE"
if [[ "$NOBK" == "1" ]]; then BAKLINE="备份   （--no-backup：本次未备份）"; else BAKLINE="备份   backups/$STAMP/（pg.sql + env.bak + license.tar.gz）"; fi
cat <<EOF

   已升级到 $NEW_TAG
   ${BAKLINE}
   回滚   ./upgrade-standalone.sh --rollback
   注意   Flyway 单向：回滚镜像能起，库结构不倒退；连数据回退用 pg.sql
   总耗时 $((SECONDS/60)) 分 $((SECONDS%60)) 秒

EOF

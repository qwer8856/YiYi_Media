#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# backup.sh —— 整套部署的「删目录重装」备份
#
#   ./backup.sh                 # 备份到 backups/<时间戳>/
#   BACKUP_DIR=/mnt/usb ./backup.sh
#   PG_CONTAINER=yiyi-postgres ./backup.sh      # 容器名不是默认值时
#
# 只备份「删了不可恢复」的东西：
#   1. .env                     MFA 密钥 / 云盘主密钥 / 服务令牌 / 库密码
#   2. pg.sql                   pg_dumpall（不要直接拷 data/postgres，运行中物理文件不一致）
#   3. uploads.tar.gz           data/config/uploads（库里只有引用）
#   4. license.tar.gz + jwk     data/license/lease 与 files/license-public.jwk（占位文件，丢了要补）
#   5. meta.txt + SHA256SUMS    当时的镜像 tag / git 版本 / 校验值
#
# 不备份（可从仓库和镜像重建）：fix-v2/、*.sh、compose.yaml、agent-stub/、docs/、镜像本身
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
BASE="$(cd "$(dirname "$0")" && pwd)"
say() { printf '\n\033[36m== %s\033[0m\n' "$*"; }
ok()  { printf '   \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '   \033[33m!\033[0m %s\n' "$*"; }
die() { printf '\n\033[31m!! %s\033[0m\n' "$*" >&2; exit 1; }

# ==== 进度显示 begin ========================================================
# pg_dumpall / tar 在大库上要跑几分钟，以前全程静默；这里统一显示「耗时 + 已写入体积」。
TTY=0; [[ -t 1 ]] && TTY=1
SECONDS=0

# run_to_file <标签> <文件> <命令...>   命令 stdout 写入 <文件>（pg_dumpall）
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
    printf '   \033[31m✗\033[0m %s（%ds, %9s）\n' "$label" $((SECONDS-t0)) "$hsz"; return 1
  fi
}

# run_watch <标签> <文件> <命令...>     命令自己写 <文件>（tar czf）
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
  rm -f "$log"
}
# ==== 进度显示 end ==========================================================

[[ -f "$BASE/.env" ]] || die "缺 $BASE/.env —— 这个文件本身就是最该备份的东西，先确认目录对不对"
env_get() { grep -E "^$1=" "$BASE/.env" 2>/dev/null | tail -1 | cut -d= -f2- || true; }

YIYI_BASE="$(env_get YIYI_BASE)"; YIYI_BASE="${YIYI_BASE:-$BASE}"
DBUSER="$(env_get YIYI_DB_USER)"; DBUSER="${DBUSER:-yiyi}"
PG="${PG_CONTAINER:-yiyi-postgres}"
STAMP="$(date +%Y%m%d-%H%M%S)"
DEST="${BACKUP_DIR:-$BASE/backups}/$STAMP"
mkdir -p "$DEST"
say "备份到 $DEST"
ok "部署目录 $BASE"
ok "数据目录 $YIYI_BASE"

# ---------------------------------------------------------------- 1) .env
cp -p "$BASE/.env" "$DEST/env.bak"
chmod 600 "$DEST/env.bak"
ok ".env（含 MFA / 云盘主密钥，权限已设 600）"

# ---------------------------------------------------------------- 2) 数据库
docker ps --format '{{.Names}}' | grep -qx "$PG" \
  || die "找不到容器 $PG（用 PG_CONTAINER=<名字> 指定；数据库不备等于没备）"
run_to_file "pg_dumpall（数据库）" "$DEST/pg.sql" docker exec "$PG" pg_dumpall -U "$DBUSER" \
  || die "pg_dumpall 失败（容器 $PG / 用户 $DBUSER）"
SZ=$(wc -c < "$DEST/pg.sql")
[[ "$SZ" -gt 10240 ]] || die "pg_dumpall 只有 $SZ 字节，明显不对，检查 $PG / 用户 $DBUSER"
for db in yiyi_config yiyi_user yiyi_media yiyi_storage; do
  if grep -q "CREATE DATABASE $db" "$DEST/pg.sql"; then ok "  含 $db"; else warn "  未含 $db（如果你没部署该服务可忽略）"; fi
done

# ---------------------------------------------------------------- 3) 上传
if [[ -d "$YIYI_BASE/data/config/uploads" ]]; then
  run_watch "打包 data/config/uploads" "$DEST/uploads.tar.gz" \
    tar czf "$DEST/uploads.tar.gz" -C "$YIYI_BASE/data/config" uploads
else
  warn "没有 $YIYI_BASE/data/config/uploads（跳过；确认你的 YIYI_BASE 对不对）"
fi

# ---------------------------------------------------------------- 4) license
if [[ -d "$YIYI_BASE/data/license" ]]; then
  run_watch "打包 data/license" "$DEST/license.tar.gz" \
    tar czf "$DEST/license.tar.gz" -C "$YIYI_BASE/data" license
else
  warn "没有 $YIYI_BASE/data/license（跳过）"
fi
[[ -f "$YIYI_BASE/files/license-public.jwk" ]] && cp -p "$YIYI_BASE/files/license-public.jwk" "$DEST/" && ok "license-public.jwk"

# ---------------------------------------------------------------- 5) 元信息
{
  echo "stamp=$STAMP"
  echo "base=$BASE"
  echo "yiyi_base=$YIYI_BASE"
  echo "git=$(git -C "$BASE" rev-parse --short HEAD 2>/dev/null || echo none)"
  echo "image_prefix=$(env_get YIYI_IMAGE_PREFIX)"
  echo "image_suffix=$(env_get YIYI_IMAGE_SUFFIX)"
  echo "base_tag=$(env_get YIYI_BASE_TAG)"
  echo "--- containers ---"
  docker ps --format '{{.Names}}\t{{.Image}}' | grep -i yiyi || true
} > "$DEST/meta.txt"
ok "meta.txt（镜像 tag / git 版本，重装时用来对齐版本）"

# ---------------------------------------------------------------- 6) 校验
( cd "$DEST" && sha256sum pg.sql env.bak meta.txt \
    $( [[ -f uploads.tar.gz ]] && echo uploads.tar.gz ) \
    $( [[ -f license.tar.gz ]] && echo license.tar.gz ) > SHA256SUMS )
say "完成"
du -sh "$DEST"
echo
cat <<EOF
   备份内容：
     $DEST/env.bak            ← 丢了：TOTP 全部要重绑，已存网盘凭据永远解不开
     $DEST/pg.sql             ← 用户 / 媒体库 / 节点注册 / 播放历史
     $DEST/uploads.tar.gz     ← 用户上传的实体文件
     $DEST/license.tar.gz     ← 占位 lease（补丁生效前置条件）
     $DEST/meta.txt           ← 当时的镜像 tag 与 git 版本

   删目录重装的恢复顺序（顺序错了 Flyway 会在空库上先跑一遍）：
     1. 新目录 git clone 本仓库，把 env.bak 拷成 .env 并改 YIYI_BASE 为新路径
     2. 只起数据库：docker compose up -d postgres redis
     3. 灌库：  docker exec -i \$(容器名) psql -U $DBUSER -d postgres < pg.sql
        （pg_dumpall 自带 CREATE ROLE / CREATE DATABASE，导到 postgres 库即可）
     4. 解 uploads.tar.gz 到 \$YIYI_BASE/data/config/、license.tar.gz 到 \$YIYI_BASE/data/
     5. ./upgrade.sh --precheck <tag>  →  ./upgrade.sh <tag>
     6. 验证：四端口 /api/license/status 全 ACTIVE、能登录老账号、节点列表还在
EOF

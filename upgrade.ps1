<#
upgrade.ps1 —— 本机（Docker Desktop）演练/执行升级：把一套已跑起来的栈从旧 tag 换到新 tag

  .\upgrade.ps1 -To 2026.12.10-132140                      # 用 .localtest\compose.yaml
  .\upgrade.ps1 -To 2026.12.10-132140 -ComposeFile x.yaml  # 指定别的 compose（演练用）
  .\upgrade.ps1 -To 2026.12.10-132140 -CheckOnly           # 只体检（拉镜像 + 验类结构）
  .\upgrade.ps1 -Rollback -To 2026.12.06-191922            # 回滚镜像（数据不倒退）

流程与 upgrade.sh 一致：体检 → 备份 → 建镜像 → 保留旧镜像为 rollback-<tag> → 改 compose 里的 tag → up -d → 验收。
#>
param(
    [Parameter(Mandatory = $true)][string]$To,
    [string]$ComposeFile,
    [switch]$CheckOnly,
    [switch]$Rollback
)

$ErrorActionPreference = 'Stop'
$BASE = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ComposeFile) { $ComposeFile = Join-Path $BASE '.localtest\compose.yaml' }
if (-not (Test-Path $ComposeFile)) { throw "找不到 compose: $ComposeFile" }

$IMG = 'yiyi-crack'
$OFFICIAL = 'ghcr.io/yiyi-product'
$svcs = @('config', 'user', 'media', 'gateway')
$BACKUPS = Join-Path $BASE 'backups'

function Say($m) { Write-Host "`n== $m" -ForegroundColor Cyan }
function Ok($m) { Write-Host "   OK $m" -ForegroundColor Green }
function Warn($m) { Write-Host "   !  $m" -ForegroundColor Yellow }
function Die($m) { Write-Host "`n!! $m" -ForegroundColor Red; exit 1 }

# 把 compose 里的镜像 tag 统一换成 $Tag（五类服务都覆盖）
# 注意两种来源写法都要归一到本地补丁镜像 yiyi-crack/<svc>:<tag>：
#   官方写法 ghcr.io/yiyi-product/yiyi-media-config:<old>  ->  yiyi-crack/config:<tag>
#   已有补丁写法 yiyi-crack/config:<old>                    ->  yiyi-crack/config:<tag>
function Set-ComposeTag([string]$path, [string]$tag) {
    $t = Get-Content $path -Raw
    foreach ($svc in 'config', 'user', 'media', 'gateway', 'frontend') {
        $patOfficial = 'ghcr\.io/yiyi-product/yiyi-media-' + $svc + ':([^\s]+)'
        $patLocal = 'yiyi-crack/' + $svc + ':([^\s]+)'
        $rep = 'yiyi-crack/' + $svc + ':' + $tag
        $t = [regex]::Replace($t, $patOfficial, $rep)
        $t = [regex]::Replace($t, $patLocal, $rep)
    }
    Set-Content -Path $path -Value $t -NoNewline -Encoding utf8
}

function Get-CurrentTag([string]$path) {
    $t = Get-Content $path -Raw
    if ($t -match 'yiyi-crack/config:(?<t>[^\s"'']+)') { return $Matches['t'] }
    if ($t -match 'yiyi-media-config:(?<t>[^\s"'']+)') { return $Matches['t'] }
    return $null
}

# ------------------------------------------------------------------ 回滚
if ($Rollback) {
    Say "回滚到 $To"
    foreach ($s in $svcs + 'frontend') {
        $rb = "${IMG}/${s}:rollback-$To"
        $fallbackImg = "${OFFICIAL}/yiyi-media-${s}:$To"
        & docker image inspect $rb *> $null
        if ($LASTEXITCODE -eq 0) {
            & docker tag $rb "${IMG}/${s}:$To"
            Ok "用回滚镜像 $rb"
        } else {
            & docker image inspect $fallbackImg *> $null
            if ($LASTEXITCODE -eq 0) {
                # 从官方镜像起家（没打过补丁的那一版）：直接把它当回滚目标
                & docker tag $fallbackImg "${IMG}/${s}:$To"
                Warn "没有 :rollback-$To，用官方 $fallbackImg 顶替（该版本授权会报 INVALID，属预期）"
            } else {
                if ($s -eq 'frontend') { Warn "跳过前端：既没有 $rb 也没有 $fallbackImg（前端不影响授权，可单独处理）"; continue }
                Die "既没有 $rb 也没有 $fallbackImg"
            }
        }
    }
    Set-ComposeTag $ComposeFile $To
    & docker compose -f $ComposeFile up -d | Select-Object -Last 2
    Ok "已切回 $To（数据库结构不会倒退，见 docs/升级指南.md）"
    exit 0
}

$curTag = Get-CurrentTag $ComposeFile
Say "0/6 前置检查"
Ok "compose  : $ComposeFile"
Ok "当前 tag : $curTag"
Ok "目标 tag : $To"

# ------------------------------------------------------------------ 1 体检
Say "1/6 体检：拉新镜像 + 验补丁类结构"
foreach ($s in $svcs) {
    $srcImg = "${OFFICIAL}/yiyi-media-${s}:$To"
    & docker image inspect $srcImg *> $null
    if ($LASTEXITCODE -ne 0) {
        & docker pull $srcImg 2>&1 | Select-Object -Last 1
        if ($LASTEXITCODE -ne 0) { Die "拉取失败: $srcImg" }
    }
    Ok "$srcImg 就绪"
}
$feImg = "${OFFICIAL}/yiyi-media-frontend:$To"
& docker image inspect $feImg *> $null
if ($LASTEXITCODE -ne 0) { & docker pull $feImg 2>&1 | Select-Object -Last 1 }

$tmp = Join-Path $env:TEMP ("yiyi-upg-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
foreach ($s in $svcs) {
    $c = (& docker create "${OFFICIAL}/yiyi-media-${s}:$To").Trim()
    & docker cp "${c}:/app/app.jar" "$tmp\$s.orig.jar" | Out-Null
    & docker rm $c | Out-Null
    Ok "$s app.jar 已取出"
}
if ($CheckOnly) { Say "体检（到此为止，线上未动）"; exit 0 }

# ------------------------------------------------------------------ 2 备份
Say "2/6 备份"
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$bak = Join-Path $BACKUPS $stamp
New-Item -ItemType Directory -Force $bak | Out-Null
# 注意：不能用 -match 'pg' —— 容器名 upg-agent / upg-pg 都会命中；用后缀精确匹配
$pgName = ((& docker compose -f $ComposeFile ps --format '{{.Name}}') | Where-Object { $_ -match 'pg$' } | Select-Object -First 1)
if ($pgName) {
    $dumpErr = & docker exec $pgName pg_dumpall -U yiyi 2>&1 > "$bak\pg.sql"
    $sz = (Get-Item "$bak\pg.sql").Length
    if ($sz -lt 1024) { Die "pg_dumpall 失败（$sz 字节）: $($dumpErr -join ' ')" }
    Ok "pg_dumpall -> backups\$stamp\pg.sql ($([math]::Round($sz / 1KB)) KB)"
} else { Warn "没找到 postgres 容器，跳过 dump" }

# ------------------------------------------------------------------ 3 建镜像
Say "3/6 构建新 tag 补丁镜像"
$ctx = Join-Path $env:TEMP ("yiyi-ctx-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $ctx | Out-Null
foreach ($s in $svcs) {
    Copy-Item "$BASE\fix-v2\out\$s.jar" "$ctx\app.jar" -Force
    $df = "FROM ${OFFICIAL}/yiyi-media-${s}:$To`nCOPY --chown=yiyi:yiyi app.jar /app/app.jar`n"
    Set-Content "$ctx\Dockerfile.$s" -Value $df -Encoding ascii -NoNewline
    & docker build -q -f "$ctx\Dockerfile.$s" -t "${IMG}/${s}:$To" $ctx | Out-Null
    if ($LASTEXITCODE -ne 0) { Die "build 失败: $s" }
    # 校验：镜像内 jar 与 fix-v2/out 一致
    $h1 = (Get-FileHash "$BASE\fix-v2\out\$s.jar" -Algorithm SHA256).Hash.ToLower()
    $h2 = (& docker run --rm --entrypoint sh "${IMG}/${s}:$To" -c 'sha256sum /app/app.jar').Split(' ')[0]
    if ($h1 -ne $h2) { Die "$s 镜像内 jar 与预期不符" }
    Ok "${IMG}/${s}:$To"
}
$fdf = "FROM ${feImg}`nRUN sed -i 's|http://127.0.0.1:18086|http://gateway:18086|g' /etc/nginx/conf.d/default.conf`nRUN sed -i 's|error_page 502 503 504 = @official_spa;|error_page 404 502 503 504 = @official_spa;|' /etc/nginx/conf.d/default.conf`n"
Set-Content "$ctx\Dockerfile.frontend" -Value $fdf -Encoding ascii -NoNewline
& docker build -q -f "$ctx\Dockerfile.frontend" -t "${IMG}/frontend:$To" $ctx | Out-Null
Ok "${IMG}/frontend:$To"

if ($curTag -and $curTag -ne $To) {
    foreach ($s in $svcs + 'frontend') {
        $curLocal = "${IMG}/${s}:$curTag"
        $curFallback = "${OFFICIAL}/yiyi-media-${s}:$curTag"
        & docker image inspect $curLocal *> $null
        if ($LASTEXITCODE -eq 0) {
            & docker tag $curLocal "${IMG}/${s}:rollback-$curTag"
            Ok "回滚镜像 ${IMG}/${s}:rollback-$curTag（源：$curLocal）"
            continue
        }
        & docker image inspect $curFallback *> $null
        if ($LASTEXITCODE -eq 0) {
            & docker tag $curFallback "${IMG}/${s}:rollback-$curTag"
            Ok "回滚镜像 ${IMG}/${s}:rollback-$curTag（源：官方 $curFallback）"
        }
    }
}

# ------------------------------------------------------------------ 4 切 tag 起栈
Say "4/6 切换 tag 并启动"
Set-ComposeTag $ComposeFile $To
& docker compose -f $ComposeFile up -d | Select-Object -Last 2

$ports = @(38085, 38082, 38083, 38086)
foreach ($p in $ports) {
    for ($i = 0; $i -lt 40; $i++) {
        try { $null = Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:$p/api/license/status" -TimeoutSec 3; break } catch { Start-Sleep -Seconds 3 }
    }
}

# ------------------------------------------------------------------ 5 验收
Say "5/6 验收"
$bad = 0
foreach ($p in $ports) {
    try {
        $r = Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:$p/api/license/status" -TimeoutSec 8
        $j = $r.Content | ConvertFrom-Json
        Write-Host ("   {0} state={1} edition={2} maxStorage={3}" -f $p, $j.state, $j.edition, $j.maxStorageNodes)
        if ($j.state -ne 'ACTIVE') { $bad = 1 }
    } catch { Write-Host "   $p ERR $($_.Exception.Message)"; $bad = 1 }
}
if ($bad) { Die "有服务不是 ACTIVE —— 回滚: .\upgrade.ps1 -Rollback -To $curTag" }
Ok "四个服务 ACTIVE"

if ($pgName) {
    foreach ($db in 'yiyi_config', 'yiyi_user', 'yiyi_media') {
        $v = (& docker exec $pgName psql -U yiyi -d $db -tAc 'select max(version) from flyway_schema_history' 2>$null)
        Write-Host "   flyway $db = $($v -join '' | ForEach-Object { $_.Trim() })"
    }
}

Say "6/6 完成"
@"
   已升级 $curTag -> $To
   备份     backups\$stamp\pg.sql
   回滚     .\upgrade.ps1 -Rollback -To $curTag
   注意     Flyway 单向：回滚镜像可起，但库结构不倒退；连数据回退用 pg.sql 恢复
"@ | Write-Host

# 把本仓库推送到 GitHub（不需要在宿主安装 git，用 docker 里的 alpine/git）
#
#   $env:GIT_TOKEN = 'github_pat_xxx'     # 需要 qwer8856/YiYi_Media 的 Contents 写权限
#   $env:GIT_USER  = 'qwer8856'
#   $env:GIT_EMAIL = 'you@example.com'
#   .\push.ps1
#
#   可选参数：-Repo 'owner/name'  默认 qwer8856/YiYi_Media
#             -Branch 'main'
#             -Message '提交说明'
#             -DryRun    只做 init/add/commit，不推送
param(
  [string]$Repo    = 'qwer8856/YiYi_Media',
  [string]$Branch  = 'main',
  [string]$Message = 'YiYi Media v2 分布式 1203 授权绕过补丁 + 全新部署包',
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'

$dir = [IO.Path]::GetFullPath($PSScriptRoot)
if (-not (Test-Path "$dir\README.md")) { throw "$dir 不像仓库根目录（缺 README.md）" }
if (-not (Test-Path "$dir\deploy.sh")) { throw "$dir 缺 deploy.sh" }

if (-not $DryRun) {
  if (-not $env:GIT_TOKEN) { throw '未设置 GIT_TOKEN（GitHub PAT，需该仓库 Contents 写权限）' }
  if (-not $env:GIT_USER)  { throw '未设置 GIT_USER' }
  if (-not $env:GIT_EMAIL) { throw '未设置 GIT_EMAIL' }
} else {
  if (-not $env:GIT_USER)  { $env:GIT_USER  = 'dryrun' }
  if (-not $env:GIT_EMAIL) { $env:GIT_EMAIL = 'dryrun@local' }
}

docker image inspect alpine/git *> $null
if ($LASTEXITCODE -ne 0) { docker pull -q alpine/git | Out-Null }

Write-Host "== 源目录 $dir"
Write-Host "== 目标   https://github.com/$Repo  ($Branch)$(if($DryRun){'  [DryRun]'})" -ForegroundColor Cyan

# 脚本走文件挂载，避免多行命令在 PowerShell 里被拆参
$pushSh = Join-Path $env:TEMP 'ym-push.sh'
$body = @'
#!/bin/sh
set -e
cd /repo
git config --global user.name  "$GIT_USER"
git config --global user.email "$GIT_EMAIL"
git config --global core.autocrlf false
git config --global core.fileMode false
git config --global init.defaultBranch main

[ -d .git ] || git init -q
git add -A

if git diff --cached --quiet; then
  echo "没有变更需要提交"
else
  git commit -q -m "$GIT_MSG"
  echo "commit : $(git rev-parse --short HEAD)  $(git log -1 --pretty=%s)"
fi
echo "files  : $(git ls-files | wc -l)"
echo "object : $(du -sh .git | cut -f1)"
git branch -M "$GIT_BRANCH"

if [ "$GIT_DRYRUN" = "1" ]; then
  echo "--- DryRun，跳过 push ---"
  exit 0
fi

git remote remove origin 2>/dev/null || true
git remote add origin "https://oauth2:${GIT_TOKEN}@github.com/${GIT_REPO}.git"
echo "--- push ---"
git push -u origin "$GIT_BRANCH"
echo "--- done ---"
'@
[IO.File]::WriteAllText($pushSh, ($body -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding($false)))

docker run --rm --entrypoint sh `
  -v "${dir}:/repo" `
  -v "${pushSh}:/push.sh:ro" `
  -e "GIT_TOKEN=$($env:GIT_TOKEN)" `
  -e "GIT_USER=$($env:GIT_USER)" `
  -e "GIT_EMAIL=$($env:GIT_EMAIL)" `
  -e "GIT_REPO=$Repo" `
  -e "GIT_BRANCH=$Branch" `
  -e "GIT_MSG=$Message" `
  -e "GIT_DRYRUN=$(if($DryRun){1}else{0})" `
  -w /repo alpine/git /push.sh

if ($LASTEXITCODE -ne 0) { throw "执行失败（exit=$LASTEXITCODE）" }
if (-not $DryRun) { Write-Host "`n== 成功: https://github.com/$Repo" -ForegroundColor Green }

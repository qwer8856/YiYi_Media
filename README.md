# YiYi Media v2 分布式 —— 1229 授权绕过补丁 + 全新部署包

面向 `ghcr.io/yiyi-product/yiyi-media-*:2026.12.29-150025`（Spring Boot 4.0.8 / Java 21）。
一条命令把这套分布式控制面装起来，或把已有的旧版本升上来。

> 本仓库只做两件事：**给 1229 的四个 Java 服务打补丁**、**用补丁镜像起一套完整栈**。
> 不动原生库 `libyiyi_license_native.so`，不注入动态库，不改 license-agent。
>
> 已部署 1210/1206/1203 的，直接看下一节 **[升级已有部署](#升级已有部署克隆安装的三步)**：拉库 → 赋权 → `./upgrade.sh 2026.12.29-150025`（自动备份 + 可秒级回滚）。

---

## 快速开始（全新服务器）

```bash
# 1) 克隆
git clone https://github.com/qwer8856/YiYi_Media.git
cd YiYi_Media

# 2) 一键部署
chmod +x deploy.sh fix-v2/build.sh
./deploy.sh
```

`deploy.sh` 会：检查环境 → 生成 `.env`（含不可再生密钥）→ 拉 1229 官方镜像 →
用 `fix-v2/out/*.jar` 构建补丁镜像 → 起 8 个服务 → 验收四服务 `ACTIVE`。

跑完打印网页地址、初始化令牌、建管理员命令。

### 拉镜像超时怎么办

`ghcr.io` 在部分地区不稳（典型报错：`net/http: timeout awaiting response headers`）。脚本已内置 3 次重试，仍失败可走加速器：

```bash
GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh
```

手工拉单个镜像：

```bash
IMG=ghcr.io/yiyi-product/yiyi-media-gateway:2026.12.29-150025
for i in 1 2 3 4 5; do docker pull "$IMG" && break; sleep 10; done
```

多架构清单解析失败时加 `PULL_PLATFORM=linux/amd64`。已拉取的镜像会被跳过，重跑 `./deploy.sh` 即可续上。

| 项 | 要求 |
|---|---|
| 系统 | Linux x86_64（Ubuntu 22.04+ / Debian 12+） |
| Docker | 24+，含 compose v2 |
| 内存 | ≥ 8 GB |
| 磁盘 | ≥ 20 GB |
| 端口 | `18080 18082 18083 18085 18086 18088 5432 6379` |
| 出网 | 能拉 `ghcr.io`（约 3 GB）与 `docker.io` |

---

## 升级已有部署（克隆安装的，三步）

> 部署目录是从本仓库 `git clone` 的（有 `.git`）。本次目标版本 **2026.12.29-150025**（上一版 2026.12.27-155100）。
> 全过程 5～10 分钟，数据目录原地不动，自动备份，可秒级回滚。

> **懒人版一条命令（仿官方 `install.sh`）**：`git pull --ff-only && sudo ./install.sh` —— 不备份、不在本机打补丁：直接 `docker pull gongjuren8856/*:latest`（我们自己推的补丁镜像）→ 改 `.env` → `docker compose up -d` → 等健康并验 ACTIVE，和官方 `install.sh` 拉 `:latest` 重建是同一种升级方式。也支持 `./install.sh 2026.12.29-150025`（指定版本 tag）、`./install.sh --rollback`（切回上次记录的镜像）、`./install.sh --help`。要“体检 / 先备份 / 本机重打补丁”用 `./upgrade.sh`（`--check`、`--no-backup`、`--prebuilt gongjuren8856` 等）。官方发新版后需我先同步并把新版本打成 `:latest` 推到 `gongjuren8856`。

**① 拉库**

```bash
cd ~/YiYi_Media
git stash push -m "pre-upgrade" -- upgrade.sh backup.sh package-images.sh 2>/dev/null || true
git pull                                             # 应到 c2c320b 或更新（含 1229 适配）
git log --oneline -1
```

连不上 github（本地代理失效：`Failed to connect ... via 127.0.0.1`）时直连绕过：

```bash
git -c http.proxy= -c https.proxy= pull
```

> 合并被挡（`Your local changes to the following files would be overwritten by merge`）时：先 `git status --short`
> 看是哪些文件，`git diff --numstat -- <文件>` 判断有无内容改动；只有权限位就按上面的 `git stash push` 再 merge；
> 确有内容要保留则 merge 后 `git stash pop`。未跟踪文件（如 `compose.heap-override.yaml`）不挡合并。

**② 赋权**

```bash
cd ~/YiYi_Media
chmod +x upgrade.sh backup.sh package-images.sh deploy.sh fix-v2/build.sh
ls -l upgrade.sh backup.sh | awk '{print $1, $NF}'
```

非 root 用户需要能访问 docker：`sudo usermod -aG docker $USER` 后重新登录。

**③ 三重校验（拉对了没有，缺一条就别升）**

```bash
cd ~/YiYi_Media
cat fix-v2/out/BUILT_FOR           # 期望：2026.12.29-150025
grep -n 'VERIF   =' fix-v2/src/PatchCore.java        # 期望：xa745e64b9a7c2533d914
grep -c 'isProtectedBuild' fix-v2/src/PatchCore.java # 期望：> 0（1218 起新版标志；1217 旧版是 0）
grep -c BUILT_FOR upgrade.sh       # 期望：> 0
grep -c 'M5 in d' fix-v2/build.sh  # 期望：1
```

**④ 一键升级**

```bash
cd ~/YiYi_Media
./upgrade.sh 2026.12.29-150025
```

不在本机打补丁、直接拉已推好的成品镜像（二选一）：

```bash
./upgrade.sh --prebuilt gongjuren8856 2026.12.29-150025
```

**⑤ 成功判定**（脚本自己打印，核对这四行）

```
== 1/6 体检   ✓ fix-v2/out 预构建版本: 2026.12.29-150025
== 3/6 建镜像 ✓ yiyi-crack/config:2026.12.29-150025（839 MB）
== 4/6 切 tag  Container yiyi-config/user/media/gateway/frontend Started
== 5/6 验收   18085/18082/18083/18086 → state=ACTIVE
              flyway yiyi_config = 178 / yiyi_user = 332 / yiyi_media = 464（示例值，以实际打印为准）
```

一分钟复核 + 建节点（只改一半的补丁在这里必 403）：

```bash
for p in 18085 18082 18083 18086; do printf '%s ' $p; curl -s http://127.0.0.1:$p/api/license/status | head -c 90; echo; done

read -rsp 'admin 密码: ' PW; echo
TOKEN=$(curl -s -X POST http://127.0.0.1:18082/api/auth/login \
  -H 'Content-Type: application/json' -d "{\"username\":\"admin\",\"password\":\"$PW\"}" \
  | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p'); unset PW
curl -s -X POST http://127.0.0.1:18085/api/config/nodes -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"nodeName":"verify-node","serviceName":"YiYi-control-storage","expectedHost":"storage.local",
       "expectedPort":18084,"expectedScheme":"http","listenPort":18084,"regionCode":"local",
       "ispTagsJson":"[]","routingCapacityJson":"{}"}'
# 期望：HTTP 200 + "status":"PENDING" + "nodeScope":"EXTERNAL"
```

**⑥ 失败对照**

| 位置 | 现象 | 处理 |
|---|---|---|
| ① | `git pull`/`git merge` 被 `upgrade.sh`（或 `backup.sh`、`package-images.sh`）挡住 | `git stash push -- upgrade.sh backup.sh package-images.sh` 或 `git checkout -- <文件>` 后重试；`git diff --numstat -- <文件>` 判断是否只有权限位 |
| ① | 合并成功但 `BUILT_FOR`/`VERIF` 还是旧版 | `fix-v2` 没跟上：`git log --oneline -1` 应为 `c2c320b` 或更新，重跑 `git merge --ff-only origin/main` |
| ① | `git merge --ff-only` 报 `not possible to fast-forward` | 本地多了提交 → `git log --oneline origin/main..HEAD` 看是什么，`git reset --hard origin/main`（丢弃本地提交）或先 `git stash` |
| ① | 连不上 github | `git -c http.proxy= -c https.proxy= pull` |
| ② | `Permission denied` | 漏了 `chmod +x upgrade.sh`；或在 docker 组 |
| ③ | `BUILT_FOR` 不是目标 tag / grep 计数不对 | 没拉到最新提交，回到 ① |
| ④ 1/6 | `5 参入口没命中` | 官方又重混淆了类名 → 改 `fix-v2/src/PatchCore.java` 的 `VERIF`（**线上未动**）；`build.sh` 自动探测类名，只有描述符变了才需要动手 |
| ④ 1/6 | `patched … 5arg=3 6arg=1 bind=0` + `入口方法没按预期命中`（`StubClaims.class` 2671 B） | 本地 `fix-v2` 还是 1217 的 `PatchCore`（不认识 1218 起的 `(LicenseValidation,Instant,boolean)` 绑定层）→ 先合到 `c2c320b` 或更新再重跑；**不是官方又改结构** |
| ④ 1/6 | `m8=0` 或 `prot=0` | 本地 `PatchCore` 缺 1218 新增门（8 参 nodeLease / `isProtectedBuild`）→ 拉最新 `fix-v2`；`5arg=0` 或 `6arg=0` 才是官方又改结构 |
| ④ 2/6 | `pg_dumpall 失败` | 容器名不是 `yiyi-postgres` 或 `YIYI_DB_USER` 不对（**线上未动**） |
| ④ 4~5/6 | 有服务不是 `ACTIVE` | `./upgrade.sh --rollback` 秒回旧版，把报错贴出来 |

`1~3/6` 失败线上零改动，修完重跑；`4~5/6` 失败只能回滚。要连数据一起退：

```bash
docker compose down
docker exec -i yiyi-postgres psql -U yiyi -d postgres < backups/<时间戳>/pg.sql
./upgrade.sh --rollback
```

**下次官方发新 tag**：先探路，别只改 `VERIF`。

```bash
NEW_TAG=2026.XX.XX-XXXXXX
cd ~/YiYi_Media && git pull && chmod +x upgrade.sh
./upgrade.sh --precheck $NEW_TAG
./upgrade.sh --check    $NEW_TAG     # 失败看 5arg/6arg/m8/prot 哪项没命中
./upgrade.sh            $NEW_TAG
```

> 1218 起不是「只改 VERIF」：新增 8 参 nodeLease 入口（2 重载）→ `StubClaims.receiptOk()`、
> `FileLicenseRuntime.isProtectedBuild()` → false、绑定层 `(LicenseValidation,Instant,boolean)` 恒等返回。
> `bind=0`/`m8=0`/`prot=0` 先确认本地 `PatchCore` 是不是最新版；`5arg=0` 或 `6arg=0` 才是官方又改结构。

校验器类名对照（确定要不要改 `VERIF`）：`x190f769c4892f2f6c243`(2026.12.03-140711) → `xa54b03725f00f0195ad1`(2026.12.06-191922) → `x7d545182cf872605bf0a`(2026.12.10-132140) → `xf27100fc84eedcdca228`(2026.12.15-133017) → `xf13fc03fc63894d42995`(2026.12.17-220154) → `x72f50bf1ac23add24dc2`(2026.12.18-093814) → `xfb2ff362250cf836e144`(2026.12.22-135815) → `xcde854615e0b91497972`(2026.12.25-123113) → `xa4ad96ef97ad0e7cb4cd`(2026.12.27-155100) → `xa745e64b9a7c2533d914`(2026.12.29-150025)。

一页版与逐步 SOP 见 [`docs/升级速查.md`](docs/升级速查.md)、[`docs/升级操作手册.md`](docs/升级操作手册.md)。

---

## 单机版（v1-standalone）在另一个分支

官方仓库 `YiYi-media-deploy` 的 `main` 分支是**单机版**：一个聚合镜像
`yiyi-media-standalone`（内置 8 个服务）+ postgres + redis。

本仓库不把两套混在一起，**单机版放在独立分支**：

```bash
git clone -b v1-standalone https://github.com/qwer8856/YiYi_Media.git YiYi_Media_v1
cd YiYi_Media_v1
sudo ./deploy-standalone.sh /opt/yiyi_media
```

[`v1-standalone` 分支](https://github.com/qwer8856/YiYi_Media/tree/v1-standalone) 里的内容：

```
README.md                单机版完整说明（含三个部署坑）
deploy-standalone.sh     一键：拉镜像→建补丁镜像→放占位文件→换镜像→验收
fix-v2/                  补丁工具 + out/*.jar
files/                   占位 lease.jwt / license-public.jwk
```

分支之间共享同一批 jar（git 按内容寻址，不额外占空间），因为实测单机版
`/opt/yiyi/services/` 下 config/gateway/media/user 四个 jar 与分布式版**逐字节相同**，
`storage.jar` 不参与授权判定。区别只在 `StubClaims` 按容器环境变量
`YIYI_DEPLOYMENT_MODE` 选择 edition：`STANDALONE` / `DISTRIBUTED`。

---

## 仓库结构

```
.
├── deploy.sh                 一键部署（新机器）
├── compose.yaml              生产 compose（8 服务，network_mode: host）
├── pg-init.sql               建四个业务库
├── .env.example              环境变量样例
├── files/
│   ├── lease.jwt             占位租约（补丁只验存在性）
│   └── license-public.jwk    占位公钥
├── agent-stub/agent.py       桩 license-agent（让「新增节点」能过）
├── fix-v2/                   补丁工具包
│   ├── out/*.jar             四个已打好的 jar（1229 专用，开箱可用）
│   ├── build.sh              对其它 tag 现场打补丁
│   ├── patch_jar2.py         注入器
│   ├── verify_patch.py       结构校验
│   ├── src/                  PatchCore.java / StubClaims.java
│   └── stub/                 LicenseVerifier 桩
├── .localtest/               本机 Windows 验证用（bridge + 3808x 端口）
└── docs/
    ├── 部署教程.md            完整部署教程（15 节）
    ├── 从-11.29-升级到-1203.md 旧部署升级指南
    └── 真实栈验证记录.txt      验证输出留档
```

---

## 补丁做了什么

1229 的授权判定在 Java 层有六处门，全部短路：

```
LicenseVerifier.verify(...)                      -> 桩，返回 ACTIVE
xa745e64b9a7c2533d914  5 参校验入口（3 个重载）   -> StubClaims.active(null)
xa745e64b9a7c2533d914  6 参校验入口（带 operation）-> StubClaims.active(op)
xa745e64b9a7c2533d914  8 参校验入口（2 个重载，1218 新增，nodeLease 凭证）-> StubClaims.receiptOk()（code=NODE_ALLOCATION_RECEIPT_OK）
FileLicenseRuntime.isProtectedBuild()             -> 恒等 false（1218 新增；否则强制要求 nodeLease）
FileLicenseRuntime 的绑定层 (LicenseValidation,Instant,boolean) -> 恒等返回（1218 起多一个 boolean 参数）
```

改动落在内层 `BOOT-INF/lib/YiYi-license-core-*.jar` 的 4 个 class 上（3 改 1 增），
外层 jar 其余条目原样保留，内层 jar 以 `ZIP_STORED` 写回。

> 版本说明：1203 里这个校验器类叫 `x190f769c4892f2f6c243`，1206 重新混淆成 `xa54b03725f00f0195ad1`，
> 1210 为 `x7d545182cf872605bf0a`，1215 为 `xf27100fc84eedcdca228`，1217 为 `xf13fc03fc63894d42995`，1218 为 `x72f50bf1ac23add24dc2`，1222 为 `xfb2ff362250cf836e144`，1225 为 `xcde854615e0b91497972`，1227 为 `xa4ad96ef97ad0e7cb4cd`，1229 为 **`xa745e64b9a7c2533d914`**；5 参入口有 3 个同描述符重载（混淆器把一堆方法改成同名）。
> `PatchCore` 现在**只按方法描述符匹配、不看方法名**，所以换名不影响。
>
> 另一个 1206 的变化：`LicenseClaims` 多了一个 `RuntimeSyncProfile` 字段（运行时同步画像）。
> `StubClaims` 显式给一个 `enabled=false` 的空画像而不是 `null`——
> `RuntimeSyncProfile.isActiveAt()` 会先判 `enabled` 再解引用，给空画像可确保新的同步逻辑不会 NPE。

### 为什么要改四个地方

| 入口 | 调用方 | 只改 `LicenseVerifier` 会怎样 |
|---|---|---|
| `verify(...)` 5 参 | `LicenseVerifier.verify` | ✅ 状态接口正常 |
| `xa745e64b9a7c2533d914` 6 参 | `FileLicenseRuntime.require / requireNodeAllocation` | ❌ 加节点仍被拒 |
| 8 参 nodeLease（1218 新增） | `FileLicenseRuntime.verifyNodeAllocationReceipt` | ❌ 报 `NODE_ALLOCATION_RECEIPT_OK` 不匹配 |
| `isProtectedBuild()`（1218 新增） | config 的 `LicenseNodeQuotaService` | ❌ 无 `nodeLease` 时直接抛「授权服务器未返回有效签名节点分配凭证」 |
| `FileLicenseRuntime` 绑定层 | `withAgentBinding` | ❌ 读不到 agent 持钥证明 → `LICENSE_AGENT_BINDING_FAILED` |

只改第一个是社区里流传的旧做法，症状是「界面显示 ACTIVE，但新增节点必失败」。

---

## 为什么不用「替换原生库信任根」

11.29 的旧做法是把 `.so` 里 43 字符的厂商 Ed25519 公钥等长替换成自己的，再自建 license-center 签租约。1203 上这条路走不通：

| 检查 | 结果 |
|---|---|
| 1203 `.so` 里搜旧公钥 `wKWitITf11oh1kRC-…` | **0 命中** |
| 同 jar 内搜同一根针 | 0 命中 |
| 1203 `.so` 里的 `prf_…` kid | 从 `prf_961cc485…` 换成 `prf_4a0866f2…` |

厂商把「单一信任根」改成了「按 JWT header 的 kid 查白名单」（新增错误码 `LICENSE_KEY_ID_MISSING` / `LICENSE_TRUST_KEY_MISMATCH` / `LICENSE_TRUST_KEY_UNPINNED`）。公钥不再是明文 43 字符，等长替换无从下手。

---

## 生效前置条件（两个文件）

补丁在校验**之前**先查文件，缺了直接 `UNACTIVATED`：

```bash
data/license/lease/lease.jwt            # 内容不需要能验签，存在即可
files/license-public.jwk                # 同上
```

`deploy.sh` 会自动放置。手工部署时别忘了。

---

## 验证过什么

在真实 1203 镜像 + 镜像内真 `.so` + postgres/redis 的栈上：

| 项 | 结果 |
|---|---|
| 四个服务 `/api/license/status` | `ACTIVE / DISTRIBUTED / maxStorageNodes=2147483647` |
| `deployment/capabilities` | `editionMatchesDeployment=true`、`externalManagedNodesAllowed=true` |
| 建 Storage 节点 | HTTP 200，`status=PENDING` |
| 建 Play Agent 节点 | HTTP 200，`status=PENDING` |
| agent 侧观测 | `/v1/renew` ×3、`/v1/node-allocations` ×2、**`/v1/proof` 0 次** |
| 网页 | `YiYi Control Center`，前端反代 `/api/` 正常 |

对照组（只改 `LicenseVerifier` 的旧补丁）：状态 `LICENSE_AGENT_BINDING_MISMATCH`，建节点 **403**；再往前那版把内层 jar 写成 DEFLATED，服务直接起不来（`Lookup method resolution failed`）。

---

## 换版本

`fix-v2/out/*.jar` 只对 `2026.12.29-150025` 有效。换 tag 有两条路：

**A. 已有部署要升级（推荐）** —— 保留数据、自动备份、可回滚：

```bash
./upgrade.sh 2026.12.29-150025        # 六步走：体检 → 备份 → 建镜像 → 切 tag → 验收 → 收尾
./upgrade.sh --precheck 2026.12.29-150025  # 本机自检（不联网/不动线上）：缺什么一次说清
./upgrade.sh --check 2026.12.29-150025     # 拉镜像 + 验补丁命中，仍不动线上
./upgrade.sh --rollback                    # 回滚到上一版
```

拉镜像 / 建镜像 / `pg_dumpall` / `tar` 全程有进度：TTY 下单行滚动「耗时 + 层进度或已写入体积」，
输出被重定向到日志时每 10 秒打一行心跳，失败才把日志打出来。

**克隆部署三步走**（拉库 → 赋权 → 一键升级）见 [`docs/升级速查.md`](docs/升级速查.md)；逐步 SOP（验收 5 项、回滚、换 tag 处置）见 [`docs/升级操作手册.md`](docs/升级操作手册.md)；原理与 Caveat 见 [`docs/升级指南.md`](docs/升级指南.md)。

**B. 全新部署或想重打一遍**：

```bash
./deploy.sh --tag <新tag> --rebuild
```

`--rebuild` 用 `fix-v2/build.sh` 从新镜像现取 jar 打补丁。类结构变了会报 `入口方法没按预期命中` 并中止，不会产出坏包。

> **1227 只换了类名**：校验器类 `xcde854615e0b91497972` → `xa4ad96ef97ad0e7cb4cd`；方法描述符、绑定层、8 参 nodeLease、`isProtectedBuild()` 与 1225/1222/1218 一致。
> **1229 只换了类名**：校验器类 `xa4ad96ef97ad0e7cb4cd` → `xa745e64b9a7c2533d914`；方法描述符、绑定层、8 参 nodeLease、`isProtectedBuild()` 与 1227/1225/1218 一致。
> 1218 那次不是只改常量：新增 8 参 nodeLease 入口（2 个重载）→ `StubClaims.receiptOk()`、`FileLicenseRuntime.isProtectedBuild()` → false、
> 绑定层 `(LicenseValidation,Instant,boolean)` 恒等返回。`fix-v2/src/PatchCore.java` 已改好，别只改 `VERIF`。
> 1229 的 fat jar 位置仍是 `/app/app.jar`（`deploy.sh` / `upgrade.sh` 无需改动）。

---

## 本机验证（Windows）

`.localtest/` 是一套 bridge + `3808x` 端口的本地栈，因为 Docker Desktop 的 host 网络不把端口暴露给宿主：

```powershell
cd .localtest
docker compose up -d      # http://127.0.0.1:38080
docker compose down -v
```

生产请用上级 `compose.yaml` + `deploy.sh`。

---

## 备份（务必做）

想「删目录重装」时能完整还原，只备份这四处（其余都能从仓库和镜像重建）：

| 路径 | 丢了会怎样 |
|---|---|
| `.env` | `YIYI_MFA_SECRET_KEY` 丢了 → 所有 TOTP 用户要重绑；`YIYI_CREDENTIAL_MASTER_KEY` 丢了 → 已存网盘凭据永远解不开 |
| PostgreSQL（导出成 `pg.sql`） | 用户、媒体库、节点注册、播放历史 |
| `data/config/uploads` | 用户上传，库里只有引用 |
| `data/license` + `files/license-public.jwk` | 占位 lease / 公钥，补丁生效的前置条件（丢了要补，但内容不需要能验签） |

一条命令搞定：

```bash
./backup.sh                       # 落盘到 backups/<时间戳>/，含 pg.sql / env.bak / uploads.tar.gz / license.tar.gz / meta.txt / SHA256SUMS
BACKUP_DIR=/mnt/usb ./backup.sh   # 备份到外部盘
```

它内部就是 `docker exec <pg> pg_dumpall` + 三个 tar，脚本末尾会打印恢复顺序。

备份数据库用 `pg_dumpall`，**不要**直接拷 `data/postgres` 目录（运行中物理文件不一致）。

恢复顺序（顺序错了 Flyway 会先在空库上跑一遍迁移）：

```bash
# 1) 新目录重新 clone，把 env.bak 拷成 .env，改 YIYI_BASE 为新路径
# 2) 只起数据库
docker compose up -d postgres redis
# 3) 灌库（pg_dumpall 自带 CREATE ROLE / CREATE DATABASE，导进 postgres 库）
docker exec -i yiyi-postgres psql -U yiyi -d postgres < backups/<时间戳>/pg.sql
# 4) 解 uploads / license 回原位
# 5) ./upgrade.sh --precheck <tag> && ./upgrade.sh <tag>
# 6) 验证：四端口 /api/license/status 全 ACTIVE、老账号能登录、节点列表还在
```

---

## 已知边界

- 只覆盖 Java 层。原生库 `libyiyi_license_native.so` 仍在镜像里，只是不再有调用走到它的判定结果上。
- 「新增节点」依赖 `POST /v1/node-allocations` 返 2xx，由 `agent-stub/agent.py` 提供；不加节点可以整个删掉。
- 升级数据库是 Flyway 单向迁移，**先备份**。
- `fix-v2/apply-prebuilt.sh` 与 `fix-v2/stub/LicenseVerifier.class` 是历史遗留，`deploy.sh` 不依赖它们。

---

> 发版 / 同步作业规范见 [docs/版本同步规范.md](docs/版本同步规范.md)（每次更新版本必须同时更新镜像、三分支、部署脚本、升级脚本和全部 md 文档，并实跑验证）。

## 免责

仅供自有部署的兼容性研究与运维使用。使用前请确认你对该部署拥有合法授权。
---

## 同步官方新版本

官方发新 tag（如 `2026.12.06-191922`）时，按 [`docs/同步新版本检查单.md`](docs/同步新版本检查单.md) 走。

**每次同步必须实测：v2（分布式）+ 单机版。v3 多机只做静态校验（compose 渲染），不要求实跑。**

要点：
- 校验器类名会随版本重新混淆（1203 是 `x190f769c…`，1206 是 `xa54b03725f00f0195ad1`），`PatchCore` 按方法描述符匹配
- `LicenseClaims` 的构造参数个数会变（1206 多一个 `RuntimeSyncProfile`），改 `StubClaims`
- `fix-v2/build.sh` / `patch_jar2.py` 里的类名和断言必须同步改，否则 `--rebuild` 会崩
---

## 迁移数据

从旧版本迁到新版本见 [`docs/迁移数据.md`](docs/迁移数据.md)。

**补丁不影响迁移**：数据库结构、Flyway 迁移、数据目录全是官方的，我们只改了授权判定 4 个类。
实测 1203 → 1206 跨版本迁移：Flyway 自动前进（config 167→169、user 320→321、media 447→450），
用户、节点、密码全部保留，四服务 ACTIVE。

必要条件只有一条：**`.env` 必须带过去**（`YIYI_CREDENTIAL_MASTER_KEY` / `YIYI_MFA_SECRET_KEY` 丢了不可恢复）。
---

## 打包 / 推送镜像

补丁镜像可以在本机构建后推到自己的仓库，供其它机器直接拉：

```bash
# 推到 Docker Hub（先 docker login）
./package-images.sh push --registry gongjuren8856 --tag 2026.12.29-150025 --alias 1229

# 离线包（内网/无外网机器）
./package-images.sh save --tag 2026.12.29-150025          # -> dist/yiyi-images-<tag>.tar + .sha256 + .manifest.txt
./package-images.sh load dist/yiyi-images-2026.12.29-150025.tar

# 远端校验
./package-images.sh verify --registry gongjuren8856 --tag 2026.12.29-150025
```

五镜像。别人（或你自己的新机器）可以直接用这些已经打好的镜像，**本机不再打补丁、不再拉 3 GB 官方镜像**：```bash
./upgrade.sh --prebuilt gongjuren8856 2026.12.29-150025     # 升级：直接拉补丁镜像
./deploy.sh  --prebuilt gongjuren8856 --tag 2026.12.29-150025  # 全新部署：同上
```
`--prebuilt` 会顺手做完整性校验：镜像内 `/app/app.jar` 的 sha256 必须与仓库 `fix-v2/out/<svc>.jar` 一致，不一致直接中止。

五个镜像：`config user media gateway frontend`。推送后把 `.env` 的 `YIYI_IMAGE_PREFIX` 设成命名空间、
`YIYI_IMAGE_SUFFIX` 设成 tag（或短别名）即可，`compose.yaml` 不用改。

---
## 用自己打包的镜像部署

默认从 `ghcr.io` 拉官方镜像再本地打补丁。想用自己的镜像（私有仓库 / 完全离线），见
[`docs/自定义镜像.md`](docs/自定义镜像.md)：

```bash
# 推到自己仓库
./deploy.sh images --registry registry.example.com/yiyi
docker push registry.example.com/yiyi/config:1206   # user/media/gateway/frontend 同理

# 目标机（不碰官方仓库）
./deploy.sh up --registry registry.example.com/yiyi --no-build
```

```bash
# 或者做成离线包（8 个镜像打包后只有 0.82 GB，docker save 会共享层）
./deploy.sh save /tmp/bundle                    # 联网机器导出
./deploy.sh load /tmp/bundle                    # 目标机导入（先校验 sha256）
./deploy.sh up --no-build                       # 起服务，全程零 pull
```
---

## 关于镜像来源

| 形态 | 默认镜像前缀 | 说明 |
|---|---|---|
| v2 分布式（本分支） | `gongjuren8856` | 5 个应用镜像已推到 Docker Hub，`./deploy.sh up` 直接拉 |
| v1 单机版（`v1-standalone` 分支） | `yiyi-free` | **本地构建**，因为 `standalone:1206` 有 2.7 GB，国内网络推 Hub 反复失败 |
| v3 多机（`v3-multi-host` 分支） | `gongjuren8856` | 用的是和 v2 同一批镜像 |

换掉默认前缀：`./deploy.sh up --registry <你的前缀>`，或改 `.env` 里的 `YIYI_IMAGE_PREFIX`。
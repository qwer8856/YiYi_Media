# YiYi Media 单机版（v1-standalone）—— 授权绕过 + 自包含部署

**独立分支，不依赖任何其它仓库或分支。** 一条命令从干净服务器起一套单机版。

- 镜像：`ghcr.io/yiyi-product/yiyi-media-standalone:2026.12.29-150025`
- 形态：一个聚合镜像（内置 8 个服务）+ postgres + redis
- edition：`STANDALONE`（内置 Storage / Play Agent 节点）

> 分布式版（v2）在 [`main` 分支](https://github.com/qwer8856/YiYi_Media)。

---

## 快速开始

```bash
git clone -b v1-standalone https://github.com/qwer8856/YiYi_Media.git YiYi_Media_v1
cd YiYi_Media_v1
chmod +x deploy.sh fix-v2/build.sh
./deploy.sh
```

`deploy.sh` 会：检查环境 → 生成 `.env` → 建目录与占位文件（交属主）→ 拉官方镜像 →
用 `fix-v2/out/*.jar` 构建补丁镜像 → 起栈 → 验收。

### 常用参数

```bash
./deploy.sh --app-port 8080 --play-port 9090   # 换端口
./deploy.sh --ip 10.0.0.8                      # 指定对外地址（内置节点的默认对外 host）
./deploy.sh --tag 2026.12.29-150025            # 指定镜像 tag
./deploy.sh --rebuild                          # 对当前 tag 现取 jar 重打补丁
GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh     # ghcr 拉不动时走加速器
```

### 子命令

```bash
./deploy.sh images     # 只构建补丁镜像
./deploy.sh up         # 只起服务
./deploy.sh verify     # 只验收
./deploy.sh down       # 停栈，数据保留
./deploy.sh reset      # 停栈并清空数据（要输 yes 确认）
```

---

## 升级已有部署（三步）

> 单机版是**一个聚合镜像**：官方 `ghcr.io/yiyi-product/yiyi-media-standalone:<tag>` 里
> `/opt/yiyi/services/` 有 5 个 jar，其中 `config / user / media / gateway` 参与授权判定。
> 升级 = 用官方新 tag 镜像做基础、替换这 4 个 jar、重建容器；`data/` 原地不动。
> 本次目标版本 **2026.12.29-150025**（上一版 2026.12.27-155100）。详见 [`docs/单机版-升级教程.md`](docs/单机版-升级教程.md)。

> **懒人版一条命令（仿官方 `install.sh`）**：`git pull --ff-only && sudo ./install.sh` —— 不备份、不在本机打补丁：直接 `docker pull gongjuren8856/standalone:latest`（我们推的补丁聚合镜像）→ 改 `.env` → `docker compose up -d` → 等健康并验 ACTIVE。也支持 `./install.sh 2026.12.29-150025`（指定版本 tag）、`./install.sh --rollback`（切回上次记录的镜像）、`./install.sh --help`。要“体检 / 先备份 / 本机重打补丁”用 `./upgrade-standalone.sh`。官方发新版后需先同步并把新版本打成 `:latest` 推到 `gongjuren8856`。

**① 拉库**

```bash
cd ~/YiYi_Media
git fetch origin v1-standalone && git checkout v1-standalone
git stash push -m "pre-upgrade" -- upgrade-standalone.sh deploy.sh 2>/dev/null || true
git merge --ff-only origin/v1-standalone
git log --oneline -1
```

> 合并被挡（`Your local changes ... would be overwritten by merge`）：`git status --short` 看文件，
> `git diff --numstat -- <文件>` 判断是否只有权限位；`git stash push` 后再 merge，要保留就 `git stash pop`。
> 未跟踪文件（如 `compose.heap-override.yaml`）不挡合并。

**② 赋权**

```bash
cd ~/YiYi_Media
chmod +x upgrade-standalone.sh deploy.sh fix-v2/build.sh
ls -l upgrade-standalone.sh | awk '{print $1, $NF}'
```

**③ 三重校验 + 一键升级**

```bash
cd ~/YiYi_Media
cat fix-v2/out/BUILT_FOR                     # 期望 2026.12.29-150025
grep -c 'M5 in d' fix-v2/build.sh            # 期望 1
grep 'VERIF   =' fix-v2/src/PatchCore.java   # 期望 xa745e64b9a7c2533d914

./upgrade-standalone.sh --precheck 2026.12.29-150025   # 本机条件（不联网/不动线上）
./upgrade-standalone.sh --check    2026.12.29-150025   # 拉镜像 + 验补丁 jar（不动线上）
./upgrade-standalone.sh            2026.12.29-150025   # 备份 → 建镜像 → 切 tag → 验收
```

期望结尾：

```
== 4/4 切 tag 并重建容器
   {"state":"ACTIVE","code":"LICENSE_ACTIVE","edition":"STANDALONE",...}
   ✓ 单机版授权 ACTIVE（edition=STANDALONE）
```

**验收 3 条**（单机版的 capability 是"内置节点"模式，与分布式不同）：

```bash
curl -s http://127.0.0.1:18080/api/license/status          # ACTIVE / STANDALONE
read -rsp 'admin 密码: ' PW; echo
TOKEN=$(curl -s -X POST http://127.0.0.1:18080/api/auth/login \
  -H 'Content-Type: application/json' -d "{\"username\":\"admin\",\"password\":\"$PW\"}" \
  | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p'); unset PW
curl -s http://127.0.0.1:18080/api/config/deployment/capabilities -H "Authorization: Bearer $TOKEN"
#   期望 edition=STANDALONE、editionMatchesDeployment=true、embeddedNodes=true、externalManagedNodesAllowed=false
curl -s http://127.0.0.1:18080/api/config/nodes -H "Authorization: Bearer $TOKEN" \
  | grep -o '"nodeScope":"[^"]*"\|"status":"[^"]*"'        # 期望 EMBEDDED + ONLINE
```

**回滚**：`./upgrade-standalone.sh --rollback`（Flyway 单向，连数据回退用 `backups/<时间戳>/pg.sql`）。

---

## 前置条件

| 项 | 要求 |
|---|---|
| 系统 | Linux x86_64（Ubuntu 22.04+ / Debian 12+）；macOS 也可 |
| Docker | 24+，含 compose v2 |
| 内存 | ≥ 4 GB（单容器内跑 8 个服务） |
| 磁盘 | ≥ 20 GB（镜像 1.9 GB + 数据） |
| 端口 | `18080`（网页）、`19090`（播放代理）空闲 |
| 出网 | 能拉 `ghcr.io`（约 1.9 GB）与 `docker.io`（postgres / redis） |

---

## 仓库结构

```
.
├── deploy.sh                 一键部署（自包含，全新装）
├── upgrade-standalone.sh     一键升级（拉库赋权后直接跑，带 --precheck / --check / --rollback）
├── compose.yaml              三容器栈：yiyi-media + postgres + redis
├── pg-init.sql               建四个业务库
├── .env.example              变量样例（deploy.sh 会自动生成 .env）
├── files/
│   ├── lease.jwt             占位租约
│   └── license-public.jwk    占位公钥
├── fix-v2/                   补丁工具包
│   ├── out/*.jar             4 个已打好的 jar（开箱可用）+ BUILT_FOR 标记版本
│   ├── build.sh              对其它 tag 现场打补丁（按描述符自动探测校验器类名）
│   ├── patch_jar2.py         注入器
│   ├── verify_patch.py       结构校验
│   └── src/ PatchCore.java  StubClaims.java
├── docs/
│   └── 单机版-升级教程.md      升级/回滚/换 tag 的完整步骤
└── README.md
```

---

## 补丁做了什么

单机版 `/opt/yiyi/services/` 下有 5 个 Spring Boot jar：

```
config.jar  gateway.jar  media.jar  storage.jar  user.jar
```

其中 **`storage.jar` 不含任何 license 代码**（2159 个条目里 0 处 license 引用），
它是纯存储服务，不参与授权判定——**原样保留，不动**。

其余 4 个 jar 的内层 `BOOT-INF/lib/YiYi-license-core-0.0.1-SNAPSHOT.jar` 里改 4 个 class：

```
LicenseVerifier.class                沿用原类（它会调用下面的 5 参入口）
xa745e64b9a7c2533d914.class          5 参 + 6 参 + 8 参（1218 新增 nodeLease）-> StubClaims.active(...) / receiptOk()
FileLicenseRuntime.class             绑定层 (LicenseValidation,Instant,boolean) -> 恒等返回；isProtectedBuild() -> false（1218 新增）
StubClaims.class                     新增（含 receiptOk(): state=ACTIVE, code=NODE_ALLOCATION_RECEIPT_OK）
```

这些入口缺一不可（1218 起共六处门：5 参×3、6 参×1、8 参 nodeLease×2、绑定层、`isProtectedBuild()`；只改 `LicenseVerifier` 不够）：

| 入口 | 调用方 | 只改 `LicenseVerifier` 会怎样 |
|---|---|---|
| 5 参校验 | `LicenseVerifier.verify` | ✅ 状态接口正常 |
| 6 参校验 | `FileLicenseRuntime.require / requireNodeAllocation` | ❌ 相关接口仍被拒 |
| `FileLicenseRuntime` 绑定层 | `withAgentBinding` | ❌ 报 `LICENSE_AGENT_BINDING_FAILED` |
| 8 参 nodeLease（1218 新增） | `FileLicenseRuntime.verifyNodeAllocationReceipt` | ❌ 报 `NODE_ALLOCATION_RECEIPT_OK` 不匹配 |
| `isProtectedBuild()`（1218 新增） | config 的 `LicenseNodeQuotaService` | ❌ 无 `nodeLease` 时直接抛「授权服务器未返回有效签名节点分配凭证」 |

`StubClaims` 的 edition **由容器环境变量 `YIYI_DEPLOYMENT_MODE` 决定**：

```
STANDALONE  -> edition=STANDALONE, standalone=true, 允许 EMBEDDED 节点
DISTRIBUTED -> edition=DISTRIBUTED
未设置      -> DISTRIBUTED
```

`compose.yaml` 里固定写 `YIYI_DEPLOYMENT_MODE: STANDALONE`，所以同一份 jar 在
本分支（单机版）和 `main`（分布式版）都正确。

---

## 验收

```bash
curl -s http://127.0.0.1:18080/api/license/status
```

期望：

```json
{"state":"ACTIVE","code":"LICENSE_ACTIVE","message":"ok","edition":"STANDALONE",
 "expiresAt":"2036-...","maxStorageNodes":2147483647,"maxPlayAgentNodes":2147483647,...}
```

再看能力边界与内置节点：

```bash
TOKEN=$(curl -s -X POST http://127.0.0.1:18080/api/auth/login \
  -H 'Content-Type: application/json' -d '{"username":"admin","password":"<密码>"}' \
  | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p')

curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18080/api/config/deployment/capabilities
# 期望：editionMatchesDeployment=true, embeddedNodes=true,
#       externalManagedNodesAllowed=false, nodeBinaryDistributionAllowed=false

curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18080/api/config/nodes
# 期望：node-local-storage / node-local-play-agent 都是 EMBEDDED + ONLINE
```

浏览器打开 `http://<服务器IP>:18080`。

### 建管理员（全新库）

```bash
curl -s http://127.0.0.1:18080/api/auth/setup/status      # {"initialized":false}

TOKEN=$(grep '^YIYI_SETUP_TOKEN=' .env | cut -d= -f2)
curl -s -X POST http://127.0.0.1:18080/api/auth/setup/init \
  -H 'Content-Type: application/json' -H "X-YiYi-Setup-Token: $TOKEN" \
  -d '{"username":"admin","password":"<你的密码>","email":"admin@local","remark":"","avatarUrl":"",
       "enabled":true,"isAdmin":true,"allowDownload":true,"expiresAt":null,"mediaLibraries":[],
       "bandwidthLimitKbps":0,"maxConcurrentStreams":0,"webPlayerEnabled":true,
       "oneOneFivePlaybackMode":"DIRECT","cloudPlaybackModes":{},"cloudPlaybackPolicy":{}}'
# 期望 HTTP 201
```

---

## 三个必须知道的点

### 1. 可选环境变量必须显式给空串

聚合镜像内的 `supervisor.py` 用容器环境展开各服务配置的 `${...}` 占位符。
**变量不存在时占位符会留成字面量**，Spring 解析时变成自引用循环，user 服务直接崩：

```
Circular placeholder reference 'YIYI_TELEGRAM_BOT_TOKEN' in value "${YIYI_TELEGRAM_BOT_TOKEN}"
  <-- "${YIYI_TELEGRAM_BOT_TOKEN}" <-- "${yiyi.telegram.bot-token:}"
```

`compose.yaml` 里这 9 个变量都写成 `${VAR:-}`，**一个都不能删**：

```
YIYI_SETUP_TOKEN  YIYI_MFA_SECRET_KEY  YIYI_MFA_SECRET_KEY_PREVIOUS
YIYI_TELEGRAM_BOT_TOKEN  YIYI_TELEGRAM_BOT_USERNAME  YIYI_TELEGRAM_MINIAPP_URL
YIYI_TELEGRAM_WEBHOOK_SECRET  YIYI_TELEGRAM_WEBHOOK_URL  YIYI_GOOGLE_CLIENT_ID
```

### 2. license 目录属主

`config` 在容器内以 `uid=10001(yiyi)` 运行（其余服务 root）。
`data/license/lease` 若归 root 且 `chmod 700`，config 进不去目录 →
`Files.isRegularFile()` 返回 false → `LICENSE_UNACTIVATED 许可证租约文件不存在`。

`deploy.sh` 的 `prepare_files` 已自动 `chown -R 10001:999 data/license`。
非 root 运行时它会提示你手工执行。

### 3. 启动慢

单容器内要顺序起 8 个服务 + Flyway 建表，健康检查的 `start_period` 是 **12 分钟**。
`deploy.sh` 会轮询 `/api/license/status` 最多 300 秒；慢盘/低配机可能要更久，
看进度：`docker compose logs -f yiyi-media | grep '|'`

---

## 端口

| 端口 | 用途 |
|---|---|
| 18080 | 网页（后台 + 用户门户），容器内 nginx |
| 19090 | Play Agent（播放客户端直连，必须对外） |
| 5432 / 6379 | postgres / redis，**只在 compose 私有网络内**，不对外发布 |

改端口：`.env` 里 `YIYI_APP_PORT` / `YIYI_PLAY_AGENT_PORT`，然后 `./deploy.sh up`。

---

## 换版本

`fix-v2/out/*.jar` 只对 `2026.12.29-150025` 有效（可用 tag：`2026.12.10-132140`、`2026.12.29-150025`、`latest`，后者会漂移）。

**已有部署要升级**（保留数据、自动备份、可回滚）——用升级脚本，不要重装：

```bash
./upgrade-standalone.sh --precheck <新tag>   # 本机条件，不联网不动线上
./upgrade-standalone.sh --check    <新tag>   # 拉官方镜像 + 验补丁 jar
./upgrade-standalone.sh            <新tag>   # 备份 → 建镜像 → 切 tag → 验收
./upgrade-standalone.sh --rollback           # 回滚
```

**全新安装或想重新构建补丁镜像**：

```bash
./deploy.sh --tag <新tag> --rebuild
```

`--rebuild` 会用 `fix-v2/build.sh` 从新镜像现取 jar 打补丁；类结构若变了会报
`入口方法没按预期命中` 并中止。**先确认本地 fix-v2 是否最新**（`git log --oneline -1` 应为 `e2b8716` 或更新、`BUILT_FOR=2026.12.29-150025`）；1218 起不是只改 `VERIF` —— 8 参 nodeLease、`isProtectedBuild()`、`MBIND` 多 boolean 都在 `PatchCore.java` 里。
（`build.sh` 已按方法描述符自动探测类名；1218 新增 8 参 nodeLease 入口 / `isProtectedBuild()` / MBIND 多 boolean，PatchCore 已适配）。

> 1210 相对 1206 的变化：聚合镜像里的 jar 内容变了（`config/user/media/gateway` 四个 app.jar 与分布式版逐字节相同），
> 校验器类名从 `xa54b03725f00f0195ad1` 重混淆为 `x7d545182cf872605bf0a`。
>
> 1218 相对 1217 的变化：校验器类名从 `xf13fc03fc63894d42995` 重混淆为 `x72f50bf1ac23add24dc2`；新增 8 参 nodeLease 入口（2 个重载）与 `isProtectedBuild()`，绑定层签名加了一个 boolean。
> 1222 相对 1218 的变化：校验器类名 `x72f50bf1ac23add24dc2` → `xfb2ff362250cf836e144`，方法描述符与 `LicenseClaims` 18 参构造未变；`M5`/`M6` 描述符未变。
> 1225 相对 1222 的变化：校验器类名 `xfb2ff362250cf836e144` → `xcde854615e0b91497972`，方法描述符与 `LicenseClaims` 18 参构造未变；`M5`/`M6` 描述符未变。
> 1227 相对 1225 的变化：校验器类名 `xcde854615e0b91497972` → `xa4ad96ef97ad0e7cb4cd`，方法描述符与 `LicenseClaims` 18 参构造未变；`M5`/`M6` 描述符未变。
> 1229 相对 1227 的变化：校验器类名 `xa4ad96ef97ad0e7cb4cd` → `xa745e64b9a7c2533d914`，方法描述符与 `LicenseClaims` 18 参构造未变；`M5`/`M6` 描述符未变。

---

## 已验证（真实镜像 + 真原生库）

在**空目录**里只放 `compose.yaml` + `pg-init.sql` + `files/`（无官方仓库）起栈：

| 项 | 结果 |
|---|---|
| 容器 | `Up (healthy)` |
| `/api/license/status` | `{"state":"ACTIVE","edition":"STANDALONE","maxStorageNodes":2147483647,...}` |
| `deployment/capabilities` | `editionMatchesDeployment=true`、`embeddedNodes=true`、`externalManagedNodesAllowed=false` |
| 内置节点 | `node-local-storage` / `node-local-play-agent` 均 `EMBEDDED` + `ONLINE` |
| 网页 | `HTTP 200`，`YiYi Control Center` |
| `storage.jar` | 未改动（`ab9321d2…`） |

---

## 回滚

```bash
./deploy.sh down
```

数据保留在 `data/`。回到官方镜像：

```bash
# 把 compose.yaml 里 yiyi-media 的 image 换回官方镜像，或临时：
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock alpine/git true   # 忽略
```

更简单：`YIYI_IMAGE_PREFIX=ghcr.io/yiyi-product YIYI_IMAGE_SUFFIX=2026.12.29-150025` 写进
`.env` 覆盖镜像名（官方镜像本地还有，不会重新拉），再 `./deploy.sh up`。

---

> 发版 / 同步作业规范见 [docs/版本同步规范.md](docs/版本同步规范.md)（每次更新版本必须同时更新镜像、三分支、部署脚本、升级脚本和全部 md 文档，并实跑验证）。

## 免责

仅供自有部署的兼容性研究与运维使用。使用前请确认你对该部署拥有合法授权。
---

## 关于镜像来源

| 形态 | 默认镜像前缀 | Hub 上有没有 |
|---|---|---|
| v2 分布式（`main` 分支） | `gongjuren8856` | ✅ 5 个应用镜像 |
| v1 单机版（本分支） | `gongjuren8856` | ✅ `standalone:1210`（2.13 GB） |
| v3 多机（`v3-multi-host` 分支） | `gongjuren8856` | ✅ 与 v2 同一批镜像 |

`./deploy.sh up` 会直接从 Docker Hub 拉，零构建。

换前缀：`./deploy.sh up --registry <你的前缀>`，或改 `.env` 的 `YIYI_IMAGE_PREFIX`。
完全离线时用 `./deploy.sh save` / `load` 走离线包。
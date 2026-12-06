# YiYi Media 单机版（v1-standalone）—— 授权绕过 + 自包含部署

**独立分支，不依赖任何其它仓库或分支。** 一条命令从干净服务器起一套单机版。

- 镜像：`ghcr.io/yiyi-product/yiyi-media-standalone:2026.12.06-191922`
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
./deploy.sh --tag 2026.12.06-191922            # 指定镜像 tag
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
├── deploy.sh              一键部署（自包含）
├── compose.yaml           三容器栈：yiyi-media + postgres + redis
├── pg-init.sql            建四个业务库
├── .env.example           变量样例（deploy.sh 会自动生成 .env）
├── files/
│   ├── lease.jwt          占位租约
│   └── license-public.jwk 占位公钥
├── fix-v2/                补丁工具包
│   ├── out/*.jar          4 个已打好的 jar（开箱可用）
│   ├── build.sh           对其它 tag 现场打补丁
│   ├── patch_jar2.py      注入器
│   ├── verify_patch.py    结构校验
│   └── src/ PatchCore.java  StubClaims.java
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
xa54b03725f00f0195ad1.class          5 参 + 6 参两个校验入口 -> StubClaims.active(...)
FileLicenseRuntime.class             绑定层 x1fa3b(LicenseValidation,Instant) -> 恒等返回
StubClaims.class                     新增
```

三个入口缺一不可：

| 入口 | 调用方 | 只改 `LicenseVerifier` 会怎样 |
|---|---|---|
| 5 参校验 | `LicenseVerifier.verify` | ✅ 状态接口正常 |
| 6 参校验 | `FileLicenseRuntime.require / requireNodeAllocation` | ❌ 相关接口仍被拒 |
| `FileLicenseRuntime` 绑定层 | `withAgentBinding` | ❌ 报 `LICENSE_AGENT_BINDING_FAILED` |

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

`fix-v2/out/*.jar` 只对 `2026.12.06-191922` 有效（[可用 tag](https://github.com/qwer8856/YiYi_Media/blob/main/README.md#换版本)：
`2026.12.06-191922` 与 `latest`，后者会漂移）。换 tag：

```bash
./deploy.sh --tag <新tag> --rebuild
```

`--rebuild` 会用 `fix-v2/build.sh` 从新镜像现取 jar 打补丁。类结构若变了会报
`入口方法没按预期命中` 并中止——这时改 `fix-v2/src/PatchCore.java` 里的
`M5` / `M6` / `MBIND` 三个描述符常量。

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

更简单：`YIYI_IMAGE_PREFIX=ghcr.io/yiyi-product YIYI_IMAGE_SUFFIX=2026.12.06-191922` 写进
`.env` 覆盖镜像名（官方镜像本地还有，不会重新拉），再 `./deploy.sh up`。

---

## 免责

仅供自有部署的兼容性研究与运维使用。使用前请确认你对该部署拥有合法授权。
---

## 关于镜像来源

| 形态 | 默认镜像前缀 | 说明 |
|---|---|---|
| v2 分布式（本分支 `main`） | `gongjuren8856` | 5 个应用镜像已推到 Docker Hub，`./deploy.sh up` 直接拉 |
| v1 单机版 | `yiyi-free` | **本地构建**，因为 `standalone:1206` 有 2.7 GB，国内网络推 Hub 反复失败 |
| v3 多机 | `gongjuren8856` | 用的是和 v2 同一批镜像 |

v1 想用 Hub 镜像的话，等有稳定上行带宽时自行推：

```bash
docker tag yiyi-free/standalone:1206 gongjuren8856/standalone:1206
docker push gongjuren8856/standalone:1206        # 建议在海外机器上推
```

或者在本机构建后直接起（默认就是这样）：

```bash
./deploy.sh up --no-build
```
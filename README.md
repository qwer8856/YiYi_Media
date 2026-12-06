# YiYi Media v3-multi-host —— 授权绕过 + 按角色多机部署

**独立分支，不依赖任何其它仓库或分支。** 官方仓库 `YiYi-Product/YiYi-media-deploy`
的 `v3-multi-host` 分支把控制面按角色分散到多台机器，本分支把它的授权判定摘掉，
并自带完整部署脚本。

- 镜像：`ghcr.io/yiyi-product/yiyi-media-{config,user,media,gateway,frontend}:2026.12.06-191922`
- 形态：四类角色，每类一台（也可四合一单机跑）
- edition：`DISTRIBUTED`

> 单机版（v1）见 [`v1-standalone` 分支](https://github.com/qwer8856/YiYi_Media/tree/v1-standalone)；
> 分布式同机版（v2）见 [`main`](https://github.com/qwer8856/YiYi_Media)。

---

## 拓扑

| 角色 | 跑的服务 | 对外端口 |
|---|---|---|
| `control` | postgres、redis、config、license-agent（桩） | 18085、5432、6379 |
| `user` | user、license-sync（桩） | 18082 |
| `media` | media、license-sync（桩） | 18083 |
| `edge` | gateway、frontend、license-sync（桩） | **18080**（网页）、18086 |

每台机器一个 `YIYI_DEPLOY_ROLE`，`COMPOSE_PROFILES` 只启动该角色的服务。
`license-sync` 在各角色主机上监听 `127.0.0.1:18088`，把 config 的节点分配请求接住。

---

## 部署

### 第一台：control

```bash
git clone -b v3-multi-host https://github.com/qwer8856/YiYi_Media.git /opt/yiyi
cd /opt/yiyi
chmod +x deploy.sh fix-v2/build.sh
sudo ./deploy.sh --role control
```

跑完把 `/opt/yiyi/.env` 拷到其它三台（**密钥必须完全一致**）：

```bash
scp /opt/yiyi/.env user-host:/tmp/control.env
```

### 其它三台

```bash
git clone -b v3-multi-host https://github.com/qwer8856/YiYi_Media.git /opt/yiyi
cd /opt/yiyi
chmod +x deploy.sh fix-v2/build.sh

sudo ./deploy.sh --role user  --import-env /tmp/control.env --config-host <control-ip>
sudo ./deploy.sh --role media --import-env /tmp/control.env --config-host <control-ip>
sudo ./deploy.sh --role edge  --import-env /tmp/control.env --config-host <control-ip>
```

`--import-env` 会复用 control 的密钥，只覆盖本机相关项（角色、本机地址、`COMPOSE_PROFILES`）。

### 四合一单机（测试用）

```bash
sudo ./deploy.sh --role all
```

四个角色在同一台起，端口不冲突（18080/18082/18083/18085/18086/18088/5432/6379）。

### 常用参数

```bash
--self-ip <地址>       本机对内地址（默认自动探测 hostname -I 第一个）
--config-host <地址>   control 的地址（非 control 角色必填）
--user-host <地址>     user 的地址
--tag <镜像tag>        默认 2026.12.06-191922
--rebuild              从官方镜像现取 jar 重打补丁
GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh ...   # ghcr 拉不动时
```

子命令：`images` / `up` / `verify` / `down`

---

## 补丁做了什么

v3 的四个业务镜像与 v2 **完全相同**（同一个 `ghcr.io/yiyi-product/yiyi-media-<svc>:2026.12.06-191922`），
所以补丁逐字节复用到 4 个 jar 的内层 `BOOT-INF/lib/YiYi-license-core-0.0.1-SNAPSHOT.jar`：

```
LicenseVerifier.class                沿用原类（它调用下面的 5 参入口）
xa54b03725f00f0195ad1.class          5 参 + 6 参两个校验入口 -> StubClaims.active(...)
FileLicenseRuntime.class             绑定层 x1fa3b(LicenseValidation,Instant) -> 恒等返回
StubClaims.class                     新增，edition 读环境变量 YIYI_DEPLOYMENT_MODE
```

`frontend` 是 nginx 静态前端，不含授权逻辑，只改 tag。

### license-agent / license-sync 换成桩

官方这两个是 Go 二进制，部署后行为是：

1. 到 `YIYI_LICENSE_SERVER_URL` 拉租约 → 我们不打这个服务器，失败
2. `config` 的节点分配会打 `http://127.0.0.1:18088/v1/node-allocations` → 官方 agent 不认自签租约

`compose.yaml` 里这两个服务已换成 `python:3.11-slim` + `agent-stub/agent.py`：
任何请求回 200，日志里能看到 `AGENT {"method":...}`。这样节点分配能过。

租约文件由 `deploy.sh` 的 `prepare_files` 放置（补丁只验「文件存在」，不验内容）。

---

## 验收

```bash
# control
curl -s http://<control-ip>:18085/api/license/status
# user / media
curl -s http://<user-ip>:18082/api/license/status
curl -s http://<media-ip>:18083/api/license/status
# edge
curl -s http://<edge-ip>:18080/api/license/status
```

期望：

```json
{"state":"ACTIVE","code":"LICENSE_ACTIVE","edition":"DISTRIBUTED",
 "maxStorageNodes":2147483647,"maxPlayAgentNodes":2147483647,...}
```

建管理员（在 control 或 edge）：

```bash
TOKEN=$(grep '^YIYI_SETUP_TOKEN=' .env | cut -d= -f2)
curl -s -X POST http://<edge-ip>:18080/api/auth/setup/init \
  -H 'Content-Type: application/json' -H "X-YiYi-Setup-Token: $TOKEN" \
  -d '{"username":"admin","password":"<你的密码>","email":"admin@local","remark":"","avatarUrl":"",
       "enabled":true,"isAdmin":true,"allowDownload":true,"expiresAt":null,"mediaLibraries":[],
       "bandwidthLimitKbps":0,"maxConcurrentStreams":0,"webPlayerEnabled":true,
       "oneOneFivePlaybackMode":"DIRECT","cloudPlaybackModes":{},"cloudPlaybackPolicy":{}}'
# 期望 HTTP 201
```

---

## 四个必须知道的点

### 1. 四台的密钥必须完全一致

`YIYI_SERVICE_TOKEN` / `YIYI_NODE_TOKEN` / `YIYI_MFA_SECRET_KEY` /
`YIYI_LICENSE_CLUSTER_TOKEN` 有一台不一致，服务间鉴权就失败。
所以用 `--import-env` 复用 control 的 `.env`。

（`YIYI_CREDENTIAL_MASTER_KEY` 在 v3 的 compose 里**不被引用**，只有 v2 用；保留仅为方便同一份 `.env` 迁移。）

### 2. postgres / redis 只发布在内网地址上，不能连 127.0.0.1

compose 里是 `"${YIYI_INFRA_BIND_HOST}:5432:5432"` —— 只绑 `YIYI_INFRA_BIND_HOST`。
而 4 个 Java 服务都用 `network_mode: host`，它们看到的 `127.0.0.1` 是宿主自己，
那里**没有**监听 5432。

官方 compose 的默认值 `${YIYI_DB_HOST:-127.0.0.1}` 在 host 网络下不可用，
所以 `deploy.sh` 会显式写入：

```
control/all : YIYI_DB_HOST = YIYI_REDIS_HOST = 本机地址
其它角色    : YIYI_DB_HOST = YIYI_REDIS_HOST = --config-host 的值
```

防火墙需放通 `5432` / `6379`（仅内网）。

### 3. compose 依赖两个 postgres 辅助文件

`compose.yaml` 里 postgres 服务的：

```yaml
entrypoint: ["bash", "/yiyi/postgres-autotune.sh"]
volumes:
  - ./postgres-init.sql:/docker-entrypoint-initdb.d/00-init-yiyi.sql:ro
  - ./postgres-autotune.sh:/yiyi/postgres-autotune.sh:ro
```

这两个文件**必须存在**。缺了 Docker 会把不存在的源路径建成**目录**，
然后 `bash <目录>` 直接失败 —— postgres 容器根本起不来，整套部署挂掉。
本分支已内置（`postgres-init.sql` 建四个库，`postgres-autotune.sh` 按机器内存/CPU 调参）。

### 4. license 目录属主

`config` 以 `uid=10001(yiyi)` 运行（其余三个是 root）。`data/license/lease` 归 root 且
`chmod 700` 会让它报 `LICENSE_UNACTIVATED 许可证租约文件不存在`。
`deploy.sh` 会 `chown -R 10001:999 data/license`，同时把 `data/logs/*` 和
`data/config/uploads` 也交出去（否则 config 写不了日志）。

---

## 仓库结构

```
.
├── deploy.sh             按角色部署（--role control|user|media|edge|all）
├── compose.yaml          官方 v3 拓扑 + 补丁镜像 + 桩 agent
├── postgres-init.sql     建四个业务库（compose 挂载，必须存在）
├── postgres-autotune.sh  postgres 按机器自动调参（compose 的 entrypoint，必须存在）
├── config/
│   └── license-public.runtime.jwk  占位公钥（compose 挂载）
├── .env.example          变量样例
├── agent-stub/agent.py   桩 license-agent / license-sync
├── files/                占位 lease.jwt / license-public.jwk
├── fix-v2/               补丁工具包（out/*.jar 为成品）
└── README.md
```

---

## 验证状态（如实说明）

| 项 | 状态 |
|---|---|
| 四个 jar 的补丁 | ✅ 与 v2 **同一批 jar**，已在真实 1203 栈上验证（状态 ACTIVE、建节点 200、`/v1/proof` 0 次） |
| compose 引用的本地文件 | ✅ 4 个全部存在（`agent-stub/agent.py`、`config/license-public.runtime.jwk`、`postgres-init.sql`、`postgres-autotune.sh`） |
| `docker compose config` 五角色渲染 | ✅ control→config+pg+redis+agent；user→user；media→media；edge→frontend+gateway；all→8 服务 |
| 环境变量对账 | ✅ compose 引用的 28 个变量：必填的由 `deploy.sh` 写入，可选的 compose 侧都有 `:-` 默认 |
| 镜像内原生库路径 | ✅ `/opt/yiyi/lib/libyiyi_license_native.so` 四个镜像都在，与 `YIYI_LICENSE_NATIVE_LIBRARY` 一致 |
| 健康检查工具 | ✅ 四个服务镜像都有 curl + wget；frontend 有 wget |
| 服务运行身份 | ✅ config=`uid 10001`，user/media/gateway=root（与 chown 策略一致） |
| `deploy.sh` 静态检查 | ✅ `bash -n` 通过、`shellcheck -S warning` 0 告警 |
| **v3 多主机运行时** | ⚠️ **未实测**（Windows Docker Desktop 无 host 网络、也没有多台主机）。首次真机部署请先 `--role all` 单机跑通，再拆多机 |

---

## 回滚

```bash
sudo ./deploy.sh --role <角色> down
```

数据在 `data/`。回到官方镜像：把 `.env` 里 `YIYI_IMAGE_PREFIX` 改成 `ghcr.io/yiyi-product`、
`YIYI_IMAGE_SUFFIX` 改成 `2026.12.06-191922`，再 `up`。

---

## 免责

仅供自有部署的兼容性研究与运维使用。使用前请确认你对该部署拥有合法授权。

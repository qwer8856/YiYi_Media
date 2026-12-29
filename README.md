# YiYi Media v3-multi-host —— 授权绕过 + 按角色多机部署

**独立分支，不依赖任何其它仓库或分支。** 官方仓库 `YiYi-Product/YiYi-media-deploy`
的 `v3-multi-host` 分支把控制面按角色分散到多台机器，本分支把它的授权判定摘掉，
并自带完整部署脚本。

- 镜像：`ghcr.io/yiyi-product/yiyi-media-{config,user,media,gateway,frontend}:2026.12.29-150025`
- 形态：四类角色，每类一台（也可四合一单机跑）
- edition：`DISTRIBUTED`

> 单机版（v1）见 [`v1-standalone` 分支](https://github.com/qwer8856/YiYi_Media/tree/v1-standalone)；
> 分布式同机版（v2）见 [`main`](https://github.com/qwer8856/YiYi_Media)。

---

## 拓扑

| 角色 | 跑的服务 | 对外端口 |
|---|---|---|
| `control` | postgres、redis、config、license-agent（桩） | 18085、5432、6379 |
| `user` | user | 18082 |
| `media` | media | 18083 |
| `edge` | gateway、frontend | **18080**（网页）、18086 |

每台机器一个 `YIYI_DEPLOY_ROLE`，`COMPOSE_PROFILES` 只启动该角色的服务。
每台角色主机由 `deploy.sh` 预置占位租约 `data/license/lease/lease.jwt`，补丁只验存在性，
因此不需要官方 license-sync；只有 control 上跑一个桩 license-agent（端口 18088）接住节点分配请求。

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
--tag <镜像tag>        默认 2026.12.29-150025
--rebuild              从官方镜像现取 jar 重打补丁
GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh ...   # ghcr 拉不动时
```

子命令：`images` / `up` / `verify` / `down` / `upgrade`

### 升级（逐角色）

在每台角色主机上拉取新代码，用同一个目标 tag 执行 `upgrade`。该命令会备份 `.env` 与 `data/license`，
`control`/`all` 额外执行 `pg_dumpall`；旧镜像打 `rollback-<旧tag>` 标签；重建补丁镜像后切 tag 并验收。

```bash
cd /opt/yiyi
git pull
chmod +x deploy.sh fix-v2/build.sh install.sh

sudo ./deploy.sh upgrade --role control --tag 2026.12.29-150025
sudo ./deploy.sh upgrade --role user    --tag 2026.12.29-150025
sudo ./deploy.sh upgrade --role media   --tag 2026.12.29-150025
sudo ./deploy.sh upgrade --role edge    --tag 2026.12.29-150025
```
- 嫌逐角色手敲麻烦：每台主机 `git pull --ff-only && sudo ./install.sh` —— 仿官方 `install.sh`：读 `.env` 的 `YIYI_DEPLOY_ROLE`，直接 `docker pull gongjuren8856/<本角色服务>:latest` → 改 `.env` → 本角色 `docker compose up -d` → 等健康并验 ACTIVE；不备份、不在本机打补丁。支持 `./install.sh <tag>`（指定版本）、`./install.sh --rollback`、`--role X`、`--help`。要备份/本机重建用 `deploy.sh upgrade --role <角色> --tag <tag>`。官方发新版后需先同步并把新版本打成 `:latest` 推到 `gongjuren8856`。

- 顺序：先 control，再 user / media / edge；升级会重建对应角色的容器。
- 默认使用仓库内 `fix-v2/out`（`BUILT_FOR` 必须等于目标 tag）；不一致或加 `--rebuild` 时从官方镜像现取 jar 打补丁。
- 备份在 `backups/<时间戳>/`（`env.bak`、`license.tar.gz`，control 另有 `pg.sql`）。
- 回滚（每台主机分别执行）：`sudo ./deploy.sh upgrade --role <角色> --rollback`（镜像级；Flyway 不倒退）。

> 合并被挡（`Your local changes ... would be overwritten by merge`）：`git status --short` 看文件，
> `git diff --numstat -- <文件>` 判断是否只有权限位；`git stash push -m "pre-upgrade" -- <文件>` 或 `git checkout -- <文件>` 后
> `git merge --ff-only origin/v3-multi-host`（远端 HEAD `1504c6d` 或更新）。未跟踪文件不挡合并。
>
> `deploy.sh upgrade` 报 `5 参入口没命中` → 官方重混淆了类名；报 `bind=0`/`m8=0`/`prot=0` → 先确认本地 `fix-v2` 是最新版
> （`cat fix-v2/out/BUILT_FOR` 应为 `2026.12.29-150025`，`grep 'VERIF   =' fix-v2/src/PatchCore.java` 应为 `xa745e64b9a7c2533d914`），
> 1218 起不是只改 `VERIF`（8 参 nodeLease、`isProtectedBuild()`、`MBIND` 多 boolean）；1222、1225、1227、1229 只是再换一次类名（1222：`x72f50bf1ac23add24dc2` → `xfb2ff362250cf836e144`；1225：`xfb2ff362250cf836e144` → `xcde854615e0b91497972`；1227：`xcde854615e0b91497972` → `xa4ad96ef97ad0e7cb4cd`；1229：`xa4ad96ef97ad0e7cb4cd` → `xa745e64b9a7c2533d914`），逻辑同 1218。

---

## 补丁做了什么

v3 的四个业务镜像与 v2 **完全相同**（同一个 `ghcr.io/yiyi-product/yiyi-media-<svc>:2026.12.29-150025`），
所以补丁逐字节复用到 4 个 jar 的内层 `BOOT-INF/lib/YiYi-license-core-0.0.1-SNAPSHOT.jar`：

```
LicenseVerifier.class                沿用原类（它会调用下面的 5 参入口）
xa745e64b9a7c2533d914.class          5 参 + 6 参 + 8 参（1218 新增 nodeLease）-> StubClaims.active(...) / receiptOk()
FileLicenseRuntime.class             绑定层 (LicenseValidation,Instant,boolean) -> 恒等返回；isProtectedBuild() -> false（1218 新增）
StubClaims.class                     新增（含 receiptOk(): state=ACTIVE, code=NODE_ALLOCATION_RECEIPT_OK）
```

`frontend` 是 nginx 静态前端，不含授权逻辑；`deploy.sh` 在官方镜像基础上把 `error_page` 从 502/503/504 扩为 404/502/503/504，让根路径回落到官方 SPA（否则根路径 404、前端健康检查失败）。

### license-agent 换成桩；不需要 license-sync

官方 v3 的 control 跑 license-agent、user/media/edge 跑 license-sync（Go 二进制），用来向授权中心拉租约并在集群内同步。本分支的补丁已经在 Java 层短路授权判定，租约只验「文件存在」，所以：

- control 的 `license-agent` 换成 `python:3.11-slim` + `agent-stub/agent.py`，所有请求回 200，节点分配接口（`/v1/node-allocations` 等）能过，日志里能看到 `AGENT {"method":...}`；
- 不部署 license-sync，`deploy.sh` 的 `prepare_files` 在每台角色主机预置 `data/license/lease/lease.jwt`（任意内容），Java 服务只检查该文件是否存在。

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
| 四个 jar 的补丁 | ✅ 与 v2 **同一批 1229 jar**（校验器类 `xa745e64b9a7c2533d914`） |
| compose 引用的本地文件 | ✅ 全部存在（`agent-stub/agent.py`、`config/license-public.runtime.jwk`、`postgres-init.sql`、`postgres-autotune.sh`） |
| `docker compose config` 五角色渲染 | ✅ control→control 角色服务；user→user；media→media；edge→frontend+gateway；all→8 服务 |
| **`--role all` 实机容器测试（2026-12-16，Docker Desktop host 网络）** | ✅ 8 容器 healthy；18085/18082/18083/18086 四服务 `ACTIVE / DISTRIBUTED`；经 edge 18080 初始化管理员成功；`capabilities` 为 `editionMatchesDeployment=true / externalManagedNodesAllowed=true`；`POST /api/config/nodes` HTTP 200 `PENDING / EXTERNAL`；桩 agent 收到 `/v1/node-allocations`，`/v1/proof` 0 次 |
| **`deploy.sh upgrade` / `--rollback` 实跑（1215 时期，模拟 1210→1215）** | ✅ 备份 `pg.sql` + `env.bak` + `license.tar.gz`；旧镜像打 `rollback-<旧tag>`；重建补丁镜像后切 tag 并验收 `ACTIVE`；`--rollback` 能切回旧镜像 |
| `deploy.sh` 静态检查 | ✅ `bash -n` 通过 |
| **跨机多主机（4 台真机）运行时** | ⚠️ 未实测：本次只在同一台机器以 `--role all` 跑通 host 网络与服务互通；跨机需放通 18085（config）、5432/6379（仅 control）、18082/18083/18086 等内网端口 |

---

## 回滚

```bash
sudo ./deploy.sh upgrade --role <角色> --rollback
```

回滚是镜像级（把 `rollback-<旧tag>` 镜像重新打回当前后缀并 `compose up -d`）；数据在 `data/`，
Flyway 不会倒退，要连数据一起回退需用 `backups/<时间戳>/pg.sql`（在 control 恢复）。

回到官方镜像：把 `.env` 里 `YIYI_IMAGE_PREFIX` 改成 `ghcr.io/yiyi-product`、
`YIYI_IMAGE_SUFFIX` 改成 `1229`，再 `./deploy.sh up --role <角色> --no-build`。

---

> 发版 / 同步作业规范见 [docs/版本同步规范.md](docs/版本同步规范.md)（每次更新版本必须同时更新镜像、三分支、部署脚本、升级脚本和全部 md 文档，并实跑验证）。

## 免责

仅供自有部署的兼容性研究与运维使用。使用前请确认你对该部署拥有合法授权。

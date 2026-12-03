# YiYi Media v2 分布式 —— 1203 授权绕过补丁 + 全新部署包

面向 `ghcr.io/yiyi-product/yiyi-media-*:2026.12.03-140711`（Spring Boot 4.0.8 / Java 21）。
一条命令把这套分布式控制面装起来，或把已有的旧版本升上来。

> 本仓库只做两件事：**给 1203 的四个 Java 服务打补丁**、**用补丁镜像起一套完整栈**。
> 不动原生库 `libyiyi_license_native.so`，不注入动态库，不改 license-agent。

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

`deploy.sh` 会：检查环境 → 生成 `.env`（含不可再生密钥）→ 拉 1203 官方镜像 →
用 `fix-v2/out/*.jar` 构建补丁镜像 → 起 8 个服务 → 验收四服务 `ACTIVE`。

跑完打印网页地址、初始化令牌、建管理员命令。

### 拉镜像超时怎么办

`ghcr.io` 在部分地区不稳（典型报错：`net/http: timeout awaiting response headers`）。脚本已内置 3 次重试，仍失败可走加速器：

```bash
GHCR_MIRROR=ghcr.m.daocloud.io ./deploy.sh
```

手工拉单个镜像：

```bash
IMG=ghcr.io/yiyi-product/yiyi-media-gateway:2026.12.03-140711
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

## 单机版（v1-standalone）

官方仓库 `YiYi-media-deploy` 的 **`main` 分支**是单机版：一个聚合镜像
`yiyi-media-standalone`（内置 8 个服务）+ postgres + redis。

**这套补丁同样适用**，而且不需要另做一份：

```bash
git clone -b main https://github.com/YiYi-Product/YiYi-media-deploy.git /opt/yiyi_media
cd /opt/yiyi_media && cp .env.example .env && sudo ./install.sh

cd ~/YiYi_Media/v1-standalone
sudo ./deploy-standalone.sh /opt/yiyi_media
```

细节见 [`v1-standalone/README.md`](v1-standalone/README.md)。要点：

- 单机版 `/opt/yiyi/services/` 下 config/gateway/media/user 四个 jar 与 v2 **逐字节相同**，
  `fix-v2/out/*.jar` 一套通用
- `storage.jar` **不参与授权判定**，原样保留
- `StubClaims` 按容器环境变量 `YIYI_DEPLOYMENT_MODE` 决定 edition——
  `STANDALONE` 走单机版，`DISTRIBUTED`（或不设）走分布式

实测：`edition=STANDALONE`、`editionMatchesDeployment=true`、`embeddedNodes=true`，
内置 `node-local-storage` / `node-local-play-agent` 均 `EMBEDDED + ONLINE`。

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
│   ├── out/*.jar             四个已打好的 jar（1203 专用，开箱可用）
│   ├── build.sh              对其它 tag 现场打补丁
│   ├── patch_jar2.py         注入器
│   ├── verify_patch.py       结构校验
│   ├── src/                  PatchCore.java / StubClaims.java
│   └── stub/                 LicenseVerifier 桩
├── .localtest/               本机 Windows 验证用（bridge + 3808x 端口）
├── v1-standalone/            单机版补丁（Dockerfile + 一键脚本 + 说明）
└── docs/
    ├── 部署教程.md            完整部署教程（15 节）
    ├── 从-11.29-升级到-1203.md 旧部署升级指南
    └── 真实栈验证记录.txt      验证输出留档
```

---

## 补丁做了什么

1203 的授权判定在 Java 层有三个入口，全部短路：

```
LicenseVerifier.verify(...)                         -> 桩，返回 ACTIVE/DISTRIBUTED
x190f769c4892f2f6c243  5 参校验入口                  -> StubClaims.active(null)
x190f769c4892f2f6c243  6 参校验入口（带 operation）   -> StubClaims.active(op)
FileLicenseRuntime 的「本地代理持钥证明」绑定层       -> 恒等返回
```

改动落在内层 `BOOT-INF/lib/YiYi-license-core-*.jar` 的 4 个 class 上，外层 jar 其余 739 个条目原样保留，内层 jar 以 `ZIP_STORED` 写回。

### 为什么要改四个地方

| 入口 | 调用方 | 只改 `LicenseVerifier` 会怎样 |
|---|---|---|
| `verify(...)` 5 参 | `LicenseVerifier.verify` | ✅ 状态接口正常 |
| `x190f…` 6 参 | `FileLicenseRuntime.require / requireNodeAllocation` | ❌ 加节点仍被拒 |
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

`fix-v2/out/*.jar` 只对 `2026.12.03-140711` 有效。换 tag：

```bash
./deploy.sh --tag <新tag> --rebuild
```

`--rebuild` 用 `fix-v2/build.sh` 从新镜像现取 jar 打补丁。类结构变了会报 `入口方法没按预期命中` 并中止，不会产出坏包——这时改 `fix-v2/src/PatchCore.java` 里的 `M5` / `M6` / `MBIND` 三个描述符常量。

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

丢了这三个不可恢复：

| 路径 | 丢了会怎样 |
|---|---|
| `.env` | `YIYI_MFA_SECRET_KEY` 丢了 → 所有 TOTP 用户要重绑；`YIYI_CREDENTIAL_MASTER_KEY` 丢了 → 已存网盘凭据永远解不开 |
| `data/postgres` | 用户、媒体库、节点注册、播放历史 |
| `data/config/uploads` | 用户上传，库里只有引用 |

```bash
docker exec yiyi-postgres pg_dumpall -U yiyi > pg-$(date +%F).sql
tar czf app-$(date +%F).tar.gz .env data/config/uploads data/license
```

备份数据库用 `pg_dumpall`，**不要**直接拷 `data/postgres` 目录（运行中物理文件不一致）。

---

## 已知边界

- 只覆盖 Java 层。原生库 `libyiyi_license_native.so` 仍在镜像里，只是不再有调用走到它的判定结果上。
- 「新增节点」依赖 `POST /v1/node-allocations` 返 2xx，由 `agent-stub/agent.py` 提供；不加节点可以整个删掉。
- 升级数据库是 Flyway 单向迁移，**先备份**。
- `fix-v2/apply-prebuilt.sh` 与 `fix-v2/stub/LicenseVerifier.class` 是历史遗留，`deploy.sh` 不依赖它们。

---

## 免责

仅供自有部署的兼容性研究与运维使用。使用前请确认你对该部署拥有合法授权。

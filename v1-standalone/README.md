# 单机版 v1-standalone —— 授权绕过

面向官方仓库 `YiYi-Product/YiYi-media-deploy` 的 **`main` 分支**（= v1-standalone，单机版）。
镜像：`ghcr.io/yiyi-product/yiyi-media-standalone:2026.12.03-140711`

---

## 和分布式版（v2）的关系

| | v1-standalone（本目录） | v2-all-in-one |
|---|---|---|
| 镜像 | **1 个聚合镜像** `yiyi-media-standalone` | 4 个服务镜像 |
| 容器 | `yiyi-media` + `postgres` + `redis` | 4 服务 + pg + redis + 前端 |
| 内部服务 | 8 个（frontend/gateway/config/user/media/storage/play-agent/license-agent）由 `supervisor.py` 托管 | 每服务一个容器 |
| 需要补的 jar | **4 个**（config/gateway/media/user） | 4 个（同左） |
| `storage.jar` | **不参与授权判定**，原样保留 | 独立服务镜像 |
| edition | `STANDALONE`（内置节点） | `DISTRIBUTED`（外部节点） |

**关键发现**：单机版 `/opt/yiyi/services/` 下的 config/gateway/media/user 四个 jar
与 v2 各服务镜像里的**逐字节相同**（配置项见下表）。所以补丁完全复用，
`fix-v2/out/*.jar` 一套同时适用 v1 和 v2。

| 服务 | jar sha256（原始） |
|---|---|
| config | `ebf6c76e38489ad794e9611dd7b2e906757daee6b2f8fc944feae15e5a52dce0` |
| gateway | `47dc3d5c933a259b258647d3613cc0cbe9f22bfbe034f70743b92bef534d9099` |
| media | `a7d230271d9bb574d14f8a11951b79bb2ef85fa005812479e1c8834709c8b2d7` |
| user | `1df0dfd5bd522f60c8a2cb4f3874d8dbc9c3aeaa356ac9532f87208b0483f2cc` |

---

## 补丁内容

内层 `BOOT-INF/lib/YiYi-license-core-0.0.1-SNAPSHOT.jar` 里改 4 个 class：

```
LicenseVerifier.class                替换（沿用原类即可）
x190f769c4892f2f6c243.class          5 参 + 6 参两个校验入口 -> StubClaims.active(...)
FileLicenseRuntime.class             绑定层 x1fa3b(LicenseValidation,Instant) -> 恒等返回
StubClaims.class                     新增
```

`StubClaims` 的 edition **由容器环境变量 `YIYI_DEPLOYMENT_MODE` 决定**：

```
STANDALONE  -> edition=STANDALONE, standalone=true, 允许 EMBEDDED 节点
DISTRIBUTED -> edition=DISTRIBUTED（v2 默认）
未设置      -> DISTRIBUTED
```

所以同一份 jar 在 v1 和 v2 上都正确。实测：

```
YIYI_DEPLOYMENT_MODE=STANDALONE   -> state=ACTIVE edition=STANDALONE standalone=true
YIYI_DEPLOYMENT_MODE=DISTRIBUTED  -> state=ACTIVE edition=DISTRIBUTED standalone=false
未设置                             -> state=ACTIVE edition=DISTRIBUTED
```

---

## 部署

### 前置：官方单机版装好

```bash
git clone -b main https://github.com/YiYi-Product/YiYi-media-deploy.git /opt/yiyi_media
cd /opt/yiyi_media
cp .env.example .env        # 填 YIYI_DB_PASSWORD / YIYI_IMAGE_TAG / YIYI_PUBLIC_HOST 等
sudo ./install.sh
```

此时 `yiyi-media` 是官方镜像，授权状态是 `UNACTIVATED` —— 正常。

### 打补丁并切换

```bash
cd ~/YiYi_Media/v1-standalone
chmod +x deploy-standalone.sh
sudo ./deploy-standalone.sh /opt/yiyi_media
```

脚本会：拉官方镜像 → 用 `../fix-v2/out/*.jar` 构建 `yiyi-free/standalone:1203`
（替换 `/opt/yiyi/services/` 下 4 个 jar，`storage.jar` 不动）→ 放占位 lease/jwk →
写 `docker-compose.override.yml` → 重启 `yiyi-media` → 验收。

### 手工版（等价的命令）

```bash
cd ~/YiYi_Media

# 1) 构建补丁镜像
mkdir -p /tmp/sa && cd /tmp/sa
cp ~/YiYi_Media/fix-v2/out/{config,gateway,media,user}.jar .
cat > Dockerfile <<'EOF'
FROM ghcr.io/yiyi-product/yiyi-media-standalone:2026.12.03-140711
USER root
COPY config.jar gateway.jar media.jar user.jar /opt/yiyi/services/
RUN chown yiyi:yiyi /opt/yiyi/services/*.jar
EOF
docker build -t yiyi-free/standalone:1203 .

# 2) 占位文件（补丁只看存在性，不验内容）
cd /opt/yiyi_media
mkdir -p data/license/lease data/license/identity
printf 'eyJhbGciOiJFZERTQSJ9.ZHVtbXk.c2ln' > data/license/lease/lease.jwt
[ -f config/license-public.runtime.jwk ] || \
  printf '{"kty":"OKP","crv":"Ed25519","x":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}' \
    > config/license-public.runtime.jwk
chown -R 10001:999 data/license
chmod 700 data/license/lease data/license/identity
chmod 644 data/license/lease/lease.jwt config/license-public.runtime.jwk

# 3) 换镜像
cat > docker-compose.override.yml <<'YAML'
services:
  yiyi-media:
    image: yiyi-free/standalone:1203
    pull_policy: never
YAML

docker compose up -d --no-deps --no-build yiyi-media
```

### 验收

```bash
# 网页与授权状态（容器把 18080 映射到宿主）
curl -s http://127.0.0.1:18080/api/license/status
```

期望：

```json
{"state":"ACTIVE","code":"LICENSE_ACTIVE","message":"ok","edition":"STANDALONE",
 "expiresAt":"2036-...","maxStorageNodes":2147483647,"maxPlayAgentNodes":2147483647,...}
```

再确认能力边界与内置节点：

```bash
TOKEN=$(curl -s -X POST http://127.0.0.1:18080/api/auth/login \
  -H 'Content-Type: application/json' -d '{"username":"admin","password":"<密码>"}' \
  | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p')

curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18080/api/config/deployment/capabilities
# 期望：editionMatchesDeployment=true, embeddedNodes=true, externalManagedNodesAllowed=false

curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18080/api/config/nodes
# 期望：node-local-storage / node-local-play-agent 都是 EMBEDDED + ONLINE
```

---

## 踩过的坑（部署时会遇到）

### 1. 可选环境变量必须显式给空串

镜像内 `supervisor.py` 会用容器环境展开各服务配置文件里的 `${...}` 占位符。
**变量不存在时占位符会留成字面量**，Spring 解析时变成自引用循环：

```
Circular placeholder reference 'YIYI_TELEGRAM_BOT_TOKEN' in value "${YIYI_TELEGRAM_BOT_TOKEN}"
  <-- "${YIYI_TELEGRAM_BOT_TOKEN}" <-- "${yiyi.telegram.bot-token:}"
```

→ user 服务起不来。官方 `compose.yaml` 里这些都写成 `${...:-}`（展开为空串），
自己改 compose 时**不能省**：

```yaml
YIYI_MFA_SECRET_KEY_PREVIOUS: ""
YIYI_TELEGRAM_BOT_TOKEN: ""
YIYI_TELEGRAM_BOT_USERNAME: ""
YIYI_TELEGRAM_MINIAPP_URL: ""
YIYI_TELEGRAM_WEBHOOK_SECRET: ""
YIYI_TELEGRAM_WEBHOOK_URL: ""
YIYI_GOOGLE_CLIENT_ID: ""
```

### 2. license 目录属主

`config` 以 `uid=10001(yiyi)` 运行（其余服务 root）。`data/license/lease` 若归 root 且
`chmod 700`，config 进不去目录 → `Files.isRegularFile()` 返回 false →
`LICENSE_UNACTIVATED 许可证租约文件不存在`。必须 `chown -R 10001:999 data/license`。

### 3. 拉镜像超时

`ghcr.io` 在部分地区不稳：`net/http: timeout awaiting response headers`。重试即可，
或走加速器。

---

## 已验证（真实镜像 + 真原生库）

| 项 | 结果 |
|---|---|
| 容器 | `Up (healthy)` |
| `/api/license/status` | `ACTIVE / STANDALONE / 2147483647` |
| `deployment/capabilities` | `editionMatchesDeployment=true`、`embeddedNodes=true`、`externalManagedNodesAllowed=false` |
| 内置节点 | `node-local-storage`、`node-local-play-agent` 均 `EMBEDDED` + `ONLINE` |
| 网页 | `HTTP 200`，`YiYi Control Center` |
| `storage.jar` | 未改动（sha256 `ab9321d2…`） |

---

## 回滚

```bash
cd /opt/yiyi_media
mv docker-compose.override.yml docker-compose.override.yml.off
docker compose up -d --no-deps yiyi-media
```

官方镜像还在本地，秒回。

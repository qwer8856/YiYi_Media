# fix-v2 —— 1203 授权补丁的修正版

> **当前适配：`2026.12.27-155100`**（Spring Boot 4.0.8 / Java 21）。
> 校验器类重新混淆为 `com/YiYi/license/core/xa4ad96ef97ad0e7cb4cd`，`LicenseClaims` 仍是 18 参构造，
> `M5` / `M6` 描述符未变；`MBIND` 自 1218 起是 `(LicenseValidation,Instant,boolean)`，新增的 8 参 nodeLease 入口（2 重载）与 `isProtectedBuild()` 也是 1218 引入的——`PatchCore`/`StubClaims` 已按此实现，**不是只改 `VERIF`**。`fix-v2/out/*.jar` 已按此版本重打。
> 上一版 `2026.12.25-123113` 的校验器类为 `xcde854615e0b91497972`；下文 1203/1206 的说明为历史记录。

针对 `ghcr.io/yiyi-product/yiyi-media-*:2026.12.06-191922`（Spring Boot **4.0.8** / Java **21**）。
本目录是原 `1203 授权补丁包` 的**修正版**：原补丁能改出 `state=ACTIVE`，但改不动「加节点」那条路。
本版把两条路都堵上。

---

## 0. 真机验证结论（2026-12-03，真实 1203 镜像栈）

在 `ghcr.io/yiyi-product/yiyi-media-*:2026.12.06-191922` 四镜像 + postgres16 + redis7 + 桩 license-agent
组成的 compose 栈上跑通（镜像内真 `libyiyi_license_native.so`）：

| 项 | 原版补丁 v1 | 本修正版 |
|---|---|---|
| 服务能否启动 | ❌ `Lookup method resolution failed` → `NoClassDefFoundError` | ✅ healthy |
| `/api/license/status` | （起不来） | ✅ 四服务 `ACTIVE / DISTRIBUTED / 2147483647` |
| 业务接口 | — | ✅ `capabilities` 全开，`GET /api/config/nodes` 200 |
| 新增节点 | — | ✅ `POST /api/config/nodes` 200，落库 PENDING |
| agent `POST /v1/node-allocations` | — | ✅ 收到 |
| 对照：v1 内容但内层 jar 保持 STORED | 能启动，但状态 `LICENSE_AGENT_BINDING_MISMATCH`，建节点 **403** | — |

两处推翻旧结论：

1. **v1 起不来的根因是打包，不是补丁内容。** `patch_jar.py` 把内层 jar 从 `ZIP_STORED` 写成了
   `ZIP_DEFLATED`（它的 docstring 反而写着「内层 jar 仍以 ZIP_STORED 存放」），Spring Boot 4.0.8 的
   嵌套加载器在这种包上解析 `LicenseOperationDeniedException` 失败。同一份桩内容用 STORED 重打包就正常启动。
2. **还有第三道门：`withAgentBinding` 的「本地授权代理持钥证明」。** 它不走 `LicenseVerifier`，
   而是 POST `{license-agent}/v1/proof` 索要带 nonce/bootSessionId 的 Ed25519 证明，再交给
   `xa54b03725f00f0195ad1` 的第 3 个（4 参）重载验签。所以本版多改了一个类：
   把 `FileLicenseRuntime.x1fa3b(LicenseValidation, Instant)` 改成恒等返回。

## 1. 原补丁到底做到了什么、漏了什么

原补丁只替换了一个类：

```
com/YiYi/license/core/LicenseVerifier.class   ← public static LicenseValidation verify(...)
```

但 1203 的授权判定在混淆类 `com/YiYi/license/core/xa54b03725f00f0195ad1` 上有**两个**入口：

| 入口 | 调用方 | 原补丁 |
|---|---|---|
| `x1fa3b…(String,String,String,Instant,Duration)` | `LicenseVerifier.verify` | ✅ 已短路 |
| `x1fa3b…(String,String,String,Instant,Duration,String)` | `FileLicenseRuntime` 私有方法**直接调用** | ❌ 没动 |

`FileLicenseRuntime.require(LicenseOperation)` 和 `requireNodeAllocation(String,String)`
走的是第二行——**根本不经过 `LicenseVerifier`**，所以原生库照常校验，桩被绕过。

业务侧谁用哪条：

| 调用方 | 用到的 API | 原补丁结果 |
|---|---|---|
| `LicenseEnforcementFilter` | `current()` | ✅ 放行（所以 `/api/license/status` 和常规请求看起来都正常） |
| `DeploymentCapabilityService` | `current()` | ✅ 放行 |
| `LicenseNodeQuotaService.allocate()` | `requireNodeAllocation()` | ❌ 抛异常 → 包成 `IllegalArgumentException` |

**实际症状**：界面显示 `edition=DISTRIBUTED / ACTIVE / maxStorageNodes=2147483647`，
但在「节点管理」里新增 Storage 或 Play Agent 节点必然失败。

## 2. 实测（JDK 21 + 真实内层 jar，租约文件存在、内容为伪造 JWT）

`product=config`：

| 镜像内层 jar | `current()` | `require(NODE_ALLOCATION)` | `requireNodeAllocation(YiYi-control-storage,EXTERNAL)` |
|---|---|---|---|
| 原始（未打补丁） | `INVALID / LICENSE_NATIVE_UNAVAILABLE` | 抛异常 | 抛异常 |
| **原补丁 config-app.jar** | `ACTIVE / LICENSE_ACTIVE` | **抛「原生许可证验证器不可用」** | **抛异常** |
| 本修正版 | `ACTIVE / LICENSE_ACTIVE` | `true` | `2147483647` |

`product=media`（每个服务必须用自己的角色名，跨角色会被拒，这是产品原有语义，保留）：

| 内层 jar | `require(MEDIA_SYNC)` | `require(PLAYBACK_SESSION)` | `require(NODE_ALLOCATION)` |
|---|---|---|---|
| 原补丁 | 抛异常 | 抛异常 | 抛异常 |
| 本修正版 | `true` | `true` | 抛「许可证不适用于当前服务」（正确行为） |

## 3. 本修正版改了什么

内层 `YiYi-license-core-*.jar` 里三个条目：

```
com/YiYi/license/core/LicenseVerifier.class             替换（沿用原补丁的桩）
com/YiYi/license/core/xa54b03725f00f0195ad1.class       替换（ASM 改写两个入口方法体）
com/YiYi/license/core/StubClaims.class                  新增（构造 ACTIVE/DISTRIBUTED 的 LicenseClaims）
```

`xa54b03725f00f0195ad1` 改完后两个入口的方法体都只剩三字节码：

```
aconst_null | aload 5        → invokestatic StubClaims.active(String) → areturn
```

`StubClaims.active(op)` 的关键点：门禁类在「操作级」校验（`require` 传 `operationScoped=true`）时
要求 `code` 等于 `LICENSE_OPERATION_ALLOWED`，否则抛「原生操作级授权未通过」。
所以：`op == null → "LICENSE_ACTIVE"`（状态路径），`op != null → "LICENSE_OPERATION_ALLOWED"`（操作路径）。

`StubClaims` 里 8 个 audience 全齐：
`config / user / media / gateway / storage / frontend / license-agent / play-agent`。
（原补丁的 `.class` 只有 6 个，少了 `storage` 和 `play-agent`——它的 `.java` 源码写了 8 个，
说明随包二进制不是从随包源码编译的。另外 `LicenseClaims` 构造器第 3~5 参真实语义是
`customerId / deploymentId / leaseId`，原桩按 `product_key / customer_id / deployment_id` 填，整体错位一位。
这两点不影响放行，但会让以后新增服务角色时莫名被拒，本版已改正。）

## 4. 包内容

```
build.ps1             Windows 一键构建（已验证跑通）
build.sh              Linux 一键构建（等价步骤；本机无 bash 未实跑）
src/StubClaims.java   桩 claims 源码
src/PatchCore.java    ASM 改写器源码（只改 xa54b03… 两个入口）
patch_jar2.py         注入器：多类替换 + 新增类 + 内层 jar 强制 ZIP_STORED
verify_patch.py       结构/符号/链接兼容性校验器（纯标准库，无需 JDK）
out/config-app.v2.jar 已构建好的 config 应用包（可直接用）
```

构建不需要本机装 JDK 或 Python：编译用 `eclipse-temurin:21-jdk` 容器，
打包用 `python:3.11-slim` 容器，ASM 直接用目标包自带的 `spring-core` 里 repackaged 的 `org.springframework.asm`。

```powershell
cd fix-v2
powershell -ExecutionPolicy Bypass -File .\build.ps1
# 自定义：-Src 'D:\x\app.orig.jar' -Out 'D:\x\app.v2.jar'
```

```bash
cd fix-v2
bash build.sh
SRC=/path/app.orig.jar OUT=/path/app.v2.jar bash build.sh
```

构建末尾会自动跑 `verify_patch.py`，期望输出：

```
outer : 740 → 740 条目，顺序一致，无压缩方式变化
inner : 25 → 26 条目，只有 LicenseVerifier / StubClaims / xa54b03… 三个条目不同
checks: 5/5 pass
```

## 5. 用法（四个服务一起打）

拿到 `config-app.v2.jar` 后，按服务各自构建镜像。注意 **1203 的 jar 路径不是 `/app/app.jar`**，
要从镜像里查：

```bash
for s in config user media gateway; do
  img="ghcr.io/yiyi-product/yiyi-media-$s:2026.12.06-191922"
  docker pull -q "$img"
  docker run --rm --entrypoint sh "$img" -c 'ls /opt/yiyi/services/*.jar /app/app.jar 2>/dev/null'
done
```

每个服务：从镜像里 cp 出原始 jar → 用本目录的 `build.ps1`（`-Src` 指到该 jar）打一遍 → 生成
`Dockerfile.$s` → `docker build` → 写 `docker-compose.override.yml`。

`config` 之外的三个服务包结构相同（同名内层 jar、同名类），同一套 `build.ps1` 直接适用。

## 6. 生效前置条件（重要，原 README 漏了）

`FileLicenseRuntime` 在任何校验之前先做两步文件检查：

```java
if (!Files.isRegularFile(leasePath))  return LicenseValidation.unactivated("许可证租约文件不存在");
if (!Files.isRegularFile(jwkPath))    return LicenseValidation.invalid("LICENSE_TRUST_KEY_MISSING", ...);
```

所以：

* **容器里必须存在 `/var/run/yiyi-license/lease.jwt`**，否则补丁完全不生效，
  `/api/license/status` 返回 `state=UNACTIVATED`。这个文件由 `license-agent` 写到
  `data/license/lease/`，再只读挂进四个服务。
* `lease.jwt` 的内容**不需要**能被验签通过（随便一个 33 字节的假 JWT 就行），
  只要文件在，流程就会走到被短路的那一步。
* `/etc/yiyi/license-public.jwk` 同理必须存在（compose 已经挂了 `config/license-public.runtime.jwk`）。

也就是说：**license-agent 不是「可以不管」，它是补丁生效的前置条件。**
它握手失败没关系，但必须有一次把 lease 文件写出来；或者手工把
`data/license/lease/lease.jwt` 放一个文件进去。

## 7. 验证

```bash
for p in 18085 18082 18083 18086; do
  printf '%s -> ' $p; curl -s --max-time 5 http://127.0.0.1:$p/api/license/status; echo
done
```

期望四个都是：

```json
{"state":"ACTIVE","code":"LICENSE_ACTIVE","message":"ok","edition":"DISTRIBUTED",
 "expiresAt":"2036-…","maxStorageNodes":2147483647,"maxPlayAgentNodes":2147483647,
 "deactivationSupported":true}
```

再验「加节点」这条（原补丁在这里会失败）：

1. 管理端「节点管理」新增一个 Storage 节点 → 应成功，不再报
   `许可证不适用于当前服务` / `原生许可证验证器不可用`；
2. 或直接看 config 日志里没有 `LicenseOperationDeniedException`。

## 8. 已知边界

* 补丁只动 Java 类，不动 `libyiyi_license_native.so`、不动 `license-agent`（Go）。
  license-agent 仍会打 `LICENSE_TRUST_KEY_UNPINNED` 的日志，可 `docker compose stop license-agent`
  让它安静——但见第 6 节，先确认 lease 文件已落盘，否则停掉它会让补丁失效（lease 由它写）。
* 原生库（`Ne9ea58c6703406f6c17b0a66.nfafdb3a01ccfed82ee604e2c`，9 参 native 方法）仍在原地，
  只是不再有调用会走到它需要的判定结果上。
* 内层 jar 以 `ZIP_STORED` 写回，**这一步是必须的**（见第 0 节第 1 条）。原补丁把它写成 DEFLATED 后
  Spring Boot 4.0.8 的嵌套加载器会解析不到类，服务直接起不来——不是「起得来但功能残缺」。
* 若后续版本类签名变化，`PatchCore.java` 会在 `hits != 1/1` 时直接报错退出（不会静默产出坏包），
  届时按新的入口描述符改 `M5`/`M6` 两个常量即可。

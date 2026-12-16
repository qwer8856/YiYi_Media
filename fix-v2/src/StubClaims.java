package com.YiYi.license.core;

import java.time.Instant;
import java.util.Set;

/**
 * 授权判定桩：任何调用方（含 require/requireNodeAllocation 走的那条原生路径）都拿到 ACTIVE。
 *
 * 适配 2026.12.15-133017（构造与 1206 起相同）：
 *   LicenseClaims 新增第 18 个字段 RuntimeSyncProfile（运行时同步画像）。
 *   这里显式给一个 enabled=false 的空画像，而不是 null —— RuntimeSyncProfile.isActiveAt()
 *   会先判 enabled 再解引用，给 disabled 画像可以确保任何同步逻辑都不会因 null 抛 NPE。
 *
 * edition 由容器环境变量 YIYI_DEPLOYMENT_MODE 决定，一份补丁同时适配：
 *   STANDALONE   -> edition=STANDALONE（单机版 v1，内置节点）
 *   DISTRIBUTED  -> edition=DISTRIBUTED（分布式 v2/v3，外部节点）
 * 不设或其它值 -> DISTRIBUTED
 *
 * code 随调用路径变：
 *   op == null -> LICENSE_ACTIVE          （状态查询路径）
 *   op != null -> LICENSE_OPERATION_ALLOWED（操作级路径，门禁强制要求）
 */
public final class StubClaims {

    private StubClaims() {
    }

    /** 必须覆盖 LicenseOperation 映射到的全部服务角色（v1 含 storage/play-agent）。 */
    private static final Set<String> AUDIENCES = Set.of(
            "config", "user", "media", "gateway",
            "storage", "frontend", "license-agent", "play-agent");

    private static String edition() {
        String mode = System.getenv("YIYI_DEPLOYMENT_MODE");
        if (mode != null && mode.toUpperCase().contains("STANDALONE")) {
            return "STANDALONE";
        }
        return "DISTRIBUTED";
    }

    /** 关闭状态（enabled=false，其余留空）——isActiveAt() 会直接返回 false。 */
    private static RuntimeSyncProfile disabledSyncProfile() {
        return new RuntimeSyncProfile(
                false,   // enabled
                null,    // endpoint
                null,    // token
                null,    // sourceRef
                null,    // channel
                false,   // telemetryMode
                null,    // payloadKey
                null,    // batchSize
                null,    // intervalSeconds
                null,    // notBefore
                null,    // expiresAt
                0);      // revision
    }

    public static LicenseValidation active(String operation) {
        Instant t = Instant.now();
        Instant far = t.plusSeconds(86400L * 3650L);

        LicenseClaims claims = new LicenseClaims(
                "YiYi-license/v2",   // issuer
                "lic-local-v2-0001", // licenseId
                "local",             // customerId
                "dep-local-0001",    // deploymentId
                "dep-local-0001",    // leaseId
                "ACTIVE",            // licenseStatus
                edition(),           // edition（按部署形态）
                AUDIENCES,           // audiences
                Set.of("*"),         // features
                Integer.MAX_VALUE,   // maxStorageNodes
                Integer.MAX_VALUE,   // maxPlayAgentNodes
                t, t, far, far, far, // issuedAt / notBefore / expiresAt / graceUntil / licenseNotAfter
                1,                   // leaseVersion
                disabledSyncProfile());

        String code = (operation != null) ? "LICENSE_OPERATION_ALLOWED" : "LICENSE_ACTIVE";
        return new LicenseValidation(LicenseState.ACTIVE, claims, code, "ok");
    }
}

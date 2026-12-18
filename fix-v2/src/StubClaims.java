package com.YiYi.license.core;

import java.time.Instant;
import java.util.Set;

/**
 * 授权判定桩（2026.12.18-093814 适配）。
 *
 * 1218 新增两道门（都来自官方构建新增的方法）：
 *   FileLicenseRuntime.verifyNodeAllocationReceipt(...)  -> 要求校验器 8 参入口
 *       返回 state=ACTIVE 且 code=NODE_ALLOCATION_RECEIPT_OK
 *   FileLicenseRuntime.isProtectedBuild()                -> 官方返回 true，会强制要求 nodeLease
 * 补丁：8 参入口 -> receiptOk()（本类的 code）；isProtectedBuild() -> false。
 */
public final class StubClaims {

    private StubClaims() {
    }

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

    private static RuntimeSyncProfile disabledSyncProfile() {
        return new RuntimeSyncProfile(
                false, null, null, null, null, false, null, null, null, null, null, 0);
    }

    private static LicenseClaims claims() {
        Instant t = Instant.now();
        Instant far = t.plusSeconds(86400L * 3650L);
        return new LicenseClaims(
                "YiYi-license/v2", "lic-local-v2-0001", "local",
                "dep-local-0001", "dep-local-0001", "ACTIVE",
                edition(), AUDIENCES, Set.of("*"),
                Integer.MAX_VALUE, Integer.MAX_VALUE,
                t, t, far, far, far, 1, disabledSyncProfile());
    }

    public static LicenseValidation active(String operation) {
        String code = (operation != null) ? "LICENSE_OPERATION_ALLOWED" : "LICENSE_ACTIVE";
        return new LicenseValidation(LicenseState.ACTIVE, claims(), code, "ok");
    }

    /** 1218 节点分配凭证校验要求的 code。 */
    public static LicenseValidation receiptOk() {
        return new LicenseValidation(LicenseState.ACTIVE, claims(), "NODE_ALLOCATION_RECEIPT_OK", "ok");
    }
}

package com.YiYi.license.core;

import java.time.Duration;
import java.time.Instant;
import java.util.Set;

/**
 * 授权判定桩：不调用原生库，直接返回 ACTIVE / DISTRIBUTED。
 *
 * 替换对象：BOOT-INF/lib/YiYi-license-core-*.jar 内的同名类。
 * 签名必须与原类一致：
 *   public static LicenseValidation verify(String, String, String, Instant, Duration)
 * 编译：
 *   javac -cp <原内层 jar> -d out LicenseVerifier.java
 */
public final class LicenseVerifier {

    public static final String SOFTWARE_PROTECTION_NOTICE = "";

    private LicenseVerifier() {
    }

    public static LicenseValidation verify(String licensePath,
                                           String publicJwkPath,
                                           String product,
                                           Instant now,
                                           Duration grace) {
        Instant t = (now != null) ? now : Instant.now();
        Instant far = t.plusSeconds(86400L * 3650L);

        LicenseClaims claims = new LicenseClaims(
                "YiYi-license/v2",              // iss
                "lic-local-v2-0001",            // sub / license_id
                "yiyi-media",                   // product_key
                "local",                        // customer_id
                "dep-local-0001",               // deployment_id
                "ACTIVE",                       // license_status
                "DISTRIBUTED",                  // edition
                Set.of("config", "user", "media", "gateway",
                       "storage", "frontend", "license-agent", "play-agent"),
                Set.of("*"),                    // features
                2147483647,                     // max_storage_nodes
                2147483647,                     // max_play_agent_nodes
                t,                              // iat
                t,                              // nbf
                far,                            // exp
                far,                            // grace_until
                far,                            // license_not_after
                1);                             // lease_version

        return new LicenseValidation(LicenseState.ACTIVE, claims, "LICENSE_ACTIVE", "ok");
    }
}

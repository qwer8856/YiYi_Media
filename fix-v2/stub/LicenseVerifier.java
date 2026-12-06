package com.YiYi.license.core;

import java.time.Duration;
import java.time.Instant;

/**
 * 授权判定桩：不调用原生库、不验签，直接返回 ACTIVE。
 *
 * 替换对象：BOOT-INF/lib/YiYi-license-core-*.jar 内的同名类。
 * 签名必须与原类一致：
 *   public static LicenseValidation verify(String, String, String, Instant, Duration)
 *
 * 真正的构造逻辑在 StubClaims 里（edition 按 YIYI_DEPLOYMENT_MODE 决定），
 * 这里只做转发，保证「替换 LicenseVerifier」和「改写内部校验入口」两条路
 * 产出的 claims 完全一致。
 *
 * 编译（对目标版本的原始 jar）：javac -cp inner.jar -d out LicenseVerifier.java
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
        return StubClaims.active(null);
    }
}

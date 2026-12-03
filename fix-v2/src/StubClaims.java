package com.YiYi.license.core;

import java.time.Instant;
import java.util.Set;

/** ??????????? LICENSE_ACTIVE??????? LICENSE_OPERATION_ALLOWED? */
public final class StubClaims {

    private StubClaims() {
    }

    private static final Set<String> AUDIENCES = Set.of(
            "config", "user", "media", "gateway",
            "storage", "frontend", "license-agent", "play-agent");

    public static LicenseValidation active(String operation) {
        Instant t = Instant.now();
        Instant far = t.plusSeconds(86400L * 3650L);

        LicenseClaims claims = new LicenseClaims(
                "YiYi-license/v2",
                "lic-local-v2-0001",
                "local",
                "dep-local-0001",
                "dep-local-0001",
                "ACTIVE",
                "DISTRIBUTED",
                AUDIENCES,
                Set.of("*"),
                Integer.MAX_VALUE,
                Integer.MAX_VALUE,
                t, t, far, far, far,
                1);

        String code = (operation != null) ? "LICENSE_OPERATION_ALLOWED" : "LICENSE_ACTIVE";
        return new LicenseValidation(LicenseState.ACTIVE, claims, code, "ok");
    }
}
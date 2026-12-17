import Testing
@testable import TelemetryCore

@Suite struct HelperAuthorizationTests {
    private static let canonicalBundleID = "io.github.miohalationm.batteryarchive"

    @Test func requiresIdentifierAndExactInstalledClientHash() {
        #expect(HelperAuthorization.allows(
            identifier: Self.canonicalBundleID,
            actualCDHash: "A1B2",
            expectedCDHash: "a1b2"
        ))
        #expect(!HelperAuthorization.allows(
            identifier: Self.canonicalBundleID,
            actualCDHash: "attacker",
            expectedCDHash: "trusted"
        ))
        #expect(!HelperAuthorization.allows(
            identifier: "com.batteryarchive.app",
            actualCDHash: "trusted",
            expectedCDHash: "trusted"
        ))
        #expect(!HelperAuthorization.allows(
            identifier: "com.example.copy",
            actualCDHash: "trusted",
            expectedCDHash: "trusted"
        ))
        #expect(!HelperAuthorization.allows(
            identifier: Self.canonicalBundleID,
            actualCDHash: "trusted",
            expectedCDHash: nil
        ))
    }

    @Test func certificatePinningAllowsRebuiltAppAndRejectsAdhocOrMismatchedCert() {
        let certA = String(repeating: "a", count: 64)
        let certB = String(repeating: "b", count: 64)

        // 同证书签名更新后 CDHash 改变，仍可免密通过校验
        #expect(HelperAuthorization.allows(
            identifier: Self.canonicalBundleID,
            actualCDHash: "new-build-cdhash",
            expectedCDHash: nil,
            actualSigningCertSHA256: certA.uppercased(),
            expectedSigningCertSHA256: certA
        ))

        // 证书绑定模式下，拒绝 ad-hoc（无证书）、其他证书、错误 bundle id 或非法指纹长度
        #expect(!HelperAuthorization.allows(
            identifier: Self.canonicalBundleID,
            actualCDHash: "same",
            expectedCDHash: "same",
            actualSigningCertSHA256: nil,
            expectedSigningCertSHA256: certA
        ))
        #expect(!HelperAuthorization.allows(
            identifier: Self.canonicalBundleID,
            actualCDHash: "same",
            expectedCDHash: "same",
            actualSigningCertSHA256: certB,
            expectedSigningCertSHA256: certA
        ))
        #expect(!HelperAuthorization.allows(
            identifier: "com.batteryarchive.app",
            actualCDHash: "same",
            expectedCDHash: "same",
            actualSigningCertSHA256: certA,
            expectedSigningCertSHA256: certA
        ))
        #expect(!HelperAuthorization.allows(
            identifier: Self.canonicalBundleID,
            actualCDHash: "same",
            expectedCDHash: "same",
            actualSigningCertSHA256: "short",
            expectedSigningCertSHA256: "short"
        ))
    }
}

import Foundation

/// Privileged Helper 的纯身份判定。签名有效性由 Security.framework 的 `kSecCSStrictValidate` 先验证；
/// - 证书签名构建（Apple Development / Developer ID）：按 `bundle id + 叶证书 SHA-256 指纹` 校验，
///   同证书更新主应用无需重新输入管理员密码；
/// - ad-hoc 签名构建（如开源 GitHub Release DMG）：按 `bundle id + 精确二进制 CDHash` 校验。
public enum HelperAuthorization {
    public static func allows(
        identifier: String?,
        actualCDHash: String?,
        expectedCDHash: String?,
        actualSigningCertSHA256: String? = nil,
        expectedSigningCertSHA256: String? = nil
    ) -> Bool {
        guard identifier == "io.github.miohalationm.batteryarchive" else { return false }

        if let expectedCert = expectedSigningCertSHA256?.lowercased(), !expectedCert.isEmpty {
            guard expectedCert.count == 64,
                  expectedCert.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let actualCert = actualSigningCertSHA256?.lowercased(),
                  !actualCert.isEmpty
            else {
                return false
            }
            return actualCert == expectedCert
        }

        guard let actual = actualCDHash?.lowercased(),
              let expected = expectedCDHash?.lowercased(),
              !actual.isEmpty,
              !expected.isEmpty else { return false }
        return actual == expected
    }
}

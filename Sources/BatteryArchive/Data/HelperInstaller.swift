import Foundation
import Security
import CryptoKit
import os

private let helperInstallerLogger = Logger(subsystem: AppBrand.bundleIdentifier, category: "HelperInstaller")

/// Disk/signature checks and explicit privileged operations. No sampling or XPC.
struct HelperInstaller: Sendable {
    static let helperIdentifier = AppBrand.helperIdentifier
    static let legacyHelperIdentifier = "com.batterybar.helper"
    static let legacyArchiveHelperIdentifier = "com.batteryarchive.helper"

    func installedState() -> InstalledHelperState {
        Self.installedState(
            binaryExists: FileManager.default.fileExists(atPath: "/Library/PrivilegedHelperTools/\(Self.helperIdentifier)"),
            plistExists: FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/\(Self.helperIdentifier).plist"),
            needsUpdate: dormantInstalledHelperNeedsUpdate()
        )
    }

    func hasLegacyHelperInstalled() -> Bool {
        let fm = FileManager.default
        let hasLegacyBar = Self.hasLegacyHelperInstalled(
            binaryExists: fm.fileExists(atPath: "/Library/PrivilegedHelperTools/\(Self.legacyHelperIdentifier)"),
            plistExists: fm.fileExists(atPath: "/Library/LaunchDaemons/\(Self.legacyHelperIdentifier).plist")
        )
        let hasLegacyArchive = Self.hasLegacyHelperInstalled(
            binaryExists: fm.fileExists(atPath: "/Library/PrivilegedHelperTools/\(Self.legacyArchiveHelperIdentifier)"),
            plistExists: fm.fileExists(atPath: "/Library/LaunchDaemons/\(Self.legacyArchiveHelperIdentifier).plist")
        )
        return hasLegacyBar || hasLegacyArchive
    }

    static func hasLegacyHelperInstalled(binaryExists: Bool, plistExists: Bool) -> Bool {
        binaryExists || plistExists
    }

    static func needsUninstall(
        binaryExists: Bool,
        plistExists: Bool,
        legacyBinaryExists: Bool,
        legacyPlistExists: Bool
    ) -> Bool {
        binaryExists || plistExists || legacyBinaryExists || legacyPlistExists
    }

    static func installedState(binaryExists: Bool, plistExists: Bool,
                               needsUpdate: @autoclosure () -> Bool) -> InstalledHelperState {
        guard binaryExists || plistExists else { return .notInstalled }
        guard binaryExists && plistExists else { return .needsUpdate }
        return needsUpdate() ? .needsUpdate : .current
    }

    /// 安装 helper（首次需要管理员密码，app 内自动触发）
    /// 如果已安装但版本旧，或检测到旧版 BatteryBar 后台服务残留，也会触发重新安装；`force == true` 时即便磁盘文件一致也重新 bootstrap launchd。
    @discardableResult
    func installHelperIfNeeded(force: Bool = false, forClosedLid: Bool = false) -> Bool {
        // 已安装且版本匹配且无旧版残留，无需操作
        if !force, installedState() == .current, !hasLegacyHelperInstalled() { return true }

        let helperPath: String
        if let bundledPath = resolvedHelperSourcePath() {
            helperPath = bundledPath
        } else {
            helperInstallerLogger.error("Helper binary not found in app bundle. Ensure scripts/build-app.sh was used.")
            return false
        }
        return installHelper(from: helperPath, forClosedLid: forClosedLid)
    }

    private func resolvedHelperSourcePath() -> String? {
        if let bundledPath = validatedBundledHelperPath() {
            return bundledPath
        }
#if DEBUG
        if let envPath = ProcessInfo.processInfo.environment["BATTERYARCHIVE_HELPER_PATH"],
           FileManager.default.isExecutableFile(atPath: envPath) {
            // 仅 Debug 裸二进制开发使用；Release 构建绝不接受环境变量提供的 root payload。
            return envPath
        }
#endif
        return nil
    }

    /// 只接受当前已签名 App Bundle 内、解析符号链接后仍位于 Resources 下的 Helper。
    /// 这既阻止 Release 环境变量替换 payload，也避免 bundle 内符号链接逃逸。
    private func validatedBundledHelperPath() -> String? {
        guard let resourceURL = Bundle.main.resourceURL?.resolvingSymlinksInPath(),
              let rawURL = Bundle.main.url(forResource: "BatteryArchiveHelper", withExtension: nil)
        else { return nil }
        let helperURL = rawURL.resolvingSymlinksInPath()
        let resourcePrefix = resourceURL.path.hasSuffix("/") ? resourceURL.path : resourceURL.path + "/"
        guard helperURL.path.hasPrefix(resourcePrefix),
              FileManager.default.isExecutableFile(atPath: helperURL.path),
              staticCodeIsValid(at: Bundle.main.bundleURL),
              staticCodeIsValid(at: helperURL)
        else {
            helperInstallerLogger.error("Rejecting untrusted bundled Helper")
            return nil
        }
        return helperURL.path
    }

    private func staticCodeIsValid(at url: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
    }

    /// Helper 关闭时比较磁盘代码签名哈希、客户端绑定与 RunAtLoad 配置，不建立 XPC 连接、不触发 launchd。
    /// 用于提示遗留版本需要更新，同时保持“默认关闭 = 零 Helper 调用”。
    private func dormantInstalledHelperNeedsUpdate() -> Bool {
        let installedURL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/\(Self.helperIdentifier)")
        guard let bundledPath = resolvedHelperSourcePath(),
              staticCodeIsValid(at: installedURL),
              let installedHash = staticCodeCDHash(at: installedURL),
              let bundledHash = staticCodeCDHash(at: URL(fileURLWithPath: bundledPath)),
              let clientHash = currentExecutableCDHash(),
              let data = try? Data(contentsOf: URL(fileURLWithPath: "/Library/LaunchDaemons/\(Self.helperIdentifier).plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let env = plist["EnvironmentVariables"] as? [String: String],
              (plist["RunAtLoad"] as? Bool) == true
        else { return true }
        return Self.needsUpdate(
            installedHash: installedHash,
            bundledHash: bundledHash,
            clientHash: clientHash,
            authorizedHash: env["BATTERYARCHIVE_AUTHORIZED_CLIENT_CDHASH"],
            clientCertSHA256: currentExecutableSigningCertSHA256(),
            authorizedCertSHA256: env["BATTERYARCHIVE_AUTHORIZED_CLIENT_CERT_SHA256"]
        )
    }

    static func needsUpdate(
        installedHash: String,
        bundledHash: String,
        clientHash: String,
        authorizedHash: String?,
        clientCertSHA256: String? = nil,
        authorizedCertSHA256: String? = nil
    ) -> Bool {
        guard installedHash.lowercased() == bundledHash.lowercased() else { return true }
        if let expectedCert = authorizedCertSHA256?.lowercased(), !expectedCert.isEmpty {
            guard let actualCert = clientCertSHA256?.lowercased(), !actualCert.isEmpty else {
                return true
            }
            return actualCert != expectedCert
        }
        return clientHash.isEmpty || authorizedHash?.lowercased() != clientHash.lowercased()
    }

    // The hash is checked on the root-owned copy that will actually be installed.
    // This prefix is also exercised in temporary directories without elevation.
    static let payloadStagingScript = """
    set -eu
    source=$1; destination=$2; plistDestination=$3; plistContents=$4; expected=$5
    umask 077
    stage=$(/usr/bin/mktemp -d "$(/usr/bin/dirname "$destination")/.batteryarchive.XXXXXXXX")
    trap '/bin/rm -rf "$stage"' EXIT
    trap 'exit 1' HUP INT TERM
    /bin/cp -PX "$source" "$stage/helper"
    test -f "$stage/helper" && test ! -L "$stage/helper"
    actual=$(/usr/bin/shasum -a 256 "$stage/helper")
    test "${actual%% *}" = "$expected"
    /usr/bin/codesign --verify --strict "$stage/helper"
    /usr/bin/printf %s "$plistContents" > "$stage/daemon.plist"
    /usr/bin/plutil -lint "$stage/daemon.plist" >/dev/null
    """

    static let installShellScript = payloadStagingScript + "\n" + """
    /usr/sbin/chown root:wheel "$stage/helper" "$stage/daemon.plist"
    /bin/chmod 755 "$stage/helper"
    /bin/chmod 644 "$stage/daemon.plist"
    /bin/launchctl bootout system/io.github.miohalationm.batteryarchive.helper 2>/dev/null || true
    if test -f "/Library/Application Support/BatteryArchive/sleep-override.json" || test -f /var/run/com.batteryarchive.sleep-override; then
        if ! "$stage/helper" --restore-sleep; then
            if test -f "$plistDestination"; then
                /bin/launchctl bootstrap system "$plistDestination" 2>/dev/null || true
            fi
            exit 1
        fi
    fi
    /bin/launchctl bootout system/com.batteryarchive.helper 2>/dev/null || true
    /bin/rm -f /Library/PrivilegedHelperTools/com.batteryarchive.helper /Library/LaunchDaemons/com.batteryarchive.helper.plist
    /bin/launchctl bootout system/com.batterybar.helper 2>/dev/null || true
    /bin/rm -f /Library/PrivilegedHelperTools/com.batterybar.helper /Library/LaunchDaemons/com.batterybar.helper.plist
    /bin/mv -fh "$stage/helper" "$destination"
    /bin/mv -fh "$stage/daemon.plist" "$plistDestination"
    /bin/launchctl bootstrap system "$plistDestination"
    """

    static var installAppleScript: String {
        // Pass the shell program and paths as quoted argv, never interpolate user paths.
        """
        on run argv
            set shellProgram to item 7 of argv
            set shellCommand to "/bin/mkdir -p /Library/PrivilegedHelperTools && /bin/sh -c " & quoted form of shellProgram & " --"
            repeat with i from 1 to 4
                set shellCommand to shellCommand & " " & quoted form of (item i of argv)
            end repeat
            set shellCommand to shellCommand & " " & quoted form of (item 6 of argv)
            do shell script shellCommand with administrator privileges with prompt (item 5 of argv)
        end run
        """
    }

    private func staticCodeCDHash(at url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let hash = info[kSecCodeInfoUnique as String] as? Data,
              !hash.isEmpty else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private func currentExecutableCDHash() -> String? {
        guard let executableURL = Bundle.main.executableURL else { return nil }
        return staticCodeCDHash(at: executableURL)
    }

    private func staticCodeSigningCertSHA256(at url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leafCert = certs.first else { return nil }
        let certData = SecCertificateCopyData(leafCert) as Data
        guard !certData.isEmpty else { return nil }
        return SHA256.hash(data: certData).map { String(format: "%02x", $0) }.joined()
    }

    private func currentExecutableSigningCertSHA256() -> String? {
        guard let executableURL = Bundle.main.executableURL else { return nil }
        return staticCodeSigningCertSHA256(at: executableURL)
    }

    /// Expected payload digest; the privileged installer verifies its private staged copy.
    static func sha256Hex(at path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 执行安装
    private func installHelper(from helperPath: String, forClosedLid: Bool) -> Bool {
        let helperID = Self.helperIdentifier
        let installPath = "/Library/PrivilegedHelperTools/\(helperID)"
        let plistPath = "/Library/LaunchDaemons/\(helperID).plist"
        guard let authorizedClientCDHash = currentExecutableCDHash() else {
            helperInstallerLogger.error("Cannot bind Helper to the current signed executable")
            return false
        }
        guard let expectedSourceSHA256 = Self.sha256Hex(at: helperPath) else {
            helperInstallerLogger.error("Cannot hash bundled Helper before install")
            return false
        }

        let authEnvEntry: String
        if let signingCertSHA256 = currentExecutableSigningCertSHA256() {
            authEnvEntry = """
                    <key>BATTERYARCHIVE_AUTHORIZED_CLIENT_CERT_SHA256</key>
                    <string>\(signingCertSHA256)</string>
            """
        } else {
            authEnvEntry = """
                    <key>BATTERYARCHIVE_AUTHORIZED_CLIENT_CDHASH</key>
                    <string>\(authorizedClientCDHash)</string>
            """
        }

        let plistContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(helperID)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(installPath)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <dict><key>SuccessfulExit</key><false/></dict>
            <key>MachServices</key>
            <dict>
                <key>\(helperID)</key>
                <true/>
            </dict>
            <key>EnvironmentVariables</key>
            <dict>
        \(authEnvEntry)
            </dict>
        </dict>
        </plist>
        """

        let script = Self.installAppleScript

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = [
            "-e", script, "--",
            helperPath,
            installPath,
            plistPath,
            plistContent,
            forClosedLid ? Lf("%@需要安装后台辅助服务以启用合盖不休眠", AppBrand.displayName)
                : Lf("%@需要安装后台辅助服务以读取 CPU/GPU 分项功耗", AppBrand.displayName),
            expectedSourceSHA256,
            Self.installShellScript,
        ]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            task.waitUntilExit()
            if task.terminationStatus == 0 {
                return true
            }
        } catch {
            helperInstallerLogger.error("Failed to install helper: \(error.localizedDescription)")
        }
        return false
    }

    static var uninstallAppleScript: String {
        """
        on run argv
            set restoreCmd to "if test -f '/Library/Application Support/BatteryArchive/sleep-override.json' || test -f /var/run/com.batteryarchive.sleep-override; then if test -x " & quoted form of (item 2 of argv) & "; then " & quoted form of (item 2 of argv) & " --restore-sleep || /usr/bin/pmset -a disablesleep 0; else /usr/bin/pmset -a disablesleep 0; fi; fi"
            set legacyCleanup to "(/bin/launchctl bootout system/com.batteryarchive.helper 2>/dev/null || true) && /bin/rm -f /Library/PrivilegedHelperTools/com.batteryarchive.helper /Library/LaunchDaemons/com.batteryarchive.helper.plist"
            set shellCommand to "(/bin/launchctl bootout " & quoted form of (item 1 of argv) & " 2>/dev/null || true) && (/bin/launchctl bootout " & quoted form of (item 4 of argv) & " 2>/dev/null || true) && (" & legacyCleanup & ") && (" & restoreCmd & ") && /bin/rm -f " & quoted form of (item 2 of argv) & " " & quoted form of (item 3 of argv) & " " & quoted form of (item 5 of argv) & " " & quoted form of (item 6 of argv) & " '/Library/Application Support/BatteryArchive/sleep-override.json' /var/run/com.batteryarchive.sleep-override"
            do shell script shellCommand with administrator privileges with prompt (item 7 of argv)
        end run
        """
    }

    /// 卸载 helper：一次管理员授权同时 bootout 并清理当前与旧版后台服务及 plist。
    /// 返回 false 表示用户取消密码框或卸载失败（守护进程保留，但 app 侧不再调用；
    /// helper 4.0 起 powermetrics 有 60s 空闲自停，保留也不产生持续开销）。
    @discardableResult
    func uninstallHelper() -> Bool {
        let installPath = "/Library/PrivilegedHelperTools/\(Self.helperIdentifier)"
        let plistPath = "/Library/LaunchDaemons/\(Self.helperIdentifier).plist"
        let legacyInstallPath = "/Library/PrivilegedHelperTools/\(Self.legacyHelperIdentifier)"
        let legacyPlistPath = "/Library/LaunchDaemons/\(Self.legacyHelperIdentifier).plist"
        let legacyArchiveInstallPath = "/Library/PrivilegedHelperTools/\(Self.legacyArchiveHelperIdentifier)"
        let legacyArchivePlistPath = "/Library/LaunchDaemons/\(Self.legacyArchiveHelperIdentifier).plist"

        // 当前与旧版均不在则无需提权
        let fm = FileManager.default
        guard Self.needsUninstall(
            binaryExists: fm.fileExists(atPath: installPath),
            plistExists: fm.fileExists(atPath: plistPath),
            legacyBinaryExists: fm.fileExists(atPath: legacyInstallPath) || fm.fileExists(atPath: legacyArchiveInstallPath),
            legacyPlistExists: fm.fileExists(atPath: legacyPlistPath) || fm.fileExists(atPath: legacyArchivePlistPath)
        ) else {
            return true
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = [
            "-e", Self.uninstallAppleScript, "--",
            "system/\(Self.helperIdentifier)",
            installPath,
            plistPath,
            "system/\(Self.legacyHelperIdentifier)",
            legacyInstallPath,
            legacyPlistPath,
            Lf("%@需要移除后台服务", AppBrand.displayName),
        ]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            task.waitUntilExit()
            if task.terminationStatus == 0 {
                helperInstallerLogger.info("Helper uninstalled")
                return true
            }
            helperInstallerLogger.error("Helper uninstall cancelled or failed")
            return false
        } catch {
            helperInstallerLogger.error("Failed to uninstall helper: \(error.localizedDescription)")
            return false
        }
    }

}

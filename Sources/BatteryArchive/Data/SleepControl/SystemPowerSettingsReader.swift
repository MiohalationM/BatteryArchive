import AppKit
import Foundation

/// macOS 系统级「插电且显示器关闭时，防止自动进入睡眠」（`AC Power: sleep 0`）的只读状态。
///
/// 仅反映系统电源管理配置，不修改全局 `pmset`，与 BatteryArchive 的会话级休眠控制和合盖租约解耦。
enum SystemACSleepPreventionStatus: Equatable, Sendable {
    /// 系统已开启插电息屏防自动睡眠（`System Sleep Timer == 0`）。
    case enabled
    /// 系统未开启插电防自动睡眠（`System Sleep Timer > 0`）。
    case disabled(sleepMinutes: Int)
    /// 无法读取系统配置。
    case unknown
}

/// 零特权读取 macOS 系统电源管理中的「插电不休眠」配置，并提供跳转系统设置入口。
enum SystemPowerSettingsReader {
    static let defaultPreferencesDirectory = URL(fileURLWithPath: "/Library/Preferences", isDirectory: true)
    static let primaryPlistName = "com.apple.PowerManagement.plist"

    /// 优先零子进程读取 `/Library/Preferences/com.apple.PowerManagement*.plist`；
    /// 仅当 plist 尚未写入 `AC Power -> System Sleep Timer`（如全新出厂默认值）时返回 `nil`。
    static func readFromPlist(
        preferencesDirectory: URL = defaultPreferencesDirectory
    ) -> SystemACSleepPreventionStatus? {
        let primaryURL = preferencesDirectory.appendingPathComponent(primaryPlistName)
        if let data = try? Data(contentsOf: primaryURL),
           let parsed = parsePowerManagementPlist(data) {
            return parsed
        }

        // 部分系统版本或机型可能将电源配置写入带硬件 UUID 的 plist，按字典序稳定兜底扫描。
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: preferencesDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates = entries
            .filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("com.apple.PowerManagement.")
                    && name.hasSuffix(".plist")
                    && name != primaryPlistName
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let parsed = parsePowerManagementPlist(data) {
                return parsed
            }
        }
        return nil
    }

    /// 完整读取入口：优先读 plist（< 1ms），缺失时零特权回退 `pmset -g custom`。
    static func readACSleepPreventionStatus(
        preferencesDirectory: URL = defaultPreferencesDirectory
    ) -> SystemACSleepPreventionStatus {
        if let fromPlist = readFromPlist(preferencesDirectory: preferencesDirectory) {
            return fromPlist
        }
        if let output = runPmsetCustom(),
           let fromPmset = parsePmsetCustomOutput(output) {
            return fromPmset
        }
        return .unknown
    }

    /// 纯解析函数：从 `com.apple.PowerManagement*.plist` 原始二进制/XML 中提取 `AC Power -> System Sleep Timer`。
    static func parsePowerManagementPlist(_ data: Data) -> SystemACSleepPreventionStatus? {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
              let acPower = plist["AC Power"] as? [String: Any],
              let rawValue = acPower["System Sleep Timer"]
        else {
            return nil
        }

        guard let minutes = nonBooleanInt(rawValue) else {
            return nil
        }
        return status(forACSleepMinutes: minutes)
    }

    /// 纯解析函数：从 `pmset -g custom` 文本输出中提取 `AC Power:` 分段下的 `sleep <N>`。
    static func parsePmsetCustomOutput(_ output: String) -> SystemACSleepPreventionStatus? {
        var inACSection = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed.hasSuffix(":") {
                inACSection = (trimmed == "AC Power:")
                continue
            }
            guard inACSection else { continue }

            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, parts[0] == "sleep", let minutes = Int(parts[1]) {
                return status(forACSleepMinutes: minutes)
            }
        }
        return nil
    }

    /// 跳转至 macOS「系统设置 → 电池 / 节能」面板。
    @MainActor
    static func openPowerSettings(hasInternalBattery: Bool) {
        let primary = hasInternalBattery
            ? "x-apple.systempreferences:com.apple.Battery-Settings.extension"
            : "x-apple.systempreferences:com.apple.Energy-Settings.extension"
        if let url = URL(string: primary), NSWorkspace.shared.open(url) {
            return
        }
        let fallback = hasInternalBattery
            ? "x-apple.systempreferences:com.apple.Energy-Settings.extension"
            : "x-apple.systempreferences:com.apple.Battery-Settings.extension"
        if let url = URL(string: fallback) {
            NSWorkspace.shared.open(url)
        }
    }

    private static func status(forACSleepMinutes minutes: Int) -> SystemACSleepPreventionStatus {
        minutes <= 0 ? .enabled : .disabled(sleepMinutes: minutes)
    }

    private static func nonBooleanInt(_ value: Any) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else {
            return nil
        }
        return number.intValue
    }

    private static func runPmsetCustom() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "custom"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

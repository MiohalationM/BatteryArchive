import AppKit
import Foundation

/// 应用品牌、版本与开源项目信息。
///
/// 产品名称统一使用 BatteryArchive；版本号在已打包 `.app` 内优先读取 Info.plist，
/// 调试与测试环境回退至下方编译期常量。全部监测数据仅保存在本机。
enum AppBrand {
    static let displayName = "BatteryArchive"
    static var tagline: String { L("电池健康与功耗记录") }
    static var summary: String { L("原生 macOS 菜单栏电池健康、离电使用与功耗记录工具") }
    static let bundleIdentifier = "io.github.miohalationm.batteryarchive"
    static let helperIdentifier = "io.github.miohalationm.batteryarchive.helper"
    static let legacyBundleIdentifier = "com.batteryarchive.app"
    static let version = "1.3.5"
    static let build = "11"
    static let minimumSystemVersion = "macOS 14.0+"
    static let licenseName = "MIT License"
    static let copyrightNotice = "Copyright © 2026 MiohalationM · BatteryArchive Contributors"

    /// 一次性将旧包名（`com.batteryarchive.app`）下的 `BatteryArchive*` 偏好设置无缝迁移到当前标准包名，
    /// 不覆盖已在新包名下写入的值，保证老安装平滑升级。
    static func migrateLegacyPreferencesIfNeeded(defaults: UserDefaults = .standard) {
        let sentinelKey = "BatteryArchiveMigratedFromLegacyBundleIDv1"
        guard !defaults.bool(forKey: sentinelKey) else { return }
        defer { defaults.set(true, forKey: sentinelKey) }

        guard Bundle.main.bundleIdentifier != legacyBundleIdentifier,
              let legacyDefaults = UserDefaults(suiteName: legacyBundleIdentifier)
        else { return }
        let legacyValues = legacyDefaults.dictionaryRepresentation()
        for (key, value) in legacyValues where key.hasPrefix("BatteryArchive") {
            if defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
    }

    static let repositoryOwner = "MiohalationM"
    static let repositoryName = "BatteryArchive"
    static let repositoryDisplayPath = "\(repositoryOwner)/\(repositoryName)"
    static let repositoryURL = URL(string: "https://github.com/MiohalationM/BatteryArchive")!
    static let releasesURL = URL(string: "https://github.com/MiohalationM/BatteryArchive/releases")!
    static let issuesURL = URL(string: "https://github.com/MiohalationM/BatteryArchive/issues")!
    static let licenseURL = URL(string: "https://github.com/MiohalationM/BatteryArchive/blob/main/LICENSE")!
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/MiohalationM/BatteryArchive/releases/latest")!

    /// 运行时版本号：打包为 `.app` 时优先读取 `CFBundleShortVersionString`，否则回退到编译期常量。
    static var currentVersion: String {
        if let bundled = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !bundled.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return bundled.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return version
    }

    /// 运行时构建号：打包为 `.app` 时优先读取 `CFBundleVersion`，否则回退到编译期常量。
    static var currentBuild: String {
        if let bundled = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !bundled.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return bundled.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return build
    }

    /// 生成便于粘贴到 GitHub Issue 的精简环境信息（不含任何个人隐私或序列号）。
    static func diagnosticSummary() -> String {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "Apple Silicon (arm64)"
        #elseif arch(x86_64)
        let arch = "Intel (x86_64)"
        #else
        let arch = "Unknown"
        #endif
        let modelIdentifier = hardwareModelIdentifier()
        var lines = [
            "- App: \(displayName) v\(currentVersion) (Build \(currentBuild))",
            "- macOS: \(osVersion)",
            "- Architecture: \(arch)",
        ]
        if let modelIdentifier {
            lines.append("- Mac Model: \(modelIdentifier)")
        }
        return lines.joined(separator: "\n")
    }

    private static func hardwareModelIdentifier() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let raw = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let model = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return model.isEmpty ? nil : model
    }

    @MainActor private static var cachedIconSourceID: ObjectIdentifier?
    @MainActor private static var appIconCache: [Int: NSImage] = [:]

    /// 预降采样并缓存 2x Retina 应用图标，避免每次打开 Popover / 主窗口 / 关于面板重复解码 1024×1024 `.icns`。
    /// 缓存随 `NSApplication.shared.applicationIconImage` 对象身份自动失效，兼容测试替换图标。
    @MainActor
    static func cachedAppIcon(pointSize: CGFloat) -> NSImage {
        let clampedPointSize = max(1, pointSize)
        let key = Int((clampedPointSize * 2).rounded())
        guard let source = NSApplication.shared.applicationIconImage else {
            return NSImage(size: NSSize(width: clampedPointSize, height: clampedPointSize))
        }
        let sourceID = ObjectIdentifier(source)
        if cachedIconSourceID != sourceID {
            cachedIconSourceID = sourceID
            appIconCache.removeAll(keepingCapacity: true)
        }
        if let cached = appIconCache[key] {
            return cached
        }
        let rendered = renderDownsampledIcon(from: source, pointSize: clampedPointSize)
        appIconCache[key] = rendered
        return rendered
    }

    @MainActor
    private static func renderDownsampledIcon(from source: NSImage, pointSize: CGFloat) -> NSImage {
        let pixelSize = max(1, Int((pointSize * 2).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let cgContext = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return source
        }
        cgContext.interpolationQuality = .high
        cgContext.scaleBy(x: CGFloat(pixelSize) / pointSize, y: CGFloat(pixelSize) / pointSize)

        let graphicsContext = NSGraphicsContext(cgContext: cgContext, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        source.draw(
            in: NSRect(x: 0, y: 0, width: pointSize, height: pointSize),
            from: .zero,
            operation: .copy,
            fraction: 1.0
        )
        graphicsContext.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = cgContext.makeImage() else {
            return source
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: pointSize, height: pointSize))
    }
}

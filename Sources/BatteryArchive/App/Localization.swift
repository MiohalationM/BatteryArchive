import Foundation
import Observation

/// 应用界面语言选项（持久化于 UserDefaults，默认跟随 macOS 系统语言）。
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case en

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: L("跟随系统")
        case .zhHans: "简体中文"
        case .en: "English"
        }
    }
}

/// 解析后的实际渲染语言。
enum ResolvedAppLanguage: String, Equatable, Sendable {
    case zhHans = "zh-Hans"
    case en

    var localeIdentifier: String {
        switch self {
        case .zhHans: "zh_CN"
        case .en: "en_US"
        }
    }

    var locale: Locale {
        Locale(identifier: localeIdentifier)
    }

    var isEnglish: Bool { self == .en }
}

extension Notification.Name {
    static let appLanguageDidChange = Notification.Name("BatteryArchiveAppLanguageDidChange")
}

/// 线程安全、零依赖的轻量本地化引擎：
/// - 以简体中文为源键，运行时从 `en.lproj/Localizable.strings` 加载英文词表；
/// - 优先查 `Bundle.main`（适配 `scripts/build-app.sh` 打包的 `.app`），回退 `Bundle.module`（适配 `swift test` / `swift run`）；
/// - 单元测试环境下默认解析为简体中文（防止英文 CI Runner 破坏既有中文单测），
///   同时支持通过 `L10n.withLanguage(.en)` 在测试中全面验证英文文案与排版。
enum L10n {
    static let storageKey = "BatteryArchiveAppLanguage"

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var selection: AppLanguage
        lazy var englishTable: [String: String] = L10n.loadEnglishTable()

        init() {
            let raw = UserDefaults.standard.string(forKey: L10n.storageKey)
            self.selection = raw.flatMap(AppLanguage.init(rawValue:)) ?? .system
        }
    }

    @TaskLocal private static var taskOverride: ResolvedAppLanguage?
    private static let state = State()

    /// 识别 XCTest 与 Swift Testing 测试宿主进程，确保 `en-US` CI Runner 默认不破坏中文断言。
    static let isRunningInTestHarness: Bool = {
        let processName = ProcessInfo.processInfo.processName.lowercased()
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil
            || processName.contains("xctest")
            || processName.contains("swiftpm-testing-helper")
    }()

    /// 当前持久化语言偏好。
    static var selection: AppLanguage {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.selection
    }

    /// 根据系统偏好语言解析最终展示语言。
    static func resolve(_ selection: AppLanguage, preferredLanguages: [String] = Locale.preferredLanguages) -> ResolvedAppLanguage {
        switch selection {
        case .zhHans:
            return .zhHans
        case .en:
            return .en
        case .system:
            if isRunningInTestHarness {
                return .zhHans
            }
            guard let first = preferredLanguages.first?.lowercased() else {
                return .en
            }
            return first.hasPrefix("zh") ? .zhHans : .en
        }
    }

    /// 当前生效语言（测试可通过 `withLanguage` 在当前任务内隔离覆盖）。
    static var resolved: ResolvedAppLanguage {
        if let override = taskOverride {
            return override
        }
        state.lock.lock()
        let sel = state.selection
        state.lock.unlock()
        return resolve(sel)
    }

    static var isEnglish: Bool { resolved == .en }

    static var locale: Locale { resolved.locale }

    static var localeIdentifier: String { resolved.localeIdentifier }

    /// 更新当前语言偏好（供 `AppLanguagePreferences` 调用）。
    static func setSelection(_ newValue: AppLanguage, defaults: UserDefaults = .standard) {
        state.lock.lock()
        state.selection = newValue
        state.lock.unlock()
        defaults.set(newValue.rawValue, forKey: storageKey)
    }

    /// 在当前任务作用域内隔离切换生效语言（仅供单测与视觉 QA 渲染使用，绝不影响并行测试套件）。
    static func withLanguage<T>(_ language: ResolvedAppLanguage, perform body: () throws -> T) rethrows -> T {
        try $taskOverride.withValue(language, operation: body)
    }

    @MainActor
    static func withMainActorLanguage<T: Sendable>(_ language: ResolvedAppLanguage, perform body: @MainActor () throws -> T) rethrows -> T {
        try $taskOverride.withValue(language) {
            try MainActor.assumeIsolated {
                try body()
            }
        }
    }

    /// 返回当前已加载的完整英文词表（供完整性单测核验）。
    static var loadedEnglishTable: [String: String] {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.englishTable
    }

    static func string(_ key: String) -> String {
        guard resolved == .en else { return key }
        state.lock.lock()
        let translated = state.englishTable[key]
        state.lock.unlock()
        return translated ?? key
    }

    static func format(_ key: String, _ arguments: [CVarArg]) -> String {
        let template = string(key)
        return String(format: template, locale: locale, arguments: arguments)
    }

    private static func loadEnglishTable() -> [String: String] {
        let candidateURLs: [URL] = [
            Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: "en.lproj"),
            Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: "Resources/en.lproj"),
            Bundle.module.url(forResource: "Localizable", withExtension: "strings", subdirectory: "en.lproj"),
            Bundle.module.url(forResource: "Localizable", withExtension: "strings", subdirectory: "Resources/en.lproj"),
            Bundle.module.url(forResource: "Localizable", withExtension: "strings"),
        ].compactMap { $0 }

        for url in candidateURLs {
            if let dict = NSDictionary(contentsOf: url) as? [String: String], !dict.isEmpty {
                return dict
            }
        }
        return [:]
    }
}

/// 简洁静态文案本地化入口（中文即键，英文查表）。
@inline(__always)
func L(_ key: String) -> String {
    L10n.string(key)
}

/// 带格式化参数的文案本地化入口（支持 `%@` / `%d` / `%.1f` 及位置占位符 `%1$@`）。
@inline(__always)
func Lf(_ key: String, _ arguments: CVarArg...) -> String {
    L10n.format(key, arguments)
}

/// 可观察的界面语言设置控制器（主线程驱动 SwiftUI 视图与 AppKit 菜单即时切换，无需重启应用）。
@MainActor
@Observable
final class AppLanguagePreferences {
    static let shared = AppLanguagePreferences()

    @ObservationIgnored private let defaults: UserDefaults

    var selection: AppLanguage {
        didSet {
            guard selection != oldValue else { return }
            if defaults === UserDefaults.standard {
                L10n.setSelection(selection, defaults: defaults)
            } else {
                defaults.set(selection.rawValue, forKey: L10n.storageKey)
            }
            resolved = L10n.resolve(selection)
            revision &+= 1
            if defaults === UserDefaults.standard {
                NotificationCenter.default.post(name: .appLanguageDidChange, object: selection)
            }
        }
    }

    private(set) var resolved: ResolvedAppLanguage
    private(set) var revision: Int = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let raw = defaults.string(forKey: L10n.storageKey)
        let loaded = raw.flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.selection = loaded
        if defaults === UserDefaults.standard {
            L10n.setSelection(loaded, defaults: defaults)
        }
        self.resolved = L10n.resolve(loaded)
    }

    var effectiveLocale: Locale { resolved.locale }
}

import Foundation
import Observation
import TelemetryCore

/// 休眠控制三选一互斥意图模式（Option B 极简手动架构）。
/// - `.preventIdle` / `.keepDisplayOn`：零特权内核 `IOPMAssertion`，所有 macOS 14+ 设备均支持；
/// - `.keepAwakeClosedLid`：MacBook 专属，经特权 Helper 管理 `SleepDisabled` 租约与合盖屏幕行为。
enum SleepControlMode: String, CaseIterable, Identifiable, Sendable {
    case preventIdle = "preventIdle"
    case keepDisplayOn = "keepDisplayOn"
    case keepAwakeClosedLid = "keepAwakeClosedLid"

    var id: Self { self }

    var title: String {
        switch self {
        case .preventIdle: "防闲置休眠"
        case .keepDisplayOn: "保持屏幕常亮"
        case .keepAwakeClosedLid: "合盖继续运行"
        }
    }

    var shortLabel: String {
        switch self {
        case .preventIdle: "防闲置"
        case .keepDisplayOn: "屏幕常亮"
        case .keepAwakeClosedLid: "合盖运行"
        }
    }

    var symbolName: String {
        switch self {
        case .preventIdle: "cup.and.saucer.fill"
        case .keepDisplayOn: "sun.max.fill"
        case .keepAwakeClosedLid: "laptopcomputer"
        }
    }

    /// 供 IOKit `IOPMAssertionCreateWithDescription` 使用的纯 ASCII 名称，确保 `pmset -g assertions` 正常展示。
    var assertionName: String {
        switch self {
        case .preventIdle: "Prevent Idle Sleep"
        case .keepDisplayOn: "Keep Display On"
        case .keepAwakeClosedLid: "Closed-Lid Mode"
        }
    }

    /// 是否需要特权后台辅助服务（Helper）接管系统级 `SleepDisabled` 租约。
    var requiresClosedLidHelper: Bool {
        self == .keepAwakeClosedLid
    }

    var detail: String {
        switch self {
        case .preventIdle:
            "开盖防闲置休眠，屏幕可自动息屏；无外接屏合盖仍会休眠。"
        case .keepDisplayOn:
            "开盖保持系统与屏幕常亮；无外接屏合盖仍会休眠。"
        case .keepAwakeClosedLid:
            "MacBook 专属；无论插电/离电、有无外接屏，合盖后系统继续运行不休眠（开盖期间同时防闲置休眠）。"
        }
    }

    var quickWakeMode: QuickWakeMode? {
        QuickWakeMode(mode: self)
    }

    static func availableModes(for capability: HardwareWakeCapability) -> [SleepControlMode] {
        capability.supportsClosedLid ? Self.allCases : [.preventIdle, .keepDisplayOn]
    }
}

/// 1-Click 顶部开关与右键菜单快速开启专用的零特权唤醒模式子集。
/// 绝不包含特权「合盖继续运行」，避免一键开关误触发管理员授权或意外合盖散热风险。
enum QuickWakeMode: String, CaseIterable, Identifiable, Sendable {
    case preventIdle = "preventIdle"
    case keepDisplayOn = "keepDisplayOn"

    var id: Self { self }

    var sleepControlMode: SleepControlMode {
        switch self {
        case .preventIdle: .preventIdle
        case .keepDisplayOn: .keepDisplayOn
        }
    }

    var title: String { sleepControlMode.title }
    var shortLabel: String { sleepControlMode.shortLabel }
    var symbolName: String { sleepControlMode.symbolName }
    var detail: String { sleepControlMode.detail }

    init?(mode: SleepControlMode) {
        switch mode {
        case .preventIdle: self = .preventIdle
        case .keepDisplayOn: self = .keepDisplayOn
        case .keepAwakeClosedLid: return nil
        }
    }
}

/// 统一会话预设时长（0 表示持续开启）。
enum WakeDuration: Int, CaseIterable, Identifiable, Sendable {
    case halfHour = 1800
    case oneHour = 3600
    case twoHours = 7200
    case fourHours = 14400
    case indefinite = 0

    var id: Self { self }

    var label: String {
        switch self {
        case .halfHour: "30 分钟"
        case .oneHour: "1 小时"
        case .twoHours: "2 小时"
        case .fourHours: "4 小时"
        case .indefinite: "持续开启"
        }
    }

    var shortLabel: String {
        switch self {
        case .halfHour: "30分"
        case .oneHour: "1小时"
        case .twoHours: "2小时"
        case .fourHours: "4小时"
        case .indefinite: "常开"
        }
    }
}

/// 统一的休眠控制供电适用范围（对全部 3 种模式统一生效）。
enum SleepControlPowerScope: String, CaseIterable, Identifiable, Sendable {
    case batteryAndAC = "batteryAndAC"
    case acOnly = "acOnly"

    var id: Self { self }

    var title: String {
        switch self {
        case .batteryAndAC: "插电与离电"
        case .acOnly: "仅外接电源"
        }
    }

    var shortLabel: String {
        switch self {
        case .batteryAndAC: "不限电源"
        case .acOnly: "仅插电"
        }
    }

    var detail: String {
        switch self {
        case .batteryAndAC: "插电或电池供电时均可使用，离电低电量时仍受自动保护。"
        case .acOnly: "仅连接外接电源时允许运行，拔电后立即恢复系统默认休眠。"
        }
    }
}

/// 休眠控制持久化偏好容器（UserDefaults 统一 `BatteryArchive...` 命名空间）。
/// Popover 每次关闭都会销毁视图树，因此选态全部托管在此处，重新打开时完整保留。
@MainActor
@Observable
final class SleepControlPreferences {
    enum Key {
        static let defaultQuickMode = "BatteryArchiveSleepControlQuickMode"
        static let defaultDuration = "BatteryArchiveWakeDefaultDuration"
        static let closedLidSleepExternalDisplay = "BatteryArchiveClosedLidSleepExternalDisplay"
        static let powerScope = "BatteryArchiveSleepControlPowerScope"
        static let lowBatteryThreshold = "BatteryArchiveSleepControlLowBatteryThreshold"
        static let closedLidActiveSessionFlag = "BatteryArchiveClosedLidActiveSessionFlag"

        // 旧版迁移回退键（仅在新键缺失时只读迁移，不再写入）
        static let legacyDefaultMode = "BatteryArchiveWakeDefaultMode"
        static let legacyClosedLidDisplay = "BatteryArchiveWakeClosedLidDisplay"
        static let legacyWakeLowBatteryThreshold = "BatteryArchiveWakeLowBatteryThreshold"
        static let legacyClosedLidLowBatteryThreshold = "BatteryArchiveClosedLidLowBatteryThreshold"
        static let legacyWakeACOnly = "BatteryArchiveWakeACOnly"
        static let legacyClosedLidACOnly = "BatteryArchiveClosedLidACOnly"
    }

    /// 统一低电量硬保护阈值选项（不可低于 15%，保护电池免受过放）。
    static let lowBatteryOptions: [Int] = [15, 20, 25, 30]

    @ObservationIgnored private let defaults: UserDefaults

    /// 一键开关与右键菜单快速开启时使用的默认零特权唤醒模式（初装默认：防闲置休眠）。
    var defaultQuickMode: QuickWakeMode {
        didSet { defaults.set(defaultQuickMode.rawValue, forKey: Key.defaultQuickMode) }
    }

    /// 默认预设时长（初装默认：持续开启 / 常开）。
    var defaultDuration: WakeDuration {
        didSet { defaults.set(defaultDuration.rawValue, forKey: Key.defaultDuration) }
    }

    /// 合盖继续运行期间连着外接显示器时，是否在合盖瞬间自动息屏外接显示器（默认关闭：保持外接屏常亮）。
    var closedLidSleepExternalDisplay: Bool {
        didSet { defaults.set(closedLidSleepExternalDisplay, forKey: Key.closedLidSleepExternalDisplay) }
    }

    /// 统一供电适用范围（默认：插电与离电，对全部 3 种模式生效）。
    var powerScope: SleepControlPowerScope {
        didSet { defaults.set(powerScope.rawValue, forKey: Key.powerScope) }
    }

    /// 统一离电低电量自动停止阈值（默认 20%；强制钳制在 15...30%，不可关闭）。
    var lowBatteryThreshold: Int {
        didSet {
            let normalized = SleepOverridePolicy.clampedLowBatteryPercent(lowBatteryThreshold)
            if normalized != lowBatteryThreshold {
                lowBatteryThreshold = normalized
                return
            }
            defaults.set(normalized, forKey: Key.lowBatteryThreshold)
        }
    }

    /// 异常退出/重启恢复提示标记：合盖继续运行生效期间置 true，正常停止后清 false。
    var hadActiveClosedLidSession: Bool {
        didSet { defaults.set(hadActiveClosedLidSession, forKey: Key.closedLidActiveSessionFlag) }
    }

    var isACOnly: Bool { powerScope == .acOnly }

    var currentClosedLidPolicy: SleepOverridePolicy {
        SleepOverridePolicy(
            acOnly: powerScope == .acOnly,
            lowBatteryPercent: lowBatteryThreshold
        )
    }

    func makeQuickSessionConfig(duration: WakeDuration? = nil) -> SleepControlSessionConfig {
        SleepControlSessionConfig(
            mode: defaultQuickMode.sleepControlMode,
            closedLidSleepExternalDisplay: closedLidSleepExternalDisplay,
            duration: duration ?? defaultDuration
        )
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let rawQuick = defaults.string(forKey: Key.defaultQuickMode),
           let parsed = QuickWakeMode(rawValue: rawQuick) {
            self.defaultQuickMode = parsed
        } else if defaults.string(forKey: Key.legacyDefaultMode) == "display" {
            self.defaultQuickMode = .keepDisplayOn
        } else {
            self.defaultQuickMode = .preventIdle
        }

        if defaults.object(forKey: Key.defaultDuration) != nil,
           let parsed = WakeDuration(rawValue: defaults.integer(forKey: Key.defaultDuration)) {
            self.defaultDuration = parsed
        } else {
            self.defaultDuration = .indefinite
        }

        if defaults.object(forKey: Key.closedLidSleepExternalDisplay) != nil {
            self.closedLidSleepExternalDisplay = defaults.bool(forKey: Key.closedLidSleepExternalDisplay)
        } else {
            self.closedLidSleepExternalDisplay =
                defaults.string(forKey: Key.legacyClosedLidDisplay) == "sleepDisplays"
        }

        if let rawScope = defaults.string(forKey: Key.powerScope),
           let parsed = SleepControlPowerScope(rawValue: rawScope) {
            self.powerScope = parsed
        } else if defaults.bool(forKey: Key.legacyWakeACOnly) || defaults.bool(forKey: Key.legacyClosedLidACOnly) {
            self.powerScope = .acOnly
        } else {
            self.powerScope = .batteryAndAC
        }

        if defaults.object(forKey: Key.lowBatteryThreshold) != nil {
            self.lowBatteryThreshold = SleepOverridePolicy.clampedLowBatteryPercent(
                defaults.integer(forKey: Key.lowBatteryThreshold)
            )
        } else if defaults.object(forKey: Key.legacyClosedLidLowBatteryThreshold) != nil {
            self.lowBatteryThreshold = SleepOverridePolicy.clampedLowBatteryPercent(
                defaults.integer(forKey: Key.legacyClosedLidLowBatteryThreshold)
            )
        } else if defaults.object(forKey: Key.legacyWakeLowBatteryThreshold) != nil {
            let legacyWake = defaults.integer(forKey: Key.legacyWakeLowBatteryThreshold)
            self.lowBatteryThreshold = legacyWake > 0
                ? SleepOverridePolicy.clampedLowBatteryPercent(legacyWake)
                : SleepOverridePolicy.defaultLowBatteryPercent
        } else {
            self.lowBatteryThreshold = SleepOverridePolicy.defaultLowBatteryPercent
        }

        self.hadActiveClosedLidSession = defaults.bool(forKey: Key.closedLidActiveSessionFlag)
    }
}

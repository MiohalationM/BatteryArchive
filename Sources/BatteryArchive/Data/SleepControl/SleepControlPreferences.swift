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
        case .preventIdle: L("保持唤醒")
        case .keepDisplayOn: L("屏幕常亮")
        case .keepAwakeClosedLid: L("合盖不休眠")
        }
    }

    var shortLabel: String {
        switch self {
        case .preventIdle: L("保持唤醒")
        case .keepDisplayOn: L("屏幕常亮")
        case .keepAwakeClosedLid: L("合盖不休眠")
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
            L("开盖防止休眠，屏幕可自动息屏")
        case .keepDisplayOn:
            L("开盖防止休眠，屏幕保持常亮")
        case .keepAwakeClosedLid:
            L("插电或离电合盖均不休眠，屏幕按当前策略息屏或常亮")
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
    var screenLabel: String {
        switch self {
        case .preventIdle: L("允许息屏")
        case .keepDisplayOn: L("保持常亮")
        }
    }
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

/// 统一会话预设时长（0 表示持续开启；rawValue 为秒数，兼容既有 UserDefaults 键 `BatteryArchiveWakeDefaultDuration`）。
enum WakeDuration: Int, CaseIterable, Identifiable, Sendable {
    case indefinite = 0
    case fifteenMinutes = 900
    case halfHour = 1800
    case oneHour = 3600
    case twoHours = 7200
    case fourHours = 14400
    case eightHours = 28800

    /// Popover 3×2 网格中的 5 个固定快捷预设芯片（第 6 格为「自定义…」/ 当前自定义或到点目标）。
    static let popoverPresets: [WakeDuration] = [.indefinite, .halfHour, .oneHour, .twoHours, .fourHours]

    var id: Self { self }

    var label: String {
        switch self {
        case .indefinite: L("持续开启")
        case .fifteenMinutes: L("15 分钟")
        case .halfHour: L("30 分钟")
        case .oneHour: L("1 小时")
        case .twoHours: L("2 小时")
        case .fourHours: L("4 小时")
        case .eightHours: L("8 小时")
        }
    }

    var shortLabel: String {
        switch self {
        case .indefinite: L("常开")
        case .fifteenMinutes: L("15分")
        case .halfHour: L("30分")
        case .oneHour: L("1小时")
        case .twoHours: L("2小时")
        case .fourHours: L("4小时")
        case .eightHours: L("8小时")
        }
    }
}

/// 休眠控制会话定时调度方案（双锚点时钟模型）：
/// - `.indefinite`：持续开启，无到期时间；
/// - `.duration(seconds:preset:)`：单调时钟（`systemUptime`）锚点，不受系统改时/NTP 校时影响；
///   仅刚选中预设时 `preset` 非空，延长或自定义时长后 `preset` 为 `nil`；
/// - `.until(targetDate:)`：墙钟（`Date`）目标时刻锚点，系统时钟或时区变更时自动重同步。
enum WakeTimerSchedule: Equatable, Sendable {
    case indefinite
    case duration(seconds: Int, preset: WakeDuration?)
    case until(targetDate: Date)

    static func from(_ duration: WakeDuration) -> WakeTimerSchedule {
        if duration == .indefinite {
            return .indefinite
        }
        return .duration(seconds: duration.rawValue, preset: duration)
    }

    var isTimed: Bool {
        switch self {
        case .indefinite: false
        case .duration, .until: true
        }
    }

    var activePreset: WakeDuration? {
        switch self {
        case .indefinite:
            return .indefinite
        case .duration(_, let preset):
            return preset
        case .until:
            return nil
        }
    }

    var targetDate: Date? {
        switch self {
        case .until(let date): date
        case .indefinite, .duration: nil
        }
    }

    /// 是否为自定义时长、非 Popover 固定 5 预设时长（如 15 分 / 8 小时 / 延长后）或墙钟到点目标。
    var isCustomOrClockTarget: Bool {
        switch self {
        case .indefinite:
            return false
        case .duration(_, let preset):
            guard let preset else { return true }
            return !WakeDuration.popoverPresets.contains(preset)
        case .until:
            return true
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
        case .batteryAndAC: L("插电与离电")
        case .acOnly: L("仅外接电源")
        }
    }

    var shortLabel: String {
        switch self {
        case .batteryAndAC: L("不限电源")
        case .acOnly: L("仅插电")
        }
    }

    var detail: String {
        switch self {
        case .batteryAndAC: L("插电或电池供电时均可使用，离电低电量时仍受自动保护。")
        case .acOnly: L("仅连接外接电源时允许运行，拔电后立即恢复系统默认休眠。")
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

    /// 合盖不休眠期间是否在合盖瞬间自动息屏（覆盖内置屏与外接显示器；默认随「允许息屏」开启）。
    var closedLidSleepExternalDisplay: Bool {
        didSet { defaults.set(closedLidSleepExternalDisplay, forKey: Key.closedLidSleepExternalDisplay) }
    }

    /// 统一的屏幕策略便捷读写：同步驱动开盖模式与合盖息屏/亮屏行为。
    var keepDisplayOn: Bool {
        get { defaultQuickMode == .keepDisplayOn }
        set {
            defaultQuickMode = newValue ? .keepDisplayOn : .preventIdle
            closedLidSleepExternalDisplay = !newValue
        }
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
        makeQuickSessionConfig(schedule: .from(duration ?? defaultDuration))
    }

    func makeQuickSessionConfig(schedule: WakeTimerSchedule) -> SleepControlSessionConfig {
        SleepControlSessionConfig(
            mode: defaultQuickMode.sleepControlMode,
            closedLidSleepExternalDisplay: closedLidSleepExternalDisplay,
            schedule: schedule
        )
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let resolvedQuickMode: QuickWakeMode
        if let rawQuick = defaults.string(forKey: Key.defaultQuickMode),
           let parsed = QuickWakeMode(rawValue: rawQuick) {
            resolvedQuickMode = parsed
        } else if defaults.string(forKey: Key.legacyDefaultMode) == "display" {
            resolvedQuickMode = .keepDisplayOn
        } else {
            resolvedQuickMode = .preventIdle
        }
        self.defaultQuickMode = resolvedQuickMode

        if defaults.object(forKey: Key.defaultDuration) != nil,
           let parsed = WakeDuration(rawValue: defaults.integer(forKey: Key.defaultDuration)) {
            self.defaultDuration = parsed
        } else {
            self.defaultDuration = .indefinite
        }

        if defaults.object(forKey: Key.closedLidSleepExternalDisplay) != nil {
            self.closedLidSleepExternalDisplay = defaults.bool(forKey: Key.closedLidSleepExternalDisplay)
        } else if let legacyDisplay = defaults.string(forKey: Key.legacyClosedLidDisplay) {
            self.closedLidSleepExternalDisplay = (legacyDisplay == "sleepDisplays")
        } else {
            // 新安装默认与屏幕策略一致：允许息屏时合盖立即息屏，避免内置屏在合盖状态下继续亮屏发热耗电
            self.closedLidSleepExternalDisplay = (resolvedQuickMode == .preventIdle)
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

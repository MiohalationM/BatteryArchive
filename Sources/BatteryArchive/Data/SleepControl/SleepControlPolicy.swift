import Foundation
import TelemetryCore

/// 休眠控制会话配置（三选一互斥模式 + 合盖外接屏息屏选项 + 双锚点定时调度）。
struct SleepControlSessionConfig: Equatable, Sendable {
    var mode: SleepControlMode
    var closedLidSleepExternalDisplay: Bool
    var schedule: WakeTimerSchedule

    var duration: WakeDuration {
        get { schedule.activePreset ?? .indefinite }
        set { schedule = .from(newValue) }
    }

    init(
        mode: SleepControlMode,
        closedLidSleepExternalDisplay: Bool = false,
        schedule: WakeTimerSchedule
    ) {
        self.mode = mode
        self.closedLidSleepExternalDisplay = closedLidSleepExternalDisplay
        self.schedule = schedule
    }

    init(
        mode: SleepControlMode,
        closedLidSleepExternalDisplay: Bool = false,
        duration: WakeDuration = .indefinite
    ) {
        self.mode = mode
        self.closedLidSleepExternalDisplay = closedLidSleepExternalDisplay
        self.schedule = .from(duration)
    }
}

/// 供纯逻辑策略层消费的供电与热压力摘要（与 PowerSampler 解耦，便于无硬件单测）。
struct PowerTelemetryInput: Equatable, Sendable {
    let sourceKnown: Bool
    let batteryPercent: Int
    let externalConnected: Bool
    let isCharging: Bool
    let thermal: SleepProtectionSnapshot.ThermalLevel

    var isExplicitlyOnBattery: Bool {
        sourceKnown && !externalConnected && !isCharging
    }
}

/// 休眠控制结束/拒绝原因（统一驱动 UI 状态文案与可选系统通知）。
enum WakeTerminationReason: Equatable, Sendable {
    case manual
    case expired
    case lowBattery(threshold: Int, closedLid: Bool)
    case acDisconnected(closedLid: Bool)
    case thermalProtection
    case systemSleep
    case occupied
    case unknownPower
    case externalRestore
    case sessionLost
    case disconnected
    case helperInstallFailed
    case helperBusy
    case helperNeedsUpdate
    case helperUnavailable(String)
    case unsupportedHardware(String)
    case assertionFailed
    case restoreUnconfirmed

    var uiMessage: String {
        switch self {
        case .manual:
            return ""
        case .expired:
            return L("休眠控制已到期，已恢复系统默认休眠")
        case .lowBattery(let threshold, let closedLid):
            return closedLid
                ? Lf("电量降至 %d%% 以下，已恢复合盖休眠", threshold)
                : Lf("电量降至 %d%% 以下，已自动停止保持唤醒", threshold)
        case .acDisconnected(let closedLid):
            return closedLid
                ? L("已拔掉外接电源，合盖继续运行已自动停止")
                : L("已拔掉外接电源，保持唤醒已自动停止")
        case .thermalProtection:
            return L("系统温度过高，已自动恢复合盖休眠以保护硬件")
        case .systemSleep:
            return L("系统进入睡眠，保持唤醒已自动结束")
        case .occupied:
            return L("系统休眠已被其他程序禁用，无法接管")
        case .unknownPower:
            return L("无法确认供电状态，合盖继续运行已安全停止")
        case .externalRestore:
            return L("系统休眠设置已恢复，合盖继续运行已停止")
        case .sessionLost:
            return L("后台服务会话已中断，合盖继续运行已停止")
        case .disconnected:
            return L("与后台辅助服务连接中断，已恢复默认休眠")
        case .helperInstallFailed:
            return L("后台辅助服务安装失败或管理员授权已取消")
        case .helperBusy:
            return L("后台辅助服务正在处理其他操作，请稍后重试")
        case .helperNeedsUpdate:
            return L("后台辅助服务版本不匹配，请重新开启以更新")
        case .helperUnavailable(let detail):
            return detail.isEmpty ? L("无法连接后台辅助服务") : detail
        case .unsupportedHardware(let detail):
            return detail
        case .assertionFailed:
            return L("macOS 未能创建保持唤醒断言")
        case .restoreUnconfirmed:
            return L("无法确认休眠已恢复，后台辅助服务将自动重试")
        }
    }

    /// 需要通过系统通知告知用户的保护性中断事件（仅在用户已授权系统通知时投递）。
    var notificationPayload: (title: String, body: String, identifier: String)? {
        switch self {
        case .lowBattery(let threshold, let closedLid):
            return (
                title: closedLid ? L("合盖继续运行已自动停止") : L("保持唤醒已自动停止"),
                body: closedLid
                    ? Lf("电量已降至 %d%% 保护阈值，系统合盖休眠已恢复。", threshold)
                    : Lf("电量已降至 %d%% 保护阈值，已恢复系统默认休眠。", threshold),
                identifier: "sleep-control-low-battery"
            )
        case .acDisconnected(let closedLid):
            return (
                title: closedLid ? L("合盖继续运行已自动停止") : L("保持唤醒已自动停止"),
                body: L("检测到已断开外接电源，按当前电源策略已恢复系统默认休眠。"),
                identifier: "sleep-control-ac-disconnected"
            )
        case .thermalProtection:
            return (
                title: L("温度过高 · 合盖继续运行已停止"),
                body: L("系统进入高热压力状态，已自动恢复合盖休眠以保护硬件。"),
                identifier: "sleep-control-thermal"
            )
        case .unknownPower:
            return (
                title: L("合盖继续运行已安全停止"),
                body: L("持续无法读取有效供电状态，已自动恢复系统默认休眠。"),
                identifier: "sleep-control-unknown-power"
            )
        case .disconnected:
            return (
                title: L("合盖继续运行已中断"),
                body: L("与后台辅助服务的连接意外断开，系统合盖休眠已自动恢复。"),
                identifier: "sleep-control-disconnected"
            )
        case .restoreUnconfirmed:
            return (
                title: L("合盖休眠恢复未确认"),
                body: L("暂时无法确认系统休眠是否已恢复，后台辅助服务将持续尝试自动恢复。"),
                identifier: "sleep-control-restore-unconfirmed"
            )
        default:
            return nil
        }
    }
}

/// 休眠控制纯逻辑规则引擎（100% 脱离硬件/XPC 可单测）。
enum SleepControlPolicy {
    /// 产品层定时合法区间：1 分钟至 24 小时（严格落在 Helper `60...604_800` 安全区间内）。
    static let validTimerSecondsRange: ClosedRange<Int> = 60...86_400

    static func clampedTimerSeconds(_ seconds: Int) -> Int {
        min(validTimerSecondsRange.upperBound, max(validTimerSecondsRange.lowerBound, seconds))
    }

    /// 解析下一个未来的 `hour:minute` 墙钟目标时刻（至少晚于 `now` 60 秒，严格不超过 24 小时）：
    /// - 当日目标尚未到达且距 `now` ≥ 60 秒 -> 返回当日目标时刻；
    /// - 当日目标已过或距 `now` < 60 秒 -> 自动顺延至次日；
    /// - 经由 `Calendar.nextDate` 保证夏令时（DST）切换日安全，最终钳制在 `[now + 60s, now + 24h]`。
    static func resolveNextClockTarget(
        hour: Int,
        minute: Int,
        now: Date,
        calendar: Calendar = .current
    ) -> Date {
        let clampedHour = min(23, max(0, hour))
        let clampedMinute = min(59, max(0, minute))
        let minimumTarget = now.addingTimeInterval(TimeInterval(validTimerSecondsRange.lowerBound))
        let maximumTarget = now.addingTimeInterval(TimeInterval(validTimerSecondsRange.upperBound))

        let components = DateComponents(hour: clampedHour, minute: clampedMinute, second: 0, nanosecond: 0)
        var candidate = calendar.nextDate(
            after: now,
            matching: components,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        )
        if let first = candidate, first < minimumTarget {
            candidate = calendar.nextDate(
                after: first,
                matching: components,
                matchingPolicy: .nextTime,
                repeatedTimePolicy: .first,
                direction: .forward
            )
        }
        let resolved = candidate ?? maximumTarget
        return min(maximumTarget, max(minimumTarget, resolved))
    }

    /// 统一启动前置校验（自动分流零特权模式与特权合盖模式）。
    static func validateStart(
        mode: SleepControlMode,
        capability: HardwareWakeCapability,
        power: PowerTelemetryInput,
        powerScope: SleepControlPowerScope,
        lowBatteryThreshold: Int
    ) -> WakeTerminationReason? {
        let clamped = SleepOverridePolicy.clampedLowBatteryPercent(lowBatteryThreshold)
        if mode.requiresClosedLidHelper {
            let policy = SleepOverridePolicy(
                acOnly: powerScope == .acOnly,
                lowBatteryPercent: clamped
            )
            return validateClosedLidStart(capability: capability, power: power, policy: policy)
        }
        return validateWakeStart(power: power, powerScope: powerScope, lowBatteryThreshold: clamped)
    }

    /// 启动零特权唤醒模式（`.preventIdle` / `.keepDisplayOn`）的前置保护校验。
    static func validateWakeStart(
        power: PowerTelemetryInput,
        powerScope: SleepControlPowerScope,
        lowBatteryThreshold: Int
    ) -> WakeTerminationReason? {
        evaluateWakeProtection(
            power: power,
            powerScope: powerScope,
            lowBatteryThreshold: lowBatteryThreshold
        )
    }

    /// 运行中零特权唤醒保护裁决（统一供电范围 + 硬保护低电量阈值 15%...30%）。
    static func evaluateWakeProtection(
        power: PowerTelemetryInput,
        powerScope: SleepControlPowerScope,
        lowBatteryThreshold: Int
    ) -> WakeTerminationReason? {
        guard power.sourceKnown else { return nil }
        if powerScope == .acOnly && !power.externalConnected {
            return .acDisconnected(closedLid: false)
        }
        let threshold = SleepOverridePolicy.clampedLowBatteryPercent(lowBatteryThreshold)
        if power.isExplicitlyOnBattery && power.batteryPercent <= threshold {
            return .lowBattery(threshold: threshold, closedLid: false)
        }
        return nil
    }

    /// 启动特权「合盖继续运行」的前置硬门槛校验。
    static func validateClosedLidStart(
        capability: HardwareWakeCapability,
        power: PowerTelemetryInput,
        policy: SleepOverridePolicy
    ) -> WakeTerminationReason? {
        if let reason = capability.unsupportedClosedLidReason {
            return .unsupportedHardware(reason)
        }
        guard power.sourceKnown else {
            return .unknownPower
        }
        if power.thermal >= .serious {
            return .thermalProtection
        }
        if policy.acOnly && !power.externalConnected {
            return .acDisconnected(closedLid: true)
        }
        if power.isExplicitlyOnBattery && power.batteryPercent <= policy.lowBatteryPercent {
            return .lowBattery(threshold: policy.lowBatteryPercent, closedLid: true)
        }
        return nil
    }

    /// 裁决当前应当持有的内核 `IOPMAssertion` 类型：
    /// - `.preventIdle`：`PreventUserIdleSystemSleep`；
    /// - `.keepDisplayOn`：`PreventUserIdleDisplaySleep`；
    /// - `.keepAwakeClosedLid`：
    ///   - `closedLidSleepExternalDisplay == true`（允许息屏 / 合盖立即息屏）：始终持有 `PreventUserIdleSystemSleep`，
    ///     配合合盖上升沿 `pmset displaysleepnow` 熄灭内置屏与外接屏；
    ///   - `closedLidSleepExternalDisplay == false`（保持常亮 / 合盖亮屏）：持有 `PreventUserIdleDisplaySleep`，
    ///     无论是否连接外接显示器，合盖与开盖均保持屏幕常亮。
    static func effectiveAssertionKind(
        mode: SleepControlMode,
        closedLidSleepExternalDisplay: Bool,
        snapshot: ClosedLidDisplaySnapshot?
    ) -> WakeAssertionKind {
        switch mode {
        case .preventIdle:
            return .preventUserIdleSystemSleep
        case .keepDisplayOn:
            return .preventUserIdleDisplaySleep
        case .keepAwakeClosedLid:
            return closedLidSleepExternalDisplay
                ? .preventUserIdleSystemSleep
                : .preventUserIdleDisplaySleep
        }
    }

    /// 根据当前设备类型、供电状态、外接屏连接情况及所选模式，生成准确的一句话中文环境说明（覆盖全部 8 种 macOS 组合与台式机型）。
    static func scenarioHint(
        mode: SleepControlMode,
        isRunning: Bool,
        capability: HardwareWakeCapability,
        power: PowerTelemetryInput,
        externalDisplayConnected: Bool,
        closedLidSleepExternalDisplay: Bool
    ) -> String {
        if !capability.supportsClosedLid {
            switch mode {
            case .preventIdle:
                return isRunning
                    ? L("系统保持运行，闲置期间屏幕可按系统设置自动息屏。")
                    : L("阻止闲置休眠，屏幕可按系统设置自动息屏。")
            case .keepDisplayOn:
                return isRunning
                    ? L("系统与屏幕均保持常亮，不会因闲置自动息屏。")
                    : L("闲置期间同时保持系统运行与屏幕常亮。")
            case .keepAwakeClosedLid:
                return capability.unsupportedClosedLidReason ?? L("当前机型不支持合盖继续运行。")
            }
        }

        let onAC = power.sourceKnown && power.externalConnected
        let onBattery = power.sourceKnown && !power.externalConnected

        switch mode {
        case .preventIdle:
            if externalDisplayConnected {
                if onAC {
                    return isRunning
                        ? L("已插电连外接屏：系统防休眠且可息屏，合盖进入系统原生合盖模式。")
                        : L("已插电连外接屏：开盖防休眠可息屏，合盖将进入系统原生合盖模式。")
                } else if onBattery {
                    return isRunning
                        ? L("离电连外接屏：开盖防休眠可息屏；离电合盖仍会休眠，需用「合盖运行」。")
                        : L("离电连外接屏：开盖防闲置休眠；离电合盖仍会休眠，需选「合盖运行」。")
                } else {
                    return L("开盖防闲置休眠，屏幕可自动息屏；仅插电连外接屏时合盖可继续运行。")
                }
            } else {
                if onBattery {
                    return isRunning
                        ? L("离电开盖防闲置休眠，屏幕可自动息屏；未连外接屏，合盖仍会休眠。")
                        : L("离电开盖防闲置休眠，屏幕可自动息屏；无外接屏合盖仍会休眠。")
                } else {
                    return isRunning
                        ? L("开盖防闲置休眠，屏幕可自动息屏；未连外接屏，合盖仍会休眠。")
                        : L("开盖防闲置休眠，屏幕可自动息屏；无外接屏合盖仍会休眠。")
                }
            }

        case .keepDisplayOn:
            if externalDisplayConnected {
                if onAC {
                    return isRunning
                        ? L("已插电连外接屏：屏幕保持常亮，合盖进入原生合盖模式且外接屏常亮。")
                        : L("已插电连外接屏：开盖全屏常亮，合盖进入原生合盖模式且外接屏常亮。")
                } else if onBattery {
                    return isRunning
                        ? L("离电连外接屏：开盖屏幕常亮；离电合盖仍会休眠，需用「合盖运行」。")
                        : L("离电连外接屏：开盖保持屏幕常亮；离电合盖仍会休眠，需选「合盖运行」。")
                } else {
                    return L("开盖保持系统与屏幕常亮；仅插电连外接屏时合盖可保持外接屏常亮。")
                }
            } else {
                if onBattery {
                    return isRunning
                        ? L("离电开盖保持系统与屏幕常亮；未连外接屏，合盖仍会休眠。")
                        : L("离电开盖保持系统与屏幕常亮；无外接屏合盖仍会休眠。")
                } else {
                    return isRunning
                        ? L("开盖保持系统与屏幕常亮；未连外接屏，合盖仍会休眠。")
                        : L("开盖保持系统与屏幕常亮；无外接屏合盖仍会休眠。")
                }
            }

        case .keepAwakeClosedLid:
            if closedLidSleepExternalDisplay {
                return L("合盖立即息屏，后台继续运行")
            } else {
                return L("合盖保持亮屏，不进入休眠")
            }
        }
    }

    /// 生成始终与实际偏好完全一致的统一保护策略摘要。
    static func protectionSummary(
        powerScope: SleepControlPowerScope,
        lowBatteryThreshold: Int,
        includesThermal: Bool
    ) -> String {
        let threshold = SleepOverridePolicy.clampedLowBatteryPercent(lowBatteryThreshold)
        switch powerScope {
        case .acOnly:
            return includesThermal
                ? L("仅外接电源 · 拔电或过热自动恢复")
                : L("仅外接电源 · 拔电自动恢复")
        case .batteryAndAC:
            return includesThermal
                ? Lf("插电/离电可用 · ≤%d%% 或过热自动恢复", threshold)
                : Lf("插电/离电可用 · ≤%d%% 自动恢复", threshold)
        }
    }

    /// 将 Helper 返回状态码映射为领域终止原因。
    static func terminationReason(
        from status: SleepOverrideStatus,
        lowBatteryThreshold: Int,
        expired: Bool = false
    ) -> WakeTerminationReason {
        switch status {
        case .stopped:
            return expired ? .expired : .manual
        case .expired:
            return .expired
        case .occupied:
            return .occupied
        case .lowBattery:
            return .lowBattery(threshold: lowBatteryThreshold, closedLid: true)
        case .acDisconnected:
            return .acDisconnected(closedLid: true)
        case .hot:
            return .thermalProtection
        case .unknownPower:
            return .unknownPower
        case .interrupted:
            return .externalRestore
        case .sessionLost:
            return .sessionLost
        case .disconnected:
            return .disconnected
        case .restoreFailed:
            return .restoreUnconfirmed
        case .active, .failed, .unavailable:
            return .helperUnavailable(L("无法启用合盖继续运行，请稍后重试"))
        }
    }

    /// 格式化剩余时间文案（详版，供设置页、菜单、Tooltip 与预览使用）：
    /// - `< 60s` 返回 `"不足 1 分钟"`；
    /// - 其余精确到分钟/小时（与 UI 分钟刷新节奏一致）。
    static func formattedRemainingDuration(remainingSeconds: TimeInterval) -> String {
        if remainingSeconds < 60 {
            return L("不足 1 分钟")
        }
        let clamped = max(1, Int(ceil(remainingSeconds / 60.0)))
        if clamped.isMultiple(of: 60) {
            return Lf("%d 小时", clamped / 60)
        } else if clamped > 60 {
            return Lf("%d 小时 %d 分钟", clamped / 60, clamped % 60)
        } else {
            return Lf("%d 分钟", clamped)
        }
    }

    /// 格式化极简剩余时间文案（适配 312pt Popover 顶栏 ~160pt 宽度，零截断）：
    /// 如 `"不足 1 分钟"`、`"42 分钟"`、`"1小时15分"`、`"8 小时"`。
    static func formattedCompactRemaining(remainingSeconds: TimeInterval) -> String {
        if remainingSeconds < 60 {
            return L("不足 1 分钟")
        }
        let clamped = max(1, Int(ceil(remainingSeconds / 60.0)))
        if clamped.isMultiple(of: 60) {
            return Lf("%d 小时", clamped / 60)
        } else if clamped > 60 {
            return Lf("%d小时%d分", clamped / 60, clamped % 60)
        } else {
            return Lf("%d 分钟", clamped)
        }
    }

    /// 格式化预计结束的墙钟时刻（24 小时制 `HH:mm`，零 `DateFormatter` 分配）：
    /// - 同日 -> `"HH:mm"`；
    /// - 次日 -> `compact == true` 返回 `"明 HH:mm"`，`compact == false` 返回 `"明天 HH:mm"`。
    static func formattedClockTime(
        _ date: Date,
        relativeTo now: Date,
        calendar: Calendar = .current,
        compact: Bool = false
    ) -> String {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let timeString = String(format: "%02d:%02d", hour, minute)
        if calendar.isDate(date, inSameDayAs: now) {
            return timeString
        }
        if date > now {
            return compact ? Lf("明 %@", timeString) : Lf("明天 %@", timeString)
        }
        return timeString
    }
}

/// 合盖息屏边沿检测器（统一覆盖 Apple Silicon 内置屏与外接显示器）：
/// - 在 Apple Silicon 上开启 `SleepDisabled = 1` 且无外接屏时，macOS 不会自动切断内置屏幕背光；
/// - 只要在机盖由「开/未知 -> 闭」边沿检测到仍有亮着的在线显示器（内置屏或外接屏），即单次触发 `pmset displaysleepnow`；
/// - 合盖期间用户主动通过外接键鼠唤醒显示器时，绝不反复强制息屏打断用户操作；
/// - 若硬件已切断全部在线显示器（`onlineDisplayCount == 0` 或 `displaysAsleep == true`），不重复调用。
struct ClosedLidDisplayEdgeTracker: Equatable, Sendable {
    private var lastObservedLidClosed: Bool?
    private var hasDispatchedForCurrentClosure = false

    mutating func reset() {
        lastObservedLidClosed = nil
        hasDispatchedForCurrentClosure = false
    }

    mutating func shouldTriggerDisplaySleep(for snapshot: ClosedLidDisplaySnapshot) -> Bool {
        guard let lidClosed = snapshot.lidClosed else { return false }
        defer { lastObservedLidClosed = lidClosed }

        if !lidClosed {
            hasDispatchedForCurrentClosure = false
            return false
        }

        // 仅当本次合盖尚未触发过，且确实存在亮着的在线显示器（内置屏或外接屏）时才请求一次息屏。
        let enteredClosedState = (lastObservedLidClosed != true)
        guard enteredClosedState || !hasDispatchedForCurrentClosure else {
            return false
        }
        guard snapshot.hasAwakeOnlineDisplay else {
            hasDispatchedForCurrentClosure = true
            return false
        }
        hasDispatchedForCurrentClosure = true
        return true
    }
}

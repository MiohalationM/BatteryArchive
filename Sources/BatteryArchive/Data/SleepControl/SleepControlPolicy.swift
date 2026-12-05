import Foundation
import TelemetryCore

/// 休眠控制会话配置（三选一互斥模式 + 合盖外接屏息屏选项 + 统一会话时长）。
struct SleepControlSessionConfig: Equatable, Sendable {
    var mode: SleepControlMode
    var closedLidSleepExternalDisplay: Bool
    var duration: WakeDuration

    init(
        mode: SleepControlMode,
        closedLidSleepExternalDisplay: Bool = false,
        duration: WakeDuration = .indefinite
    ) {
        self.mode = mode
        self.closedLidSleepExternalDisplay = closedLidSleepExternalDisplay
        self.duration = duration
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
            return "休眠控制已到期，已恢复系统默认休眠"
        case .lowBattery(let threshold, let closedLid):
            return closedLid
                ? "电量降至 \(threshold)% 以下，已恢复合盖休眠"
                : "电量降至 \(threshold)% 以下，已自动停止保持唤醒"
        case .acDisconnected(let closedLid):
            return closedLid
                ? "已拔掉外接电源，合盖继续运行已自动停止"
                : "已拔掉外接电源，保持唤醒已自动停止"
        case .thermalProtection:
            return "系统温度过高，已自动恢复合盖休眠以保护硬件"
        case .systemSleep:
            return "系统进入睡眠，保持唤醒已自动结束"
        case .occupied:
            return "系统休眠已被其他程序禁用，无法接管"
        case .unknownPower:
            return "无法确认供电状态，合盖继续运行已安全停止"
        case .externalRestore:
            return "系统休眠设置已由其他方式恢复"
        case .disconnected:
            return "与后台辅助服务连接中断，已恢复默认休眠"
        case .helperInstallFailed:
            return "后台辅助服务安装失败或管理员授权已取消"
        case .helperBusy:
            return "后台辅助服务正在处理其他操作，请稍后重试"
        case .helperNeedsUpdate:
            return "后台辅助服务版本不匹配，请重新开启以更新"
        case .helperUnavailable(let detail):
            return detail.isEmpty ? "无法连接后台辅助服务" : detail
        case .unsupportedHardware(let detail):
            return detail
        case .assertionFailed:
            return "macOS 未能创建保持唤醒断言"
        case .restoreUnconfirmed:
            return "无法确认休眠已恢复，后台辅助服务将自动重试"
        }
    }

    /// 需要通过系统通知告知用户的保护性中断事件（仅在用户已授权系统通知时投递）。
    var notificationPayload: (title: String, body: String, identifier: String)? {
        switch self {
        case .lowBattery(let threshold, let closedLid):
            return (
                title: closedLid ? "合盖继续运行已自动停止" : "保持唤醒已自动停止",
                body: closedLid
                    ? "电量已降至 \(threshold)% 保护阈值，系统合盖休眠已恢复。"
                    : "电量已降至 \(threshold)% 保护阈值，已恢复系统默认休眠。",
                identifier: "sleep-control-low-battery"
            )
        case .acDisconnected(let closedLid):
            return (
                title: closedLid ? "合盖继续运行已自动停止" : "保持唤醒已自动停止",
                body: "检测到已断开外接电源，按当前电源策略已恢复系统默认休眠。",
                identifier: "sleep-control-ac-disconnected"
            )
        case .thermalProtection:
            return (
                title: "温度过高 · 合盖继续运行已停止",
                body: "系统进入高热压力状态，已自动恢复合盖休眠以保护硬件。",
                identifier: "sleep-control-thermal"
            )
        case .unknownPower:
            return (
                title: "合盖继续运行已安全停止",
                body: "持续无法读取有效供电状态，已自动恢复系统默认休眠。",
                identifier: "sleep-control-unknown-power"
            )
        case .disconnected:
            return (
                title: "合盖继续运行已中断",
                body: "与后台辅助服务的连接意外断开，系统合盖休眠已自动恢复。",
                identifier: "sleep-control-disconnected"
            )
        case .restoreUnconfirmed:
            return (
                title: "合盖休眠恢复未确认",
                body: "暂时无法确认系统休眠是否已恢复，后台辅助服务将持续尝试自动恢复。",
                identifier: "sleep-control-restore-unconfirmed"
            )
        default:
            return nil
        }
    }
}

/// 休眠控制纯逻辑规则引擎（100% 脱离硬件/XPC 可单测）。
enum SleepControlPolicy {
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
    ///   - 无外接显示器：硬件合盖自动灭内屏，持有 `PreventUserIdleSystemSleep`；
    ///   - 有外接显示器且 `closedLidSleepExternalDisplay == false`：合盖时持有 `PreventUserIdleDisplaySleep` 保持外接屏常亮，开盖时持有 `PreventUserIdleSystemSleep`；
    ///   - 有外接显示器且 `closedLidSleepExternalDisplay == true`：始终持有 `PreventUserIdleSystemSleep`（并在合盖上升沿单次触发息屏）。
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
            if !closedLidSleepExternalDisplay,
               snapshot?.lidClosed == true,
               snapshot?.externalAvailable == true {
                return .preventUserIdleDisplaySleep
            }
            return .preventUserIdleSystemSleep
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
                    ? "系统保持运行，闲置期间屏幕可按系统设置自动息屏。"
                    : "阻止闲置休眠，屏幕可按系统设置自动息屏。"
            case .keepDisplayOn:
                return isRunning
                    ? "系统与屏幕均保持常亮，不会因闲置自动息屏。"
                    : "闲置期间同时保持系统运行与屏幕常亮。"
            case .keepAwakeClosedLid:
                return capability.unsupportedClosedLidReason ?? "当前机型不支持合盖继续运行。"
            }
        }

        let onAC = power.sourceKnown && power.externalConnected
        let onBattery = power.sourceKnown && !power.externalConnected

        switch mode {
        case .preventIdle:
            if externalDisplayConnected {
                if onAC {
                    return isRunning
                        ? "已插电连外接屏：系统防休眠且可息屏，合盖进入系统原生合盖模式。"
                        : "已插电连外接屏：开盖防休眠可息屏，合盖将进入系统原生合盖模式。"
                } else if onBattery {
                    return isRunning
                        ? "离电连外接屏：开盖防休眠可息屏；离电合盖仍会休眠，需用「合盖运行」。"
                        : "离电连外接屏：开盖防闲置休眠；离电合盖仍会休眠，需选「合盖运行」。"
                } else {
                    return "开盖防闲置休眠，屏幕可自动息屏；仅插电连外接屏时合盖可继续运行。"
                }
            } else {
                if onBattery {
                    return isRunning
                        ? "离电开盖防闲置休眠，屏幕可自动息屏；未连外接屏，合盖仍会休眠。"
                        : "离电开盖防闲置休眠，屏幕可自动息屏；无外接屏合盖仍会休眠。"
                } else {
                    return isRunning
                        ? "开盖防闲置休眠，屏幕可自动息屏；未连外接屏，合盖仍会休眠。"
                        : "开盖防闲置休眠，屏幕可自动息屏；无外接屏合盖仍会休眠。"
                }
            }

        case .keepDisplayOn:
            if externalDisplayConnected {
                if onAC {
                    return isRunning
                        ? "已插电连外接屏：屏幕保持常亮，合盖进入原生合盖模式且外接屏常亮。"
                        : "已插电连外接屏：开盖全屏常亮，合盖进入原生合盖模式且外接屏常亮。"
                } else if onBattery {
                    return isRunning
                        ? "离电连外接屏：开盖屏幕常亮；离电合盖仍会休眠，需用「合盖运行」。"
                        : "离电连外接屏：开盖保持屏幕常亮；离电合盖仍会休眠，需选「合盖运行」。"
                } else {
                    return "开盖保持系统与屏幕常亮；仅插电连外接屏时合盖可保持外接屏常亮。"
                }
            } else {
                if onBattery {
                    return isRunning
                        ? "离电开盖保持系统与屏幕常亮；未连外接屏，合盖仍会休眠。"
                        : "离电开盖保持系统与屏幕常亮；无外接屏合盖仍会休眠。"
                } else {
                    return isRunning
                        ? "开盖保持系统与屏幕常亮；未连外接屏，合盖仍会休眠。"
                        : "开盖保持系统与屏幕常亮；无外接屏合盖仍会休眠。"
                }
            }

        case .keepAwakeClosedLid:
            if externalDisplayConnected {
                if closedLidSleepExternalDisplay {
                    if onBattery {
                        return isRunning
                            ? "离电合盖自动息屏外接屏，后台持续运行；期间暂禁系统睡眠。"
                            : "离电连外接屏：合盖自动息屏外接屏并保持后台运行，按键可唤醒。"
                    } else if onAC {
                        return isRunning
                            ? "合盖自动息屏外接屏，后台持续运行；期间暂禁系统睡眠。"
                            : "已连外接屏：合盖瞬间自动息屏外接屏，后台持续运行（按键可唤醒）。"
                    } else {
                        return "已连外接屏：合盖瞬间自动息屏外接屏，系统在后台继续运行。"
                    }
                } else {
                    if onBattery {
                        return isRunning
                            ? "离电合盖运行且外接屏常亮；期间暂禁系统睡眠，留意散热。"
                            : "离电连外接屏：支持离电合盖外接屏常亮，系统继续运行不休眠。"
                    } else if onAC {
                        return isRunning
                            ? "已插电连外接屏：合盖保持外接屏常亮；期间暂禁系统睡眠。"
                            : "已插电连外接屏：合盖后系统继续运行，外接屏保持常亮。"
                    } else {
                        return "已连外接屏：合盖后系统继续运行并保持外接屏常亮。"
                    }
                }
            } else {
                if onBattery {
                    return isRunning
                        ? "离电合盖自动灭内屏，后台持续运行；期间暂禁系统睡眠，留意散热。"
                        : "离电也支持合盖继续运行：合盖自动灭内屏，后台任务持续运行。"
                } else if onAC {
                    return isRunning
                        ? "合盖自动灭内屏，后台持续运行；期间暂禁系统睡眠，留意散热。"
                        : "未连外接屏：合盖自动灭内屏，系统与后台任务继续运行不休眠。"
                } else {
                    return "未连外接屏：合盖自动灭内屏，系统继续运行（开盖同时防闲置休眠）。"
                }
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
                ? "仅外接电源 · 拔电或过热自动恢复"
                : "仅外接电源 · 拔电自动恢复"
        case .batteryAndAC:
            return includesThermal
                ? "插电/离电可用 · ≤\(threshold)% 或过热自动恢复"
                : "插电/离电可用 · ≤\(threshold)% 自动恢复"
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
        case .disconnected:
            return .disconnected
        case .restoreFailed:
            return .restoreUnconfirmed
        case .active, .failed, .unavailable:
            return .helperUnavailable("无法启用合盖继续运行，请稍后重试")
        }
    }

    /// 格式化剩余时间文案（精确到分钟，与 UI 30~60s 刷新节奏一致）。
    static func formattedRemainingDuration(remainingSeconds: TimeInterval) -> String {
        let clamped = max(1, Int(ceil(remainingSeconds / 60.0)))
        if clamped.isMultiple(of: 60) {
            return "\(clamped / 60) 小时"
        } else if clamped > 60 {
            return "\(clamped / 60) 小时 \(clamped % 60) 分钟"
        } else {
            return "\(clamped) 分钟"
        }
    }
}

/// 合盖外接屏息屏边沿检测器：
/// - 仅在机盖由「开/未知 -> 闭」边沿、已连外接显示器且存在亮着的在线显示器时触发一次息屏；
/// - 合盖期间用户主动通过外接键鼠唤醒外接显示器时，绝不反复强制息屏打断用户操作；
/// - 无外接显示器或无在线显示器（`onlineDisplayCount == 0`）时永不触发 `pmset displaysleepnow`。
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

        // 仅当本次合盖尚未触发过，且确实存在亮着的在线外接显示器时才请求一次息屏。
        let enteredClosedState = (lastObservedLidClosed != true)
        guard enteredClosedState || !hasDispatchedForCurrentClosure else {
            return false
        }
        guard snapshot.externalAvailable && snapshot.hasAwakeOnlineDisplay else {
            hasDispatchedForCurrentClosure = true
            return false
        }
        hasDispatchedForCurrentClosure = true
        return true
    }
}

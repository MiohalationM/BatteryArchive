import Foundation

/// 供 Helper 与纯逻辑单测共用的系统供电与热压力快照。
public struct SleepProtectionSnapshot: Equatable, Sendable {
    public enum PowerSource: Equatable, Sendable {
        case acPower
        case battery(percent: Int)
        case unknown
    }

    public enum ThermalLevel: Int, Equatable, Sendable, Comparable {
        case nominal = 0
        case fair = 1
        case serious = 2
        case critical = 3

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let powerSource: PowerSource
    public let thermal: ThermalLevel

    public init(powerSource: PowerSource, thermal: ThermalLevel) {
        self.powerSource = powerSource
        self.thermal = thermal
    }

    /// 与主应用 `BatteryLevelPresentation.percent` 完全一致的整数百分比口径，避免 20.4% 等边界漂移。
    public static func batteryPercent(currentCapacity: Int, maxCapacity: Int) -> Int? {
        guard currentCapacity >= 0, maxCapacity > 0 else { return nil }
        let normalized = min(100.0, max(0.0, Double(currentCapacity) * 100.0 / Double(maxCapacity)))
        return min(100, max(0, Int(normalized.rounded())))
    }
}

/// 合盖不休眠保护评估器（纯状态逻辑）：
/// - 启动门槛：任意 `.serious`/`.critical` 热压力、供电未知、不满足 AC-Only 或低电量均立即拒绝；
/// - 运行中防抖：`.critical` 立即终止，`.serious` 连续 2 次检查（约 10s 窗口）触发；
///   供电未知连续超过 `unknownPowerGraceSeconds`（默认 15s）触发，避免单次 IOPS 抖动误杀。
public struct SleepOverrideProtectionEvaluator: Sendable {
    public static let defaultUnknownPowerGraceSeconds: TimeInterval = 15
    public static let defaultSeriousThermalRequiredSamples = 2

    private let unknownPowerGraceSeconds: TimeInterval
    private let seriousThermalRequiredSamples: Int
    private var consecutiveSeriousThermalCount = 0
    private var unknownPowerSince: TimeInterval?

    public init(
        unknownPowerGraceSeconds: TimeInterval = Self.defaultUnknownPowerGraceSeconds,
        seriousThermalRequiredSamples: Int = Self.defaultSeriousThermalRequiredSamples
    ) {
        self.unknownPowerGraceSeconds = unknownPowerGraceSeconds
        self.seriousThermalRequiredSamples = max(1, seriousThermalRequiredSamples)
    }

    public mutating func reset() {
        consecutiveSeriousThermalCount = 0
        unknownPowerSince = nil
    }

    /// 启动前置硬校验：所有门槛立即生效，不做宽限。
    public func evaluateForStart(
        snapshot: SleepProtectionSnapshot,
        policy: SleepOverridePolicy
    ) -> SleepOverrideStatus? {
        if snapshot.thermal >= .serious {
            return .hot
        }
        return evaluatePower(snapshot: snapshot, policy: policy, unknownAllowed: false)
    }

    /// 运行中周期保护校验（含热压力 2 次防抖与 15s 供电未知宽限）。
    public mutating func evaluateRunning(
        snapshot: SleepProtectionSnapshot,
        policy: SleepOverridePolicy,
        now: TimeInterval
    ) -> SleepOverrideStatus? {
        switch snapshot.thermal {
        case .critical:
            consecutiveSeriousThermalCount += 1
            return .hot
        case .serious:
            consecutiveSeriousThermalCount += 1
            if consecutiveSeriousThermalCount >= seriousThermalRequiredSamples {
                return .hot
            }
        case .nominal, .fair:
            consecutiveSeriousThermalCount = 0
        }

        switch snapshot.powerSource {
        case .acPower:
            unknownPowerSince = nil
            return nil
        case .battery(let percent):
            unknownPowerSince = nil
            if policy.acOnly {
                return .acDisconnected
            }
            if percent <= policy.lowBatteryPercent {
                return .lowBattery
            }
            return nil
        case .unknown:
            if let since = unknownPowerSince {
                if now - since >= unknownPowerGraceSeconds {
                    return .unknownPower
                }
            } else {
                unknownPowerSince = now
            }
            return nil
        }
    }

    private func evaluatePower(
        snapshot: SleepProtectionSnapshot,
        policy: SleepOverridePolicy,
        unknownAllowed: Bool
    ) -> SleepOverrideStatus? {
        switch snapshot.powerSource {
        case .acPower:
            return nil
        case .battery(let percent):
            if policy.acOnly {
                return .acDisconnected
            }
            if percent <= policy.lowBatteryPercent {
                return .lowBattery
            }
            return nil
        case .unknown:
            return unknownAllowed ? nil : .unknownPower
        }
    }
}

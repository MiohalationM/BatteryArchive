import Foundation

/// App 与特权 Helper 共用的 XPC 协议契约与数据结构（全部可纯 Swift 单测，不依赖 NSXPCConnection）。
public enum HelperProtocolVersion {
    public static let current = "7.1"
}

public enum SleepOverrideAction: String, Sendable, Codable, CaseIterable {
    case start
    case renew
    case updatePolicy
    case stop
    case status
}

public enum SleepOverrideStatus: String, Sendable, Codable, CaseIterable {
    case active
    case stopped
    case expired
    case disconnected
    case occupied
    case interrupted
    case sessionLost
    case lowBattery
    case acDisconnected
    case hot
    case unknownPower
    case unavailable
    case failed
    case restoreFailed
}

/// 合盖不休眠硬保护策略。低电量阈值强制落在 15%...30%（不可关闭），防止合盖过放。
public struct SleepOverridePolicy: Equatable, Sendable, Codable {
    public static let validLowBatteryRange = 15...30
    public static let defaultLowBatteryPercent = 20
    /// 允许的限时范围：0 表示持续开启，否则 1 分钟至 7 天。
    public static let validTimedSecondsRange = 60...604_800
    /// `updatePolicy` 时传入 -1 表示保留当前会话截止时间不变。
    public static let preserveDeadlineSeconds = -1

    public var acOnly: Bool
    public var lowBatteryPercent: Int

    public init(acOnly: Bool = false, lowBatteryPercent: Int = Self.defaultLowBatteryPercent) {
        self.acOnly = acOnly
        self.lowBatteryPercent = lowBatteryPercent
    }

    public static func isValidLowBatteryPercent(_ value: Int) -> Bool {
        validLowBatteryRange.contains(value)
    }

    public static func clampedLowBatteryPercent(_ value: Int) -> Int {
        min(validLowBatteryRange.upperBound, max(validLowBatteryRange.lowerBound, value))
    }

    public static func isValidStartSeconds(_ seconds: Int) -> Bool {
        seconds == 0 || validTimedSecondsRange.contains(seconds)
    }

    public static func isValidUpdateSeconds(_ seconds: Int) -> Bool {
        seconds == preserveDeadlineSeconds || isValidStartSeconds(seconds)
    }
}

/// 持久化于非易失系统目录的恢复记录，用于 Helper 崩溃或 Mac 断电重启后自愈 `SleepDisabled`。
public struct SleepOverrideRecord: Equatable, Sendable, Codable {
    public let sessionID: UUID
    public let createdAt: Date
    public let previousSleepDisabled: Bool

    public init(sessionID: UUID, createdAt: Date = Date(), previousSleepDisabled: Bool = false) {
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.previousSleepDisabled = previousSleepDisabled
    }
}

/// Helper 跨 XPC 返回的结构化响应（经 NSDictionary 传递以兼容 @objc XPC 协议）。
public struct SleepOverrideReply: Equatable, Sendable {
    public let protocolVersion: String
    public let status: SleepOverrideStatus
    public let activeSessionID: UUID?
    public let sleepDisabled: Bool?
    public let needsRecovery: Bool

    public init(
        protocolVersion: String = HelperProtocolVersion.current,
        status: SleepOverrideStatus,
        activeSessionID: UUID? = nil,
        sleepDisabled: Bool? = nil,
        needsRecovery: Bool = false
    ) {
        self.protocolVersion = protocolVersion
        self.status = status
        self.activeSessionID = activeSessionID
        self.sleepDisabled = sleepDisabled
        self.needsRecovery = needsRecovery
    }

    public func toDictionary() -> NSDictionary {
        var dict: [String: Any] = [
            "protocolVersion": protocolVersion,
            "status": status.rawValue,
            "needsRecovery": needsRecovery,
        ]
        if let activeSessionID {
            dict["activeSessionID"] = activeSessionID.uuidString
        }
        if let sleepDisabled {
            dict["sleepDisabled"] = sleepDisabled
        }
        return dict as NSDictionary
    }

    public init?(dictionary: NSDictionary) {
        guard let version = dictionary["protocolVersion"] as? String,
              let rawStatus = dictionary["status"] as? String,
              let status = SleepOverrideStatus(rawValue: rawStatus)
        else {
            return nil
        }
        self.protocolVersion = version
        self.status = status
        if let rawID = dictionary["activeSessionID"] as? String {
            self.activeSessionID = UUID(uuidString: rawID)
        } else {
            self.activeSessionID = nil
        }
        if let number = dictionary["sleepDisabled"] as? NSNumber,
           CFGetTypeID(number) == CFBooleanGetTypeID() {
            self.sleepDisabled = number.boolValue
        } else {
            self.sleepDisabled = nil
        }
        if let number = dictionary["needsRecovery"] as? NSNumber,
           CFGetTypeID(number) == CFBooleanGetTypeID() {
            self.needsRecovery = number.boolValue
        } else {
            self.needsRecovery = false
        }
    }
}

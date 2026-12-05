import Foundation

/// 运行于特权 Helper 串行队列上的合盖不休眠会话状态机（零系统副作用，100% 纯逻辑可单测）。
///
/// 关键安全不变量：
/// 1. 在写入 `SleepDisabled = true` 之前，必须先原子落盘持久化恢复记录；
/// 2. 绑定专用 XPC 租约连接 ID：只有绑定的租约连接失效才触发 5 秒快速恢复宽限（短连接断开绝不误杀）；
/// 3. 同步保留 30 秒心跳租约超时作为进程挂起双保险；
/// 4. 恢复时若 `read()` 返回 `nil`（属性缺失），尝试一次 `write(false)` 后确认不为 `true` 即清理记录，杜绝死循环。
public struct SleepOverrideSession {
    private struct Lease {
        let id: UUID
        var boundConnectionID: UInt64
        var deadline: TimeInterval?
        var renewBy: TimeInterval
        var disconnectDeadline: TimeInterval?
        var policy: SleepOverridePolicy
    }

    public static let defaultLeaseTimeout: TimeInterval = 30
    public static let defaultDisconnectGracePeriod: TimeInterval = 5
    private static let endedHistoryLimit = 8

    private let read: () -> Bool?
    private let write: (Bool) -> Bool
    private let record: (SleepOverrideRecord) -> Bool
    private let clearRecord: () -> Bool
    private let readProtection: () -> SleepProtectionSnapshot
    private let leaseTimeout: TimeInterval
    private let disconnectGracePeriod: TimeInterval

    private var protectionEvaluator: SleepOverrideProtectionEvaluator
    private var lease: Lease?
    private var endedOrder: [UUID] = []
    private var endedStatuses: [UUID: SleepOverrideStatus] = [:]
    public private(set) var needsRecovery: Bool

    public init(
        hasRecord: Bool,
        read: @escaping () -> Bool?,
        write: @escaping (Bool) -> Bool,
        record: @escaping (SleepOverrideRecord) -> Bool,
        clearRecord: @escaping () -> Bool,
        readProtection: @escaping () -> SleepProtectionSnapshot,
        leaseTimeout: TimeInterval = Self.defaultLeaseTimeout,
        disconnectGracePeriod: TimeInterval = Self.defaultDisconnectGracePeriod,
        unknownPowerGraceSeconds: TimeInterval = SleepOverrideProtectionEvaluator.defaultUnknownPowerGraceSeconds,
        seriousThermalRequiredSamples: Int = SleepOverrideProtectionEvaluator.defaultSeriousThermalRequiredSamples
    ) {
        self.needsRecovery = hasRecord
        self.read = read
        self.write = write
        self.record = record
        self.clearRecord = clearRecord
        self.readProtection = readProtection
        self.leaseTimeout = leaseTimeout
        self.disconnectGracePeriod = disconnectGracePeriod
        self.protectionEvaluator = SleepOverrideProtectionEvaluator(
            unknownPowerGraceSeconds: unknownPowerGraceSeconds,
            seriousThermalRequiredSamples: seriousThermalRequiredSamples
        )
    }

    public var needsService: Bool { lease != nil || needsRecovery }
    public var activeSessionID: UUID? { lease?.id }
    public var boundConnectionID: UInt64? { lease?.boundConnectionID }
    public var hasPendingDisconnectGrace: Bool { lease?.disconnectDeadline != nil }

    public mutating func request(
        _ action: SleepOverrideAction,
        id: UUID,
        seconds: Int,
        policy: SleepOverridePolicy = SleepOverridePolicy(),
        connectionID: UInt64,
        now: TimeInterval
    ) -> SleepOverrideReply {
        check(now: now)

        if action == .status {
            let status: SleepOverrideStatus
            if let lease, lease.id == id {
                status = .active
            } else if needsRecovery {
                status = .restoreFailed
            } else if let prior = endedStatuses[id] {
                status = prior
            } else {
                status = lease == nil ? .stopped : .occupied
            }
            return makeReply(status: status)
        }

        if action == .start {
            if var existing = lease, existing.id == id {
                existing.boundConnectionID = connectionID
                existing.disconnectDeadline = nil
                existing.renewBy = now + leaseTimeout
                lease = existing
                return makeReply(status: .active)
            }
            if let prior = endedStatuses[id] {
                return makeReply(status: needsRecovery ? .restoreFailed : prior)
            }
            guard lease == nil else { return makeReply(status: .occupied) }
            guard !needsRecovery else { return makeReply(status: .restoreFailed) }
            guard SleepOverridePolicy.isValidStartSeconds(seconds),
                  SleepOverridePolicy.isValidLowBatteryPercent(policy.lowBatteryPercent)
            else {
                return makeReply(status: .failed)
            }

            let snapshot = readProtection()
            if let reason = protectionEvaluator.evaluateForStart(snapshot: snapshot, policy: policy) {
                return makeReply(status: reason)
            }
            guard let current = read() else { return makeReply(status: .unavailable) }
            guard !current else { return makeReply(status: .occupied) }

            let rec = SleepOverrideRecord(sessionID: id, createdAt: Date(), previousSleepDisabled: current)
            guard record(rec) else { return makeReply(status: .failed) }
            needsRecovery = true

            guard write(true), read() == true else {
                let recovered = recover()
                return makeReply(status: recovered ? .failed : .restoreFailed)
            }

            protectionEvaluator.reset()
            lease = Lease(
                id: id,
                boundConnectionID: connectionID,
                deadline: seconds == 0 ? nil : now + Double(seconds),
                renewBy: now + leaseTimeout,
                disconnectDeadline: nil,
                policy: policy
            )
            return makeReply(status: .active)
        }

        guard var existing = lease, existing.id == id else {
            if let prior = endedStatuses[id] {
                return makeReply(status: needsRecovery ? .restoreFailed : prior)
            }
            let status: SleepOverrideStatus = (action == .stop && !needsRecovery) ? .stopped : .interrupted
            return makeReply(status: status)
        }

        if action == .stop {
            return makeReply(status: end(.stopped))
        }

        // 活跃会话续约或动态更新策略：允许同 sessionID 在重连后迁绑至新的专用长连接。
        existing.boundConnectionID = connectionID
        existing.disconnectDeadline = nil
        existing.renewBy = now + leaseTimeout

        if action == .updatePolicy {
            guard SleepOverridePolicy.isValidUpdateSeconds(seconds),
                  SleepOverridePolicy.isValidLowBatteryPercent(policy.lowBatteryPercent)
            else {
                lease = existing
                return makeReply(status: .failed)
            }
            existing.policy = policy
            if seconds != SleepOverridePolicy.preserveDeadlineSeconds {
                existing.deadline = seconds == 0 ? nil : now + Double(seconds)
            }
            lease = existing
            // 策略更新（例如开启“仅外接电源”或提高低电量阈值）后立即按新策略检查一次。
            let snapshot = readProtection()
            if let reason = protectionEvaluator.evaluateRunning(snapshot: snapshot, policy: existing.policy, now: now) {
                return makeReply(status: end(reason))
            }
            return makeReply(status: .active)
        }

        lease = existing
        return makeReply(status: .active)
    }

    /// 仅当绑定的租约长连接异常失效时，启动 5 秒快速恢复倒计时；短连接断开会被忽略。
    public mutating func connectionDidInvalidate(_ connectionID: UInt64, now: TimeInterval) {
        guard var existing = lease, existing.boundConnectionID == connectionID else { return }
        if existing.disconnectDeadline == nil {
            existing.disconnectDeadline = now + disconnectGracePeriod
            lease = existing
        }
    }

    /// 周期检查或宽限到期检查。
    public mutating func check(now: TimeInterval) {
        guard let existing = lease else {
            if needsRecovery { _ = recover() }
            return
        }
        let current = read()
        if current == false {
            _ = end(.interrupted)
            return
        }
        if let deadline = existing.deadline, now >= deadline {
            _ = end(.expired)
            return
        }
        if let disconnectDeadline = existing.disconnectDeadline, now >= disconnectDeadline {
            _ = end(.disconnected)
            return
        }
        if now >= existing.renewBy {
            _ = end(.disconnected)
            return
        }
        let snapshot = readProtection()
        if let reason = protectionEvaluator.evaluateRunning(snapshot: snapshot, policy: existing.policy, now: now) {
            _ = end(reason)
            return
        }
        if current == nil {
            _ = end(.unavailable)
        }
    }

    /// 将系统 `SleepDisabled` 恢复为允许休眠并清除恢复记录。
    /// 若 `read()` 为 `nil`（部分机型恢复后键被移除），执行一次 `write(false)` 且回读不为 `true` 即判定恢复成功，避免死循环。
    public mutating func recover() -> Bool {
        guard needsRecovery else { return true }
        let current = read()
        if current == false {
            guard clearRecord() else { return false }
            needsRecovery = false
            return true
        }
        guard write(false), read() != true else { return false }
        guard clearRecord() else { return false }
        needsRecovery = false
        return true
    }

    private mutating func end(_ reason: SleepOverrideStatus) -> SleepOverrideStatus {
        if let existing = lease {
            recordEnded(id: existing.id, status: reason)
        }
        lease = nil
        protectionEvaluator.reset()
        return recover() ? reason : .restoreFailed
    }

    private mutating func recordEnded(id: UUID, status: SleepOverrideStatus) {
        if endedStatuses[id] == nil {
            endedOrder.append(id)
            if endedOrder.count > Self.endedHistoryLimit {
                let oldest = endedOrder.removeFirst()
                endedStatuses.removeValue(forKey: oldest)
            }
        }
        endedStatuses[id] = status
    }

    private func makeReply(status: SleepOverrideStatus) -> SleepOverrideReply {
        SleepOverrideReply(
            protocolVersion: HelperProtocolVersion.current,
            status: status,
            activeSessionID: lease?.id,
            sleepDisabled: read(),
            needsRecovery: needsRecovery
        )
    }
}

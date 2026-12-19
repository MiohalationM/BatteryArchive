import Foundation
import CoreFoundation
import TelemetryCore

@objc protocol HelperProtocol {
    @objc optional func getComponentPower(withReply reply: @escaping (NSDictionary) -> Void)
    @objc optional func getVersion(withReply reply: @escaping (String) -> Void)
    @objc optional func sleepOverride(
        _ action: String,
        token: String,
        seconds: Int,
        acOnly: Bool,
        lowBatteryPercent: Int,
        withReply reply: @escaping (NSDictionary) -> Void
    )
}

enum HelperClientError: Error, Equatable, Sendable, LocalizedError {
    case timeout, disconnected, cancelled, needsUpdate, invalidSample

    var errorDescription: String? {
        switch self {
        case .timeout: L("后台服务响应超时")
        case .disconnected: L("后台服务连接已断开")
        case .cancelled: L("请求已取消")
        case .needsUpdate: L("后台服务或客户端授权需要更新")
        case .invalidSample: L("后台服务返回了无效响应")
        }
    }
}

/// One request has exactly one outcome, including cancellation before registration.
final class HelperReply<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, HelperClientError>?
    private var continuation: CheckedContinuation<Value, any Error>?
    private var timeoutItem: DispatchWorkItem?

    func resolve(_ result: Result<Value, HelperClientError>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        let workItem = timeoutItem
        self.timeoutItem = nil
        lock.unlock()
        workItem?.cancel()
        continuation?.resume(with: result.mapError { $0 as any Error })
    }

    private func register(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result.mapError { $0 as any Error })
            return false
        } else {
            self.continuation = continuation
            lock.unlock()
            return true
        }
    }

    private func installTimeout(_ item: DispatchWorkItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard result == nil else { return false }
        timeoutItem = item
        return true
    }

    func value(timeout: TimeInterval, start: (HelperReply<Value>) -> Void) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard register(continuation) else { return }
                let workItem = DispatchWorkItem { [weak self] in
                    self?.resolve(.failure(.timeout))
                }
                if installTimeout(workItem) {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: workItem)
                }
                if !Task.isCancelled { start(self) }
            }
        } onCancel: {
            self.resolve(.failure(.cancelled))
        }
    }
}

/// 合盖不休眠专用长连接契约（生产为 XPC 专用连接，测试可注入纯内存 Stub）。
protocol SleepOverrideClientSession: AnyObject, Sendable {
    var onDisconnect: (@Sendable () -> Void)? { get set }

    func request(
        _ action: SleepOverrideAction,
        token: UUID,
        seconds: Int,
        policy: SleepOverridePolicy
    ) async throws -> SleepOverrideReply

    func invalidate()
}

/// 为 SleepControlController 提供可注入的连接与状态查询边界。
protocol SleepOverrideTransport: Sendable {
    func makeLeaseSession() -> any SleepOverrideClientSession
    func readSleepOverrideStatus(token: UUID) async throws -> SleepOverrideReply
}

/// 绑定单条合盖租约的专用 XPC 长连接：配置 interruptionHandler 与 invalidationHandler，
/// 断连立即拒绝所有在途请求并回调上层触发重连或状态同步。
final class XPCSleepOverrideSession: SleepOverrideClientSession, @unchecked Sendable {
    private let connection: NSXPCConnection
    private let lock = NSLock()
    private var pendingReplies: [ObjectIdentifier: HelperReply<SleepOverrideReply>] = [:]
    private var invalidated = false
    private var _onDisconnect: (@Sendable () -> Void)?

    var onDisconnect: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onDisconnect }
        set { lock.lock(); _onDisconnect = newValue; lock.unlock() }
    }

    init(machServiceName: String = HelperInstaller.helperIdentifier) {
        let connection = NSXPCConnection(machServiceName: machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        self.connection = connection

        connection.interruptionHandler = { [weak self] in
            self?.handleDisconnect(notifyOwner: true)
        }
        connection.invalidationHandler = { [weak self] in
            self?.handleDisconnect(notifyOwner: true)
        }
        connection.resume()
    }

    func request(
        _ action: SleepOverrideAction,
        token: UUID,
        seconds: Int,
        policy: SleepOverridePolicy
    ) async throws -> SleepOverrideReply {
        guard !Task.isCancelled else { throw HelperClientError.cancelled }
        let reply = HelperReply<SleepOverrideReply>()
        let key = ObjectIdentifier(reply)
        guard registerPending(reply, for: key) else {
            throw HelperClientError.disconnected
        }
        defer { unregisterPending(for: key) }

        return try await reply.value(timeout: 5) { pending in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                pending.resolve(.failure(.disconnected))
            }) as? HelperProtocol, let call = proxy.sleepOverride else {
                pending.resolve(.failure(.needsUpdate))
                return
            }
            call(action.rawValue, token.uuidString, seconds, policy.acOnly, policy.lowBatteryPercent) { dict in
                guard let parsed = SleepOverrideReply(dictionary: dict) else {
                    pending.resolve(.failure(.invalidSample))
                    return
                }
                guard parsed.protocolVersion == HelperClient.requiredVersion else {
                    pending.resolve(.failure(.needsUpdate))
                    return
                }
                pending.resolve(.success(parsed))
            }
        }
    }

    private func registerPending(_ reply: HelperReply<SleepOverrideReply>, for key: ObjectIdentifier) -> Bool {
        lock.withLock {
            guard !invalidated else { return false }
            pendingReplies[key] = reply
            return true
        }
    }

    private func unregisterPending(for key: ObjectIdentifier) {
        _ = lock.withLock {
            pendingReplies.removeValue(forKey: key)
        }
    }

    func invalidate() {
        handleDisconnect(notifyOwner: false)
        connection.invalidate()
    }

    private func handleDisconnect(notifyOwner: Bool) {
        lock.lock()
        let wasInvalidated = invalidated
        invalidated = true
        let pending = Array(pendingReplies.values)
        pendingReplies.removeAll()
        let callback = notifyOwner ? _onDisconnect : nil
        lock.unlock()

        for reply in pending {
            reply.resolve(.failure(.disconnected))
        }
        if !wasInvalidated, let callback {
            callback()
        }
    }
}

/// 双通道 XPC 客户端：
/// - 通道 1（短连接）：`checkVersion`、`readComponentPower`、`readSleepOverrideStatus` 每次请求独立建立并
///   立即 `invalidate()`，遇 Helper 刚空闲退出时的瞬时 `.disconnected` 自动重试 1 次；
/// - 通道 2（专用长连接）：`makeLeaseSession()` 供合盖不休眠租约使用，断连时由 Helper 5 秒宽限接管或恢复。
final class HelperClient: SleepOverrideTransport, @unchecked Sendable {
    static let requiredVersion = HelperProtocolVersion.current

    private func connection() -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: HelperInstaller.helperIdentifier, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        return connection
    }

    func makeLeaseSession() -> any SleepOverrideClientSession {
        XPCSleepOverrideSession(machServiceName: HelperInstaller.helperIdentifier)
    }

    /// 常规按需唤醒版本握手超时（避免重启后首次按需拉起稍慢时误判为未加载而重复弹授权）。
    static let defaultVersionCheckTimeout: TimeInterval = 4
    /// 新安装/更新后首次冷启动就绪探测总预算（覆盖 macOS Gatekeeper / syspolicyd 首次扫描与开机孤立恢复）。
    static let postInstallReadinessBudget: TimeInterval = 12
    /// 新安装/更新后单次握手超时（5s 足以在常见 ~2.7s 首次扫描下一次命中，无需中断重连）。
    static let postInstallAttemptTimeout: TimeInterval = 5
    /// 瞬时断连/超时退避间隔。
    static let readinessRetryDelays: [TimeInterval] = [0.15, 0.30, 0.50, 0.80, 1.0]

    func checkVersion(timeout: TimeInterval = HelperClient.defaultVersionCheckTimeout) async throws {
        try await retryOnceOnDisconnect {
            try await checkVersionOnce(timeout: timeout)
        }
    }

    /// 安装或重新 bootstrap 后的冷启动就绪探测：在总预算内对 `.disconnected` 与 `.timeout` 做退避重试，
    /// 对 `.needsUpdate` / `.cancelled` / `.invalidSample` 立即中止，绝不因首次 Gatekeeper 扫描误报安装失败。
    func waitUntilReady(
        totalBudget: TimeInterval = HelperClient.postInstallReadinessBudget,
        attemptTimeout: TimeInterval = HelperClient.postInstallAttemptTimeout
    ) async throws {
        try await Self.waitUntilReady(
            totalBudget: totalBudget,
            attemptTimeout: attemptTimeout,
            retryDelays: Self.readinessRetryDelays,
            probe: { [self] timeout in
                try await self.checkVersionOnce(timeout: timeout)
            }
        )
    }

    static func waitUntilReady(
        totalBudget: TimeInterval = HelperClient.postInstallReadinessBudget,
        attemptTimeout: TimeInterval = HelperClient.postInstallAttemptTimeout,
        retryDelays: [TimeInterval] = HelperClient.readinessRetryDelays,
        now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
            let nanos = UInt64(max(0.01, seconds) * 1_000_000_000)
            try await Task.sleep(nanoseconds: nanos)
        },
        probe: @Sendable (TimeInterval) async throws -> Void
    ) async throws {
        let clampedBudget = max(0.05, totalBudget)
        let clampedAttempt = max(0.05, attemptTimeout)
        let deadline = now() + clampedBudget
        var retryIndex = 0

        while true {
            guard !Task.isCancelled else { throw HelperClientError.cancelled }
            let remaining = deadline - now()
            let perAttemptTimeout = max(0.05, min(clampedAttempt, remaining))
            do {
                try await probe(perAttemptTimeout)
                return
            } catch let error as HelperClientError {
                guard error == .disconnected || error == .timeout else {
                    throw error
                }
                guard !Task.isCancelled else { throw HelperClientError.cancelled }
                let leftAfterFailure = deadline - now()
                guard leftAfterFailure > 0.05 else {
                    throw error
                }
                let backoff = retryDelays.isEmpty
                    ? 0.15
                    : retryDelays[min(retryIndex, retryDelays.count - 1)]
                retryIndex += 1
                let delay = min(backoff, max(0.01, leftAfterFailure - 0.05))
                do {
                    try await sleep(delay)
                } catch is CancellationError {
                    throw HelperClientError.cancelled
                }
            }
        }
    }

    func readComponentPower() async throws -> ComponentPower {
        try await retryOnceOnDisconnect {
            try await readComponentPowerOnce()
        }
    }

    func readSleepOverrideStatus(token: UUID) async throws -> SleepOverrideReply {
        try await retryOnceOnDisconnect {
            try await readSleepOverrideStatusOnce(token: token)
        }
    }

    private func retryOnceOnDisconnect<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as HelperClientError where error == .disconnected && !Task.isCancelled {
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch is CancellationError {
                throw HelperClientError.cancelled
            }
            guard !Task.isCancelled else { throw HelperClientError.cancelled }
            return try await operation()
        }
    }

    private func checkVersionOnce(timeout: TimeInterval = HelperClient.defaultVersionCheckTimeout) async throws {
        guard !Task.isCancelled else { throw HelperClientError.cancelled }
        let connection = connection()
        let reply = HelperReply<String>()
        connection.invalidationHandler = { reply.resolve(.failure(.disconnected)) }
        connection.interruptionHandler = { reply.resolve(.failure(.disconnected)) }
        connection.resume()
        defer { connection.invalidate() }
        let version = try await reply.value(timeout: timeout) { pending in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                pending.resolve(.failure(.disconnected))
            }) as? HelperProtocol, let getVersion = proxy.getVersion else {
                pending.resolve(.failure(.needsUpdate))
                return
            }
            getVersion { pending.resolve(.success($0)) }
        }
        guard version == Self.requiredVersion else { throw HelperClientError.needsUpdate }
    }

    private func readComponentPowerOnce() async throws -> ComponentPower {
        guard !Task.isCancelled else { throw HelperClientError.cancelled }
        let connection = connection()
        let reply = HelperReply<ComponentPower>()
        connection.invalidationHandler = { reply.resolve(.failure(.disconnected)) }
        connection.interruptionHandler = { reply.resolve(.failure(.disconnected)) }
        connection.resume()
        defer { connection.invalidate() }
        return try await reply.value(timeout: 3) { pending in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                pending.resolve(.failure(.disconnected))
            }) as? HelperProtocol, let getComponentPower = proxy.getComponentPower else {
                pending.resolve(.failure(.needsUpdate))
                return
            }
            getComponentPower { dict in
                guard dict["protocolVersion"] as? String == Self.requiredVersion else {
                    pending.resolve(.failure(.needsUpdate))
                    return
                }
                guard let sample = ComponentPower(reply: dict) else {
                    pending.resolve(.failure(.invalidSample))
                    return
                }
                pending.resolve(.success(sample))
            }
        }
    }

    private func readSleepOverrideStatusOnce(token: UUID) async throws -> SleepOverrideReply {
        guard !Task.isCancelled else { throw HelperClientError.cancelled }
        let connection = connection()
        let reply = HelperReply<SleepOverrideReply>()
        connection.invalidationHandler = { reply.resolve(.failure(.disconnected)) }
        connection.interruptionHandler = { reply.resolve(.failure(.disconnected)) }
        connection.resume()
        defer { connection.invalidate() }
        return try await reply.value(timeout: 3) { pending in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                pending.resolve(.failure(.disconnected))
            }) as? HelperProtocol, let call = proxy.sleepOverride else {
                pending.resolve(.failure(.needsUpdate))
                return
            }
            call(
                SleepOverrideAction.status.rawValue,
                token.uuidString,
                0,
                false,
                SleepOverridePolicy.defaultLowBatteryPercent
            ) { dict in
                guard let parsed = SleepOverrideReply(dictionary: dict) else {
                    pending.resolve(.failure(.invalidSample))
                    return
                }
                guard parsed.protocolVersion == Self.requiredVersion else {
                    pending.resolve(.failure(.needsUpdate))
                    return
                }
                pending.resolve(.success(parsed))
            }
        }
    }
}

struct ComponentPower: Sendable, Equatable {
    var cpu: Double?
    var gpu: Double?
    var dram: Double?
    /// Helper receipt time, not a sensor timestamp.
    var receivedAt: Date

    init?(reply: NSDictionary) {
        guard reply["protocolVersion"] as? String == HelperClient.requiredVersion else { return nil }
        func power(_ key: String) -> Double? {
            guard let number = reply[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            guard value.isFinite, value >= 0, value < 500 else { return nil }
            return value
        }
        cpu = power("cpu")
        gpu = power("gpu")
        dram = power("dram")
        guard let rawTime = reply["receivedAt"] else {
            // A newly started Helper has no complete frame yet.
            guard cpu == nil, gpu == nil, dram == nil else { return nil }
            receivedAt = .distantPast
            return
        }
        guard let number = rawTime as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue > 0 else { return nil }
        let time = number.doubleValue
        receivedAt = Date(timeIntervalSince1970: time)
    }
}

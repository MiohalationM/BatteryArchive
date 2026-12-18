import Foundation
import Security
import CryptoKit
import Darwin
import TelemetryCore

/// XPC 协议（v7.0）
@objc protocol HelperProtocol {
    // 读取 CPU/GPU/DRAM 功率（返回最近一次 powermetrics 采样缓存）
    // reply 标注 @Sendable：XPC 回调由 libxpc 在任意线程调用
    func getComponentPower(withReply reply: @escaping @Sendable (NSDictionary) -> Void)
    // 返回 helper 协议版本号（用于检测是否需要更新）
    func getVersion(withReply reply: @escaping @Sendable (String) -> Void)
    // 休眠控制（合盖不休眠）租约与状态查询
    func sleepOverride(
        _ action: String,
        token: String,
        seconds: Int,
        acOnly: Bool,
        lowBatteryPercent: Int,
        withReply reply: @escaping @Sendable (NSDictionary) -> Void
    )
}

/// 每条 XPC 连接独占一个轻量代理，显式携带 connectionID，确保合盖租约只绑定到专用长连接。
private final class HelperConnectionProxy: NSObject, HelperProtocol, @unchecked Sendable {
    private weak var tool: HelperTool?
    private let connectionID: UInt64

    init(tool: HelperTool, connectionID: UInt64) {
        self.tool = tool
        self.connectionID = connectionID
    }

    func getComponentPower(withReply reply: @escaping @Sendable (NSDictionary) -> Void) {
        guard let tool else {
            reply(["protocolVersion": HelperProtocolVersion.current] as NSDictionary)
            return
        }
        tool.handleGetComponentPower(withReply: reply)
    }

    func getVersion(withReply reply: @escaping @Sendable (String) -> Void) {
        guard let tool else {
            reply(HelperProtocolVersion.current)
            return
        }
        tool.handleGetVersion(withReply: reply)
    }

    func sleepOverride(
        _ action: String,
        token: String,
        seconds: Int,
        acOnly: Bool,
        lowBatteryPercent: Int,
        withReply reply: @escaping @Sendable (NSDictionary) -> Void
    ) {
        guard let tool else {
            reply(SleepOverrideReply(status: .disconnected).toDictionary())
            return
        }
        tool.handleSleepOverride(
            action,
            token: token,
            seconds: seconds,
            acOnly: acOnly,
            lowBatteryPercent: lowBatteryPercent,
            connectionID: connectionID,
            reply: reply
        )
    }
}

/// Minimal privileged sampler & sleep-override daemon.
/// 锁顺序严格固定为：powerQueue -> sleepOverrideService.queue -> connectionLock，禁止反向加锁。
class HelperTool: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    let listener: NSXPCListener
    private let sleepOverrideService = SleepOverrideService()

    private let connectionLock = NSLock()
    private var nextConnectionID: UInt64 = 0
    private var activeConnections: Set<UInt64> = []
    private var isShuttingDown = false
    private var hasReceivedRequest = false

    /// powermetrics 进程状态只在 powerQueue（串行）上访问
    private let powerQueue = DispatchQueue(label: "io.github.miohalationm.batteryarchive.helper.powermetrics")
    private var metricsProcess: Process?
    private var metricsPipe: Pipe?
    private var stream = PowerMetricsStream()
    private var latestFrame: ComponentPowerFrame?
    private var processGeneration: UInt64 = 0
    private var isWarmupProcess = false
    /// 单调运行时间（秒）：免疫 NTP / 墙钟跳变导致的空闲计时或冷却期错乱。
    private var lastRequestUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private let idleTimeout: TimeInterval = 60
    private var idleTimer: DispatchSourceTimer?
    // 启动失败退避：参数无效/二进制异常时避免 1s 重启风暴
    private var processStartedUptime: TimeInterval = 0
    private var failedStarts = 0
    private var cooldownUntilUptime: TimeInterval = 0
    private let processIdleTimeout: TimeInterval = 120
    /// RunAtLoad 开机清理后若无任何客户端连接，短暂宽限 5 秒后退出，保持零后台常驻。
    private let bootIdleGraceSeconds: TimeInterval = 5

    override init() {
        self.listener = NSXPCListener(machServiceName: "io.github.miohalationm.batteryarchive.helper")
        super.init()
        // 先于 listener.resume() 完成孤立恢复记录的开机自愈。
        self.sleepOverrideService.recoverIfOrphanedOnBoot()
        self.listener.delegate = self
        powerQueue.async { [self] in
            scheduleBootGraceExitLocked()
            scheduleIdleCheckLocked()
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard isCallerAllowed(connection) else {
            return false
        }

        let connID: UInt64
        connectionLock.lock()
        if isShuttingDown {
            connectionLock.unlock()
            return false
        }
        nextConnectionID &+= 1
        connID = nextConnectionID
        activeConnections.insert(connID)
        connectionLock.unlock()

        connection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        connection.exportedObject = HelperConnectionProxy(tool: self, connectionID: connID)
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.connectionLock.lock()
            self.activeConnections.remove(connID)
            self.connectionLock.unlock()
            self.sleepOverrideService.connectionDidInvalidate(connID)
        }
        connection.resume()
        return true
    }

    /// 调用方校验：使用 `audit_token_t`（`kSecGuestAttributeAudit`）杜绝 PID 复用 TOCTOU，
    /// 并以 `kSecCSStrictValidate` 严格验签，再核对 bundle id 与安装时绑定的主程序 CDHash。
    private func isCallerAllowed(_ connection: NSXPCConnection) -> Bool {
        guard let auditTokenData = Self.auditTokenData(for: connection) else {
            return false
        }
        var code: SecCode?
        let attrs = [kSecGuestAttributeAudit: auditTokenData] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess,
              let code else {
            return false
        }
        guard SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess else {
            return false
        }
        return HelperAuthorization.allows(
            identifier: codeIdentifier(code),
            actualCDHash: codeDirectoryHash(code),
            expectedCDHash: ProcessInfo.processInfo.environment["BATTERYARCHIVE_AUTHORIZED_CLIENT_CDHASH"],
            actualSigningCertSHA256: signingCertSHA256(code),
            expectedSigningCertSHA256: ProcessInfo.processInfo.environment["BATTERYARCHIVE_AUTHORIZED_CLIENT_CERT_SHA256"]
        )
    }

    private static func auditTokenData(for connection: NSXPCConnection) -> Data? {
        guard let value = connection.value(forKey: "auditToken") as? NSValue else {
            return nil
        }
        var token = audit_token_t()
        let size = MemoryLayout<audit_token_t>.size
        var actualSize = 0
        NSGetSizeAndAlignment(value.objCType, &actualSize, nil)
        guard actualSize == size else { return nil }
        value.getValue(&token, size: size)
        return Data(bytes: &token, count: size)
    }

    private func codeIdentifier(_ code: SecCode) -> String? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else { return nil }
        return info[kSecCodeInfoIdentifier as String] as? String
    }

    private func codeDirectoryHash(_ code: SecCode) -> String? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let hash = info[kSecCodeInfoUnique as String] as? Data,
              !hash.isEmpty else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private func signingCertSHA256(_ code: SecCode) -> String? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leafCert = certs.first else { return nil }
        let certData = SecCertificateCopyData(leafCert) as Data
        guard !certData.isEmpty else { return nil }
        return SHA256.hash(data: certData).map { String(format: "%02x", $0) }.joined()
    }

    private func noteRequestActivity() {
        connectionLock.lock()
        hasReceivedRequest = true
        connectionLock.unlock()
        powerQueue.async { [self] in
            lastRequestUptime = ProcessInfo.processInfo.systemUptime
        }
    }

    fileprivate func handleSleepOverride(
        _ action: String,
        token: String,
        seconds: Int,
        acOnly: Bool,
        lowBatteryPercent: Int,
        connectionID: UInt64,
        reply: @escaping @Sendable (NSDictionary) -> Void
    ) {
        noteRequestActivity()
        sleepOverrideService.request(
            action,
            token: token,
            seconds: seconds,
            acOnly: acOnly,
            lowBatteryPercent: lowBatteryPercent,
            connectionID: connectionID,
            reply: reply
        )
    }

    fileprivate func handleGetComponentPower(withReply reply: @escaping @Sendable (NSDictionary) -> Void) {
        connectionLock.lock()
        hasReceivedRequest = true
        connectionLock.unlock()
        powerQueue.async { [self] in
            lastRequestUptime = ProcessInfo.processInfo.systemUptime
            if metricsProcess == nil {
                startPowermetricsLocked(warmup: latestFrame == nil)
            }
            var value: [String: Any] = ["protocolVersion": HelperProtocolVersion.current]
            if let frame = latestFrame {
                value["cpu"] = frame.cpu
                value["gpu"] = frame.gpu
                value["dram"] = frame.dram
                value["receivedAt"] = frame.receivedAt.timeIntervalSince1970
            }
            reply(value as NSDictionary)
        }
    }

    fileprivate func handleGetVersion(withReply reply: @escaping @Sendable (String) -> Void) {
        noteRequestActivity()
        reply(HelperProtocolVersion.current)
    }

    // MARK: - powermetrics 流式进程管理（以下方法均在 powerQueue 上执行）

    /// 首帧采用 1.5 秒单次快采（`-i 1500 -n 1`）让功耗页约 2 秒内出数；
    /// 随后无缝切入 4 秒稳态流，离开功耗页 60 秒空闲自动停机退出，待机仍为 0 耗电。
    private func powermetricsArguments(warmup: Bool) -> [String] {
        if warmup {
            return ["--samplers", "cpu_power,gpu_power", "-i", "1500", "-n", "1", "--format", "plist", "-b", "0"]
        }
        return ["--samplers", "cpu_power,gpu_power", "-i", "4000", "--format", "plist", "-b", "0"]
    }

    private func startPowermetricsLocked(warmup: Bool) {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        guard nowUptime >= cooldownUntilUptime else { return }
        processGeneration &+= 1
        let generation = processGeneration
        isWarmupProcess = warmup
        stream.reset()
        if !warmup {
            // 保留热身刚采到的首帧缓存，无缝衔接到稳态流，避免界面瞬间闪回“等待读数”
            if let existing = latestFrame, Date().timeIntervalSince(existing.receivedAt) > 20 {
                latestFrame = nil
            }
        } else {
            latestFrame = nil
        }
        metricsPipe?.fileHandleForReading.readabilityHandler = nil
        metricsPipe = nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/powermetrics")
        process.arguments = powermetricsArguments(warmup: warmup)
        var environment = ProcessInfo.processInfo.environment
        environment["LANG"] = "C"
        environment["LC_ALL"] = "C"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.powerQueue.async {
                guard self.processGeneration == generation else { return }
                let wasWarmup = self.isWarmupProcess
                self.isWarmupProcess = false
                if let activePipe = self.metricsPipe {
                    activePipe.fileHandleForReading.readabilityHandler = nil
                    // 进程已退出，写端已关闭：同步排干管道末尾尚未送达的 plist 字节，避免 `-n 1` 首帧与终止回调竞态丢失。
                    let trailing = activePipe.fileHandleForReading.readDataToEndOfFile()
                    if !trailing.isEmpty {
                        self.consumeOutputLocked(trailing)
                    }
                }
                self.processGeneration &+= 1
                let restartGeneration = self.processGeneration
                self.stream.reset()
                self.metricsPipe = nil
                self.metricsProcess = nil

                let exitedAt = ProcessInfo.processInfo.systemUptime
                if wasWarmup && self.latestFrame != nil {
                    // 首帧热身正常退出：不计入失败，保留首帧并立刻切入 4 秒稳态流
                    self.failedStarts = 0
                    if (exitedAt - self.lastRequestUptime) < self.idleTimeout,
                       exitedAt >= self.cooldownUntilUptime {
                        self.startPowermetricsLocked(warmup: false)
                    }
                    return
                }

                self.latestFrame = nil
                let uptime = exitedAt - self.processStartedUptime
                if uptime < 10 {
                    self.failedStarts += 1
                    if self.failedStarts >= 3 {
                        self.cooldownUntilUptime = exitedAt + 60
                        self.failedStarts = 0
                        return
                    }
                } else {
                    self.failedStarts = 0
                }
                if (exitedAt - self.lastRequestUptime) < self.idleTimeout,
                   exitedAt >= self.cooldownUntilUptime {
                    self.powerQueue.asyncAfter(deadline: .now() + 1.0) {
                        let checkUptime = ProcessInfo.processInfo.systemUptime
                        if self.processGeneration == restartGeneration, self.metricsProcess == nil,
                           (checkUptime - self.lastRequestUptime) < self.idleTimeout,
                           checkUptime >= self.cooldownUntilUptime {
                            self.startPowermetricsLocked(warmup: false)
                        }
                    }
                }
            }
        }

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.powerQueue.async {
                guard self.processGeneration == generation, self.metricsProcess != nil else { return }
                self.consumeOutputLocked(chunk)
            }
        }

        do {
            try process.run()
            processStartedUptime = ProcessInfo.processInfo.systemUptime
            metricsPipe = pipe
            metricsProcess = process
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            failedStarts += 1
            if failedStarts >= 3 {
                cooldownUntilUptime = ProcessInfo.processInfo.systemUptime + 60
                failedStarts = 0
            }
        }
    }

    private func consumeOutputLocked(_ chunk: Data) {
        for frame in stream.consume(chunk, receivedAt: Date()) {
            latestFrame = frame
        }
    }

    private func scheduleBootGraceExitLocked() {
        powerQueue.asyncAfter(deadline: .now() + bootIdleGraceSeconds) { [self] in
            attemptIdleExitLocked(requireNoPriorRequest: true)
        }
    }

    private func scheduleIdleCheckLocked() {
        let timer = DispatchSource.makeTimerSource(queue: powerQueue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [self] in
            let idleFor = ProcessInfo.processInfo.systemUptime - lastRequestUptime
            if let process = metricsProcess, idleFor > idleTimeout {
                processGeneration &+= 1
                stream.reset()
                latestFrame = nil
                metricsPipe?.fileHandleForReading.readabilityHandler = nil
                metricsPipe = nil
                process.terminationHandler = nil
                metricsProcess = nil
                process.terminate()
                return
            }
            if metricsProcess == nil, idleFor > processIdleTimeout {
                attemptIdleExitLocked(requireNoPriorRequest: false)
            }
        }
        timer.resume()
        idleTimer = timer
    }

    /// 原子门控退出：与 `listener(_:shouldAcceptNewConnection:)` 互斥，杜绝刚接受的新连接被 `exit(0)` 误杀。
    private func attemptIdleExitLocked(requireNoPriorRequest: Bool) {
        guard metricsProcess == nil else { return }
        guard !sleepOverrideService.needsServiceSync() else { return }

        connectionLock.lock()
        let shouldExit = !isShuttingDown
            && activeConnections.isEmpty
            && (!requireNoPriorRequest || !hasReceivedRequest)
        if shouldExit {
            isShuttingDown = true
        }
        connectionLock.unlock()

        if shouldExit {
            listener.invalidate()
            exit(EXIT_SUCCESS)
        }
    }
}

if CommandLine.arguments.dropFirst() == ["--restore-sleep"] {
    exit(SleepOverrideService.restoreAfterUnload() ? EXIT_SUCCESS : EXIT_FAILURE)
}

// 启动 helper，等待 XPC 调用
let helper = HelperTool()
helper.listener.resume()
RunLoop.main.run()

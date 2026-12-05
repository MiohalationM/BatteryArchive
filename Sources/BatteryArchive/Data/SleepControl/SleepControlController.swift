import Foundation
import Observation
import TelemetryCore

extension Notification.Name {
    static let sleepControlStateDidChange = Notification.Name("BatteryArchiveSleepControlStateDidChange")
}

/// 休眠控制统一中枢（@MainActor @Observable）。
///
/// 采用 Option B 三选一互斥意图架构并共享统一会话计时器与电源保护偏好：
/// 1. `.preventIdle`（防闲置休眠）：零特权 `IOPMAssertion`；
/// 2. `.keepDisplayOn`（保持屏幕常亮）：零特权 `IOPMAssertion`；
/// 3. `.keepAwakeClosedLid`（合盖继续运行）：MacBook 专属，经特权 Helper 长连接租约与事件驱动外接屏策略管理。
@MainActor
@Observable
final class SleepControlController {
    enum MenuBarIndicator: Equatable, Sendable {
        case none
        case keepAwake
        case closedLid
    }

    struct Session: Equatable, Sendable {
        var mode: SleepControlMode
        var closedLidSleepExternalDisplay: Bool
        var deadlineUptime: TimeInterval?
        var presetDuration: WakeDuration
        let sessionID: UUID

        var isClosedLidActive: Bool { mode == .keepAwakeClosedLid }
        var isTimed: Bool { deadlineUptime != nil }

        var activeModeTitle: String { mode.title }
        var compactModeLabel: String { mode.shortLabel }

        func remainingSeconds(at nowUptime: TimeInterval) -> TimeInterval? {
            guard let deadlineUptime else { return nil }
            return max(0, deadlineUptime - nowUptime)
        }

        func statusLabel(at nowUptime: TimeInterval) -> String {
            guard let remaining = remainingSeconds(at: nowUptime) else {
                return "\(compactModeLabel) · 持续"
            }
            return "\(compactModeLabel) · 剩 \(SleepControlPolicy.formattedRemainingDuration(remainingSeconds: remaining))"
        }

        func remainingTimeLabel(at nowUptime: TimeInterval) -> String {
            guard let remaining = remainingSeconds(at: nowUptime) else {
                return "持续开启"
            }
            return "剩 \(SleepControlPolicy.formattedRemainingDuration(remainingSeconds: remaining))"
        }
    }

    enum State: Equatable, Sendable {
        case off
        case starting
        case running(Session)
        case stopping
        case ended(WakeTerminationReason)
        case restorationUnconfirmed

        var isActive: Bool {
            if case .running = self { return true }
            return false
        }

        var needsTerminationCleanup: Bool {
            switch self {
            case .starting, .running, .stopping: true
            case .off, .ended, .restorationUnconfirmed: false
            }
        }
    }

    static let closedLidRenewIntervalSeconds: TimeInterval = 10

    let preferences: SleepControlPreferences
    let capability: HardwareWakeCapability

    private(set) var state: State = .off {
        didSet {
            if oldValue != state {
                onStateChange?()
                NotificationCenter.default.post(name: .sleepControlStateDidChange, object: nil)
            }
        }
    }
    /// 事件驱动刷新的机盖与显示器实时环境快照（零轮询定时器）。
    private(set) var environmentSnapshot: ClosedLidDisplaySnapshot
    private(set) var displayStatus: String?
    /// 上次异常退出或重启后确认休眠已自动恢复时展示的可关闭条幅。
    private(set) var recoveryNotice: String?
    /// 运行中切换模式失败（例如从保持唤醒切换到合盖继续运行失败）的非破坏性内联提示。
    private(set) var inlineNotice: String?
    /// 合盖继续运行正在执行特权授权/安装/XPC 切换（用于 UI 展示加载态并合并重复点击，防止误报 helperBusy）。
    private(set) var isClosedLidTransitionInFlight = false
    /// 供 UI 判断共享后台辅助服务当前是否有特权操作在途。
    var isHelperBusy: Bool { helperLifecycle.isBusy }
    /// 供 UI 在分钟刻度跳变时刷新显示（每分钟更新一次，零 1 秒重绘风暴）。
    private(set) var displayClockTick: TimeInterval

    @ObservationIgnored private let helperLifecycle: HelperLifecycleController
    @ObservationIgnored private let transport: any SleepOverrideTransport
    @ObservationIgnored private let assertions: any WakeAssertionManaging
    @ObservationIgnored private let activityManager: any ProcessActivityManaging
    @ObservationIgnored private let displaySleepTrigger: any DisplaySleepTriggering
    @ObservationIgnored private let lidDisplayMonitor: any LidDisplayEventMonitoring
    @ObservationIgnored private let telemetryProvider: @MainActor () -> PowerTelemetryInput
    @ObservationIgnored private let noticeSender: @MainActor (String, String, String) -> Void
    @ObservationIgnored private let uptimeProvider: @Sendable () -> TimeInterval
    @ObservationIgnored private let helperDiskPresenceChecker: @Sendable () -> Bool
    @ObservationIgnored private let renewIntervalSeconds: TimeInterval

    @ObservationIgnored var onStateChange: (@MainActor () -> Void)?

    @ObservationIgnored private var activeAssertionID: UInt32?
    @ObservationIgnored private var activeAssertionKind: WakeAssertionKind?
    @ObservationIgnored private var activeAssertionName: String?
    @ObservationIgnored private var processActivityToken: NSObjectProtocol?
    @ObservationIgnored private var leaseConnection: (any SleepOverrideClientSession)?
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var uiMinuteTickTask: Task<Void, Never>?
    @ObservationIgnored private var visibleUISurfaces: Set<LiveReadingSurface> = []
    @ObservationIgnored private var displaySleepTask: Task<Void, Never>?
    @ObservationIgnored private var pendingEventTask: Task<Void, Never>?
    @ObservationIgnored private var pendingEventGeneration: UInt64 = 0
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectGeneration: UInt64 = 0
    @ObservationIgnored private var isDisplaySleepInFlight = false
    @ObservationIgnored private var isLidDisplayMonitoringActive = false
    @ObservationIgnored private var edgeTracker = ClosedLidDisplayEdgeTracker()
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var inFlightStopTask: Task<Void, Never>?
    @ObservationIgnored private var isReconnectingLease = false

    var activeSession: Session? {
        if case .running(let session) = state { return session }
        return nil
    }

    var isActive: Bool { state.isActive }
    var isClosedLidActive: Bool { activeSession?.isClosedLidActive == true }
    var needsTerminationCleanup: Bool { state.needsTerminationCleanup }

    var menuBarIndicator: MenuBarIndicator {
        guard case .running(let session) = state else { return .none }
        return session.isClosedLidActive ? .closedLid : .keepAwake
    }

    var currentUptime: TimeInterval { uptimeProvider() }
    var hasExternalDisplay: Bool { environmentSnapshot.externalAvailable }
    var currentPowerTelemetry: PowerTelemetryInput { telemetryProvider() }
    var isExternalPowerConnected: Bool { telemetryProvider().externalConnected }
    /// 供测试核验 UI 分钟刷新任务是否在无可见界面时保持零唤醒。
    var isUIMinuteTickRunning: Bool { uiMinuteTickTask != nil }

    init(
        preferences: SleepControlPreferences = SleepControlPreferences(),
        capability: HardwareWakeCapability = .detect(),
        helperLifecycle: HelperLifecycleController,
        transport: any SleepOverrideTransport = HelperClient(),
        assertions: any WakeAssertionManaging = SystemWakeAssertionManager(),
        activityManager: any ProcessActivityManaging = SystemProcessActivityManager(),
        displaySleepTrigger: any DisplaySleepTriggering = SystemDisplaySleepTrigger(),
        lidDisplayMonitor: (any LidDisplayEventMonitoring)? = nil,
        telemetryProvider: @escaping @MainActor () -> PowerTelemetryInput,
        noticeSender: @escaping @MainActor (String, String, String) -> Void = { title, body, id in
            NotificationManager.shared.sendSleepControlNotice(title: title, body: body, identifier: id)
        },
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        helperDiskPresenceChecker: @escaping @Sendable () -> Bool = {
            HelperInstaller().installedState() != .notInstalled
        },
        renewIntervalSeconds: TimeInterval = SleepControlController.closedLidRenewIntervalSeconds
    ) {
        let resolvedMonitor = lidDisplayMonitor ?? SystemLidDisplayEventMonitor()
        self.preferences = preferences
        self.capability = capability
        self.helperLifecycle = helperLifecycle
        self.transport = transport
        self.assertions = assertions
        self.activityManager = activityManager
        self.displaySleepTrigger = displaySleepTrigger
        self.lidDisplayMonitor = resolvedMonitor
        self.telemetryProvider = telemetryProvider
        self.noticeSender = noticeSender
        self.uptimeProvider = uptimeProvider
        self.helperDiskPresenceChecker = helperDiskPresenceChecker
        self.renewIntervalSeconds = renewIntervalSeconds
        self.displayClockTick = uptimeProvider()
        self.environmentSnapshot = resolvedMonitor.readSnapshot()
    }

    /// 绑定与 `PowerSampler` 和 `HelperLifecycleController` 的共享联动钩子。
    func attachToSampler(_ sampler: PowerSampler) {
        sampler.onSystemWillSleep = { [weak self] in
            self?.handleSystemWillSleep()
        }
        sampler.onScreensStateChanged = { [weak self] in
            self?.handleDisplayOrLidEvent(self?.lidDisplayMonitor.readSnapshot())
        }
        sampler.onTelemetryUpdated = { [weak self] in
            self?.handleTelemetryUpdate()
        }
        helperLifecycle.beforeUninstall = { [weak self] in
            await self?.handleBeforeHelperUninstall()
        }
    }

    /// 启动时检测上次异常退出/断电重启残留的合盖标记：
    /// 仅在存在标记且 Helper 确实安装在磁盘上时查询一次只读状态，绝不默认触发安装或授权。
    func checkPreviousSessionRecoveryOnLaunch() async {
        guard preferences.hadActiveClosedLidSession else { return }
        let installedOnDisk = helperLifecycle.installedState != .notInstalled || helperDiskPresenceChecker()
        guard installedOnDisk else {
            preferences.hadActiveClosedLidSession = false
            return
        }
        do {
            let reply = try await transport.readSleepOverrideStatus(token: UUID())
            if reply.needsRecovery || reply.sleepDisabled == true {
                state = .restorationUnconfirmed
            } else {
                preferences.hadActiveClosedLidSession = false
                recoveryNotice = "上次应用异常退出或重启，系统合盖休眠已自动恢复。"
                noticeSender(
                    "系统休眠已自动恢复",
                    "检测到上次合盖继续运行未正常结束，系统合盖休眠现已恢复正常。",
                    "sleep-control-crash-recovered"
                )
            }
        } catch {
            if !helperDiskPresenceChecker() {
                preferences.hadActiveClosedLidSession = false
            }
        }
    }

    /// 进程退出兜底同步释放本地断言、事件监听与 App Nap 豁免凭证。
    func releaseLocalResourcesSynchronously() {
        cancelMonitorTasks()
        stopLidDisplayMonitoring()
        releaseActiveAssertion()
        endProcessActivityIfHeld()
        leaseConnection?.onDisconnect = nil
        leaseConnection?.invalidate()
        leaseConnection = nil
    }

    func dismissRecoveryNotice() {
        recoveryNotice = nil
    }

    func dismissInlineNotice() {
        inlineNotice = nil
    }

    /// 供窗口/弹窗生命周期同步可见性：
    /// 仅当存在可见 UI（Popover 或主窗口）且处于有限时长会话时驱动每分钟 `displayClockTick` 刷新；
    /// 后台全部隐藏期间彻底停掉 UI 分钟定时，避免无意义每分钟唤醒。
    func setUISurfaceVisible(_ surface: LiveReadingSurface, visible: Bool) {
        let wasVisible = !visibleUISurfaces.isEmpty
        if visible {
            visibleUISurfaces.insert(surface)
        } else {
            visibleUISurfaces.remove(surface)
        }
        let isVisible = !visibleUISurfaces.isEmpty

        if isVisible {
            displayClockTick = uptimeProvider()
            if !wasVisible, case .running(let session) = state {
                restartUIMinuteTickTask(for: session, attempt: generation)
            }
        } else if wasVisible {
            uiMinuteTickTask?.cancel()
            uiMinuteTickTask = nil
        }
    }

    /// 同步刷新当前机盖与显示器环境快照（零轮询，按需调用）。
    func refreshEnvironment() {
        refreshEnvironmentSnapshot()
    }

    /// 当前实时环境下指定模式的一句话中文说明（直接委托纯策略函数 `SleepControlPolicy.scenarioHint`）。
    func scenarioHint(
        for mode: SleepControlMode,
        isRunning: Bool? = nil,
        closedLidSleepExternalDisplay: Bool? = nil
    ) -> String {
        let running = isRunning ?? (activeSession?.mode == mode)
        let sleepExternal = closedLidSleepExternalDisplay
            ?? (activeSession?.mode == .keepAwakeClosedLid ? activeSession?.closedLidSleepExternalDisplay : nil)
            ?? preferences.closedLidSleepExternalDisplay
        return SleepControlPolicy.scenarioHint(
            mode: mode,
            isRunning: running,
            capability: capability,
            power: telemetryProvider(),
            externalDisplayConnected: hasExternalDisplay,
            closedLidSleepExternalDisplay: sleepExternal
        )
    }

    /// 当前偏好对应的统一电源保护摘要（直接委托纯策略函数 `SleepControlPolicy.protectionSummary`）。
    func protectionSummary(for mode: SleepControlMode? = nil) -> String {
        let includesThermal = (mode ?? activeSession?.mode)?.requiresClosedLidHelper ?? capability.supportsClosedLid
        return SleepControlPolicy.protectionSummary(
            powerScope: preferences.powerScope,
            lowBatteryThreshold: preferences.lowBatteryThreshold,
            includesThermal: includesThermal
        )
    }

    /// 便捷启动入口：按指定模式与当前偏好（或显式时长）开启会话。
    func start(mode: SleepControlMode, duration: WakeDuration? = nil) async {
        let config = SleepControlSessionConfig(
            mode: mode,
            closedLidSleepExternalDisplay: preferences.closedLidSleepExternalDisplay,
            duration: duration ?? preferences.defaultDuration
        )
        await start(config)
    }

    /// 开启会话（或已在运行时直接平滑更新当前会话，无需先停再开）。
    func start(_ config: SleepControlSessionConfig) async {
        inlineNotice = nil
        recoveryNotice = nil

        if case .running = state {
            await updateRunningSession(to: config)
            return
        }
        switch state {
        case .off, .ended, .restorationUnconfirmed:
            break
        case .starting, .stopping, .running:
            return
        }

        let initialSnapshot = lidDisplayMonitor.readSnapshot()
        refreshEnvironmentSnapshot(initialSnapshot)

        let power = telemetryProvider()
        if let failure = SleepControlPolicy.validateStart(
            mode: config.mode,
            capability: capability,
            power: power,
            powerScope: preferences.powerScope,
            lowBatteryThreshold: preferences.lowBatteryThreshold
        ) {
            state = .ended(failure)
            return
        }

        generation &+= 1
        let attempt = generation
        let requiresHelper = config.mode.requiresClosedLidHelper
        // 仅涉及特权 Helper 安装或 XPC 通信时才进入 .starting；零特权模式同步一步生效，杜绝 1 帧高度闪跳。
        if requiresHelper {
            state = .starting
        }

        let sessionID = UUID()
        let seconds = config.duration.rawValue
        let closedLidPolicy = preferences.currentClosedLidPolicy
        var establishedLease: (any SleepOverrideClientSession)?

        if requiresHelper {
            guard !helperLifecycle.isBusy else {
                state = .ended(.helperBusy)
                return
            }
            let installed = await helperLifecycle.prepareForClosedLid()
            guard generation == attempt else { return }
            guard installed else {
                state = .ended(.helperInstallFailed)
                return
            }

            let connection = transport.makeLeaseSession()
            do {
                let reply = try await connection.request(
                    .start,
                    token: sessionID,
                    seconds: seconds,
                    policy: closedLidPolicy
                )
                guard generation == attempt else {
                    // 启动期间用户已停止或退出：立即清理刚在 Helper 侧建立的租约，防止 SleepDisabled 泄漏。
                    if reply.status == .active {
                        _ = try? await connection.request(.stop, token: sessionID, seconds: 0, policy: closedLidPolicy)
                    }
                    connection.invalidate()
                    return
                }
                guard reply.status == .active else {
                    connection.invalidate()
                    let reason = SleepControlPolicy.terminationReason(
                        from: reply.status,
                        lowBatteryThreshold: closedLidPolicy.lowBatteryPercent
                    )
                    applyEndedState(reason, notify: false)
                    return
                }
                establishedLease = connection
            } catch let clientError as HelperClientError {
                guard generation == attempt else {
                    connection.invalidate()
                    return
                }
                await cleanUpFailedStart(
                    connection: connection,
                    sessionID: sessionID,
                    policy: closedLidPolicy,
                    error: clientError,
                    attempt: attempt
                )
                return
            } catch {
                guard generation == attempt else {
                    connection.invalidate()
                    return
                }
                await cleanUpFailedStart(
                    connection: connection,
                    sessionID: sessionID,
                    policy: closedLidPolicy,
                    error: .disconnected,
                    attempt: attempt
                )
                return
            }
        }

        let effectiveSnapshot = requiresHelper ? lidDisplayMonitor.readSnapshot() : initialSnapshot
        refreshEnvironmentSnapshot(effectiveSnapshot)
        let desiredKind = SleepControlPolicy.effectiveAssertionKind(
            mode: config.mode,
            closedLidSleepExternalDisplay: config.closedLidSleepExternalDisplay,
            snapshot: effectiveSnapshot
        )
        let assertionLabel = config.mode.assertionName

        guard let assertionID = assertions.create(kind: desiredKind, name: assertionLabel, timeoutSeconds: seconds) else {
            if let establishedLease {
                let stopReply = try? await establishedLease.request(.stop, token: sessionID, seconds: 0, policy: closedLidPolicy)
                establishedLease.invalidate()
                if stopReply?.status == .restoreFailed {
                    state = .restorationUnconfirmed
                    return
                }
            }
            state = .ended(.assertionFailed)
            return
        }

        activeAssertionID = assertionID
        activeAssertionKind = desiredKind
        activeAssertionName = assertionLabel

        if let establishedLease {
            bindLeaseConnection(establishedLease, sessionID: sessionID, attempt: attempt)
            preferences.hadActiveClosedLidSession = true
        }

        let now = uptimeProvider()
        let deadline: TimeInterval? = seconds == 0 ? nil : now + Double(seconds)
        let session = Session(
            mode: config.mode,
            closedLidSleepExternalDisplay: config.closedLidSleepExternalDisplay,
            deadlineUptime: deadline,
            presetDuration: config.duration,
            sessionID: sessionID
        )
        syncProcessActivity(for: session)
        displayClockTick = now
        inlineNotice = nil
        state = .running(session)

        if session.isClosedLidActive {
            configureLidDisplayMonitoring(for: session, initialSnapshot: effectiveSnapshot, resetEdgeTracker: true)
        } else {
            stopLidDisplayMonitoring()
        }
        restartMonitorTasks(for: session, attempt: attempt)
    }

    /// 运行中无缝切换互斥模式、调整合盖外接屏息屏选项或切换时长。
    func updateRunningSession(to config: SleepControlSessionConfig, preserveDeadline: Bool = false) async {
        guard case .running(let currentSession) = state else { return }
        // 若当前合盖授权/XPC 切换正在进行，静默合并重复触发，绝不弹出虚假的“后台辅助服务正在处理其他操作”。
        guard !isClosedLidTransitionInFlight else { return }
        inlineNotice = nil

        let now = uptimeProvider()
        if preserveDeadline, let existingDeadline = currentSession.deadlineUptime, now >= existingDeadline {
            await stop(reason: .expired)
            return
        }

        let nextDeadline: TimeInterval?
        let helperSeconds: Int
        if preserveDeadline {
            nextDeadline = currentSession.deadlineUptime
            if let existingDeadline = currentSession.deadlineUptime {
                helperSeconds = max(60, Int(ceil(existingDeadline - now)))
            } else {
                helperSeconds = 0
            }
        } else {
            let seconds = config.duration.rawValue
            nextDeadline = seconds == 0 ? nil : now + Double(seconds)
            helperSeconds = seconds
        }

        let power = telemetryProvider()
        let closedLidPolicy = preferences.currentClosedLidPolicy
        let attempt = generation
        let wasClosedLid = currentSession.isClosedLidActive
        let wantsClosedLid = config.mode.requiresClosedLidHelper
        let togglingClosedLid = wasClosedLid != wantsClosedLid

        // 零特权模式间切换或更新时长前先校验统一保护规则（降级退出合盖时先归还 Helper 租约再做校验）。
        if !wasClosedLid && !wantsClosedLid,
           let wakeFailure = SleepControlPolicy.validateWakeStart(
               power: power,
               powerScope: preferences.powerScope,
               lowBatteryThreshold: preferences.lowBatteryThreshold
           ) {
            inlineNotice = wakeFailure.uiMessage
            return
        }

        if togglingClosedLid {
            isClosedLidTransitionInFlight = true
        }
        defer {
            if togglingClosedLid {
                isClosedLidTransitionInFlight = false
            }
        }

        var nextSessionID = currentSession.sessionID
        var newlyAcquiredLease: (connection: any SleepOverrideClientSession, sessionID: UUID)?

        // 1. 处理合盖特权层变更（退出合盖 / 升级合盖 / 保持合盖同步策略）
        if wasClosedLid && !wantsClosedLid {
            let restored = await stopClosedLidLeaseOnly(sessionID: currentSession.sessionID, policy: closedLidPolicy)
            if !restored {
                await finishWithRestoreUnconfirmed()
                return
            }
            guard generation == attempt else { return }
            stopLidDisplayMonitoring()

            // 降级到零特权模式后，若当前供电状态已触发保护门槛，则直接有序终止并通知。
            if let wakeFailure = SleepControlPolicy.evaluateWakeProtection(
                power: power,
                powerScope: preferences.powerScope,
                lowBatteryThreshold: preferences.lowBatteryThreshold
            ) {
                performLocalStopSynchronously(reason: wakeFailure)
                return
            }
        } else if !wasClosedLid && wantsClosedLid {
            if let closedLidFailure = SleepControlPolicy.validateClosedLidStart(
                capability: capability,
                power: power,
                policy: closedLidPolicy
            ) {
                inlineNotice = closedLidFailure.uiMessage
                return
            }
            guard !helperLifecycle.isBusy else {
                inlineNotice = WakeTerminationReason.helperBusy.uiMessage
                return
            }
            let installed = await helperLifecycle.prepareForClosedLid()
            guard generation == attempt else { return }
            guard installed else {
                inlineNotice = WakeTerminationReason.helperInstallFailed.uiMessage
                return
            }

            // 每次新获取 Helper 租约均分配全新 UUID，避免「合盖 -> 防闲置 -> 再回合盖」撞上 Helper 历史 endedStatuses。
            let freshLeaseID = UUID()
            let connection = transport.makeLeaseSession()
            do {
                let reply = try await connection.request(
                    .start,
                    token: freshLeaseID,
                    seconds: helperSeconds,
                    policy: closedLidPolicy
                )
                guard generation == attempt else {
                    if reply.status == .active {
                        _ = try? await connection.request(.stop, token: freshLeaseID, seconds: 0, policy: closedLidPolicy)
                    }
                    connection.invalidate()
                    return
                }
                guard reply.status == .active else {
                    connection.invalidate()
                    let reason = SleepControlPolicy.terminationReason(
                        from: reply.status,
                        lowBatteryThreshold: closedLidPolicy.lowBatteryPercent
                    )
                    inlineNotice = reason.uiMessage
                    return
                }
                newlyAcquiredLease = (connection, freshLeaseID)
                nextSessionID = freshLeaseID
            } catch {
                connection.invalidate()
                guard generation == attempt else { return }
                inlineNotice = (error as? HelperClientError)?.errorDescription ?? "无法开启合盖继续运行"
                return
            }
        } else if wasClosedLid && wantsClosedLid, let leaseConnection {
            let updateSeconds = preserveDeadline ? SleepOverridePolicy.preserveDeadlineSeconds : helperSeconds
            do {
                let reply = try await leaseConnection.request(
                    .updatePolicy,
                    token: currentSession.sessionID,
                    seconds: updateSeconds,
                    policy: closedLidPolicy
                )
                guard generation == attempt else { return }
                if reply.status != .active {
                    let reason = SleepControlPolicy.terminationReason(
                        from: reply.status,
                        lowBatteryThreshold: closedLidPolicy.lowBatteryPercent
                    )
                    await terminateFromHelperStatus(reason: reason)
                    return
                }
            } catch {
                guard generation == attempt else { return }
                await handleLeaseDisconnect(expectedSessionID: currentSession.sessionID, attempt: attempt)
                return
            }
        }

        // 2. 更新环境快照、断言与会话元数据
        let snapshot = lidDisplayMonitor.readSnapshot()
        refreshEnvironmentSnapshot(snapshot)

        let desiredKind = SleepControlPolicy.effectiveAssertionKind(
            mode: config.mode,
            closedLidSleepExternalDisplay: config.closedLidSleepExternalDisplay,
            snapshot: snapshot
        )
        let assertionTimeout: Int = if let nextDeadline {
            max(1, Int(ceil(nextDeadline - now)))
        } else {
            0
        }
        let label = config.mode.assertionName
        if !replaceAssertion(kind: desiredKind, name: label, timeoutSeconds: assertionTimeout, forceRecreate: !preserveDeadline) {
            if let acquired = newlyAcquiredLease {
                let stopReply = try? await acquired.connection.request(.stop, token: acquired.sessionID, seconds: 0, policy: closedLidPolicy)
                acquired.connection.invalidate()
                if stopReply?.status == .restoreFailed {
                    await finishWithRestoreUnconfirmed()
                    return
                }
                inlineNotice = WakeTerminationReason.assertionFailed.uiMessage
                return
            }
            if wasClosedLid && !wantsClosedLid {
                // Helper 租约已归还，若新本地断言创建失败则诚实终止会话而非假装仍处于合盖模式。
                performLocalStopSynchronously(reason: .assertionFailed)
                return
            }
            inlineNotice = WakeTerminationReason.assertionFailed.uiMessage
            return
        }

        if let acquired = newlyAcquiredLease {
            bindLeaseConnection(acquired.connection, sessionID: acquired.sessionID, attempt: attempt)
            preferences.hadActiveClosedLidSession = true
        }

        let updatedSession = Session(
            mode: config.mode,
            closedLidSleepExternalDisplay: config.closedLidSleepExternalDisplay,
            deadlineUptime: nextDeadline,
            presetDuration: preserveDeadline ? currentSession.presetDuration : config.duration,
            sessionID: nextSessionID
        )
        syncProcessActivity(for: updatedSession)

        displayClockTick = now
        inlineNotice = nil
        state = .running(updatedSession)

        if updatedSession.isClosedLidActive {
            let shouldResetEdge = !wasClosedLid
                || (currentSession.closedLidSleepExternalDisplay != updatedSession.closedLidSleepExternalDisplay)
            configureLidDisplayMonitoring(
                for: updatedSession,
                initialSnapshot: snapshot,
                resetEdgeTracker: shouldResetEdge
            )
        } else {
            stopLidDisplayMonitoring()
        }
        restartMonitorTasks(for: updatedSession, attempt: attempt)
    }

    /// 供设置页修改统一保护策略（供电范围 / 低电量阈值 / 合盖外接屏息屏）时实时同步到运行中会话与 Helper。
    func syncPreferencesToRunningSession() async {
        guard case .running(let session) = state else { return }

        if !session.isClosedLidActive {
            let power = telemetryProvider()
            if let reason = SleepControlPolicy.evaluateWakeProtection(
                power: power,
                powerScope: preferences.powerScope,
                lowBatteryThreshold: preferences.lowBatteryThreshold
            ) {
                await stop(reason: reason)
            }
            return
        }

        let config = SleepControlSessionConfig(
            mode: .keepAwakeClosedLid,
            closedLidSleepExternalDisplay: preferences.closedLidSleepExternalDisplay,
            duration: session.presetDuration
        )
        await updateRunningSession(to: config, preserveDeadline: true)
    }

    /// 供 Popover 打开或定时唤醒时主动刷新环境快照与运行态会话（覆盖全部 3 种模式的到期与保护校验）。
    func refresh() async {
        refreshEnvironmentSnapshot()
        guard case .running(let session) = state else { return }
        let now = uptimeProvider()
        displayClockTick = now

        if let deadline = session.deadlineUptime, now >= deadline {
            await stop(reason: .expired)
            return
        }

        if !session.isClosedLidActive {
            let power = telemetryProvider()
            if let reason = SleepControlPolicy.evaluateWakeProtection(
                power: power,
                powerScope: preferences.powerScope,
                lowBatteryThreshold: preferences.lowBatteryThreshold
            ) {
                await stop(reason: reason)
            }
            return
        }

        guard let leaseConnection else { return }
        let attempt = generation
        let policy = preferences.currentClosedLidPolicy
        do {
            let reply = try await leaseConnection.request(
                .renew,
                token: session.sessionID,
                seconds: 0,
                policy: policy
            )
            guard generation == attempt else { return }
            if reply.status != .active {
                let reason = SleepControlPolicy.terminationReason(
                    from: reply.status,
                    lowBatteryThreshold: policy.lowBatteryPercent
                )
                await terminateFromHelperStatus(reason: reason)
            }
        } catch {
            guard generation == attempt else { return }
            await handleLeaseDisconnect(expectedSessionID: session.sessionID, attempt: attempt)
        }
    }

    /// 幂等安全停止：任意模式（含合盖继续运行）均彻底归零（无残留模式），并发重复调用复用同一在途停机任务。
    func stop(reason: WakeTerminationReason = .manual) async {
        if let existingStop = inFlightStopTask {
            await existingStop.value
            return
        }
        switch state {
        case .off:
            return
        case .ended, .restorationUnconfirmed:
            if reason == .manual {
                state = .off
            }
            return
        case .starting, .running, .stopping:
            break
        }

        // 零特权本地断言停止无需 XPC，同步一步归零，零延迟、零 .stopping 闪跳。
        if leaseConnection == nil {
            performLocalStopSynchronously(reason: reason)
            return
        }

        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performStop(reason: reason)
            self.inFlightStopTask = nil
        }
        inFlightStopTask = task
        await task.value
    }

    private func performLocalStopSynchronously(reason: WakeTerminationReason) {
        generation &+= 1
        cancelMonitorTasks()
        stopLidDisplayMonitoring()
        releaseActiveAssertion()
        endProcessActivityIfHeld()
        preferences.hadActiveClosedLidSession = false
        inlineNotice = nil
        applyEndedState(reason, notify: reason != .manual)
    }

    /// 供 `AppDelegate.applicationShouldTerminate` 调用的带 2 秒超时兜底退出清理。
    func prepareForTermination(timeout: TimeInterval = 2.0) async {
        guard needsTerminationCleanup else { return }
        let stopTask = Task { @MainActor [weak self] in
            await self?.stop(reason: .manual)
        }
        let timeoutNanos = UInt64(max(0.1, timeout) * 1_000_000_000)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await stopTask.value }
            group.addTask { try? await Task.sleep(nanoseconds: timeoutNanos) }
            await group.next()
            group.cancelAll()
        }
    }

    /// 测试钩子：等待所有在途异步事件任务（息屏触发、重连、遥测/睡眠回调）完成，避免测试依赖 `Task.sleep`。
    func waitForPendingTasks() async {
        while pendingEventTask != nil || displaySleepTask != nil || reconnectTask != nil || inFlightStopTask != nil {
            if let task = pendingEventTask { await task.value }
            if let task = displaySleepTask { await task.value }
            if let task = reconnectTask { await task.value }
            if let task = inFlightStopTask { await task.value }
        }
    }

    /// 供 `PowerSampler` 遥测更新回调触发：低电量或拔电立即生效，不等 10s 心跳。
    func handleTelemetryUpdate() {
        guard case .running(let session) = state else { return }
        let power = telemetryProvider()

        if !session.isClosedLidActive {
            if let wakeFailure = SleepControlPolicy.evaluateWakeProtection(
                power: power,
                powerScope: preferences.powerScope,
                lowBatteryThreshold: preferences.lowBatteryThreshold
            ) {
                scheduleEventTask { [weak self] in
                    await self?.stop(reason: wakeFailure)
                }
            }
            return
        }

        let policy = preferences.currentClosedLidPolicy
        if (policy.acOnly && power.sourceKnown && !power.externalConnected)
            || (power.isExplicitlyOnBattery && power.batteryPercent <= policy.lowBatteryPercent)
            || power.thermal == .critical
        {
            scheduleEventTask { [weak self] in
                await self?.refresh()
            }
        }
    }

    /// 供 `PowerSampler.onSystemWillSleep` 调用：
    /// 零特权保持唤醒期间系统进入睡眠即自动结束，醒来后不再擅自阻止休眠。
    func handleSystemWillSleep() {
        guard case .running(let session) = state else { return }
        if !session.isClosedLidActive {
            scheduleEventTask { [weak self] in
                await self?.stop(reason: .systemSleep)
            }
        } else {
            // 极端情况：外部解除了 SleepDisabled 后系统发生睡眠，同步刷新状态。
            scheduleEventTask { [weak self] in
                await self?.refresh()
            }
        }
    }

    private func scheduleEventTask(_ operation: @escaping @MainActor () async -> Void) {
        let prior = pendingEventTask
        pendingEventGeneration &+= 1
        let eventGen = pendingEventGeneration
        pendingEventTask = Task<Void, Never> { @MainActor [weak self] in
            await prior?.value
            await operation()
            if let self, self.pendingEventGeneration == eventGen {
                self.pendingEventTask = nil
            }
        }
    }

    /// 供 `HelperLifecycleController.beforeUninstall` 协调调用：
    /// 在卸载辅助服务前先有序停止合盖继续运行，绝不触发虚假 `.restorationUnconfirmed`。
    func handleBeforeHelperUninstall() async {
        switch state {
        case .running(let session) where session.isClosedLidActive:
            await stop(reason: .manual)
        case .starting:
            await stop(reason: .manual)
        default:
            break
        }
    }

    /// 供测试或事件监听器注入最新的机盖/显示器快照：
    /// - 始终更新可观察的 `environmentSnapshot`（供 UI 实时展示环境说明）；
    /// - 若正在运行「合盖继续运行」，则按纯策略动态刷新断言、状态文案与外接屏单次息屏边沿。
    func handleDisplayOrLidEvent(_ snapshot: ClosedLidDisplaySnapshot?) {
        guard let snapshot else { return }
        refreshEnvironmentSnapshot(snapshot)

        guard case .running(let session) = state, session.isClosedLidActive else { return }

        // 1. 刷新有效 IOPMAssertion（外接屏常亮仅在合盖 + 有外接屏且未开启息屏时激活）
        let desiredKind = SleepControlPolicy.effectiveAssertionKind(
            mode: session.mode,
            closedLidSleepExternalDisplay: session.closedLidSleepExternalDisplay,
            snapshot: snapshot
        )
        let remaining: Int = if let deadline = session.deadlineUptime {
            max(1, Int(ceil(deadline - uptimeProvider())))
        } else {
            0
        }
        _ = replaceAssertion(
            kind: desiredKind,
            name: session.mode.assertionName,
            timeoutSeconds: remaining,
            forceRecreate: false
        )

        // 2. 更新合盖外接屏行为状态文案与单次息屏边沿触发
        if session.closedLidSleepExternalDisplay {
            if snapshot.lidClosed == false {
                setDisplayStatus(snapshot.externalAvailable ? "合盖时自动息屏外接显示器" : "未连外接屏 · 合盖自动灭内屏")
            } else if snapshot.lidClosed == nil {
                setDisplayStatus("暂时无法读取机盖状态")
            } else if !snapshot.externalAvailable {
                setDisplayStatus("合盖运行中 · 内置屏幕已息屏")
            } else if !snapshot.hasAwakeOnlineDisplay {
                setDisplayStatus("合盖运行中 · 外接显示器已息屏")
            } else {
                setDisplayStatus("合盖运行中 · 外接显示器已唤醒")
            }
            if edgeTracker.shouldTriggerDisplaySleep(for: snapshot) {
                triggerDisplaySleep(attempt: generation)
            }
        } else {
            if snapshot.lidClosed == true {
                if snapshot.externalAvailable {
                    setDisplayStatus(snapshot.displaysAsleep ? "合盖中 · 外接屏当前息屏" : "合盖中 · 外接屏保持常亮")
                } else {
                    setDisplayStatus("合盖运行中 · 内置屏幕已息屏")
                }
            } else {
                setDisplayStatus(snapshot.externalAvailable ? "合盖后保持外接屏常亮" : "合盖后自动灭内屏，后台继续运行")
            }
        }
    }

    // MARK: - 内部清理与恢复

    private func refreshEnvironmentSnapshot(_ snapshot: ClosedLidDisplaySnapshot? = nil) {
        let next = snapshot ?? lidDisplayMonitor.readSnapshot()
        if environmentSnapshot != next {
            environmentSnapshot = next
        }
    }

    private func performStop(reason: WakeTerminationReason) async {
        generation &+= 1
        let attempt = generation

        // 先取消监测与定时器，再发 XPC `.stop`，杜绝重入与倒置竞态。
        cancelMonitorTasks()
        stopLidDisplayMonitoring()
        releaseActiveAssertion()
        endProcessActivityIfHeld()

        let activeLease = leaseConnection
        leaseConnection = nil
        let activeSessionID: UUID? = if case .running(let s) = state { s.sessionID } else { nil }

        if let activeLease {
            state = .stopping
            activeLease.onDisconnect = nil
            let policy = preferences.currentClosedLidPolicy
            let stopID = activeSessionID ?? UUID()
            let reply = try? await activeLease.request(.stop, token: stopID, seconds: 0, policy: policy)
            activeLease.invalidate()
            guard generation == attempt else { return }

            if let reply, reply.status != .restoreFailed, !reply.needsRecovery {
                preferences.hadActiveClosedLidSession = false
                inlineNotice = nil
                applyEndedState(reason, notify: reason != .manual)
            } else {
                applyEndedState(.restoreUnconfirmed, notify: true)
            }
        } else {
            preferences.hadActiveClosedLidSession = false
            inlineNotice = nil
            applyEndedState(reason, notify: reason != .manual)
        }
    }

    private func stopClosedLidLeaseOnly(sessionID: UUID, policy: SleepOverridePolicy) async -> Bool {
        guard let activeLease = leaseConnection else {
            preferences.hadActiveClosedLidSession = false
            return true
        }
        leaseConnection = nil
        activeLease.onDisconnect = nil
        let reply = try? await activeLease.request(.stop, token: sessionID, seconds: 0, policy: policy)
        activeLease.invalidate()
        if let reply, reply.status != .restoreFailed, !reply.needsRecovery {
            preferences.hadActiveClosedLidSession = false
            return true
        }
        return false
    }

    private func terminateFromHelperStatus(reason: WakeTerminationReason) async {
        generation &+= 1
        cancelMonitorTasks()
        stopLidDisplayMonitoring()
        releaseActiveAssertion()
        endProcessActivityIfHeld()
        leaseConnection?.onDisconnect = nil
        leaseConnection?.invalidate()
        leaseConnection = nil
        if reason != .restoreUnconfirmed {
            preferences.hadActiveClosedLidSession = false
        }
        inlineNotice = nil
        applyEndedState(reason, notify: reason != .manual)
    }

    private func finishWithRestoreUnconfirmed() async {
        await terminateFromHelperStatus(reason: .restoreUnconfirmed)
    }

    private func cleanUpFailedStart(
        connection: any SleepOverrideClientSession,
        sessionID: UUID,
        policy: SleepOverridePolicy,
        error: HelperClientError,
        attempt: UInt64
    ) async {
        connection.onDisconnect = nil
        if error == .needsUpdate {
            connection.invalidate()
            guard generation == attempt else { return }
            applyEndedState(.helperNeedsUpdate, notify: false)
            return
        }
        let stopReply = try? await connection.request(.stop, token: sessionID, seconds: 0, policy: policy)
        connection.invalidate()
        guard generation == attempt else { return }
        if stopReply?.status == .restoreFailed {
            applyEndedState(.restoreUnconfirmed, notify: true)
        } else {
            applyEndedState(.helperUnavailable(error.errorDescription ?? "无法连接后台辅助服务"), notify: false)
        }
    }

    private func bindLeaseConnection(
        _ connection: any SleepOverrideClientSession,
        sessionID: UUID,
        attempt: UInt64
    ) {
        leaseConnection?.onDisconnect = nil
        leaseConnection?.invalidate()
        leaseConnection = connection
        connection.onDisconnect = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reconnectGeneration &+= 1
                let gen = self.reconnectGeneration
                self.reconnectTask = Task<Void, Never> { @MainActor [weak self] in
                    guard let self else { return }
                    await self.handleLeaseDisconnect(expectedSessionID: sessionID, attempt: attempt)
                    if self.reconnectGeneration == gen {
                        self.reconnectTask = nil
                    }
                }
            }
        }
    }

    /// 专用长连接意外断开时，在 Helper 5 秒宽限窗内立即用同 `sessionID` 重连一次：
    /// - 若 Helper 仍在等待重连，迁绑新长连接并无缝续约；
    /// - 若 Helper 已重启或已恢复休眠，立即同步结束态并通知用户。
    private func handleLeaseDisconnect(expectedSessionID: UUID, attempt: UInt64) async {
        guard generation == attempt, !isReconnectingLease else { return }
        guard case .running(let session) = state, session.isClosedLidActive, session.sessionID == expectedSessionID else {
            return
        }
        isReconnectingLease = true
        defer { isReconnectingLease = false }

        let policy = preferences.currentClosedLidPolicy
        let freshConnection = transport.makeLeaseSession()
        do {
            let reply = try await freshConnection.request(
                .renew,
                token: expectedSessionID,
                seconds: 0,
                policy: policy
            )
            guard generation == attempt else {
                freshConnection.invalidate()
                return
            }
            if reply.status == .active {
                bindLeaseConnection(freshConnection, sessionID: expectedSessionID, attempt: attempt)
                return
            }
            freshConnection.invalidate()
            let reason = SleepControlPolicy.terminationReason(
                from: reply.status,
                lowBatteryThreshold: policy.lowBatteryPercent
            )
            await terminateFromHelperStatus(reason: reason == .manual ? .disconnected : reason)
        } catch {
            freshConnection.invalidate()
            guard generation == attempt else { return }
            // 再查询一次只读状态确认 Helper 是否已恢复休眠
            if let statusReply = try? await transport.readSleepOverrideStatus(token: expectedSessionID),
               !statusReply.needsRecovery, statusReply.sleepDisabled != true {
                await terminateFromHelperStatus(reason: .disconnected)
            } else {
                await terminateFromHelperStatus(reason: .restoreUnconfirmed)
            }
        }
    }

    private func applyEndedState(_ reason: WakeTerminationReason, notify: Bool) {
        if reason == .manual {
            state = .off
        } else if reason == .restoreUnconfirmed {
            state = .restorationUnconfirmed
        } else {
            state = .ended(reason)
        }
        if notify, let payload = reason.notificationPayload {
            noticeSender(payload.title, payload.body, payload.identifier)
        }
    }

    // MARK: - 断言、App Nap 与事件驱动监测

    @discardableResult
    private func replaceAssertion(
        kind: WakeAssertionKind,
        name: String,
        timeoutSeconds: Int,
        forceRecreate: Bool
    ) -> Bool {
        if !forceRecreate, activeAssertionID != nil, activeAssertionKind == kind, activeAssertionName == name {
            return true
        }
        guard let newID = assertions.create(kind: kind, name: name, timeoutSeconds: timeoutSeconds) else {
            return false
        }
        if let oldID = activeAssertionID {
            assertions.release(oldID)
        }
        activeAssertionID = newID
        activeAssertionKind = kind
        activeAssertionName = name
        return true
    }

    private func releaseActiveAssertion() {
        if let id = activeAssertionID {
            assertions.release(id)
            activeAssertionID = nil
            activeAssertionKind = nil
            activeAssertionName = nil
        }
    }

    /// 仅在存在后台定时/心跳需求时持有 App Nap 豁免凭证（合盖 10s XPC 续约或有限时长到期定时）；
    /// 零特权「持续开启（常开）」完全由内核 `powerd` 的 `IOPMAssertion` 维持，不阻止系统对应用做能效合并。
    private func syncProcessActivity(for session: Session) {
        if session.isClosedLidActive || session.deadlineUptime != nil {
            ensureProcessActivityHeld()
        } else {
            endProcessActivityIfHeld()
        }
    }

    private func ensureProcessActivityHeld() {
        guard processActivityToken == nil else { return }
        processActivityToken = activityManager.beginActivity(reason: "BatteryArchive Sleep Control Session")
    }

    private func endProcessActivityIfHeld() {
        if let token = processActivityToken {
            activityManager.endActivity(token)
            processActivityToken = nil
        }
    }

    private func configureLidDisplayMonitoring(
        for session: Session,
        initialSnapshot: ClosedLidDisplaySnapshot?,
        resetEdgeTracker: Bool
    ) {
        guard session.isClosedLidActive else {
            stopLidDisplayMonitoring()
            return
        }

        if !isLidDisplayMonitoringActive {
            isLidDisplayMonitoringActive = true
            edgeTracker.reset()
            lidDisplayMonitor.start { [weak self] snapshot in
                self?.handleDisplayOrLidEvent(snapshot)
            }
        } else if resetEdgeTracker {
            edgeTracker.reset()
        }

        handleDisplayOrLidEvent(initialSnapshot ?? lidDisplayMonitor.readSnapshot())
    }

    private func stopLidDisplayMonitoring() {
        if isLidDisplayMonitoringActive {
            lidDisplayMonitor.stop()
            isLidDisplayMonitoringActive = false
        }
        displaySleepTask?.cancel()
        displaySleepTask = nil
        isDisplaySleepInFlight = false
        edgeTracker.reset()
        setDisplayStatus(nil)
    }

    private func triggerDisplaySleep(attempt: UInt64) {
        guard !isDisplaySleepInFlight else { return }
        isDisplaySleepInFlight = true
        setDisplayStatus("已请求外接屏息屏")
        let trigger = displaySleepTrigger
        displaySleepTask = Task { @MainActor [weak self] in
            let ok = await trigger.requestDisplaySleep()
            guard let self else { return }
            self.isDisplaySleepInFlight = false
            self.displaySleepTask = nil
            guard self.generation == attempt else { return }
            if !ok {
                self.setDisplayStatus("macOS 未接受息屏请求")
            }
        }
    }

    private func setDisplayStatus(_ value: String?) {
        if displayStatus != value {
            displayStatus = value
        }
    }

    private func restartMonitorTasks(for session: Session, attempt: UInt64) {
        cancelMonitorTasks()

        if session.isClosedLidActive || session.deadlineUptime != nil {
            let renewInterval = renewIntervalSeconds
            monitorTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self, self.generation == attempt else { return }
                    let now = self.uptimeProvider()
                    let nextWait: TimeInterval
                    if let deadline = session.deadlineUptime {
                        let remaining = deadline - now
                        if remaining <= 0 {
                            await self.stop(reason: .expired)
                            return
                        }
                        nextWait = session.isClosedLidActive ? min(renewInterval, remaining) : remaining
                    } else if session.isClosedLidActive {
                        nextWait = renewInterval
                    } else {
                        return
                    }

                    let sleepNanos = UInt64(max(0.05, nextWait) * 1_000_000_000)
                    do {
                        try await Task.sleep(nanoseconds: sleepNanos)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, self.generation == attempt else { return }
                    await self.refresh()
                }
            }
        }

        // 仅在有限时长会话且存在可见 UI（Popover/主窗口）期间按分钟边界刷新 displayClockTick；
        // 后台无可见界面时保持 0 次额外唤醒，打开界面瞬间由 setUISurfaceVisible 立即同步最新刻度。
        restartUIMinuteTickTask(for: session, attempt: attempt)
    }

    private func restartUIMinuteTickTask(for session: Session, attempt: UInt64) {
        uiMinuteTickTask?.cancel()
        uiMinuteTickTask = nil

        guard !visibleUISurfaces.isEmpty, let deadline = session.deadlineUptime else { return }
        uiMinuteTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == attempt else { return }
                let now = self.uptimeProvider()
                self.displayClockTick = now
                let remaining = deadline - now
                guard remaining > 0 else { return }
                let mod = remaining.truncatingRemainder(dividingBy: 60)
                let step = mod > 0.5 ? mod : min(60, remaining)
                let sleepNanos = UInt64(max(1.0, step) * 1_000_000_000)
                do {
                    try await Task.sleep(nanoseconds: sleepNanos)
                } catch {
                    return
                }
            }
        }
    }

    private func cancelMonitorTasks() {
        monitorTask?.cancel()
        monitorTask = nil
        uiMinuteTickTask?.cancel()
        uiMinuteTickTask = nil
    }
}

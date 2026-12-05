import AppKit
import Foundation
import SwiftUI
import TelemetryCore
import Testing
@testable import BatteryArchive

/// 休眠控制（Sleep Control Option B）全链路自动化测试：
/// 全部通过注入的纯内存 Stub 完成，绝不触碰本机真实 `powerd`、`IOPMAssertion` 或 XPC Helper。
@Suite struct SleepControlTests {
    // MARK: - Test Doubles

    private final class FakeWakeAssertions: WakeAssertionManaging, @unchecked Sendable {
        struct Record: Equatable {
            let id: UInt32
            let kind: WakeAssertionKind
            let name: String
            let timeoutSeconds: Int
        }

        private let lock = NSLock()
        private var nextID: UInt32 = 100
        private var _created: [Record] = []
        private var _activeIDs: Set<UInt32> = []
        private var _shouldFail = false

        var created: [Record] { lock.withLock { _created } }
        var activeIDs: Set<UInt32> { lock.withLock { _activeIDs } }
        var activeKinds: [WakeAssertionKind] {
            lock.withLock {
                _created.filter { _activeIDs.contains($0.id) }.map(\.kind)
            }
        }
        var activeNames: [String] {
            lock.withLock {
                _created.filter { _activeIDs.contains($0.id) }.map(\.name)
            }
        }
        var shouldFail: Bool {
            get { lock.withLock { _shouldFail } }
            set { lock.withLock { _shouldFail = newValue } }
        }

        func create(kind: WakeAssertionKind, name: String, timeoutSeconds: Int) -> UInt32? {
            lock.withLock {
                guard !_shouldFail else { return nil }
                nextID += 1
                let id = nextID
                _created.append(Record(id: id, kind: kind, name: name, timeoutSeconds: timeoutSeconds))
                _activeIDs.insert(id)
                return id
            }
        }

        func release(_ id: UInt32) {
            lock.withLock {
                _ = _activeIDs.remove(id)
            }
        }
    }

    private final class FakeProcessActivity: ProcessActivityManaging, @unchecked Sendable {
        private let lock = NSLock()
        private var _beginCount = 0
        private var _activeCount = 0

        var beginCount: Int { lock.withLock { _beginCount } }
        var activeCount: Int { lock.withLock { _activeCount } }

        func beginActivity(reason: String) -> NSObjectProtocol {
            lock.withLock {
                _beginCount += 1
                _activeCount += 1
            }
            return NSObject()
        }

        func endActivity(_ token: NSObjectProtocol) {
            lock.withLock {
                _activeCount -= 1
            }
        }
    }

    private final class FakeDisplaySleepTrigger: DisplaySleepTriggering, @unchecked Sendable {
        private let lock = NSLock()
        private var _triggerCount = 0
        private var _succeed = true

        var triggerCount: Int { lock.withLock { _triggerCount } }
        var succeed: Bool {
            get { lock.withLock { _succeed } }
            set { lock.withLock { _succeed = newValue } }
        }

        func requestDisplaySleep() async -> Bool {
            let shouldSucceed = lock.withLock {
                _triggerCount += 1
                return _succeed
            }
            return shouldSucceed
        }
    }

    @MainActor
    private final class FakeLidDisplayMonitor: LidDisplayEventMonitoring {
        var snapshot = ClosedLidDisplaySnapshot(
            lidClosed: false,
            internalAvailable: true,
            externalAvailable: false,
            onlineDisplayCount: 1,
            displaysAsleep: false
        )
        private var onChange: (@MainActor (ClosedLidDisplaySnapshot) -> Void)?
        private(set) var startCount = 0
        private(set) var stopCount = 0

        func readSnapshot() -> ClosedLidDisplaySnapshot { snapshot }

        func start(onChange: @escaping @MainActor (ClosedLidDisplaySnapshot) -> Void) {
            startCount += 1
            self.onChange = onChange
        }

        func stop() {
            stopCount += 1
            onChange = nil
        }

        func push(_ next: ClosedLidDisplaySnapshot) {
            snapshot = next
            onChange?(next)
        }
    }

    private final class FakeLeaseSession: SleepOverrideClientSession, @unchecked Sendable {
        private let lock = NSLock()
        private var _onDisconnect: (@Sendable () -> Void)?
        private var _requests: [(SleepOverrideAction, UUID, Int, SleepOverridePolicy)] = []
        private var _invalidated = false
        private let handler: @Sendable (SleepOverrideAction, UUID, Int, SleepOverridePolicy) async throws -> SleepOverrideReply

        var onDisconnect: (@Sendable () -> Void)? {
            get { lock.withLock { _onDisconnect } }
            set { lock.withLock { _onDisconnect = newValue } }
        }
        var requests: [(SleepOverrideAction, UUID, Int, SleepOverridePolicy)] { lock.withLock { _requests } }
        var invalidated: Bool { lock.withLock { _invalidated } }

        init(handler: @escaping @Sendable (SleepOverrideAction, UUID, Int, SleepOverridePolicy) async throws -> SleepOverrideReply) {
            self.handler = handler
        }

        func request(
            _ action: SleepOverrideAction,
            token: UUID,
            seconds: Int,
            policy: SleepOverridePolicy
        ) async throws -> SleepOverrideReply {
            lock.withLock { _requests.append((action, token, seconds, policy)) }
            return try await handler(action, token, seconds, policy)
        }

        func invalidate() {
            lock.withLock { _invalidated = true }
        }

        func simulateUnexpectedDisconnect() {
            let cb = lock.withLock { _onDisconnect }
            cb?()
        }
    }

    private final class FakeTransport: SleepOverrideTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sessions: [FakeLeaseSession] = []
        private var _requestHandler: @Sendable (SleepOverrideAction, UUID, Int, SleepOverridePolicy) async throws -> SleepOverrideReply
        private var _statusReply = SleepOverrideReply(status: .stopped, sleepDisabled: false, needsRecovery: false)

        var sessions: [FakeLeaseSession] { lock.withLock { _sessions } }
        var requestHandler: @Sendable (SleepOverrideAction, UUID, Int, SleepOverridePolicy) async throws -> SleepOverrideReply {
            get { lock.withLock { _requestHandler } }
            set { lock.withLock { _requestHandler = newValue } }
        }
        var statusReply: SleepOverrideReply {
            get { lock.withLock { _statusReply } }
            set { lock.withLock { _statusReply = newValue } }
        }

        init(
            requestHandler: @escaping @Sendable (SleepOverrideAction, UUID, Int, SleepOverridePolicy) async throws -> SleepOverrideReply = { action, token, _, _ in
                switch action {
                case .start, .renew, .updatePolicy:
                    return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
                case .stop, .status:
                    return SleepOverrideReply(status: .stopped, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
                }
            }
        ) {
            self._requestHandler = requestHandler
        }

        func makeLeaseSession() -> any SleepOverrideClientSession {
            let session = FakeLeaseSession { [weak self] action, token, seconds, policy in
                guard let self else { throw HelperClientError.disconnected }
                let handler = self.requestHandler
                return try await handler(action, token, seconds, policy)
            }
            lock.withLock { _sessions.append(session) }
            return session
        }

        func readSleepOverrideStatus(token: UUID) async throws -> SleepOverrideReply {
            statusReply
        }
    }

    private final class StubHelperOps: HelperLifecycleOps, @unchecked Sendable {
        private let lock = NSLock()
        private var _installOk = true
        private var _uninstallOk = true
        private var _installedState: InstalledHelperState = .current
        private var _uninstallCount = 0

        var installOk: Bool {
            get { lock.withLock { _installOk } }
            set { lock.withLock { _installOk = newValue } }
        }
        var installedState: InstalledHelperState {
            get { lock.withLock { _installedState } }
            set { lock.withLock { _installedState = newValue } }
        }
        var uninstallCount: Int { lock.withLock { _uninstallCount } }

        func installOrUpdate() async -> Bool { installOk }
        func installForClosedLid() async -> Bool { installOk }
        func uninstall() async -> Bool {
            lock.withLock { _uninstallCount += 1 }
            return lock.withLock { _uninstallOk }
        }
        func installedHelperState() async -> InstalledHelperState { installedState }
    }

    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _now: TimeInterval = 1_000
        var now: TimeInterval {
            get { lock.withLock { _now } }
            set { lock.withLock { _now = newValue } }
        }
    }

    private final class TelemetryBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: PowerTelemetryInput
        init(_ value: PowerTelemetryInput) { self._value = value }
        var value: PowerTelemetryInput {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    @MainActor
    private func makePreferences() -> (SleepControlPreferences, UserDefaults, String) {
        let suite = "com.batteryarchive.tests.sleepcontrol.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (SleepControlPreferences(defaults: defaults), defaults, suite)
    }

    // MARK: - 1. 硬件判定、模式契约、统一偏好持久化与旧版迁移

    @Test func hardwareCapabilityAndAvailableModesDistinguishDesktopFromMacBooks() {
        let macBook = HardwareWakeCapability(hasInternalBattery: true, hasClamshellSensor: true)
        #expect(macBook.supportsClosedLid == true)
        #expect(macBook.unsupportedClosedLidReason == nil)
        #expect(SleepControlMode.availableModes(for: macBook) == [.preventIdle, .keepDisplayOn, .keepAwakeClosedLid])

        let desktop = HardwareWakeCapability(hasInternalBattery: false, hasClamshellSensor: false)
        #expect(desktop.supportsClosedLid == false)
        #expect(desktop.unsupportedClosedLidReason?.contains("台式") == true)
        #expect(SleepControlMode.availableModes(for: desktop) == [.preventIdle, .keepDisplayOn])

        let noClamshell = HardwareWakeCapability(hasInternalBattery: true, hasClamshellSensor: false)
        #expect(noClamshell.supportsClosedLid == false)
        #expect(SleepControlMode.availableModes(for: noClamshell) == [.preventIdle, .keepDisplayOn])

        // 1-Click 快捷模式绝不包含特权合盖模式
        #expect(QuickWakeMode.allCases == [.preventIdle, .keepDisplayOn])
        #expect(QuickWakeMode(mode: .preventIdle) == .preventIdle)
        #expect(QuickWakeMode(mode: .keepDisplayOn) == .keepDisplayOn)
        #expect(QuickWakeMode(mode: .keepAwakeClosedLid) == nil)
        #expect(SleepControlMode.preventIdle.requiresClosedLidHelper == false)
        #expect(SleepControlMode.keepDisplayOn.requiresClosedLidHelper == false)
        #expect(SleepControlMode.keepAwakeClosedLid.requiresClosedLidHelper == true)

        // 全部 3 种模式的断言名称必须为纯 ASCII 且准确
        #expect(SleepControlMode.preventIdle.assertionName == "Prevent Idle Sleep")
        #expect(SleepControlMode.keepDisplayOn.assertionName == "Keep Display On")
        #expect(SleepControlMode.keepAwakeClosedLid.assertionName == "Closed-Lid Mode")
        for mode in SleepControlMode.allCases {
            let allASCII = mode.assertionName.allSatisfy(\.isASCII)
            #expect(allASCII)
        }
    }

    @MainActor
    @Test func preferencesPersistAcrossReloadAndClampUnifiedLowBatteryThreshold() {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 初装默认值（默认持续开启 / 常开、插电与离电、统一 20% 保护、外接屏默认不息屏）
        #expect(prefs.defaultQuickMode == .preventIdle)
        #expect(prefs.defaultDuration == .indefinite)
        #expect(prefs.closedLidSleepExternalDisplay == false)
        #expect(prefs.powerScope == .batteryAndAC)
        #expect(prefs.isACOnly == false)
        #expect(prefs.lowBatteryThreshold == 20)
        #expect(prefs.hadActiveClosedLidSession == false)
        #expect(prefs.currentClosedLidPolicy == SleepOverridePolicy(acOnly: false, lowBatteryPercent: 20))
        #expect(prefs.makeQuickSessionConfig() == SleepControlSessionConfig(
            mode: .preventIdle,
            closedLidSleepExternalDisplay: false,
            duration: .indefinite
        ))

        // 修改并验证统一低电量保护上下限钳制（15...30%，不可关闭）
        prefs.defaultQuickMode = .keepDisplayOn
        prefs.defaultDuration = .twoHours
        prefs.closedLidSleepExternalDisplay = true
        prefs.powerScope = .acOnly
        prefs.lowBatteryThreshold = 0
        #expect(prefs.lowBatteryThreshold == 15)
        prefs.lowBatteryThreshold = 5
        #expect(prefs.lowBatteryThreshold == 15)
        prefs.lowBatteryThreshold = 50
        #expect(prefs.lowBatteryThreshold == 30)
        prefs.lowBatteryThreshold = 25
        prefs.hadActiveClosedLidSession = true

        #expect(prefs.isACOnly == true)
        #expect(prefs.currentClosedLidPolicy == SleepOverridePolicy(acOnly: true, lowBatteryPercent: 25))
        #expect(prefs.makeQuickSessionConfig(duration: .halfHour) == SleepControlSessionConfig(
            mode: .keepDisplayOn,
            closedLidSleepExternalDisplay: true,
            duration: .halfHour
        ))

        let reloaded = SleepControlPreferences(defaults: defaults)
        #expect(reloaded.defaultQuickMode == .keepDisplayOn)
        #expect(reloaded.defaultDuration == .twoHours)
        #expect(reloaded.closedLidSleepExternalDisplay == true)
        #expect(reloaded.powerScope == .acOnly)
        #expect(reloaded.lowBatteryThreshold == 25)
        #expect(reloaded.hadActiveClosedLidSession == true)
    }

    @MainActor
    @Test func legacyUserDefaultsMigrateCleanlyAndYieldToNewKeys() {
        // Case A: legacy WakeACOnly + ClosedLidLowBatteryThreshold + sleepDisplays + display mode
        do {
            let suite = "com.batteryarchive.tests.migration.a.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set("display", forKey: SleepControlPreferences.Key.legacyDefaultMode)
            defaults.set(true, forKey: SleepControlPreferences.Key.legacyWakeACOnly)
            defaults.set(false, forKey: SleepControlPreferences.Key.legacyClosedLidACOnly)
            defaults.set(25, forKey: SleepControlPreferences.Key.legacyClosedLidLowBatteryThreshold)
            defaults.set("sleepDisplays", forKey: SleepControlPreferences.Key.legacyClosedLidDisplay)

            let prefs = SleepControlPreferences(defaults: defaults)
            #expect(prefs.defaultQuickMode == .keepDisplayOn)
            #expect(prefs.powerScope == .acOnly)
            #expect(prefs.lowBatteryThreshold == 25)
            #expect(prefs.closedLidSleepExternalDisplay == true)
        }

        // Case B: legacy ClosedLidACOnly (wakeACOnly=false) + out-of-range ClosedLid threshold + non-sleep display mode
        do {
            let suite = "com.batteryarchive.tests.migration.b.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set("systemIdle", forKey: SleepControlPreferences.Key.legacyDefaultMode)
            defaults.set(false, forKey: SleepControlPreferences.Key.legacyWakeACOnly)
            defaults.set(true, forKey: SleepControlPreferences.Key.legacyClosedLidACOnly)
            defaults.set(5, forKey: SleepControlPreferences.Key.legacyClosedLidLowBatteryThreshold)
            defaults.set("externalDisplay", forKey: SleepControlPreferences.Key.legacyClosedLidDisplay)

            let prefs = SleepControlPreferences(defaults: defaults)
            #expect(prefs.defaultQuickMode == .preventIdle)
            #expect(prefs.powerScope == .acOnly)
            #expect(prefs.lowBatteryThreshold == 15)
            #expect(prefs.closedLidSleepExternalDisplay == false)
        }

        // Case C: only legacyWakeLowBatteryThreshold present (0 -> default 20; 28 -> 28; 10 -> clamped 15)
        do {
            let suite = "com.batteryarchive.tests.migration.c1.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set(0, forKey: SleepControlPreferences.Key.legacyWakeLowBatteryThreshold)
            let prefs = SleepControlPreferences(defaults: defaults)
            #expect(prefs.lowBatteryThreshold == 20)
            #expect(prefs.powerScope == .batteryAndAC)
        }
        do {
            let suite = "com.batteryarchive.tests.migration.c2.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set(28, forKey: SleepControlPreferences.Key.legacyWakeLowBatteryThreshold)
            let prefs = SleepControlPreferences(defaults: defaults)
            #expect(prefs.lowBatteryThreshold == 28)
        }
        do {
            let suite = "com.batteryarchive.tests.migration.c3.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set(10, forKey: SleepControlPreferences.Key.legacyWakeLowBatteryThreshold)
            let prefs = SleepControlPreferences(defaults: defaults)
            #expect(prefs.lowBatteryThreshold == 15)
        }

        // Case D: new keys always take precedence over legacy keys
        do {
            let suite = "com.batteryarchive.tests.migration.d.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set("display", forKey: SleepControlPreferences.Key.legacyDefaultMode)
            defaults.set(true, forKey: SleepControlPreferences.Key.legacyWakeACOnly)
            defaults.set(30, forKey: SleepControlPreferences.Key.legacyClosedLidLowBatteryThreshold)
            defaults.set("sleepDisplays", forKey: SleepControlPreferences.Key.legacyClosedLidDisplay)

            defaults.set(QuickWakeMode.preventIdle.rawValue, forKey: SleepControlPreferences.Key.defaultQuickMode)
            defaults.set(SleepControlPowerScope.batteryAndAC.rawValue, forKey: SleepControlPreferences.Key.powerScope)
            defaults.set(18, forKey: SleepControlPreferences.Key.lowBatteryThreshold)
            defaults.set(false, forKey: SleepControlPreferences.Key.closedLidSleepExternalDisplay)

            let prefs = SleepControlPreferences(defaults: defaults)
            #expect(prefs.defaultQuickMode == .preventIdle)
            #expect(prefs.powerScope == .batteryAndAC)
            #expect(prefs.lowBatteryThreshold == 18)
            #expect(prefs.closedLidSleepExternalDisplay == false)
        }
    }

    // MARK: - 2. 全部 8 种 macOS 场景纯策略测试（断言选择、边沿息屏、环境说明、保护摘要）

    @Test func allEightMacOSScenariosAssertionSelectionAndEdgeTriggeredSleep() {
        let openNoExt = ClosedLidDisplaySnapshot(lidClosed: false, internalAvailable: true, externalAvailable: false, onlineDisplayCount: 1, displaysAsleep: false)
        let closedNoExt = ClosedLidDisplaySnapshot(lidClosed: true, internalAvailable: false, externalAvailable: false, onlineDisplayCount: 0, displaysAsleep: false)
        let openWithExt = ClosedLidDisplaySnapshot(lidClosed: false, internalAvailable: true, externalAvailable: true, onlineDisplayCount: 2, displaysAsleep: false)
        let closedExtAwake = ClosedLidDisplaySnapshot(lidClosed: true, internalAvailable: false, externalAvailable: true, onlineDisplayCount: 1, displaysAsleep: false)
        let closedExtAsleep = ClosedLidDisplaySnapshot(lidClosed: true, internalAvailable: false, externalAvailable: true, onlineDisplayCount: 1, displaysAsleep: true)
        let closedInternalOnlyHypothetical = ClosedLidDisplaySnapshot(lidClosed: true, internalAvailable: true, externalAvailable: false, onlineDisplayCount: 1, displaysAsleep: false)

        // 1. 无在线显示器时 displaysAsleep 必须为 true，hasAwakeOnlineDisplay 必须为 false
        #expect(closedNoExt.displaysAsleep == true)
        #expect(closedNoExt.hasAwakeOnlineDisplay == false)

        // 2. 全部组合下的有效 IOPMAssertion 类型
        for snapshot in [openNoExt, closedNoExt, openWithExt, closedExtAwake, closedExtAsleep] {
            for sleepExt in [false, true] {
                #expect(SleepControlPolicy.effectiveAssertionKind(
                    mode: .preventIdle,
                    closedLidSleepExternalDisplay: sleepExt,
                    snapshot: snapshot
                ) == .preventUserIdleSystemSleep)

                #expect(SleepControlPolicy.effectiveAssertionKind(
                    mode: .keepDisplayOn,
                    closedLidSleepExternalDisplay: sleepExt,
                    snapshot: snapshot
                ) == .preventUserIdleDisplaySleep)
            }
        }

        // 合盖继续运行：仅在「合盖 + 已连外接屏 + 未开启合盖息屏外接屏」时持有 Display 断言
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, snapshot: openNoExt) == .preventUserIdleSystemSleep)
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, snapshot: closedNoExt) == .preventUserIdleSystemSleep)
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, snapshot: openWithExt) == .preventUserIdleSystemSleep)
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, snapshot: closedExtAwake) == .preventUserIdleDisplaySleep)
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, snapshot: closedExtAsleep) == .preventUserIdleDisplaySleep)

        // 开启「合盖时息屏外接屏」后，合盖继续运行始终持有 System 断言（绝不阻止息屏）
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: true, snapshot: openNoExt) == .preventUserIdleSystemSleep)
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: true, snapshot: closedNoExt) == .preventUserIdleSystemSleep)
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: true, snapshot: openWithExt) == .preventUserIdleSystemSleep)
        #expect(SleepControlPolicy.effectiveAssertionKind(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: true, snapshot: closedExtAwake) == .preventUserIdleSystemSleep)

        // 3. 外接屏息屏边沿检测：开 -> 合且有亮着的外接屏仅触发一次；手动唤醒不打断；重开再合才再次触发
        var edge = ClosedLidDisplayEdgeTracker()
        #expect(edge.shouldTriggerDisplaySleep(for: openWithExt) == false)
        #expect(edge.shouldTriggerDisplaySleep(for: closedExtAwake) == true)
        #expect(edge.shouldTriggerDisplaySleep(for: closedExtAsleep) == false)
        #expect(edge.shouldTriggerDisplaySleep(for: closedExtAwake) == false)
        #expect(edge.shouldTriggerDisplaySleep(for: openWithExt) == false)
        #expect(edge.shouldTriggerDisplaySleep(for: closedExtAwake) == true)

        // 4. 无外接显示器（无论是 0 在线屏还是假设的仅内屏在线）永不触发息屏
        var noDisplayEdge = ClosedLidDisplayEdgeTracker()
        #expect(noDisplayEdge.shouldTriggerDisplaySleep(for: openNoExt) == false)
        #expect(noDisplayEdge.shouldTriggerDisplaySleep(for: closedNoExt) == false)
        var internalOnlyEdge = ClosedLidDisplayEdgeTracker()
        #expect(internalOnlyEdge.shouldTriggerDisplaySleep(for: openNoExt) == false)
        #expect(internalOnlyEdge.shouldTriggerDisplaySleep(for: closedInternalOnlyHypothetical) == false)

        // 5. 机盖状态未知时不触发
        var unknownLidEdge = ClosedLidDisplayEdgeTracker()
        let unknownLid = ClosedLidDisplaySnapshot(lidClosed: nil, internalAvailable: false, externalAvailable: true, onlineDisplayCount: 1, displaysAsleep: false)
        #expect(unknownLidEdge.shouldTriggerDisplaySleep(for: unknownLid) == false)
    }

    @Test func scenarioHintsCoverDesktopAndAllEightMacOSCombinations() {
        let macBook = HardwareWakeCapability(hasInternalBattery: true, hasClamshellSensor: true)
        let desktop = HardwareWakeCapability(hasInternalBattery: false, hasClamshellSensor: false)

        let acPower = PowerTelemetryInput(sourceKnown: true, batteryPercent: 85, externalConnected: true, isCharging: false, thermal: .nominal)
        let batteryPower = PowerTelemetryInput(sourceKnown: true, batteryPercent: 70, externalConnected: false, isCharging: false, thermal: .nominal)
        let unknownPower = PowerTelemetryInput(sourceKnown: false, batteryPercent: 0, externalConnected: false, isCharging: false, thermal: .nominal)

        // 1. 台式 Mac：无合盖概念，合盖模式给出不支持原因
        let desktopIdle = SleepControlPolicy.scenarioHint(
            mode: .preventIdle, isRunning: false, capability: desktop,
            power: acPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
        )
        let desktopDisplayRunning = SleepControlPolicy.scenarioHint(
            mode: .keepDisplayOn, isRunning: true, capability: desktop,
            power: acPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
        )
        let desktopClosedLid = SleepControlPolicy.scenarioHint(
            mode: .keepAwakeClosedLid, isRunning: false, capability: desktop,
            power: acPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
        )
        #expect(!desktopIdle.contains("合盖"))
        #expect(desktopDisplayRunning.contains("常亮"))
        #expect(desktopClosedLid.contains("台式"))

        // 2. MacBook 无外接屏（插电 & 离电 × 待机 & 运行）：零特权必须诚实提示无外接屏合盖仍休眠
        for power in [acPower, batteryPower] {
            for running in [false, true] {
                let idleHint = SleepControlPolicy.scenarioHint(
                    mode: .preventIdle, isRunning: running, capability: macBook,
                    power: power, externalDisplayConnected: false, closedLidSleepExternalDisplay: false
                )
                let displayHint = SleepControlPolicy.scenarioHint(
                    mode: .keepDisplayOn, isRunning: running, capability: macBook,
                    power: power, externalDisplayConnected: false, closedLidSleepExternalDisplay: false
                )
                #expect(idleHint.contains("合盖仍会休眠"))
                #expect(displayHint.contains("合盖仍会休眠"))
                if power == batteryPower {
                    #expect(idleHint.contains("离电"))
                    #expect(displayHint.contains("离电"))
                }

                // 合盖继续运行 + 无外接屏：灭内屏、后台运行（运行中提醒散热）
                let closedLidHint = SleepControlPolicy.scenarioHint(
                    mode: .keepAwakeClosedLid, isRunning: running, capability: macBook,
                    power: power, externalDisplayConnected: false, closedLidSleepExternalDisplay: false
                )
                #expect(closedLidHint.contains("灭内屏"))
                #expect(closedLidHint.contains("后台"))
                if running {
                    #expect(closedLidHint.contains("散热"))
                }
            }
        }

        // 3. MacBook 插电 + 外接屏：零特权诚实提示系统原生合盖模式；合盖模式按外接屏息屏开关准确区分
        for running in [false, true] {
            let acExtIdle = SleepControlPolicy.scenarioHint(
                mode: .preventIdle, isRunning: running, capability: macBook,
                power: acPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
            )
            let acExtDisplay = SleepControlPolicy.scenarioHint(
                mode: .keepDisplayOn, isRunning: running, capability: macBook,
                power: acPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
            )
            #expect(acExtIdle.contains("原生合盖模式"))
            #expect(acExtDisplay.contains("原生合盖模式"))
            #expect(acExtDisplay.contains("外接屏常亮"))

            let acExtClosedKeepOn = SleepControlPolicy.scenarioHint(
                mode: .keepAwakeClosedLid, isRunning: running, capability: macBook,
                power: acPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
            )
            let acExtClosedSleep = SleepControlPolicy.scenarioHint(
                mode: .keepAwakeClosedLid, isRunning: running, capability: macBook,
                power: acPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: true
            )
            #expect(acExtClosedKeepOn.contains("外接屏") && acExtClosedKeepOn.contains("常亮"))
            #expect(acExtClosedSleep.contains("息屏外接屏"))
        }

        // 4. MacBook 离电 + 外接屏：零特权明确提示离电合盖仍会休眠并引导「合盖运行」；合盖模式区分常亮与息屏
        for running in [false, true] {
            let batExtIdle = SleepControlPolicy.scenarioHint(
                mode: .preventIdle, isRunning: running, capability: macBook,
                power: batteryPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
            )
            let batExtDisplay = SleepControlPolicy.scenarioHint(
                mode: .keepDisplayOn, isRunning: running, capability: macBook,
                power: batteryPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
            )
            #expect(batExtIdle.contains("离电合盖仍会休眠"))
            #expect(batExtIdle.contains("合盖运行"))
            #expect(batExtDisplay.contains("离电合盖仍会休眠"))
            #expect(batExtDisplay.contains("合盖运行"))

            let batExtClosedKeepOn = SleepControlPolicy.scenarioHint(
                mode: .keepAwakeClosedLid, isRunning: running, capability: macBook,
                power: batteryPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: false
            )
            let batExtClosedSleep = SleepControlPolicy.scenarioHint(
                mode: .keepAwakeClosedLid, isRunning: running, capability: macBook,
                power: batteryPower, externalDisplayConnected: true, closedLidSleepExternalDisplay: true
            )
            #expect(batExtClosedKeepOn.contains("离电") && batExtClosedKeepOn.contains("外接屏常亮"))
            #expect(batExtClosedSleep.contains("离电") && batExtClosedSleep.contains("息屏外接屏"))
        }

        // 5. 电源状态未知兜底：全部模式与外接屏组合均返回清晰非空中文文案
        for mode in SleepControlMode.allCases {
            for ext in [false, true] {
                for sleepExt in [false, true] {
                    let hint = SleepControlPolicy.scenarioHint(
                        mode: mode, isRunning: false, capability: macBook,
                        power: unknownPower, externalDisplayConnected: ext, closedLidSleepExternalDisplay: sleepExt
                    )
                    #expect(!hint.isEmpty)
                }
            }
        }
    }

    @MainActor
    @Test func protectionSummaryMatchesRealPreferencesAndThermalFlag() {
        #expect(SleepControlPolicy.protectionSummary(powerScope: .acOnly, lowBatteryThreshold: 20, includesThermal: false) == "仅外接电源 · 拔电自动恢复")
        #expect(SleepControlPolicy.protectionSummary(powerScope: .acOnly, lowBatteryThreshold: 20, includesThermal: true) == "仅外接电源 · 拔电或过热自动恢复")
        #expect(SleepControlPolicy.protectionSummary(powerScope: .batteryAndAC, lowBatteryThreshold: 25, includesThermal: false) == "插电/离电可用 · ≤25% 自动恢复")
        #expect(SleepControlPolicy.protectionSummary(powerScope: .batteryAndAC, lowBatteryThreshold: 15, includesThermal: true) == "插电/离电可用 · ≤15% 或过热自动恢复")
        // 越界阈值自动钳制到 15...30
        #expect(SleepControlPolicy.protectionSummary(powerScope: .batteryAndAC, lowBatteryThreshold: 5, includesThermal: false) == "插电/离电可用 · ≤15% 自动恢复")
        #expect(SleepControlPolicy.protectionSummary(powerScope: .batteryAndAC, lowBatteryThreshold: 40, includesThermal: true) == "插电/离电可用 · ≤30% 或过热自动恢复")

        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in }
        )

        prefs.powerScope = .batteryAndAC
        prefs.lowBatteryThreshold = 25
        #expect(controller.protectionSummary(for: .preventIdle) == "插电/离电可用 · ≤25% 自动恢复")
        #expect(controller.protectionSummary(for: .keepAwakeClosedLid) == "插电/离电可用 · ≤25% 或过热自动恢复")

        prefs.powerScope = .acOnly
        #expect(controller.protectionSummary(for: .keepDisplayOn) == "仅外接电源 · 拔电自动恢复")
        #expect(controller.protectionSummary(for: .keepAwakeClosedLid) == "仅外接电源 · 拔电或过热自动恢复")
    }

    // MARK: - 3. 三模式互斥生命周期、零残留停止与热切换

    @MainActor
    @Test func threeModesStartMutuallyExclusivelyAndStopWithZeroResidual() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let assertions = FakeWakeAssertions()
        let activity = FakeProcessActivity()
        let transport = FakeTransport()
        let clock = ClockBox()
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: transport,
            assertions: assertions,
            activityManager: activity,
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in },
            uptimeProvider: { clock.now }
        )

        var transitions: [SleepControlController.State] = []
        controller.onStateChange = {
            transitions.append(controller.state)
        }

        // 1. 启动「防闲置休眠」（30 分钟）：零 .starting/.stopping 闪跳、纯 ASCII 断言名
        await controller.start(mode: .preventIdle, duration: .halfHour)
        #expect(transitions.count == 1)
        #expect(transitions.first?.isActive == true)
        #expect(controller.activeSession?.mode == .preventIdle)
        #expect(controller.isClosedLidActive == false)
        #expect(controller.menuBarIndicator == .keepAwake)
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(assertions.activeNames == ["Prevent Idle Sleep"])
        #expect(activity.activeCount == 1)
        #expect(prefs.hadActiveClosedLidSession == false)
        #expect(controller.activeSession?.statusLabel(at: clock.now).contains("30 分钟") == true)

        transitions.removeAll()
        await controller.stop(reason: .manual)
        #expect(transitions == [.off])
        #expect(assertions.activeIDs.isEmpty)
        #expect(activity.activeCount == 0)

        // 2. 启动「保持屏幕常亮」（持续开启）：零 .starting/.stopping 闪跳，且不持有 App Nap 豁免凭证
        transitions.removeAll()
        await controller.start(mode: .keepDisplayOn, duration: .indefinite)
        #expect(transitions.count == 1)
        #expect(controller.activeSession?.mode == .keepDisplayOn)
        #expect(controller.menuBarIndicator == .keepAwake)
        #expect(assertions.activeKinds == [.preventUserIdleDisplaySleep])
        #expect(assertions.activeNames == ["Keep Display On"])
        #expect(activity.activeCount == 0)

        transitions.removeAll()
        await controller.stop(reason: .manual)
        #expect(transitions == [.off])
        #expect(assertions.activeIDs.isEmpty)
        #expect(activity.activeCount == 0)

        // 3. 启动「合盖继续运行」并停止 -> 必须彻底回到 .off（绝不残留 .preventIdle 或 .keepDisplayOn）
        await controller.start(mode: .keepAwakeClosedLid, duration: .oneHour)
        #expect(controller.activeSession?.mode == .keepAwakeClosedLid)
        #expect(controller.isClosedLidActive == true)
        #expect(controller.menuBarIndicator == .closedLid)
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(assertions.activeNames == ["Closed-Lid Mode"])
        #expect(activity.activeCount == 1)
        #expect(prefs.hadActiveClosedLidSession == true)
        #expect(transport.sessions.count == 1)

        await controller.stop(reason: .manual)
        #expect(controller.state == .off)
        #expect(controller.activeSession == nil)
        #expect(controller.isActive == false)
        #expect(controller.isClosedLidActive == false)
        #expect(controller.menuBarIndicator == .none)
        #expect(assertions.activeIDs.isEmpty)
        #expect(activity.activeCount == 0)
        #expect(prefs.hadActiveClosedLidSession == false)
        #expect(transport.sessions.first?.invalidated == true)
        #expect(transport.sessions.first?.requests.last?.0 == .stop)

        // 4. 从「保持屏幕常亮」热切至「合盖继续运行」后再 stop() -> 同样必须彻底归零到 .off
        await controller.start(mode: .keepDisplayOn, duration: .oneHour)
        await controller.updateRunningSession(to: .init(mode: .keepAwakeClosedLid, duration: .oneHour), preserveDeadline: true)
        #expect(controller.activeSession?.mode == .keepAwakeClosedLid)
        await controller.stop(reason: .manual)
        #expect(controller.state == .off)
        #expect(controller.activeSession == nil)
        #expect(assertions.activeIDs.isEmpty)
        #expect(activity.activeCount == 0)

        // 5. 零特权定时到期通过 refresh() 正常终结并释放全部资源
        await controller.start(mode: .preventIdle, duration: .halfHour)
        clock.now += 1800
        await controller.refresh()
        #expect(controller.state == .ended(.expired))
        #expect(assertions.activeIDs.isEmpty)
        #expect(activity.activeCount == 0)
        #expect(controller.menuBarIndicator == .none)
    }

    @MainActor
    @Test func hotSwitchBetweenZeroPrivModesPreservesDeadlineAndHasZeroFlash() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let assertions = FakeWakeAssertions()
        let activity = FakeProcessActivity()
        let clock = ClockBox()
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: FakeTransport(),
            assertions: assertions,
            activityManager: activity,
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: false, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in },
            uptimeProvider: { clock.now }
        )

        var transitions: [SleepControlController.State] = []
        controller.onStateChange = {
            transitions.append(controller.state)
        }

        await controller.start(mode: .preventIdle, duration: .oneHour)
        let originalDeadline = controller.activeSession?.deadlineUptime
        #expect(originalDeadline == 4_600)

        // 推进 5 分钟后热切 .preventIdle -> .keepDisplayOn
        clock.now += 300
        transitions.removeAll()
        await controller.updateRunningSession(
            to: .init(mode: .keepDisplayOn, duration: .twoHours),
            preserveDeadline: true
        )
        #expect(transitions.count == 1)
        let allActiveAfterDisplay = transitions.allSatisfy(\.isActive)
        #expect(allActiveAfterDisplay)
        #expect(controller.activeSession?.mode == .keepDisplayOn)
        #expect(controller.activeSession?.deadlineUptime == originalDeadline)
        #expect(assertions.activeKinds == [.preventUserIdleDisplaySleep])
        #expect(assertions.activeNames == ["Keep Display On"])
        #expect(assertions.activeIDs.count == 1)
        #expect(activity.activeCount == 1)

        // 再热切 .keepDisplayOn -> .preventIdle
        transitions.removeAll()
        await controller.updateRunningSession(
            to: .init(mode: .preventIdle, duration: .fourHours),
            preserveDeadline: true
        )
        #expect(transitions.count == 1)
        let allActiveAfterIdle = transitions.allSatisfy(\.isActive)
        #expect(allActiveAfterIdle)
        #expect(controller.activeSession?.mode == .preventIdle)
        #expect(controller.activeSession?.deadlineUptime == originalDeadline)
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(assertions.activeNames == ["Prevent Idle Sleep"])
        #expect(assertions.activeIDs.count == 1)
        #expect(activity.activeCount == 1)

        await controller.stop(reason: .manual)
    }

    @MainActor
    @Test func hotSwitchBetweenKeepDisplayOnClosedLidAndPreventIdlePreservesDeadlineAndAllocatesFreshLeaseUUID() async throws {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let assertions = FakeWakeAssertions()
        let activity = FakeProcessActivity()
        let transport = FakeTransport()
        let clock = ClockBox()
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: transport,
            assertions: assertions,
            activityManager: activity,
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 85, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in },
            uptimeProvider: { clock.now }
        )

        // 1. 先开「保持屏幕常亮」（1 小时）
        await controller.start(mode: .keepDisplayOn, duration: .oneHour)
        let originalDeadline = try #require(controller.activeSession?.deadlineUptime)
        let initialSessionID = try #require(controller.activeSession?.sessionID)
        #expect(controller.isClosedLidActive == false)
        #expect(prefs.hadActiveClosedLidSession == false)

        // 2. 热切至「合盖继续运行」（保留 deadline，分配全新租约 UUID）
        clock.now += 600
        await controller.updateRunningSession(
            to: .init(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, duration: .oneHour),
            preserveDeadline: true
        )
        let firstClosedLidID = try #require(controller.activeSession?.sessionID)
        #expect(firstClosedLidID != initialSessionID)
        #expect(controller.activeSession?.mode == .keepAwakeClosedLid)
        #expect(controller.isClosedLidActive == true)
        #expect(controller.menuBarIndicator == .closedLid)
        #expect(controller.activeSession?.deadlineUptime == originalDeadline)
        #expect(prefs.hadActiveClosedLidSession == true)
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(assertions.activeNames == ["Closed-Lid Mode"])
        #expect(transport.sessions.count == 1)
        #expect(transport.sessions[0].requests.first?.0 == .start)
        #expect(transport.sessions[0].requests.first?.1 == firstClosedLidID)

        // 3. 热切降级至「防闲置休眠」（释放 Helper 租约，SleepDisabled=0，保留本地断言与 deadline）
        await controller.updateRunningSession(
            to: .init(mode: .preventIdle, duration: .oneHour),
            preserveDeadline: true
        )
        #expect(controller.isActive == true)
        #expect(controller.activeSession?.mode == .preventIdle)
        #expect(controller.isClosedLidActive == false)
        #expect(controller.menuBarIndicator == .keepAwake)
        #expect(controller.activeSession?.deadlineUptime == originalDeadline)
        #expect(prefs.hadActiveClosedLidSession == false)
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(assertions.activeNames == ["Prevent Idle Sleep"])
        #expect(activity.activeCount == 1)
        #expect(transport.sessions[0].invalidated == true)
        #expect(transport.sessions[0].requests.last?.0 == .stop)
        #expect(transport.sessions[0].requests.last?.1 == firstClosedLidID)

        // 4. 再次切回「合盖继续运行」必须分配与上次不同的全新租约 UUID（避免撞上 Helper endedStatuses）
        await controller.updateRunningSession(
            to: .init(mode: .keepAwakeClosedLid, duration: .oneHour),
            preserveDeadline: true
        )
        let secondClosedLidID = try #require(controller.activeSession?.sessionID)
        #expect(secondClosedLidID != firstClosedLidID)
        #expect(controller.activeSession?.deadlineUptime == originalDeadline)
        #expect(transport.sessions.count == 2)

        await controller.stop(reason: .manual)
        #expect(controller.state == .off)
        #expect(activity.activeCount == 0)
    }

    @MainActor
    @Test func hotSwitchToClosedLidFailurePreservesKeepDisplayOnAndSetsInlineNotice() async throws {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let ops = StubHelperOps()
        let transport = FakeTransport()
        let assertions = FakeWakeAssertions()
        let telemetry = TelemetryBox(.init(
            sourceKnown: true, batteryPercent: 85, externalConnected: true, isCharging: false, thermal: .nominal
        ))
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: ops),
            transport: transport,
            assertions: assertions,
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { telemetry.value },
            noticeSender: { _, _, _ in }
        )

        await controller.start(mode: .keepDisplayOn, duration: .oneHour)
        let originalSession = try #require(controller.activeSession)

        // 1. Helper 授权/安装失败 -> 完整保留原「保持屏幕常亮」会话并给出 inlineNotice
        ops.installOk = false
        await controller.updateRunningSession(to: .init(mode: .keepAwakeClosedLid, duration: .oneHour), preserveDeadline: true)
        #expect(controller.activeSession == originalSession)
        #expect(controller.isClosedLidActive == false)
        #expect(prefs.hadActiveClosedLidSession == false)
        #expect(assertions.activeKinds == [.preventUserIdleDisplaySleep])
        #expect(controller.inlineNotice == WakeTerminationReason.helperInstallFailed.uiMessage)

        // 2. Helper 返回被其他进程占用 (.occupied) -> 保留原会话并给出 inlineNotice
        ops.installOk = true
        transport.requestHandler = { action, _, _, _ in
            if action == .start {
                return SleepOverrideReply(status: .occupied, activeSessionID: nil, sleepDisabled: true, needsRecovery: false)
            }
            return SleepOverrideReply(status: .stopped, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
        }
        await controller.updateRunningSession(to: .init(mode: .keepAwakeClosedLid, duration: .oneHour), preserveDeadline: true)
        #expect(controller.activeSession == originalSession)
        #expect(controller.inlineNotice == WakeTerminationReason.occupied.uiMessage)

        // 3. 系统高热压力 (.serious) 前置校验拦截 -> 保留原会话并给出 inlineNotice
        telemetry.value = .init(sourceKnown: true, batteryPercent: 85, externalConnected: true, isCharging: false, thermal: .serious)
        await controller.updateRunningSession(to: .init(mode: .keepAwakeClosedLid, duration: .oneHour), preserveDeadline: true)
        #expect(controller.activeSession == originalSession)
        #expect(controller.inlineNotice == WakeTerminationReason.thermalProtection.uiMessage)

        await controller.stop(reason: .manual)
    }

    @MainActor
    @Test func duplicateClosedLidSwitchWhileAuthorizingCoalescesWithoutStaleHelperBusyNotice() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        final class GatedHelperOps: HelperLifecycleOps, @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Bool, Never>?
            private var _installCalls = 0
            var installCalls: Int { lock.withLock { _installCalls } }
            private func hasContinuation() -> Bool { lock.withLock { continuation != nil } }

            func installOrUpdate() async -> Bool { await installForClosedLid() }
            func installForClosedLid() async -> Bool {
                lock.withLock { _installCalls += 1 }
                return await withCheckedContinuation { cont in
                    lock.withLock { continuation = cont }
                }
            }
            func uninstall() async -> Bool { true }
            func installedHelperState() async -> InstalledHelperState { .needsUpdate }
            func waitUntilPrompting() async {
                while !hasContinuation() { await Task.yield() }
            }
            func finishAuthorization(_ ok: Bool) {
                let cont = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume(returning: ok)
            }
        }

        let gatedOps = GatedHelperOps()
        let helper = HelperLifecycleController(ops: gatedOps)
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: helper,
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 85, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in }
        )

        // 1. 先开启「保持屏幕常亮」
        await controller.start(mode: .keepDisplayOn, duration: .indefinite)
        #expect(controller.isActive == true)

        // 2. 发起热切至「合盖继续运行」（停留在管理员授权阶段）
        let targetConfig = SleepControlSessionConfig(
            mode: .keepAwakeClosedLid,
            closedLidSleepExternalDisplay: false,
            duration: .indefinite
        )
        let first = Task { @MainActor in
            await controller.updateRunningSession(to: targetConfig, preserveDeadline: true)
        }
        await gatedOps.waitUntilPrompting()
        #expect(controller.isClosedLidTransitionInFlight == true)

        // 3. 在授权未完成期间重复触发 -> 静默合并，绝不弹出 helperBusy 报错
        await controller.updateRunningSession(to: targetConfig, preserveDeadline: true)
        #expect(controller.inlineNotice == nil)
        #expect(gatedOps.installCalls == 1)

        // 4. 管理员授权完成后，切换成功且无残留 inlineNotice
        gatedOps.finishAuthorization(true)
        await first.value
        #expect(controller.isClosedLidTransitionInFlight == false)
        #expect(controller.isClosedLidActive == true)
        #expect(controller.activeSession?.mode == .keepAwakeClosedLid)
        #expect(controller.inlineNotice == nil)

        await controller.stop(reason: .manual)
    }

    // MARK: - 4. 统一电源保护（全 3 模式供电范围 + 统一低电量阈值）与控制器端到端场景

    @MainActor
    @Test func unifiedACOnlyScopeBlocksStartAndStopsRunningSessionAcrossAllThreeModes() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        prefs.powerScope = .acOnly

        let telemetry = TelemetryBox(.init(
            sourceKnown: true, batteryPercent: 80, externalConnected: false, isCharging: false, thermal: .nominal
        ))
        var notices: [(String, String, String)] = []
        let transport = FakeTransport { action, token, _, policy in
            switch action {
            case .start, .updatePolicy:
                return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
            case .renew:
                if policy.acOnly && !telemetry.value.externalConnected {
                    return SleepOverrideReply(status: .acDisconnected, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
                }
                return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
            case .stop, .status:
                return SleepOverrideReply(status: .stopped, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
            }
        }

        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: transport,
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { telemetry.value },
            noticeSender: { notices.append(($0, $1, $2)) }
        )

        // 1. 离电状态下启动全部 3 种模式均被拒绝
        await controller.start(mode: .preventIdle, duration: .indefinite)
        #expect(controller.state == .ended(.acDisconnected(closedLid: false)))
        await controller.start(mode: .keepDisplayOn, duration: .indefinite)
        #expect(controller.state == .ended(.acDisconnected(closedLid: false)))
        await controller.start(mode: .keepAwakeClosedLid, duration: .indefinite)
        #expect(controller.state == .ended(.acDisconnected(closedLid: true)))

        // 2. 插电启动后拔电 -> 全部 3 种模式均立即停止并发送通知
        for mode in SleepControlMode.allCases {
            telemetry.value = .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal)
            await controller.start(mode: mode, duration: .indefinite)
            #expect(controller.activeSession?.mode == mode)

            let priorNoticeCount = notices.count
            telemetry.value = .init(sourceKnown: true, batteryPercent: 80, externalConnected: false, isCharging: false, thermal: .nominal)
            controller.handleTelemetryUpdate()
            await controller.waitForPendingTasks()

            #expect(controller.state == .ended(.acDisconnected(closedLid: mode.requiresClosedLidHelper)))
            #expect(notices.count == priorNoticeCount + 1)
            #expect(prefs.hadActiveClosedLidSession == false)
        }
    }

    @MainActor
    @Test func unifiedLowBatteryThresholdProtectsAllThreeModesAndSyncsToRunningSession() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        prefs.powerScope = .batteryAndAC
        prefs.lowBatteryThreshold = 25

        let telemetry = TelemetryBox(.init(
            sourceKnown: true, batteryPercent: 25, externalConnected: false, isCharging: false, thermal: .nominal
        ))
        var notices: [(String, String, String)] = []
        let transport = FakeTransport { action, token, _, policy in
            switch action {
            case .start, .updatePolicy:
                return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
            case .renew:
                if telemetry.value.isExplicitlyOnBattery && telemetry.value.batteryPercent <= policy.lowBatteryPercent {
                    return SleepOverrideReply(status: .lowBattery, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
                }
                return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
            case .stop, .status:
                return SleepOverrideReply(status: .stopped, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
            }
        }

        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: transport,
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { telemetry.value },
            noticeSender: { notices.append(($0, $1, $2)) }
        )

        // 1. 离电且电量 <= 25% 时，全部 3 种模式均被拦截
        for mode in SleepControlMode.allCases {
            await controller.start(mode: mode, duration: .indefinite)
            #expect(controller.state == .ended(.lowBattery(threshold: 25, closedLid: mode.requiresClosedLidHelper)))
        }

        // 2. 离电运行期间电量跌至阈值 -> 全部 3 种模式均自动停止并推送通知
        for mode in SleepControlMode.allCases {
            telemetry.value = .init(sourceKnown: true, batteryPercent: 60, externalConnected: false, isCharging: false, thermal: .nominal)
            await controller.start(mode: mode, duration: .indefinite)
            #expect(controller.activeSession?.mode == mode)

            let priorNoticeCount = notices.count
            telemetry.value = .init(sourceKnown: true, batteryPercent: 25, externalConnected: false, isCharging: false, thermal: .nominal)
            controller.handleTelemetryUpdate()
            await controller.waitForPendingTasks()

            #expect(controller.state == .ended(.lowBattery(threshold: 25, closedLid: mode.requiresClosedLidHelper)))
            #expect(notices.count == priorNoticeCount + 1)
        }

        // 3. 运行中调高阈值并调用 syncPreferencesToRunningSession：
        //    - 零特权模式立即触发保护停止
        telemetry.value = .init(sourceKnown: true, batteryPercent: 28, externalConnected: false, isCharging: false, thermal: .nominal)
        await controller.start(mode: .keepDisplayOn, duration: .indefinite)
        #expect(controller.isActive == true)
        prefs.lowBatteryThreshold = 30
        await controller.syncPreferencesToRunningSession()
        #expect(controller.state == .ended(.lowBattery(threshold: 30, closedLid: false)))

        //    - 合盖继续运行模式通过 .updatePolicy 实时同步新策略到 Helper（保留原 deadline）
        telemetry.value = .init(sourceKnown: true, batteryPercent: 90, externalConnected: true, isCharging: false, thermal: .nominal)
        await controller.start(mode: .keepAwakeClosedLid, duration: .oneHour)
        prefs.lowBatteryThreshold = 20
        await controller.syncPreferencesToRunningSession()
        let lastHelperRequest = transport.sessions.last?.requests.last
        #expect(lastHelperRequest?.0 == .updatePolicy)
        #expect(lastHelperRequest?.2 == SleepOverridePolicy.preserveDeadlineSeconds)
        #expect(lastHelperRequest?.3.lowBatteryPercent == 20)
        await controller.stop(reason: .manual)
    }

    @MainActor
    @Test func closedLidExternalDisplayKeepAwakeVsEdgeSleepAndNoExternalNeverSleeps() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let assertions = FakeWakeAssertions()
        let sleepTrigger = FakeDisplaySleepTrigger()
        let monitor = FakeLidDisplayMonitor()
        let telemetry = TelemetryBox(.init(
            sourceKnown: true, batteryPercent: 90, externalConnected: true, isCharging: false, thermal: .nominal
        ))

        let openWithExt = ClosedLidDisplaySnapshot(lidClosed: false, internalAvailable: true, externalAvailable: true, onlineDisplayCount: 2, displaysAsleep: false)
        let closedExtAwake = ClosedLidDisplaySnapshot(lidClosed: true, internalAvailable: false, externalAvailable: true, onlineDisplayCount: 1, displaysAsleep: false)
        let openNoExt = ClosedLidDisplaySnapshot(lidClosed: false, internalAvailable: true, externalAvailable: false, onlineDisplayCount: 1, displaysAsleep: false)
        let closedNoExt = ClosedLidDisplaySnapshot(lidClosed: true, internalAvailable: false, externalAvailable: false, onlineDisplayCount: 0, displaysAsleep: false)

        monitor.snapshot = openNoExt

        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: FakeTransport(),
            assertions: assertions,
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: sleepTrigger,
            lidDisplayMonitor: monitor,
            telemetryProvider: { telemetry.value },
            noticeSender: { _, _, _ in }
        )

        // 0. 即使在 .off 态，refresh() 与事件注入也实时更新 environmentSnapshot 与 scenarioHint
        #expect(controller.hasExternalDisplay == false)
        #expect(controller.scenarioHint(for: .preventIdle).contains("无外接屏"))
        monitor.snapshot = openWithExt
        await controller.refresh()
        #expect(controller.hasExternalDisplay == true)
        #expect(controller.scenarioHint(for: .preventIdle).contains("原生合盖模式"))

        // 1. 有外接屏 + closedLidSleepExternalDisplay == false：
        //    开盖持有 System 断言；合盖切换为 Display 断言保持外接屏常亮，且绝不调用 pmset displaysleepnow
        await controller.start(.init(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, duration: .oneHour))
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(sleepTrigger.triggerCount == 0)

        monitor.push(closedExtAwake)
        await controller.waitForPendingTasks()
        #expect(assertions.activeKinds == [.preventUserIdleDisplaySleep])
        #expect(sleepTrigger.triggerCount == 0)

        monitor.push(openWithExt)
        await controller.waitForPendingTasks()
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        await controller.stop(reason: .manual)

        // 2. 有外接屏 + closedLidSleepExternalDisplay == true：
        //    开盖 -> 合盖单次触发息屏；合盖期间手动唤醒外接屏不重复息屏；修改无关保护阈值也不重置边沿；重新开盖再合盖才再触发一次
        prefs.closedLidSleepExternalDisplay = true
        await controller.start(.init(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: true, duration: .oneHour))
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(sleepTrigger.triggerCount == 0)

        monitor.push(closedExtAwake)
        await controller.waitForPendingTasks()
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(sleepTrigger.triggerCount == 1)

        // 手动按键唤醒外接屏（机盖仍闭合） -> 绝不重复息屏
        monitor.push(closedExtAwake)
        await controller.waitForPendingTasks()
        #expect(sleepTrigger.triggerCount == 1)

        // 调整统一低电量阈值并同步 -> 不得重置 edgeTracker 导致再次息屏
        prefs.lowBatteryThreshold = 25
        await controller.syncPreferencesToRunningSession()
        await controller.waitForPendingTasks()
        #expect(sleepTrigger.triggerCount == 1)

        // 重新开盖再合盖 -> 允许再次单次息屏
        monitor.push(openWithExt)
        monitor.push(closedExtAwake)
        await controller.waitForPendingTasks()
        #expect(sleepTrigger.triggerCount == 2)
        await controller.stop(reason: .manual)

        // 3. 无外接屏 + closedLidSleepExternalDisplay == true：
        //    合盖后 onlineDisplayCount == 0，绝不调用 pmset displaysleepnow
        let countBeforeNoExt = sleepTrigger.triggerCount
        monitor.snapshot = openNoExt
        await controller.start(.init(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: true, duration: .oneHour))
        monitor.push(closedNoExt)
        await controller.waitForPendingTasks()
        #expect(assertions.activeKinds == [.preventUserIdleSystemSleep])
        #expect(sleepTrigger.triggerCount == countBeforeNoExt)
        await controller.stop(reason: .manual)
    }

    // MARK: - 5. 保留的安全与可靠性不变量

    @MainActor
    @Test func uninstallHookStopsClosedLidGracefullyAndLeavesZeroPrivRunning() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let ops = StubHelperOps()
        let helper = HelperLifecycleController(ops: ops)
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: helper,
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in }
        )
        helper.beforeUninstall = { await controller.handleBeforeHelperUninstall() }

        // 1. 合盖继续运行期间移除 Helper -> 先有序 stop 再卸载，绝不产生 .restorationUnconfirmed
        await controller.start(mode: .keepAwakeClosedLid, duration: .indefinite)
        #expect(controller.isClosedLidActive == true)
        let removed = await helper.remove()
        #expect(removed == true)
        #expect(ops.uninstallCount == 1)
        #expect(controller.state == .off)
        #expect(prefs.hadActiveClosedLidSession == false)

        // 2. 零特权模式运行期间调用 handleBeforeHelperUninstall -> 不误停零特权会话
        await controller.start(mode: .preventIdle, duration: .indefinite)
        await controller.handleBeforeHelperUninstall()
        #expect(controller.activeSession?.mode == .preventIdle)
        await controller.stop(reason: .manual)
    }

    @MainActor
    @Test func systemSleepAutoEndsZeroPrivModes() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 60, externalConnected: false, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in }
        )

        for mode in [SleepControlMode.preventIdle, .keepDisplayOn] {
            await controller.start(mode: mode, duration: .indefinite)
            #expect(controller.activeSession?.mode == mode)
            controller.handleSystemWillSleep()
            await controller.waitForPendingTasks()
            #expect(controller.state == .ended(.systemSleep))
        }
    }

    @MainActor
    @Test func launchRecoveryCheckHandlesConfirmedAndUnconfirmedRestores() async {
        // 1. Helper 确认已自动恢复休眠 -> 清标志、显示 recoveryNotice、发送通知
        do {
            let (prefs, defaults, suite) = makePreferences()
            defer { defaults.removePersistentDomain(forName: suite) }
            prefs.hadActiveClosedLidSession = true

            var notices: [(String, String, String)] = []
            let transport = FakeTransport()
            transport.statusReply = SleepOverrideReply(status: .stopped, sleepDisabled: false, needsRecovery: false)

            let controller = SleepControlController(
                preferences: prefs,
                capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
                helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
                transport: transport,
                assertions: FakeWakeAssertions(),
                activityManager: FakeProcessActivity(),
                displaySleepTrigger: FakeDisplaySleepTrigger(),
                lidDisplayMonitor: FakeLidDisplayMonitor(),
                telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
                noticeSender: { notices.append(($0, $1, $2)) },
                helperDiskPresenceChecker: { true }
            )

            await controller.checkPreviousSessionRecoveryOnLaunch()
            #expect(prefs.hadActiveClosedLidSession == false)
            #expect(controller.recoveryNotice?.contains("自动恢复") == true)
            #expect(notices.count == 1)
        }

        // 2. Helper 仍报告 needsRecovery / sleepDisabled == true -> 进入 .restorationUnconfirmed
        do {
            let (prefs, defaults, suite) = makePreferences()
            defer { defaults.removePersistentDomain(forName: suite) }
            prefs.hadActiveClosedLidSession = true

            let transport = FakeTransport()
            transport.statusReply = SleepOverrideReply(status: .restoreFailed, sleepDisabled: true, needsRecovery: true)

            let controller = SleepControlController(
                preferences: prefs,
                capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
                helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
                transport: transport,
                assertions: FakeWakeAssertions(),
                activityManager: FakeProcessActivity(),
                displaySleepTrigger: FakeDisplaySleepTrigger(),
                lidDisplayMonitor: FakeLidDisplayMonitor(),
                telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
                noticeSender: { _, _, _ in },
                helperDiskPresenceChecker: { true }
            )

            await controller.checkPreviousSessionRecoveryOnLaunch()
            #expect(controller.state == .restorationUnconfirmed)
            #expect(prefs.hadActiveClosedLidSession == true)
        }
    }

    @MainActor
    @Test func leaseDisconnectReconnectsSeamlesslyOrFallsBackCleanly() async throws {
        // 1. 断连后在宽限期内重连成功 (.active) -> 迁绑新长连接无缝保持运行
        do {
            let (prefs, defaults, suite) = makePreferences()
            defer { defaults.removePersistentDomain(forName: suite) }

            let transport = FakeTransport { action, token, _, _ in
                switch action {
                case .start, .renew:
                    return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
                default:
                    return SleepOverrideReply(status: .stopped, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
                }
            }
            let controller = SleepControlController(
                preferences: prefs,
                capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
                helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
                transport: transport,
                assertions: FakeWakeAssertions(),
                activityManager: FakeProcessActivity(),
                displaySleepTrigger: FakeDisplaySleepTrigger(),
                lidDisplayMonitor: FakeLidDisplayMonitor(),
                telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
                noticeSender: { _, _, _ in }
            )

            await controller.start(mode: .keepAwakeClosedLid, duration: .indefinite)
            let firstSession = try #require(transport.sessions.first)
            firstSession.simulateUnexpectedDisconnect()
            for _ in 0..<200 where transport.sessions.count < 2 {
                await Task.yield()
                await controller.waitForPendingTasks()
                try? await Task.sleep(for: .milliseconds(5))
            }
            await controller.waitForPendingTasks()
            #expect(transport.sessions.count == 2)
            #expect(controller.isClosedLidActive == true)
            #expect(prefs.hadActiveClosedLidSession == true)
            await controller.stop(reason: .manual)
        }

        // 2. Helper 重启后返回 .interrupted -> 同步进入 .ended(.externalRestore)
        do {
            let (prefs, defaults, suite) = makePreferences()
            defer { defaults.removePersistentDomain(forName: suite) }

            let transport = FakeTransport { action, token, _, _ in
                switch action {
                case .start:
                    return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
                case .renew:
                    return SleepOverrideReply(status: .interrupted, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
                default:
                    return SleepOverrideReply(status: .stopped, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
                }
            }
            let controller = SleepControlController(
                preferences: prefs,
                capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
                helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
                transport: transport,
                assertions: FakeWakeAssertions(),
                activityManager: FakeProcessActivity(),
                displaySleepTrigger: FakeDisplaySleepTrigger(),
                lidDisplayMonitor: FakeLidDisplayMonitor(),
                telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
                noticeSender: { _, _, _ in }
            )

            await controller.start(mode: .keepAwakeClosedLid, duration: .indefinite)
            let firstSession = try #require(transport.sessions.first)
            firstSession.simulateUnexpectedDisconnect()
            for _ in 0..<200 where controller.isClosedLidActive {
                await Task.yield()
                await controller.waitForPendingTasks()
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(controller.state == .ended(.externalRestore))
            #expect(prefs.hadActiveClosedLidSession == false)
        }

        // 3. 重连抛错，只读 status 确认已恢复 -> .ended(.disconnected)；若仍未恢复 -> .restorationUnconfirmed
        for (statusReply, expectedState) in [
            (
                SleepOverrideReply(status: .stopped, sleepDisabled: false, needsRecovery: false),
                SleepControlController.State.ended(.disconnected)
            ),
            (
                SleepOverrideReply(status: .restoreFailed, sleepDisabled: true, needsRecovery: true),
                SleepControlController.State.restorationUnconfirmed
            ),
        ] {
            let (prefs, defaults, suite) = makePreferences()
            defer { defaults.removePersistentDomain(forName: suite) }

            let transport = FakeTransport { action, token, _, _ in
                switch action {
                case .start:
                    return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
                case .renew:
                    throw HelperClientError.disconnected
                default:
                    return SleepOverrideReply(status: .stopped, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
                }
            }
            transport.statusReply = statusReply

            let controller = SleepControlController(
                preferences: prefs,
                capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
                helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
                transport: transport,
                assertions: FakeWakeAssertions(),
                activityManager: FakeProcessActivity(),
                displaySleepTrigger: FakeDisplaySleepTrigger(),
                lidDisplayMonitor: FakeLidDisplayMonitor(),
                telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
                noticeSender: { _, _, _ in }
            )

            await controller.start(mode: .keepAwakeClosedLid, duration: .indefinite)
            let firstSession = try #require(transport.sessions.first)
            firstSession.simulateUnexpectedDisconnect()
            for _ in 0..<200 where controller.isClosedLidActive {
                await Task.yield()
                await controller.waitForPendingTasks()
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(controller.state == expectedState)
        }
    }

    @MainActor
    @Test func terminationCleanupOnlyInterceptsActiveOrTransitionalStates() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let ops = StubHelperOps()
        ops.installOk = false
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: ops),
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 80, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in }
        )

        #expect(controller.needsTerminationCleanup == false)
        await controller.start(mode: .keepAwakeClosedLid, duration: .indefinite)
        #expect(controller.state == .ended(.helperInstallFailed))
        #expect(controller.needsTerminationCleanup == false)

        await controller.start(mode: .preventIdle, duration: .halfHour)
        #expect(controller.needsTerminationCleanup == true)
        await controller.prepareForTermination(timeout: 1.0)
        #expect(controller.state == .off)
        #expect(controller.needsTerminationCleanup == false)

        ops.installOk = true
        await controller.start(mode: .keepAwakeClosedLid, duration: .oneHour)
        #expect(controller.needsTerminationCleanup == true)
        await controller.prepareForTermination(timeout: 1.0)
        #expect(controller.state == .off)
        #expect(controller.needsTerminationCleanup == false)
        #expect(prefs.hadActiveClosedLidSession == false)
    }

    // MARK: - 6. 默认 312pt Popover 布局回归与 Option B 视觉 QA 渲染

    @MainActor
    @Test func popoverSleepControlFitsExactly312ptAcrossAllStates() async throws {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let clock = ClockBox()
        let monitor = FakeLidDisplayMonitor()
        monitor.snapshot = ClosedLidDisplaySnapshot(
            lidClosed: false,
            internalAvailable: true,
            externalAvailable: false,
            onlineDisplayCount: 1,
            displaysAsleep: false
        )
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: monitor,
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 88, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in },
            uptimeProvider: { clock.now }
        )

        @discardableResult
        func verifySize(_ view: some View) -> NSSize {
            let host = NSHostingController(rootView: view)
            host.sizingOptions = .preferredContentSize
            let size = host.view.fittingSize
            #expect(size.width == 312)
            #expect(size.height > 20)
            return size
        }

        // 1. 折叠空闲态与折叠零特权运行态必须 0px 高度完全一致（无任何抖动）
        let collapsedOffSize = verifySize(SleepControlPopoverSection(sleepControl: controller, expanded: false).padding(.horizontal, 14).frame(width: 312))
        let expandedNoExtOffSize = verifySize(SleepControlPopoverSection(sleepControl: controller, expanded: true).padding(.horizontal, 14).frame(width: 312))
        #expect(expandedNoExtOffSize.height > collapsedOffSize.height)

        for mode in [SleepControlMode.preventIdle, .keepDisplayOn] {
            await controller.start(mode: mode, duration: .indefinite)
            let collapsedWakeRunningSize = verifySize(SleepControlPopoverSection(sleepControl: controller, expanded: false).padding(.horizontal, 14).frame(width: 312))
            #expect(abs(collapsedWakeRunningSize.height - collapsedOffSize.height) < 0.5)
            await controller.stop(reason: .manual)
        }

        // 2. 无外接屏展开态：OFF / 防闲置 / 屏幕常亮 / 合盖继续运行（含常开与定时）必须 0px 高度完全一致
        for (mode, duration) in [
            (SleepControlMode.preventIdle, WakeDuration.indefinite),
            (.keepDisplayOn, .indefinite),
            (.keepDisplayOn, .oneHour),
            (.keepAwakeClosedLid, .fourHours),
        ] {
            await controller.start(mode: mode, duration: duration)
            let expandedRunningSize = verifySize(SleepControlPopoverSection(sleepControl: controller, expanded: true).padding(.horizontal, 14).frame(width: 312))
            #expect(abs(expandedRunningSize.height - expandedNoExtOffSize.height) < 0.5)
            await controller.stop(reason: .manual)
        }

        // 合盖折叠态仍精确贴合 312pt
        await controller.start(mode: .keepAwakeClosedLid, duration: .fourHours)
        verifySize(SleepControlPopoverSection(sleepControl: controller, expanded: false).padding(.horizontal, 14).frame(width: 312))
        await controller.stop(reason: .manual)

        // 3. 连接外接屏展开态：弹窗打开前同步 refreshEnvironment()，稳定呈现「合盖时息屏外接屏」开关（高度 > 无外接屏），
        // 且 OFF 与 3 模式间同样 0px 跳变
        monitor.push(ClosedLidDisplaySnapshot(
            lidClosed: false,
            internalAvailable: true,
            externalAvailable: true,
            onlineDisplayCount: 2,
            displaysAsleep: false
        ))
        controller.refreshEnvironment()
        let expandedWithExtOffSize = verifySize(SleepControlPopoverSection(sleepControl: controller, expanded: true).padding(.horizontal, 14).frame(width: 312))
        #expect(expandedWithExtOffSize.height > expandedNoExtOffSize.height)

        for mode in SleepControlMode.allCases {
            await controller.start(mode: mode, duration: .oneHour)
            let expandedWithExtRunningSize = verifySize(SleepControlPopoverSection(sleepControl: controller, expanded: true).padding(.horizontal, 14).frame(width: 312))
            #expect(abs(expandedWithExtRunningSize.height - expandedWithExtOffSize.height) < 0.5)
            await controller.stop(reason: .manual)
        }

        // 4. 台式 Mac 隐藏「合盖继续运行」模式行与外接屏合盖开关，展开高度更紧凑且宽度仍严格为 312pt
        let desktopController = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: false, hasClamshellSensor: false),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: monitor,
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 100, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in },
            uptimeProvider: { clock.now }
        )
        let desktopExpanded = verifySize(SleepControlPopoverSection(sleepControl: desktopController, expanded: true).padding(.horizontal, 14).frame(width: 312))
        #expect(desktopExpanded.height < expandedNoExtOffSize.height)

        // 5. 完整 StatusPopover（含顶栏 StatusPillBadge）宽度、单宿主初高及开关 0px 高度一致性回归
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("PopoverLayout-\(UUID())")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let sampler = PowerSampler(dataStore: DataStore(directory: tmpDir))
        let popoverOff = StatusPopover(sampler: sampler, sleepControl: controller)
            .environment(UsageReportModel(loadSummaries: { [] }))
        let hostOff = NSHostingController(rootView: popoverOff)
        hostOff.sizingOptions = .preferredContentSize
        let directOffSize = hostOff.view.fittingSize
        #expect(directOffSize.width == 312)
        #expect(directOffSize.height > 300)

        let pinnedHost = NSHostingController(rootView: PopoverTopPinnedHost(content: popoverOff) { _ in })
        let pinnedSize = pinnedHost.view.fittingSize
        #expect(pinnedSize.width == 312)
        #expect(ceil(pinnedSize.height) == ceil(directOffSize.height))

        for mode in [SleepControlMode.preventIdle, .keepDisplayOn] {
            await controller.start(mode: mode, duration: .indefinite)
            let popoverRunning = StatusPopover(sampler: sampler, sleepControl: controller)
                .environment(UsageReportModel(loadSummaries: { [] }))
            let hostRunning = NSHostingController(rootView: popoverRunning)
            hostRunning.sizingOptions = .preferredContentSize
            #expect(abs(hostRunning.view.fittingSize.height - directOffSize.height) < 0.5)
            await controller.stop(reason: .manual)
        }
    }

    @MainActor
    @Test func processActivityAndUIMinuteTickRunStrictlyOnDemand() async {
        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let activity = FakeProcessActivity()
        let clock = ClockBox()
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: activity,
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: FakeLidDisplayMonitor(),
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 85, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in },
            uptimeProvider: { clock.now }
        )

        // 1. 零特权常开：不持有 App Nap 豁免，也不启动 UI 分钟刷新
        await controller.start(mode: .preventIdle, duration: .indefinite)
        #expect(activity.activeCount == 0)
        #expect(controller.isUIMinuteTickRunning == false)

        // 2. 切换为定时 1 小时：开始持有 App Nap 豁免以保护到期定时，但后台无可见 UI 时仍不启动每分钟 UI 刷新
        await controller.updateRunningSession(
            to: .init(mode: .preventIdle, duration: .oneHour),
            preserveDeadline: false
        )
        #expect(activity.activeCount == 1)
        #expect(controller.isUIMinuteTickRunning == false)

        // 3. 打开 Popover：立即同步 displayClockTick 并启动每分钟 UI 刷新
        clock.now += 125
        controller.setUISurfaceVisible(.statusPopover, visible: true)
        #expect(controller.displayClockTick == clock.now)
        #expect(controller.isUIMinuteTickRunning == true)

        // 4. 同时打开主窗口再关 Popover：仍有可见界面，保持刷新；主窗口关闭后立即停止刷新
        controller.setUISurfaceVisible(.mainWindow, visible: true)
        controller.setUISurfaceVisible(.statusPopover, visible: false)
        #expect(controller.isUIMinuteTickRunning == true)
        controller.setUISurfaceVisible(.mainWindow, visible: false)
        #expect(controller.isUIMinuteTickRunning == false)

        // 5. 切回零特权常开：立即释放 App Nap 豁免；即使 Popover 打开也不启动分钟刷新
        controller.setUISurfaceVisible(.statusPopover, visible: true)
        await controller.updateRunningSession(
            to: .init(mode: .keepDisplayOn, duration: .indefinite),
            preserveDeadline: false
        )
        #expect(activity.activeCount == 0)
        #expect(controller.isUIMinuteTickRunning == false)

        // 6. 切入合盖继续运行（常开）：需要 10s XPC 心跳，自动重新持有 App Nap 豁免
        await controller.updateRunningSession(
            to: .init(mode: .keepAwakeClosedLid, duration: .indefinite),
            preserveDeadline: false
        )
        #expect(activity.activeCount == 1)
        #expect(controller.isUIMinuteTickRunning == false)

        // 7. 降级回零特权常开：立即释放 App Nap 豁免
        await controller.updateRunningSession(
            to: .init(mode: .preventIdle, duration: .indefinite),
            preserveDeadline: true
        )
        #expect(activity.activeCount == 0)

        await controller.stop(reason: .manual)
        #expect(activity.activeCount == 0)
        #expect(controller.isUIMinuteTickRunning == false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BA_RENDER_PRODUCT_QA"] == "1"))
    @MainActor func renderPopoverSleepControlVisualQA() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = root.appendingPathComponent(".build/qa-sleep-control")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let (prefs, defaults, suite) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let monitor = FakeLidDisplayMonitor()
        monitor.snapshot = ClosedLidDisplaySnapshot(
            lidClosed: false,
            internalAvailable: true,
            externalAvailable: false,
            onlineDisplayCount: 1,
            displaysAsleep: false
        )
        let controller = SleepControlController(
            preferences: prefs,
            capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
            helperLifecycle: HelperLifecycleController(ops: StubHelperOps()),
            transport: FakeTransport(),
            assertions: FakeWakeAssertions(),
            activityManager: FakeProcessActivity(),
            displaySleepTrigger: FakeDisplaySleepTrigger(),
            lidDisplayMonitor: monitor,
            telemetryProvider: { .init(sourceKnown: true, batteryPercent: 88, externalConnected: true, isCharging: false, thermal: .nominal) },
            noticeSender: { _, _, _ in }
        )

        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            let collapsedOff = SleepControlPopoverSection(sleepControl: controller, expanded: false)
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .frame(width: 312)
            try render(collapsedOff, scheme: scheme, to: output.appendingPathComponent("collapsed-off-\(suffix).png"))

            let expandedNoExt = SleepControlPopoverSection(sleepControl: controller, expanded: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .frame(width: 312)
            try render(expandedNoExt, scheme: scheme, to: output.appendingPathComponent("expanded-no-external-\(suffix).png"))
        }

        // 模拟接入外接显示器后的 Option B 展开态
        monitor.snapshot = ClosedLidDisplaySnapshot(
            lidClosed: false,
            internalAvailable: true,
            externalAvailable: true,
            onlineDisplayCount: 2,
            displaysAsleep: false
        )
        await controller.refresh()
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            let expandedExt = SleepControlPopoverSection(sleepControl: controller, expanded: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .frame(width: 312)
            try render(expandedExt, scheme: scheme, to: output.appendingPathComponent("expanded-external-\(suffix).png"))
        }

        // 零特权「保持屏幕常亮」运行态（折叠）
        await controller.start(mode: .keepDisplayOn, duration: .indefinite)
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            let wakeRunning = SleepControlPopoverSection(sleepControl: controller, expanded: false)
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .frame(width: 312)
            try render(wakeRunning, scheme: scheme, to: output.appendingPathComponent("running-wake-\(suffix).png"))
        }

        // 「合盖继续运行」运行态（连外接屏，折叠 + 展开含外接屏息屏开关）
        await controller.updateRunningSession(
            to: .init(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, duration: .fourHours),
            preserveDeadline: false
        )
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            let runningCollapsed = SleepControlPopoverSection(sleepControl: controller, expanded: false)
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .frame(width: 312)
            try render(runningCollapsed, scheme: scheme, to: output.appendingPathComponent("running-closed-lid-\(suffix).png"))

            let runningExpanded = SleepControlPopoverSection(sleepControl: controller, expanded: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .frame(width: 312)
            try render(runningExpanded, scheme: scheme, to: output.appendingPathComponent("expanded-closed-lid-external-\(suffix).png"))
        }
        await controller.stop(reason: .manual)
    }

    @MainActor
    private func render(_ view: some View, scheme: ColorScheme, to output: URL) throws {
        let appearance = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        let content = view
            .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.95))
            .environment(\.colorScheme, scheme)
        var rendered: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            rendered = renderer.cgImage
        }
        let image = try #require(rendered)
        #expect(image.width == 624)
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: output)
    }
}

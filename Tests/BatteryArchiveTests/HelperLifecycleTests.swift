import Foundation
import Testing
@testable import BatteryArchive

/// HelperLifecycleController 反例：enable 可走安装/更新；disable 只停止采样、
/// 从不 uninstall；只有显式 remove 才卸载；安装错误进入 error 且可重试；
/// 启动检查绝不安装/卸载；迟到回写门控拒绝已关闭状态；生命周期标签完整。
/// 全部通过注入的 ops stub 完成，测试期间绝不触碰真实 Helper/launchd。
@Suite struct HelperLifecycleTests {

    private final class StubOps: HelperLifecycleOps, @unchecked Sendable {
        private let lock = NSLock()
        private var _installCount = 0
        private var _uninstallCount = 0
        private var _installResult = true
        private var _uninstallResult = true
        private var _installedState: InstalledHelperState = .notInstalled
        private var _legacyHelperInstalled = false

        var installCount: Int {
            lock.lock(); defer { lock.unlock() }; return _installCount
        }
        var uninstallCount: Int {
            lock.lock(); defer { lock.unlock() }; return _uninstallCount
        }
        var installResult: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _installResult }
            set { lock.lock(); _installResult = newValue; lock.unlock() }
        }
        var uninstallResult: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _uninstallResult }
            set { lock.lock(); _uninstallResult = newValue; lock.unlock() }
        }
        var installedState: InstalledHelperState {
            get { lock.lock(); defer { lock.unlock() }; return _installedState }
            set { lock.lock(); _installedState = newValue; lock.unlock() }
        }
        var legacyHelperInstalled: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _legacyHelperInstalled }
            set { lock.lock(); _legacyHelperInstalled = newValue; lock.unlock() }
        }

        func installOrUpdate() async -> Bool {
            incrementInstall()
            return installResult
        }
        func uninstall() async -> Bool {
            incrementUninstall()
            return uninstallResult
        }
        func installedHelperState() async -> InstalledHelperState {
            installedState
        }
        func hasLegacyHelperInstalled() async -> Bool {
            legacyHelperInstalled
        }

        // NSLock.lock() 在 async 上下文不可用；计数变更收敛到同步辅助方法
        private func incrementInstall() {
            lock.lock(); defer { lock.unlock() }; _installCount += 1
        }
        private func incrementUninstall() {
            lock.lock(); defer { lock.unlock() }; _uninstallCount += 1
        }
    }

    @MainActor
    private func makeController(_ stub: StubOps) -> HelperLifecycleController {
        HelperLifecycleController(ops: stub)
    }

    @MainActor
    @Test("Helper 缺失或旧版本时 enable 可以走安装/更新")
    func enableInstallsWhenMissingOrOutdated() async {
        let stub = StubOps()
        let controller = makeController(stub)
        let ok = await controller.beginEnable()
        #expect(ok)
        #expect(stub.installCount == 1)
        #expect(controller.state == .enabled)
    }

    @MainActor
    @Test("disable 只停止采样，从不 uninstall")
    func disableNeverUninstalls() async {
        let stub = StubOps()
        let controller = makeController(stub)
        _ = await controller.beginEnable()
        controller.setDisabled()
        #expect(controller.state == .disabled)
        #expect(stub.uninstallCount == 0)
    }

    @MainActor
    @Test("只有显式 remove 才调用 uninstall")
    func onlyExplicitRemoveUninstalls() async {
        let stub = StubOps()
        let controller = makeController(stub)
        _ = await controller.refreshAtStartup(enabled: false)
        #expect(stub.uninstallCount == 0)
        _ = await controller.beginEnable()
        #expect(stub.uninstallCount == 0)

        let ok = await controller.remove()
        #expect(ok)
        #expect(stub.uninstallCount == 1)
        #expect(controller.state == .disabled)
    }

    @MainActor
    @Test("启动检查不安装、不卸载、不请求授权")
    func startupCheckNeverInstallsOrUninstalls() async {
        let stub = StubOps()
        stub.installedState = .needsUpdate
        let controller = makeController(stub)
        let state = await controller.refreshAtStartup(enabled: false)
        #expect(state == .needsUpdate)
        #expect(stub.installCount == 0)
        #expect(stub.uninstallCount == 0)
    }

    @MainActor
    @Test("安装错误进入 error 且可以重试")
    func installFailureEntersErrorAndRetryWorks() async {
        let stub = StubOps()
        stub.installResult = false
        let controller = makeController(stub)
        let first = await controller.beginEnable()
        #expect(!first)
        #expect(controller.state != .enabled)
        #expect(controller.lastErrorMessage?.isEmpty == false)

        // 重试：恢复可安装后成功
        stub.installResult = true
        let second = await controller.beginEnable()
        #expect(second)
        #expect(controller.state == .enabled)
        #expect(stub.installCount == 2)
    }

    @MainActor
    @Test("取消管理员授权恢复真实状态（返回失败且不进入 enabled）")
    func cancelAuthorizationRestoresRealState() async {
        let stub = StubOps()
        stub.installResult = false
        let controller = makeController(stub)
        #expect(await controller.beginEnable() == false)
        // 调用方据此不写持久化开启状态；此处状态机本身不假装已开启
        #expect(controller.state != .enabled)
        #expect(controller.state == .error("安装失败或已取消"))
    }

    @MainActor
    @Test("移除失败进入 error")
    func removeFailureEntersError() async {
        let stub = StubOps()
        stub.uninstallResult = false
        let controller = makeController(stub)
        let ok = await controller.remove()
        #expect(!ok)
        #expect(controller.state != .disabled)
    }

    @MainActor
    @Test("disable 后迟到回写门控拒绝")
    func lateResultGateRejectsAfterDisable() {
        // 关闭后（helperEnabled=false / 生命周期非 enabled）迟到结果不得写回
        #expect(!ComponentReadingGate.shouldApply(
            helperEnabled: false,
            lifecycleState: .disabled,
            isStarted: true
        ))
        #expect(!ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .disabled,
            isStarted: true
        ))
        #expect(!ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .error("x"),
            isStarted: true
        ))
        #expect(!ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .enabled,
            isStarted: false
        ))
        // 只有 enabled + 开关开 + 已启动才允许
        #expect(ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .enabled,
            isStarted: true
        ))
    }

    @MainActor
    @Test("生命周期 UI 标签映射互不相同且非空")
    func stateLabelsDistinctAndNonEmpty() {
        let states: [HelperLifecycleState] = [
            .disabled, .starting, .removing, .enabled, .needsUpdate, .error("x"),
        ]
        let labels = states.map(\.label)
        #expect(labels.allSatisfy { !$0.isEmpty })
        #expect(Set(labels).count == states.count)
    }

    /// 用 continuation 精确控制 await 返回顺序，覆盖顺序 Stub 无法发现的竞态。
    private final class ControlledOps: HelperLifecycleOps, @unchecked Sendable {
        private let lock = NSLock()
        private var startupContinuation: CheckedContinuation<InstalledHelperState, Never>?
        private var installContinuation: CheckedContinuation<Bool, Never>?
        private var uninstallContinuation: CheckedContinuation<Bool, Never>?
        private var _installCount = 0
        private var _uninstallCount = 0

        var installCount: Int { lock.lock(); defer { lock.unlock() }; return _installCount }
        var uninstallCount: Int { lock.lock(); defer { lock.unlock() }; return _uninstallCount }

        func installedHelperState() async -> InstalledHelperState {
            await withCheckedContinuation { continuation in
                lock.lock(); startupContinuation = continuation; lock.unlock()
            }
        }

        func installOrUpdate() async -> Bool {
            incrementInstall()
            return await withCheckedContinuation { continuation in
                lock.lock(); installContinuation = continuation; lock.unlock()
            }
        }

        func uninstall() async -> Bool {
            incrementUninstall()
            return await withCheckedContinuation { continuation in
                lock.lock(); uninstallContinuation = continuation; lock.unlock()
            }
        }

        private func incrementInstall() { lock.lock(); _installCount += 1; lock.unlock() }
        private func incrementUninstall() { lock.lock(); _uninstallCount += 1; lock.unlock() }
        private func hasStartup() -> Bool { lock.lock(); defer { lock.unlock() }; return startupContinuation != nil }
        private func hasInstall() -> Bool { lock.lock(); defer { lock.unlock() }; return installContinuation != nil }
        private func hasUninstall() -> Bool { lock.lock(); defer { lock.unlock() }; return uninstallContinuation != nil }

        func waitForStartup() async { while !hasStartup() { await Task.yield() } }
        func waitForInstall() async { while !hasInstall() { await Task.yield() } }
        func waitForUninstall() async { while !hasUninstall() { await Task.yield() } }

        func finishStartup(_ result: InstalledHelperState) {
            lock.lock(); let continuation = startupContinuation; startupContinuation = nil; lock.unlock()
            continuation?.resume(returning: result)
        }

        func finishInstall(_ result: Bool) {
            lock.lock(); let continuation = installContinuation; installContinuation = nil; lock.unlock()
            continuation?.resume(returning: result)
        }

        func finishUninstall(_ result: Bool) {
            lock.lock(); let continuation = uninstallContinuation; uninstallContinuation = nil; lock.unlock()
            continuation?.resume(returning: result)
        }
    }

    @MainActor
    @Test("迟到的启动检查不得覆盖更新的用户开启")
    func staleStartupCheckCannotOverrideNewerEnable() async {
        let stub = ControlledOps()
        let controller = HelperLifecycleController(ops: stub)
        let startup = Task { @MainActor in await controller.refreshAtStartup(enabled: false) }
        await stub.waitForStartup()

        let enable = Task { @MainActor in await controller.beginEnable() }
        await stub.waitForInstall()
        stub.finishInstall(true)
        #expect(await enable.value)
        #expect(controller.state == .enabled)

        stub.finishStartup(.current)
        _ = await startup.value
        #expect(controller.state == .enabled)
        #expect(controller.installedState == .current)
    }

    @MainActor
    @Test("关闭会使迟到的安装结果失效但保留已安装磁盘事实")
    func disableInvalidatesLateEnableResult() async {
        let stub = ControlledOps()
        let controller = HelperLifecycleController(ops: stub)
        let enable = Task { @MainActor in await controller.beginEnable() }
        await stub.waitForInstall()
        controller.setDisabled()
        stub.finishInstall(true)

        #expect(await enable.value == false)
        #expect(controller.state == .disabled)
        #expect(controller.installedState == .current)
    }

    @MainActor
    @Test("移除期间拒绝并发安装")
    func removeAndEnableNeverOverlap() async {
        let stub = ControlledOps()
        let controller = HelperLifecycleController(ops: stub)
        let remove = Task { @MainActor in await controller.remove() }
        await stub.waitForUninstall()
        #expect(controller.state == .removing)

        #expect(await controller.beginEnable() == false)
        #expect(stub.installCount == 0)
        stub.finishUninstall(true)
        #expect(await remove.value)
        #expect(controller.state == .disabled)
        #expect(controller.installedState == .notInstalled)
        #expect(stub.uninstallCount == 1)
    }

    @MainActor
    @Test("重复移除只执行一次卸载")
    func duplicateRemoveIsCoalescedByBusyGate() async {
        let stub = ControlledOps()
        let controller = HelperLifecycleController(ops: stub)
        let first = Task { @MainActor in await controller.remove() }
        await stub.waitForUninstall()
        #expect(await controller.remove() == false)
        #expect(stub.uninstallCount == 1)
        stub.finishUninstall(true)
        #expect(await first.value)
    }

    @MainActor
    @Test("磁盘缺失不能把残留开启值冒充 enabled")
    func missingHelperRejectsPersistedEnabledState() async {
        let stub = StubOps()
        stub.installedState = .notInstalled
        let controller = makeController(stub)
        #expect(await controller.refreshAtStartup(enabled: true) == .disabled)
        #expect(controller.installedState == .notInstalled)
        #expect(controller.lastErrorMessage?.isEmpty == false)
    }

    @Test("功耗页不可见时拒绝分项读数回写与轮询，可见时放行")
    func componentReadingGateRequiresVisiblePowerPage() {
        #expect(ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .enabled,
            isStarted: true,
            isPowerPageVisible: false
        ) == false)
        #expect(ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .enabled,
            isStarted: true,
            isPowerPageVisible: true
        ) == true)
        // 默认参数保持向后兼容（等价于 isPowerPageVisible: true）
        #expect(ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .enabled,
            isStarted: true
        ) == true)
        #expect(ComponentReadingGate.shouldApply(
            helperEnabled: false,
            lifecycleState: .enabled,
            isStarted: true,
            isPowerPageVisible: true
        ) == false)
        #expect(ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .disabled,
            isStarted: true,
            isPowerPageVisible: true
        ) == false)
        #expect(ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .enabled,
            isStarted: false,
            isPowerPageVisible: true
        ) == false)
    }

    @MainActor
    @Test("启动检查可识别旧版 BatteryBar 后台服务残留且不触发安装或卸载")
    func startupDetectsLegacyHelperWithoutPrivilegedOperations() async {
        let stub = StubOps()
        stub.installedState = .notInstalled
        stub.legacyHelperInstalled = true
        let controller = makeController(stub)

        let state = await controller.refreshAtStartup(enabled: false)
        #expect(state == .disabled)
        #expect(controller.installedState == .notInstalled)
        #expect(controller.legacyHelperInstalled == true)
        #expect(stub.installCount == 0)
        #expect(stub.uninstallCount == 0)
    }

    @MainActor
    @Test("启用成功清除旧版残留标记，失败则保留残留标记")
    func enableClearsLegacyHelperFlagOnlyOnSuccess() async {
        let stub = StubOps()
        stub.installedState = .notInstalled
        stub.legacyHelperInstalled = true
        stub.installResult = false
        let controller = makeController(stub)
        _ = await controller.refreshAtStartup(enabled: false)
        #expect(controller.legacyHelperInstalled == true)

        #expect(await controller.beginEnable() == false)
        #expect(controller.legacyHelperInstalled == true)

        stub.installResult = true
        #expect(await controller.beginEnable() == true)
        #expect(controller.installedState == .current)
        #expect(controller.legacyHelperInstalled == false)
        #expect(controller.state == .enabled)
    }

    @MainActor
    @Test("移除成功清除旧版残留标记，失败则保留残留标记")
    func removeClearsLegacyHelperFlagOnlyOnSuccess() async {
        let stub = StubOps()
        stub.installedState = .notInstalled
        stub.legacyHelperInstalled = true
        stub.uninstallResult = false
        let controller = makeController(stub)
        _ = await controller.refreshAtStartup(enabled: false)
        #expect(controller.legacyHelperInstalled == true)

        #expect(await controller.remove() == false)
        #expect(controller.legacyHelperInstalled == true)

        stub.uninstallResult = true
        #expect(await controller.remove() == true)
        #expect(controller.installedState == .notInstalled)
        #expect(controller.legacyHelperInstalled == false)
        #expect(controller.state == .disabled)
    }

    @MainActor
    @Test("合盖不休眠按需安装不干扰高级采样独立开关与启动检查代际")
    func prepareForClosedLidPreservesSamplingState() async {
        let stub = StubOps()
        stub.installedState = .needsUpdate
        let controller = makeController(stub)
        _ = await controller.refreshAtStartup(enabled: false)
        #expect(controller.state == .needsUpdate)

        let ok = await controller.prepareForClosedLid()
        #expect(ok == true)
        #expect(controller.installedState == .current)
        // 从 needsUpdate 恢复为 disabled（不擅自打开高级采样）
        #expect(controller.state == .disabled)
        #expect(controller.isPreparingForClosedLid == false)
    }

    @MainActor
    @Test("移除辅助服务前先执行 beforeUninstall 钩子再执行卸载")
    func removeRunsBeforeUninstallHookFirst() async {
        final class SequenceLog: @unchecked Sendable {
            private let lock = NSLock()
            var events: [String] = []
            func append(_ event: String) { lock.lock(); events.append(event); lock.unlock() }
        }
        struct LoggingOps: HelperLifecycleOps {
            let log: SequenceLog
            func installOrUpdate() async -> Bool { true }
            func uninstall() async -> Bool { log.append("uninstall"); return true }
            func installedHelperState() async -> InstalledHelperState { .current }
        }

        let log = SequenceLog()
        let controller = HelperLifecycleController(ops: LoggingOps(log: log))
        controller.beforeUninstall = {
            log.append("beforeUninstall")
        }
        #expect(await controller.remove() == true)
        #expect(log.events == ["beforeUninstall", "uninstall"])
    }

    @Test("首次安装或更新后使用冷启动预算等待就绪，而非 2s 单次握手直接报错")
    func coordinateInstallUsesColdStartReadinessAfterInstall() async {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var installForces: [Bool] = []
            var readinessCalls: [(TimeInterval, TimeInterval)] = []
            func recordInstall(_ force: Bool) { lock.withLock { installForces.append(force) } }
            func recordWait(_ total: TimeInterval, _ attempt: TimeInterval) {
                lock.withLock { readinessCalls.append((total, attempt)) }
            }
        }

        let rec = Recorder()
        let outcome = await SystemHelperLifecycleOps.coordinateInstall(
            installedState: { .notInstalled },
            hasLegacy: { false },
            checkVersion: { Issue.record("notInstalled should not checkVersion before install") },
            waitUntilReady: { total, attempt in
                rec.recordWait(total, attempt)
            },
            install: { force in
                rec.recordInstall(force)
                return true
            }
        )
        #expect(outcome == .ready)
        #expect(rec.installForces == [false])
        #expect(rec.readinessCalls.count == 1)
        #expect(rec.readinessCalls[0].0 == HelperClient.postInstallReadinessBudget)
        #expect(rec.readinessCalls[0].1 == HelperClient.postInstallAttemptTimeout)
    }

    @Test("已安装但冷启动超时继续等待就绪，绝不误弹重复管理员授权")
    func coordinateInstallDoesNotReinstallWhenCurrentHelperOnlyTimesOut() async {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var installCount = 0
            var waitCount = 0
            func bumpInstall() { lock.withLock { installCount += 1 } }
            func bumpWait() { lock.withLock { waitCount += 1 } }
        }

        let rec = Recorder()
        let outcome = await SystemHelperLifecycleOps.coordinateInstall(
            installedState: { .current },
            hasLegacy: { false },
            checkVersion: { throw HelperClientError.timeout },
            waitUntilReady: { _, _ in rec.bumpWait() },
            install: { _ in rec.bumpInstall(); return true }
        )
        #expect(outcome == .ready)
        #expect(rec.installCount == 0)
        #expect(rec.waitCount == 1)
    }

    @Test("已安装但 launchd 被外部卸载(.disconnected)时强制重新 bootstrap 并等待就绪")
    func coordinateInstallRebootstrapsWhenCurrentHelperDisconnected() async {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var installForces: [Bool] = []
            var waitCount = 0
            func recordInstall(_ force: Bool) { lock.withLock { installForces.append(force) } }
            func bumpWait() { lock.withLock { waitCount += 1 } }
        }

        let rec = Recorder()
        let outcome = await SystemHelperLifecycleOps.coordinateInstall(
            installedState: { .current },
            hasLegacy: { false },
            checkVersion: { throw HelperClientError.disconnected },
            waitUntilReady: { _, _ in rec.bumpWait() },
            install: { force in rec.recordInstall(force); return true }
        )
        #expect(outcome == .ready)
        #expect(rec.installForces == [true])
        #expect(rec.waitCount == 1)
    }

    @Test("安装成功但冷启动握手仍超时时返回 handshakeFailed(.timeout)，与用户取消区分")
    func coordinateInstallDistinguishesHandshakeTimeoutFromInstallFailure() async {
        let timeoutOutcome = await SystemHelperLifecycleOps.coordinateInstall(
            installedState: { .notInstalled },
            hasLegacy: { false },
            checkVersion: {},
            waitUntilReady: { _, _ in throw HelperClientError.timeout },
            install: { _ in true }
        )
        #expect(timeoutOutcome == .handshakeFailed(.timeout))

        final class WaitGuard: @unchecked Sendable {
            private let lock = NSLock()
            var waited = false
            func mark() { lock.withLock { waited = true } }
        }
        let guardBox = WaitGuard()
        let cancelledOutcome = await SystemHelperLifecycleOps.coordinateInstall(
            installedState: { .notInstalled },
            hasLegacy: { false },
            checkVersion: {},
            waitUntilReady: { _, _ in guardBox.mark() },
            install: { _ in false }
        )
        #expect(cancelledOutcome == .installFailed)
        #expect(guardBox.waited == false)
    }

    @MainActor
    @Test("安装落盘但握手超时时，HelperLifecycleController 刷新真实磁盘状态并透传握手错误")
    func handshakeFailureRefreshesInstalledDiskFactAndSurfacesSpecificError() async {
        struct PartialInstallOps: HelperLifecycleOps {
            func installOrUpdate() async -> Bool { false }
            func prepareHelper(forClosedLid: Bool) async -> HelperInstallOutcome {
                .handshakeFailed(.timeout)
            }
            func uninstall() async -> Bool { true }
            func installedHelperState() async -> InstalledHelperState { .current }
        }

        let controller = HelperLifecycleController(ops: PartialInstallOps())
        let closedLidOutcome = await controller.prepareForClosedLidOutcome()
        #expect(closedLidOutcome == .handshakeFailed(.timeout))
        #expect(controller.installedState == .current)

        let enabled = await controller.beginEnable()
        #expect(enabled == false)
        #expect(controller.installedState == .current)
        #expect(controller.state == .error(HelperClientError.timeout.errorDescription ?? ""))
        #expect(controller.lastErrorMessage == HelperClientError.timeout.errorDescription)
    }

    @MainActor
    @Test("此前开启高级采样因 Helper 待更新而暂停，共用 Helper 被合盖不休眠更新后自动免密恢复")
    func sharedHelperUpdateResumesPausedAdvancedSamplingOnlyWhenPreviouslyEnabled() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedHelperResume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "SharedHelperResumeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 场景 1：用户原本开着高级采样，新版本启动检测到 Helper 需更新 -> 暂挂且不弹授权 -> 合盖更新完 Helper 后自动恢复
        defaults.set(true, forKey: "BatteryArchiveHelperEnabled")
        let stub = StubOps()
        stub.installedState = .needsUpdate
        let lifecycle = HelperLifecycleController(ops: stub)
        let sampler = PowerSampler(
            dataStore: DataStore(directory: tmpDir),
            readBase: { nil },
            helperLifecycle: lifecycle,
            userDefaults: defaults
        )
        sampler.start()
        defer { sampler.stop() }

        for _ in 0..<50 where sampler.helperState != .needsUpdate {
            await Task.yield()
        }
        #expect(sampler.helperState == .needsUpdate)
        #expect(sampler.helperEnabled == false)
        #expect(stub.installCount == 0)
        #expect(defaults.bool(forKey: "BatteryArchiveHelperResumeAfterUpdate") == true)

        // 合盖不休眠触发共用 Helper 更新
        let prepared = await lifecycle.prepareForClosedLid()
        #expect(prepared == true)
        #expect(stub.installCount == 1)
        #expect(sampler.isHelperCurrentOnDisk == true)
        #expect(sampler.helperEnabled == true)
        #expect(sampler.helperState == .enabled)
        #expect(defaults.bool(forKey: "BatteryArchiveHelperEnabled") == true)
        #expect(defaults.bool(forKey: "BatteryArchiveHelperResumeAfterUpdate") == false)
    }

    @MainActor
    @Test("用户未开启高级采样或手动关闭后，共用 Helper 更新不会擅自开启高级采样")
    func sharedHelperUpdateNeverAutoEnablesWhenUserDidNotEnableOrManuallyDisabled() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedHelperNoAutoEnable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "SharedHelperNoAutoEnableTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. 原本开着但在待更新状态下被用户手动关闭 -> 清除恢复意图
        defaults.set(true, forKey: "BatteryArchiveHelperEnabled")
        let stub = StubOps()
        stub.installedState = .needsUpdate
        let lifecycle = HelperLifecycleController(ops: stub)
        let sampler = PowerSampler(
            dataStore: DataStore(directory: tmpDir),
            readBase: { nil },
            helperLifecycle: lifecycle,
            userDefaults: defaults
        )
        sampler.start()
        defer { sampler.stop() }

        for _ in 0..<50 where sampler.helperState != .needsUpdate {
            await Task.yield()
        }
        #expect(defaults.bool(forKey: "BatteryArchiveHelperResumeAfterUpdate") == true)

        await sampler.setAdvancedSamplingEnabled(false)
        #expect(defaults.bool(forKey: "BatteryArchiveHelperResumeAfterUpdate") == false)

        let prepared = await lifecycle.prepareForClosedLid()
        #expect(prepared == true)
        #expect(sampler.isHelperCurrentOnDisk == true)
        #expect(sampler.helperEnabled == false)
        #expect(sampler.helperState == .disabled)
    }

    @MainActor
    @Test("跨重启场景：待恢复意图存在且新启动时共用 Helper 已最新，启动后自动免密恢复高级采样")
    func startupAutoResumesPendingAdvancedSamplingWhenHelperAlreadyUpdated() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedHelperCrossRestart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "SharedHelperCrossRestartTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(false, forKey: "BatteryArchiveHelperEnabled")
        defaults.set(true, forKey: "BatteryArchiveHelperResumeAfterUpdate")
        let stub = StubOps()
        stub.installedState = .current
        let lifecycle = HelperLifecycleController(ops: stub)
        let sampler = PowerSampler(
            dataStore: DataStore(directory: tmpDir),
            readBase: { nil },
            helperLifecycle: lifecycle,
            userDefaults: defaults
        )
        sampler.start()
        defer { sampler.stop() }

        for _ in 0..<50 where !sampler.helperEnabled {
            await Task.yield()
        }
        #expect(sampler.helperEnabled == true)
        #expect(sampler.helperState == .enabled)
        #expect(stub.installCount == 0)
        #expect(defaults.bool(forKey: "BatteryArchiveHelperEnabled") == true)
        #expect(defaults.bool(forKey: "BatteryArchiveHelperResumeAfterUpdate") == false)
    }
}

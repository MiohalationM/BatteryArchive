import Foundation
import Observation
import os

private let helperLifecycleLogger = Logger(subsystem: AppBrand.bundleIdentifier, category: "HelperLifecycle")

/// Helper 安装与冷启动就绪握手的细粒度结果，用于区分「管理员授权取消/安装失败」与「已安装但握手超时/断连」。
enum HelperInstallOutcome: Equatable, Sendable {
    case ready
    case installFailed
    case handshakeFailed(HelperClientError)

    var isReady: Bool { self == .ready }
}

/// 后台辅助服务生命周期状态（高级采样与休眠控制共用同一个按需特权 Helper）。
enum HelperLifecycleState: Equatable, Sendable {
    case disabled
    case starting
    case removing
    case enabled
    case needsUpdate
    case error(String)

    /// UI 短标签（纯映射，供状态行与测试断言使用）
    var label: String {
        switch self {
        case .disabled: return L("已关闭")
        case .starting: return L("启动中")
        case .removing: return L("移除中")
        case .enabled: return L("已启用")
        case .needsUpdate: return L("需要更新")
        case .error: return L("出错")
        }
    }

    /// 安装/更新和移除都是特权操作；进行中时 UI 必须禁止重复提交或反向操作。
    var isBusy: Bool {
        switch self {
        case .starting, .removing: true
        case .disabled, .enabled, .needsUpdate, .error: false
        }
    }
}

/// 启动时对磁盘 Helper 的只读检查结果。缺失与版本过旧必须区分：
/// 若 UserDefaults 残留开启但 Helper 已被外部删除，不得假装可以采样。
enum InstalledHelperState: Equatable, Sendable {
    case notInstalled
    case current
    case needsUpdate
}

/// Helper 生命周期可注入边界：生产实现包 HelperInstaller / HelperClient，
/// 测试用 stub；本边界与 UserNotifications 无关，测试绝不触碰真实 Helper/launchd。
protocol HelperLifecycleOps: Sendable {
    /// 安装或更新 Helper；实现内部把阻塞操作移出调用线程
    func installOrUpdate() async -> Bool
    func installForClosedLid() async -> Bool
    /// 细粒度安装与冷启动握手：区分管理员授权取消/安装失败与已安装但冷启动握手超时/断连。
    func prepareHelper(forClosedLid: Bool) async -> HelperInstallOutcome
    /// 显式卸载 Helper（唯一允许调用 uninstallHelper 的路径）
    func uninstall() async -> Bool
    /// 休眠态检查：区分缺失/当前/需更新（不建立 XPC、不触发 launchd）
    func installedHelperState() async -> InstalledHelperState
    /// 只读检查磁盘上是否存在旧版 BatteryBar 后台服务残留（不建立 XPC、不触发 launchd）
    func hasLegacyHelperInstalled() async -> Bool
}

extension HelperLifecycleOps {
    func installForClosedLid() async -> Bool { await installOrUpdate() }
    func hasLegacyHelperInstalled() async -> Bool { false }
    func prepareHelper(forClosedLid: Bool) async -> HelperInstallOutcome {
        let ok = forClosedLid ? await installForClosedLid() : await installOrUpdate()
        return ok ? .ready : .installFailed
    }
}

/// Privileged disk operations stay off the main actor; XPC is genuinely async.
struct SystemHelperLifecycleOps: HelperLifecycleOps {
    let installer: HelperInstaller
    let client: HelperClient

    func installForClosedLid() async -> Bool {
        await prepareHelper(forClosedLid: true).isReady
    }

    func installOrUpdate() async -> Bool {
        await prepareHelper(forClosedLid: false).isReady
    }

    func prepareHelper(forClosedLid: Bool) async -> HelperInstallOutcome {
        await Self.coordinateInstall(
            installedState: { await self.installedHelperState() },
            hasLegacy: { await self.hasLegacyHelperInstalled() },
            checkVersion: { try await self.client.checkVersion() },
            waitUntilReady: { totalBudget, attemptTimeout in
                try await self.client.waitUntilReady(totalBudget: totalBudget, attemptTimeout: attemptTimeout)
            },
            install: { force in
                await Task.detached(priority: .userInitiated) {
                    self.installer.installHelperIfNeeded(force: force, forClosedLid: forClosedLid)
                }.value
            }
        )
    }

    /// 生产与单测共用的安装/冷启动就绪编排：
    /// - 磁盘已最新且无旧版残留：优先常规握手；若仅 `.timeout`（如重启后冷拉起偏慢），继续等待就绪而不误弹管理员授权；
    ///   仅当 `.disconnected` / `.needsUpdate` 等表明服务未加载或异常时才强制重新 bootstrap；
    /// - 新安装/更新/重新 bootstrap 成功后：使用带冷启动预算的 `waitUntilReady` 等待 macOS Gatekeeper / syspolicyd 首次放行。
    static func coordinateInstall(
        installedState: @Sendable () async -> InstalledHelperState,
        hasLegacy: @Sendable () async -> Bool,
        checkVersion: @Sendable () async throws -> Void,
        waitUntilReady: @Sendable (_ totalBudget: TimeInterval, _ attemptTimeout: TimeInterval) async throws -> Void,
        install: @Sendable (_ force: Bool) async -> Bool
    ) async -> HelperInstallOutcome {
        let diskState = await installedState()
        let legacyPresent = await hasLegacy()
        if diskState == .current, !legacyPresent {
            do {
                try await checkVersion()
                return .ready
            } catch let error as HelperClientError where error == .timeout {
                do {
                    try await waitUntilReady(6, HelperClient.defaultVersionCheckTimeout)
                    return .ready
                } catch let waitError as HelperClientError {
                    helperLifecycleLogger.error("Installed helper timed out during cold start: \(String(describing: waitError))")
                    return .handshakeFailed(waitError)
                } catch {
                    helperLifecycleLogger.error("Installed helper cold-start wait failed: \(error.localizedDescription)")
                    return .handshakeFailed(.disconnected)
                }
            } catch let error as HelperClientError where error == .cancelled {
                return .handshakeFailed(.cancelled)
            } catch {
                // 磁盘签名已匹配但 launchd 服务未加载（例如曾被外部 bootout）或协议异常时，强制重新安装/bootstrap。
                helperLifecycleLogger.info("Installed helper unreachable (\(error.localizedDescription)); re-bootstrapping")
                guard await install(true) else { return .installFailed }
                return await awaitPostInstallReady(waitUntilReady: waitUntilReady)
            }
        }
        guard await install(legacyPresent) else { return .installFailed }
        return await awaitPostInstallReady(waitUntilReady: waitUntilReady)
    }

    private static func awaitPostInstallReady(
        waitUntilReady: @Sendable (_ totalBudget: TimeInterval, _ attemptTimeout: TimeInterval) async throws -> Void
    ) async -> HelperInstallOutcome {
        do {
            try await waitUntilReady(
                HelperClient.postInstallReadinessBudget,
                HelperClient.postInstallAttemptTimeout
            )
            return .ready
        } catch let error as HelperClientError {
            helperLifecycleLogger.error("Helper failed readiness handshake after install: \(String(describing: error))")
            return .handshakeFailed(error)
        } catch {
            helperLifecycleLogger.error("Helper failed readiness handshake after install: \(error.localizedDescription)")
            return .handshakeFailed(.disconnected)
        }
    }

    func uninstall() async -> Bool {
        await Task.detached(priority: .userInitiated) { installer.uninstallHelper() }.value
    }

    func installedHelperState() async -> InstalledHelperState {
        await Task.detached(priority: .utility) { installer.installedState() }.value
    }

    func hasLegacyHelperInstalled() async -> Bool {
        await Task.detached(priority: .utility) { installer.hasLegacyHelperInstalled() }.value
    }
}

/// 共享后台辅助服务「安装 / 更新 / 移除」多消费者状态机（@MainActor）。
///
/// 消费者包含：
/// 1. 高级采样（`PowerSampler`）：对应 `state` / `beginEnable()` / `setDisabled()`；
/// 2. 休眠控制-合盖不休眠（`SleepControlController`）：对应 `prepareForClosedLid()` 与 `beforeUninstall`。
///
/// 关键约束：
/// - `prepareForClosedLid()` 不推进高级采样的 `operationGeneration`，避免冲撞正在进行的高级采样启动检查；
/// - `remove()` 在执行特权 `uninstall()` 前，先异步调用 `beforeUninstall` 有序停止活跃的合盖不休眠会话，
///   杜绝卸载后产生虚假 `.restorationUnconfirmed`。
@MainActor
@Observable
final class HelperLifecycleController {
    private let ops: any HelperLifecycleOps
    private(set) var state: HelperLifecycleState = .disabled
    private(set) var installedState: InstalledHelperState = .notInstalled
    private(set) var legacyHelperInstalled = false
    private(set) var lastErrorMessage: String?
    /// 高级采样意图代际；仅由高级采样开启/关闭/移除推进，不被合盖不休眠安装干扰。
    private var operationGeneration: UInt64 = 0
    /// 磁盘安装事实代际；确保迟到的启动只读检查不能覆盖更新的安装/卸载事实。
    private var diskFactGeneration: UInt64 = 0
    /// install/uninstall 涉及同一组系统文件和 launchd job，绝不允许重叠执行。
    private var privilegedOperationInFlight = false
    /// 卸载前异步协调钩子（供 `SleepControlController` 先有序停止合盖不休眠会话）。
    @ObservationIgnored var beforeUninstall: (@MainActor () async -> Void)?
    /// 当合盖不休眠按需安装/更新共享 Helper 成功就绪后的回调（供 `PowerSampler` 恢复因待更新而暂停的高级采样）。
    @ObservationIgnored var onSharedHelperBecameCurrent: (@MainActor () -> Void)?

    /// 对外忙碌状态：涵盖进行中的特权操作（即便期间用户切回 disabled 也不允许重叠提权）。
    var isBusy: Bool { privilegedOperationInFlight || state.isBusy }
    /// 是否正在执行供合盖不休眠使用的按需安装（不改变高级采样卡片自身状态文字）。
    private(set) var isPreparingForClosedLid = false

    init(ops: any HelperLifecycleOps) {
        self.ops = ops
    }

    /// 启动时检查：只查询已安装 Helper 是否需要更新及是否存在旧版残留。不安装、不升级、绝不触发管理员授权。
    @discardableResult
    func refreshAtStartup(enabled: Bool) async -> HelperLifecycleState {
        let generation = operationGeneration
        let diskGen = diskFactGeneration
        let installedState = await ops.installedHelperState()
        let hasLegacy = await ops.hasLegacyHelperInstalled()
        // 磁盘事实已被更新的 install/remove 刷新时，不得用旧读数覆盖。
        guard diskGen == diskFactGeneration else { return state }
        self.installedState = installedState
        self.legacyHelperInstalled = hasLegacy

        // 用户在检查期间执行了高级采样开启/关闭/移除：启动旧结果不得覆盖新意图。
        guard generation == operationGeneration else { return state }

        switch installedState {
        case .needsUpdate:
            state = .needsUpdate
            lastErrorMessage = L("后台辅助服务需要更新；再次开启高级采样或合盖继续运行时会请求管理员授权")
        case .notInstalled:
            state = .disabled
            lastErrorMessage = enabled ? L("后台辅助服务未安装；再次开启高级采样时会请求管理员授权") : nil
        case .current:
            state = enabled ? .enabled : .disabled
            lastErrorMessage = nil
        }
        return state
    }

    /// 开启高级采样：安装/更新 Helper。返回 false 表示安装失败或授权被取消，
    /// 调用方必须恢复真实关闭状态（不假装高级采样已开启）。
    func beginEnable() async -> Bool {
        guard !privilegedOperationInFlight else { return false }
        let generation = advanceGeneration()
        diskFactGeneration &+= 1
        privilegedOperationInFlight = true
        state = .starting
        lastErrorMessage = nil
        let outcome = await ops.prepareHelper(forClosedLid: false)
        switch outcome {
        case .ready:
            diskFactGeneration &+= 1
            installedState = .current
            legacyHelperInstalled = false
        case .handshakeFailed:
            await refreshDiskFactAfterPartialInstall()
        case .installFailed:
            break
        }
        privilegedOperationInFlight = false
        guard generation == operationGeneration else { return false }
        switch outcome {
        case .ready:
            state = .enabled
            return true
        case .installFailed:
            state = .error(L("安装失败或已取消"))
            lastErrorMessage = L("安装后台辅助服务失败，或被取消管理员授权；采样保持关闭")
            return false
        case .handshakeFailed(let error):
            let message = error.errorDescription ?? L("无法连接后台辅助服务")
            state = .error(message)
            lastErrorMessage = message
            return false
        }
    }

    /// 供「休眠控制 · 合盖不休眠」按需安装/校验同一个 Helper，保留高级采样的独立开关与代际。
    func prepareForClosedLid() async -> Bool {
        await prepareForClosedLidOutcome().isReady
    }

    /// 返回细粒度安装/握手结果，便于区分「管理员授权取消/安装失败」与「已安装但冷启动握手超时」。
    func prepareForClosedLidOutcome() async -> HelperInstallOutcome {
        guard !privilegedOperationInFlight else { return .installFailed }
        diskFactGeneration &+= 1
        privilegedOperationInFlight = true
        isPreparingForClosedLid = true
        let outcome = await ops.prepareHelper(forClosedLid: true)
        switch outcome {
        case .ready:
            diskFactGeneration &+= 1
            installedState = .current
            legacyHelperInstalled = false
            if state == .needsUpdate {
                state = .disabled
                lastErrorMessage = nil
            }
        case .handshakeFailed:
            await refreshDiskFactAfterPartialInstall()
            if installedState == .current, state == .needsUpdate {
                state = .disabled
                lastErrorMessage = nil
            }
        case .installFailed:
            break
        }
        isPreparingForClosedLid = false
        privilegedOperationInFlight = false
        if outcome == .ready {
            onSharedHelperBecameCurrent?()
        }
        return outcome
    }

    /// 当共享后台服务已确认安装且为最新版本（例如合盖不休眠顺带完成了 Helper 更新）时，
    /// 直接恢复高级采样运行态，无需重复走特权安装流程。
    @discardableResult
    func resumeEnabledFromCurrentHelper() -> Bool {
        guard !privilegedOperationInFlight,
              installedState == .current,
              !legacyHelperInstalled
        else { return false }
        _ = advanceGeneration()
        state = .enabled
        lastErrorMessage = nil
        return true
    }

    private func refreshDiskFactAfterPartialInstall() async {
        let diskGen = diskFactGeneration
        let diskState = await ops.installedHelperState()
        let hasLegacy = await ops.hasLegacyHelperInstalled()
        guard diskGen == diskFactGeneration else { return }
        diskFactGeneration &+= 1
        installedState = diskState
        legacyHelperInstalled = hasLegacy
    }

    /// 关闭高级采样：只停止采样并回到 disabled，绝不卸载 Helper。
    func setDisabled() {
        _ = advanceGeneration()
        state = .disabled
        lastErrorMessage = nil
    }

    /// 唯一显式卸载入口：只有用户确认「移除辅助服务…」后调用。
    /// 会先通过 `beforeUninstall` 有序终止运行中的合盖不休眠会话，再执行卸载。
    @discardableResult
    func remove() async -> Bool {
        guard !privilegedOperationInFlight else { return false }
        let generation = advanceGeneration()
        diskFactGeneration &+= 1
        privilegedOperationInFlight = true
        state = .removing
        lastErrorMessage = nil

        if let beforeUninstall {
            await beforeUninstall()
        }

        let ok = await ops.uninstall()
        privilegedOperationInFlight = false
        if ok {
            diskFactGeneration &+= 1
            installedState = .notInstalled
            legacyHelperInstalled = false
        }
        guard generation == operationGeneration else { return false }
        if ok {
            state = .disabled
            lastErrorMessage = nil
        } else {
            state = .error(L("移除失败"))
            lastErrorMessage = L("移除后台辅助服务失败，或被取消管理员授权")
        }
        return ok
    }

    @discardableResult
    private func advanceGeneration() -> UInt64 {
        operationGeneration &+= 1
        return operationGeneration
    }
}

/// 分项读数回写门控（纯函数）：disable/stop/离开功耗页后迟到的异步/XPC 结果不得重新写回读数。
enum ComponentReadingGate {
    static func shouldApply(
        helperEnabled: Bool,
        lifecycleState: HelperLifecycleState,
        isStarted: Bool,
        isPowerPageVisible: Bool = true
    ) -> Bool {
        guard helperEnabled, isStarted, isPowerPageVisible else { return false }
        if case .enabled = lifecycleState { return true }
        return false
    }
}

import Foundation
import Observation
import IOKit.ps
import CoreGraphics

/// 采样与 UI 状态中枢。
///
/// 隔离模型：整个类隔离在 MainActor，@Observable 状态只允许主线程变更，
/// 消除旧实现 `@unchecked Sendable` 下定时器 / 后台队列并发写状态的数据竞争。
/// SwiftUI 通过 Observation 属性级追踪订阅：视图 body 读到哪个属性，就只在
/// 哪个属性变化时失效——页面根视图不读瓦片等高频字段，历史 Chart 因此不被
/// 高频采样带着重建。阻塞调用（system_profiler 健康度等）
/// 通过 Task.detached 移出主线程，结果回写主线程；休眠回调用 MainActor.assumeIsolated
/// 同步执行，避免 willSleep 到系统入睡之间 Task 排队延迟导致睡眠统计丢失。
///
/// 固定采样节奏（无用户可调刷新频率）：
/// - 任一读数界面可见：基础兜底读取每 5 秒；都不可见：每 15 秒；
/// - 每次界面打开立即读取一次；
/// - IOPowerSources 变化（电源增删/插拔）经 IOPSNotificationCreateRunLoopSource
///   立即读取；低电量模式与热压力走 ProcessInfo 系统通知立即更新；
/// - 通知风暴按约 180ms 合并；stop 之后的事件回调不得写状态；
///   基础读取全部在主线程同步执行，天然串行、不可能重叠。
/// IORegistry 功率/温度没有可靠公开逐字段通知，因此保留兜底轮询。
@MainActor
@Observable
final class PowerSampler {
    @ObservationIgnored private let reader: BatteryReader
    @ObservationIgnored private let readBase: () -> BatteryReader.BatteryReading?
    @ObservationIgnored private var lastReading: BatteryReader.BatteryReading?
    @ObservationIgnored private let dataStore: DataStore
    @ObservationIgnored private var usageAggregator: UsageTelemetryAggregator
    @ObservationIgnored private var usageScreenOn: Bool?
    @ObservationIgnored private var lastUsagePublishMinute: Int?
    @ObservationIgnored private var lastUsageExternal: Bool?
    @ObservationIgnored private let sleepWatcher: SleepWatcher
    @ObservationIgnored private let chargePolicyMonitor = ChargePolicyMonitor()
    @ObservationIgnored private var dispatchTimer: DispatchSourceTimer?
    @ObservationIgnored private var componentPowerTimer: DispatchSourceTimer?
    @ObservationIgnored private var storageTimer: Timer?
    @ObservationIgnored private var chargePolicyTimer: Timer?
    @ObservationIgnored private var liveReadingDemand = LiveReadingDemand()

    // MARK: 系统事件源
    /// IOPS 注册和注销都在主线程执行。C 回调的弱引用盒子随 source 一同释放。
    @ObservationIgnored private var powerSourceRegistration: (source: CFRunLoopSource, context: UnsafeMutableRawPointer)?
    @ObservationIgnored private var healthHistoryObserver: NSObjectProtocol?
    @ObservationIgnored private var systemEventObservers: [NSObjectProtocol] = []
    enum SurfaceRefreshDecision: Equatable, Sendable {
        case sampleImmediately
        case deferAsync
        case skipDuplicate
    }

    nonisolated static let freshReadingMaxAge: TimeInterval = 20
    nonisolated static let surfaceRefreshDedupInterval: TimeInterval = 1.5

    /// 抖动门限只适用于连续有效的非零读数。首次读数、恢复和零值切换始终采用新值。
    private static func shouldPublishPower(_ incoming: Double, current: Double, wasAvailable: Bool) -> Bool {
        guard incoming != current else { return false }
        return !wasAvailable || incoming == 0 || current == 0 || abs(incoming - current) >= 0.1 - 1e-9
    }

    /// 分项功耗发布门控：
    /// 避免初值 0.0W 时 0.05~0.099W 的真实 GPU/CPU 低功耗读数被 0.1W 死区锁死在 0.0W；
    /// 只要 0.1W 展示刻度变化、有效低瓦态（>= 5mW）翻转、或绝对变化 >= 0.05W，即放行更新。
    nonisolated static func shouldPublishComponentPower(current: Double, incoming: Double) -> Bool {
        guard incoming.isFinite, incoming >= 0 else { return false }
        if incoming == 0 && current != 0 { return true }
        if (current >= 0.005) != (incoming >= 0.005) { return true }
        if Int((current * 10.0).rounded()) != Int((incoming * 10.0).rounded()) { return true }
        return abs(current - incoming) >= 0.05 - 1e-9
    }

    nonisolated static func surfaceRefreshDecision(
        sourceKnown: Bool,
        lastSampleAge: TimeInterval?
    ) -> SurfaceRefreshDecision {
        guard sourceKnown,
              let age = lastSampleAge,
              age.isFinite,
              age >= 0,
              age < freshReadingMaxAge else {
            return .sampleImmediately
        }
        if age < surfaceRefreshDedupInterval {
            return .skipDuplicate
        }
        return .deferAsync
    }

    @ObservationIgnored private var baseReadingCoalescer = NotificationCoalescer()
    @ObservationIgnored private var pendingEventReadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSurfaceRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var pendingTransientReconcileTask: Task<Void, Never>?
    @ObservationIgnored private var hasRetriedTransientSourceMismatch = false
    @ObservationIgnored private var awaitingPlugIn = false
    private var chargeConfirmationTask: Task<Void, Never>?
    var isConfirmingCharge: Bool { chargeConfirmationTask != nil && currentSourceKnown }
    @ObservationIgnored private var lastBaseSampleMonotonic: TimeInterval?

    private(set) var currentLevel: Double = 0
    /// 本轮 IOPS 是否成功读到有效电量百分比（与 `currentSourceKnown` 解耦：
    /// 插拔充电器瞬间 IOPS 与 IORegistry 的 `isCharging` 短暂不一致时，
    /// `currentSourceKnown` 保持 false 保护充放电积分，但电量百分比仍有效、状态栏不闪 `—`）。
    private(set) var currentLevelKnown = false
    private(set) var currentIsCharging: Bool = false
    /// 是否接外接电源。与 currentIsCharging 相互独立：
    /// 满电保持/优化充电暂停/80% 上限都是接电未充电。
    private(set) var currentExternalConnected: Bool = false
    private(set) var currentSourceKnown = false
    var statePresentation: PowerStatePresentation {
        var presentation = PowerStatePresentation.resolve(
            external: currentSourceKnown ? currentExternalConnected : nil,
            charging: currentIsCharging, level: currentLevel,
            target: chargePolicySnapshot.expiring(at: Date(), ttl: ChargePolicyMonitor.cacheTTL).targetPercent,
            behavior: currentChargingBehaviorObservation)
        if isConfirmingCharge { presentation.detail = L("正在确认充电状态") }
        return presentation
    }
    /// 当前接电阶段的充电行为观察；读取缺口立即清空，原因回到未知。
    private(set) var currentChargingBehaviorObservation: ChargingBehaviorObservation?
    /// 系统配置/策略上限，独立于当前充电行为；目标不可用时为 nil。
    private(set) var chargePolicySnapshot = ChargePolicySnapshot.unavailable()
    private(set) var chargePolicyRevision = 0
    var pluggedNotChargingLabel: String {
        if isConfirmingCharge { return L("正在确认充电状态") }
        return ChargingStatusPresentation.pluggedNotChargingLabel(
            observation: currentChargingBehaviorObservation,
            level: currentLevel,
            targetPercent: chargePolicySnapshot.expiring(at: Date(), ttl: ChargePolicyMonitor.cacheTTL).targetPercent
        )
    }
    /// 系统负载（瓦特）。接电且无系统遥测时为 0（currentPowerAvailable == false）
    private(set) var currentWattage: Double = 0
    /// 电池包充入/放出功率绝对值（瓦特）；方向由 currentIsCharging 表达
    private(set) var currentBatteryPower: Double = 0
    /// 本轮电池包功率是否真实可用（含可信 0W；false = 没有读到功率）
    private(set) var currentBatteryPowerAvailable = false
    private(set) var currentPowerAvailable = false
    private(set) var currentPowerIsEstimated = false
    private(set) var currentVoltage: Double = 0
    private(set) var currentAmperage: Double = 0
    private(set) var currentAdapterInputPower: Double = 0
    private(set) var currentAdapterInputAvailable = false
    /// 电池温度（°C）；按 0.05°C 阈值门控，避免无关读数触发视图重绘。
    private(set) var currentTemperature: Double? = nil
    private(set) var currentLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
    /// 系统热压力与降频风险分级（事件驱动更新，零权限零额外功耗）。
    private(set) var thermalLevel: SystemThermalLevel = SystemThermalLevel(processInfoState: ProcessInfo.processInfo.thermalState)
    var currentThermalState: String { thermalLevel.label }
    /// 按需高耗电应用归因监视器：仅在主窗口停留在「功耗」页且未息屏/休眠时运行。
    let processEnergyMonitor: ProcessEnergyMonitor
    private(set) var currentInfo: BatteryInfo?
    /// 健康口径：UI 首选 macOS system_profiler 报告的「最大容量」；
    /// FullChargeCapacity÷DesignCapacity 仅作回退并标注「容量比估算」，
    /// 不冒充系统健康度。Popover 与主窗口消费同一模型。
    private(set) var healthMetric = BatteryHealthMetric()
    /// 永久本机电池健康日台账（升序）；随 `.batteryHealthHistoryDidChange` 响应式刷新。
    private(set) var healthHistory: [BatteryHealthRecord] = []
    /// 系统健康读取的小时级 TTL 状态；读取本身后台执行，不进采样路径
    @ObservationIgnored private var lastSystemHealthFetchAt: Date?
    private static let systemHealthRefreshTTL: TimeInterval = 3600
    /// 后台静默采样期间记录的最新读取时间；切回前台时一次性回写，消除后台无语义变化的 @Observable 扰动。
    @ObservationIgnored private var latestBackgroundReadAt: Date?
    @ObservationIgnored private var latestBackgroundSuccessAt: Date?
    /// 最近一次基础读数轮询成功的时刻。只有明确读取它的小视图会跟随失效。
    private(set) var lastUpdateTime: Date = Date()
    private(set) var isForegroundReadingActive = false

    // MARK: 数据质量语义（功耗诊断区消费）
    private(set) var loadMetric = TelemetrySample<Double>.initial(nil, source: .unavailable, at: .distantPast)
    private(set) var batteryPowerMetric = TelemetrySample<Double>.initial(nil, source: .unavailable, at: .distantPast)
    private(set) var inputPowerMetric = TelemetrySample<Double>.initial(nil, source: .unavailable, at: .distantPast)
    private(set) var temperatureMetric = TelemetrySample<Double>.initial(nil, source: .unavailable, at: .distantPast)

    // MARK: 分钟聚合
    @ObservationIgnored private var aggregator = WindowTelemetryAggregator()

    private(set) var cpuPower: Double = 0
    private(set) var gpuPower: Double = 0
    private(set) var dramPower: Double = 0
    /// 最近一次成功的分项功耗采样时刻。超过约 30s 未更新视为陈旧，
    /// UI 只显示绝对瓦数、不再计算占比。
    private(set) var lastComponentPowerAt: Date = .distantPast

    // MARK: 续航/充电估算（RuntimeEstimator 结果；nil = 数据不足，正在校准）
    /// 离电续航 App 估算。置信度低于门槛时保持 nil。
    private(set) var dischargeEstimate: EstimationResult?
    /// 充电剩余时间 App 估算（按当前充电速度）。
    private(set) var chargeEstimate: EstimationResult?
    /// IOPowerSources 的系统剩余时间（独立证据，永不与 App 证据静默混算）
    private(set) var systemReportedEstimate: EstimationResult?
    /// IOPowerSources 的系统充满剩余时间（独立证据，仅在充电目标为 100% 时可用）
    private(set) var systemReportedChargeEstimate: EstimationResult?
    /// 充电剩余时间展示优先级：100% 目标且仅有未聚合单点实时功率时优先采用系统估算，
    /// 历史斜率、已聚合功率证据或自定义充电上限仍优先 App 估算。
    var preferredChargeEstimate: EstimationResult? {
        guard let goal = chargePolicySnapshot.expiring(at: Date(), ttl: ChargePolicyMonitor.cacheTTL)
            .chargingEstimateTargetPercent, currentLevelKnown, currentLevel < Double(goal) else { return nil }
        let estimate = RuntimeEstimator.preferredChargeEstimate(
            app: chargeEstimate,
            system: systemReportedChargeEstimate,
            currentLevel: currentLevel
        )
        return estimate?.goalPercent == Double(goal) ? estimate : nil
    }

    /// 最近完成的分钟聚合环形缓冲（估算器输入，硬上限）
    @ObservationIgnored private var recentAggregates: [MinuteAggregate] = []
    private static let recentAggregatesLimit = 120
    /// 上一轮读取的 IOPS 系统剩余时间（分钟）
    @ObservationIgnored private var lastSystemReportedMinutes: Int = -1
    /// 估算重算节流：除分钟快照/电源切换外最多每 30 秒一次
    @ObservationIgnored private var lastEstimateRecalcAt = Date.distantPast
    private static let estimateRecalcInterval: TimeInterval = 30

    /// Helper 服务开关（默认关闭，用户在设置/功耗页手动开启；只控制分项采样是否运行）。
    /// 开启后才会安装 Helper 并读取 CPU/GPU/内存分项功耗。
    private(set) var helperEnabled: Bool
    /// Helper 生命周期状态机（可注入边界；关闭高级采样绝不卸载）
    private(set) var helperLifecycle: HelperLifecycleController
    /// 供 UI 读取的 Helper 生命周期状态
    var helperState: HelperLifecycleState { helperLifecycle.state }
    /// 供 UI 门控按钮/开关：涵盖正在进行中的特权安装/卸载操作
    var isHelperBusy: Bool { helperLifecycle.isBusy }
    /// 是否检测到旧版 BatteryBar 后台服务残留（com.batterybar.helper）
    var hasLegacyHelperInstalled: Bool { helperLifecycle.legacyHelperInstalled }
    /// 供设置页判断后台服务是否已安装（含旧版 BatteryBar 残留；均未安装时禁用“移除辅助服务…”）
    var isHelperInstalled: Bool {
        helperLifecycle.installedState != .notInstalled || helperLifecycle.legacyHelperInstalled
    }
    /// 后台辅助服务是否已安装且为最新版本（已就绪时开启高级采样无需再次输入管理员密码）。
    var isHelperCurrentOnDisk: Bool {
        helperLifecycle.installedState == .current && !helperLifecycle.legacyHelperInstalled
    }

    @ObservationIgnored private var isComponentPowerSampleInFlight = false
    @ObservationIgnored private let helperClient = HelperClient()
    /// 供休眠控制等共享模块复用同一个 HelperClient（双通道 XPC）。
    var sharedHelperClient: HelperClient { helperClient }
    /// 系统即将进入睡眠事件回调（供休眠控制自动终止保持唤醒会话，复用唯一 SleepWatcher）。
    @ObservationIgnored var onSystemWillSleep: (() -> Void)?
    /// 屏幕息屏/亮屏事件回调（供休眠控制事件驱动刷新显示器策略）。
    @ObservationIgnored var onScreensStateChanged: (() -> Void)?
    /// 供电状态/电量/热压力更新回调（供休眠控制低电量与拔电保护实时裁决）。
    @ObservationIgnored var onTelemetryUpdated: (() -> Void)?
    /// 整机实时功率（按 0.1 W 舍入）变化回调（供「百分比与功耗」状态栏样式按需刷新，零额外定时器）。
    @ObservationIgnored var onMenuBarPowerTick: (() -> Void)?
    @ObservationIgnored private var lastMenuBarPowerTenths: Int?
    @ObservationIgnored private var lastMenuBarBatteryPowerTenths: Int?
    @ObservationIgnored private var lastMenuBarAdapterInputTenths: Int?
    @ObservationIgnored private var componentGeneration: UInt64 = 0
    @ObservationIgnored private var componentTask: Task<Void, Never>?
    @ObservationIgnored private var isComponentWarmupPolling = false
    @ObservationIgnored private var componentWarmupAttempts = 0
    private(set) var cpuPowerAvailable = false
    private(set) var gpuPowerAvailable = false
    private(set) var dramPowerAvailable = false
    private(set) var componentPowerError: String?
    @ObservationIgnored private var isSleeping: Bool = false
    @ObservationIgnored private var areScreensSleeping: Bool = false
    @ObservationIgnored private var isStarted: Bool = false
    @ObservationIgnored private var isPowerPageVisible: Bool = false
    @ObservationIgnored private var chargeCompletionTracker = ChargeCompletionTracker()
    @ObservationIgnored private var estimateStateSince = Date()
    @ObservationIgnored private var chargingSource = ChargingSourceTracker()
    /// 标记本次启动是否已完成首次有效供电状态的连续性恢复，仅在冷启动首读时允许回溯磁盘快照。
    @ObservationIgnored private var hasEstablishedInitialContinuity = false
    @ObservationIgnored private let isDisplayAwake: @Sendable () -> Bool
    /// 高级采样开关持久化键
    private static let helperEnabledKey = "BatteryArchiveHelperEnabled"
    /// 升级导致 Helper 待更新时暂存用户的开启意图，待共用 Helper 更新就绪后自动恢复，避免静默丢失设置。
    private static let helperResumeAfterUpdateKey = "BatteryArchiveHelperResumeAfterUpdate"
    @ObservationIgnored private let userDefaults: UserDefaults

    init(
        dataStore: DataStore = .shared,
        processEnergyMonitor: ProcessEnergyMonitor? = nil,
        sleepWatcher: SleepWatcher = SleepWatcher(),
        readBase: (() -> BatteryReader.BatteryReading?)? = nil,
        isDisplayAwake: @escaping @Sendable () -> Bool = { CGDisplayIsAsleep(CGMainDisplayID()) == 0 },
        helperLifecycle: HelperLifecycleController? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.dataStore = dataStore
        self.userDefaults = userDefaults
        self.helperEnabled = userDefaults.object(forKey: Self.helperEnabledKey) as? Bool ?? false
        self.sleepWatcher = sleepWatcher
        let reader = BatteryReader()
        self.reader = reader
        self.readBase = readBase ?? reader.readBatteryReading
        let monitor = processEnergyMonitor ?? ProcessEnergyMonitor()
        self.processEnergyMonitor = monitor
        self.isDisplayAwake = isDisplayAwake
        self.usageAggregator = UsageTelemetryAggregator(
            measurementEpoch: dataStore.usageMeasurementEpoch
        )
        let resolvedLifecycle = helperLifecycle
            ?? HelperLifecycleController(ops: SystemHelperLifecycleOps(installer: HelperInstaller(), client: helperClient))
        self.helperLifecycle = resolvedLifecycle
        self.healthHistory = dataStore.healthHistory()
        resolvedLifecycle.onSharedHelperBecameCurrent = { [weak self] in
            self?.resumeAdvancedSamplingIfPendingUpdate()
        }
        registerHealthHistoryObserver()
        if processEnergyMonitor == nil {
            monitor.shouldProbeSystemProcesses = { [weak self] userTotalWatts, hasUserConsumers in
                guard let self else { return false }
                let componentFresh = Date().timeIntervalSince(self.lastComponentPowerAt) <= 30
                let highCPU = self.helperEnabled && componentFresh && self.cpuPowerAvailable && self.cpuPower >= 2.5
                let highSystem = self.currentPowerAvailable && self.currentWattage >= 10.0
                if !hasUserConsumers {
                    return highCPU || highSystem
                }
                // 即使有用户应用上榜，若 CPU 实测远高于用户应用合计（例如 Spotlight 索引吃掉 10W），仍补扫系统进程
                return highCPU && self.cpuPower >= 4.0 && userTotalWatts < self.cpuPower * 0.45
            }
        }
        chargePolicyMonitor.onChange = { [weak self] snapshot, revision in
            guard let self else { return }
            let changed = self.chargePolicySnapshot != snapshot || self.chargePolicyRevision != revision
            if self.chargePolicySnapshot != snapshot { self.chargePolicySnapshot = snapshot }
            if self.chargePolicyRevision != revision { self.chargePolicyRevision = revision }
            if let target = snapshot.targetPercent, self.currentLevel >= Double(target) {
                self.cancelChargeConfirmation()
            }
            if self.isStarted, !self.isSleeping, changed { self.recalculateEstimates() }
        }
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        registerHealthHistoryObserver()
        reloadHealthHistory()
        usageAggregator = UsageTelemetryAggregator(measurementEpoch: dataStore.usageMeasurementEpoch)
        let displayAwake = isDisplayAwake()
        isSleeping = false
        usageScreenOn = displayAwake
        areScreensSleeping = !displayAwake
        lastUsagePublishMinute = nil
        lastUsageExternal = nil

        aggregator = WindowTelemetryAggregator()
        recentAggregates.removeAll()
        lastReading = nil
        hasEstablishedInitialContinuity = false
        estimateStateSince = Date()

        // 首次启动时若窗口已经停留在功耗页（如启动直达功耗页），同步拉起按需归因采样。
        syncProcessEnergyMonitor()
        // 接线 SleepWatcher：通过系统休眠/唤醒事件维护 isSleeping 与睡眠时长，
        // 并在睡眠开始立即截断聚合器连续量
        sleepWatcher.onSleep = { [weak self] in
            MainActor.assumeIsolated { self?.handleSleep() }
        }
        sleepWatcher.onWake = { [weak self] in
            MainActor.assumeIsolated { self?.handleWake() }
        }
        sleepWatcher.onScreensSleep = { [weak self] in
            MainActor.assumeIsolated { self?.handleScreensSleep() }
        }
        sleepWatcher.onScreensWake = { [weak self] in
            MainActor.assumeIsolated { self?.handleScreensWake() }
        }
        sleepWatcher.start()

        registerSystemEventSources()

        // 首次读取同时用于 UI、历史与策略刷新，避免重复访问 IOKit。
        chargePolicyMonitor.start()
        sampleStorage()
        if lastReading == nil { chargePolicyMonitor.refreshIfNeeded() }

        // 健康口径：先以 IORegistry 容量比作为「估算」回退占位（明确标注），
        // 随后后台读取 macOS 系统报告值（首选口径）覆盖；不因容量比>0 而跳过。
        // 不再在启动时额外 spawn system_profiler 拉取界面未展示的序列号/机型字段。
        applyFallbackHealth()
        refreshSystemHealthInBackground()

        // Helper 服务：启动时只做休眠态版本检查（不建立 XPC、不触发 launchd），
        // 绝不自动安装/升级/弹管理员授权。
        // - 若原本开启但旧版 Helper 需要更新：暂停运行态并记下恢复意图，待共用 Helper 更新就绪后自动恢复；
        // - 若磁盘 Helper 已被外部移除（.notInstalled）：清空运行态与恢复意图，不假装开启；
        // - 若先前因待更新暂停且此刻共用 Helper 已是最新：静默恢复高级采样，无需重复手动开启。
        Task { @MainActor [weak self] in
            guard let self else { return }
            let initialEnabled = self.helperEnabled
            let hadPendingResume = self.userDefaults.bool(forKey: Self.helperResumeAfterUpdateKey)
            let state = await self.helperLifecycle.refreshAtStartup(enabled: initialEnabled)
            guard self.isStarted else { return }
            if self.helperEnabled, state != .enabled {
                self.persistAdvancedSamplingResumeAfterUpdate(state == .needsUpdate)
                self.persistAdvancedSamplingEnabled(false)
                self.helperEnabled = false
                self.stopComponentPowerTimer()
            } else if !self.helperEnabled, hadPendingResume, self.isHelperCurrentOnDisk {
                self.resumeAdvancedSamplingIfPendingUpdate()
            } else if self.helperEnabled, state == .enabled {
                self.persistAdvancedSamplingResumeAfterUpdate(false)
                self.restartComponentPowerTimer(sampleImmediately: true)
            }
        }

        // RunLoop 会持有重复定时器。闭包只弱持有采样器，确保未显式 stop 时也能释放。
        let st = Timer(timeInterval: SamplingCadence.historyInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sampleStorage() }
        }
        RunLoop.main.add(st, forMode: .common)
        storageTimer = st

        let policyTimer = Timer(timeInterval: ChargePolicyMonitor.fallbackRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isStarted, !self.isSleeping else { return }
                self.chargePolicyMonitor.refreshIfNeeded()
            }
        }
        RunLoop.main.add(policyTimer, forMode: .common)
        chargePolicyTimer = policyTimer

        // 基础读数定时器
        restartTimer()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        awaitingPlugIn = false
        cancelChargeConfirmation()
        usageAggregator.stop(at: Date(), monotonicTime: ProcessInfo.processInfo.systemUptime)
        dataStore.saveUsageBuckets(usageAggregator.takeCompleted())
        // 先关闭运行态门控：此后到达的定时器回调、事件回调、迟到 Task 一律
        // 不得写状态或 journal；随后才撤销各事件源与定时器。
        pendingEventReadTask?.cancel()
        pendingEventReadTask = nil
        pendingSurfaceRefreshTask?.cancel()
        pendingSurfaceRefreshTask = nil
        pendingTransientReconcileTask?.cancel()
        pendingTransientReconcileTask = nil
        hasRetriedTransientSourceMismatch = false
        lastBaseSampleMonotonic = nil
        // 复位合并窗口：若 stop 恰发生在 delay 窗口内，pendingSince 会永久滞留，
        // 之后的 start() 里所有事件都会被判 mergeIntoPending 而不再立即读取，
        // 事件驱动采样静默失效。此处按「已完成」记账清空 pending 状态。
        baseReadingCoalescer.fireCompleted(at: Date())
        dispatchTimer?.cancel()
        dispatchTimer = nil
        stopComponentPowerTimer()
        processEnergyMonitor.setActive(false)
        storageTimer?.invalidate()
        storageTimer = nil
        chargePolicyTimer?.invalidate()
        chargePolicyTimer = nil
        chargePolicyMonitor.stop()
        invalidateChargingObservationContinuity()
        persistCompletedBeforePause()
        sleepWatcher.stop()
        unregisterSystemEventSources()
        unregisterHealthHistoryObserver()
    }

    isolated deinit {
        stop()
        // 健康档案观察者在 init 就已注册，即使从未启动也要移除。
        unregisterHealthHistoryObserver()
    }

    // MARK: - 系统事件（IOPS / 低电量模式 / 热压力）

    /// 注册事件源：IOPS 电源变化用专用 RunLoop source；低电量模式与热压力用
    /// Foundation 系统通知。回调统一进入合并窗口后触发立即读取。
    private func registerSystemEventSources() {
        // IOPS 回调是 C 函数指针，不能捕获 Swift 上下文；通过 context 指针
        // 传回弱引用盒子。box 用 passRetained 交给 C context 持有：即使本实例
        // 未配对 stop() 就释放，盒子依然存活，回调经弱引用安全返回。
        // source 只挂在主 RunLoop 上，注销在主线程同步完成，
        // 回调内 assumeIsolated 安全且不会在 stop 后再触发。
        let box = WeakSamplerBox(self)
        let context = Unmanaged.passRetained(box).toOpaque()
        let callback: IOPowerSourceCallbackType = { rawContext in
            guard let rawContext else { return }
            let box = Unmanaged<WeakSamplerBox>.fromOpaque(rawContext).takeUnretainedValue()
            guard let sampler = box.sampler as? PowerSampler else { return }
            MainActor.assumeIsolated { sampler.handlePowerSourceEvent() }
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerSourceRegistration = (source, context)
        } else {
            Unmanaged<WeakSamplerBox>.fromOpaque(context).release()
        }

        let center = NotificationCenter.default
        systemEventObservers.append(center.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemEvent() }
        })
        systemEventObservers.append(center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncThermalLevelFromProcessInfo()
                self.handleSystemEvent()
            }
        })
    }

    private func unregisterSystemEventSources() {
        if let (source, context) = powerSourceRegistration {
            CFRunLoopSourceInvalidate(source)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            powerSourceRegistration = nil
            Unmanaged<WeakSamplerBox>.fromOpaque(context).release()
        }
        for observer in systemEventObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        systemEventObservers.removeAll()
    }

    private func registerHealthHistoryObserver() {
        guard healthHistoryObserver == nil else { return }
        healthHistoryObserver = NotificationCenter.default.addObserver(
            forName: .batteryHealthHistoryDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.healthHistoryObserver != nil else { return }
                self.reloadHealthHistory()
            }
        }
    }

    private func unregisterHealthHistoryObserver() {
        if let observer = healthHistoryObserver {
            NotificationCenter.default.removeObserver(observer)
            healthHistoryObserver = nil
        }
    }

    private func reloadHealthHistory() {
        let updated = dataStore.healthHistory()
        if updated != healthHistory {
            healthHistory = updated
        }
    }

    /// 事件入口：合并窗口内的重复通知只产生一次读取。
    private func handleSystemEvent() {
        guard isStarted else { return }
        switch baseReadingCoalescer.eventReceived(now: Date()) {
        case .fireNow:
            sampleUI()
        case .delay(let delay):
            scheduleDelayedEventRead(after: delay)
        case .mergeIntoPending:
            break
        }
    }

    /// IOPS 电源变化也检查慢变策略并失效适配器缓存（确保 USB-C ↔ MagSafe 3 换口即时更新）。
    private func handlePowerSourceEvent() {
        guard isStarted else { return }
        reader.invalidateAdapterCache()
        chargePolicyMonitor.refreshIfNeeded(force: true)
        handleSystemEvent()
    }

    /// 插拔充电器瞬间若 IOPS 与 IORegistry 的 `isCharging` 短暂不一致，
    /// 约 0.5 秒后单次复查对齐充放电状态，避免后台等待 15 秒兜底轮询；每次连续不一致最多触发一次。
    private func scheduleTransientSourceReconcileIfNeeded() {
        guard isStarted, !isSleeping, !hasRetriedTransientSourceMismatch, pendingTransientReconcileTask == nil else {
            return
        }
        hasRetriedTransientSourceMismatch = true
        pendingTransientReconcileTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.pendingTransientReconcileTask = nil
            guard self.isStarted, !self.isSleeping, !self.currentSourceKnown else { return }
            self.sampleUI()
        }
    }

    private func cancelChargeConfirmation() {
        guard let task = chargeConfirmationTask else { return }
        task.cancel()
        chargeConfirmationTask = nil
    }

    /// 只为实际观察到的离电 → 接电启动一次确认。保留真实充电标志，统计和估算照常使用原始读数。
    private func updateChargeConfirmation(external: Bool, target: Int?) {
        let justPluggedIn = awaitingPlugIn && external
        awaitingPlugIn = !external
        guard external, !currentIsCharging, currentLevel < Double(target ?? 100),
              currentChargingBehaviorObservation?.state == .reasonUnknown else {
            cancelChargeConfirmation()
            return
        }
        guard justPluggedIn, chargeConfirmationTask == nil else { return }
        let start = ContinuousClock.now
        chargeConfirmationTask = Task { @MainActor [weak self] in
            for offset in [1, 3] {
                try? await Task.sleep(until: start + .seconds(offset), clock: .continuous)
                guard !Task.isCancelled, let self, self.isStarted, !self.isSleeping else { return }
                self.sampleUI()
                guard !Task.isCancelled else { return }
                if ContinuousClock.now >= start + .seconds(3) { break }
            }
            self?.chargeConfirmationTask = nil
        }
    }

    private func scheduleDelayedEventRead(after delay: TimeInterval) {
        pendingEventReadTask?.cancel()
        pendingEventReadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isStarted else { return }
            self.baseReadingCoalescer.fireCompleted(at: Date())
            self.sampleUI()
        }
    }

    // MARK: - 界面可见性

    /// 登记主窗口 / 菜单栏弹窗的可见性。任一界面打开即切到前台节奏：
    /// 已有新鲜读数（<20s）时不阻塞首帧，在下一轮异步补采（1.5s 内刚采过直接去重跳过）；
    /// 来源未知或读数过期则立即同步读取。
    /// 只有最后一个界面关闭后才回到后台低频，避免两个界面互相覆盖生命周期。
    /// 主窗口隐藏/最小化时同步停止按需分项采样；仅打开菜单栏弹窗绝不启动 Helper 轮询。
    func setReadingSurface(_ surface: LiveReadingSurface, visible: Bool) {
        let oldInterval = effectiveRefreshInterval
        guard liveReadingDemand.set(surface, visible: visible) else { return }

        let active = liveReadingDemand.hasVisibleSurface
        if active != isForegroundReadingActive {
            isForegroundReadingActive = active
        }
        if active {
            flushPendingBackgroundReadTimestamps()
        } else {
            pendingSurfaceRefreshTask?.cancel()
            pendingSurfaceRefreshTask = nil
        }
        if surface == .mainWindow {
            if visible {
                if shouldPollComponentPower {
                    restartComponentPowerTimer(sampleImmediately: true)
                }
            } else {
                stopComponentPowerTimer()
            }
            syncProcessEnergyMonitor()
        }
        let newInterval = effectiveRefreshInterval

        guard isStarted else { return }

        if oldInterval != newInterval {
            // 最后一帧前台读数只能保持 10 秒。切到 15 秒后台周期时先按旧节奏衔接一次。
            let age = lastBaseSampleMonotonic.map { ProcessInfo.processInfo.systemUptime - $0 }
            restartTimer(firstDelay: SamplingCadence.firstDelay(
                from: oldInterval, to: newInterval, sampleAge: age
            ))
        }

        if visible {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let sampleAge = lastBaseSampleMonotonic.map { nowUptime - $0 }
            switch Self.surfaceRefreshDecision(
                sourceKnown: currentSourceKnown,
                lastSampleAge: sampleAge
            ) {
            case .sampleImmediately:
                pendingSurfaceRefreshTask?.cancel()
                pendingSurfaceRefreshTask = nil
                sampleUI()
            case .deferAsync:
                scheduleDeferredSurfaceRefresh()
            case .skipDuplicate:
                break
            }
            chargePolicyMonitor.refreshIfNeeded(force: true)
        }
    }

    /// 显式立即执行一次基础采样（跳过界面打开时的异步延后与去重窗口）。
    func sampleNow() {
        pendingSurfaceRefreshTask?.cancel()
        pendingSurfaceRefreshTask = nil
        sampleUI()
    }

    private func scheduleDeferredSurfaceRefresh() {
        guard pendingSurfaceRefreshTask == nil else { return }
        pendingSurfaceRefreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.pendingSurfaceRefreshTask = nil
            guard self.isStarted, self.liveReadingDemand.hasVisibleSurface else { return }
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if let last = self.lastBaseSampleMonotonic {
                let age = nowUptime - last
                if age >= 0, age < Self.surfaceRefreshDedupInterval {
                    return
                }
            }
            self.sampleUI()
        }
    }

    /// 登记「功耗」页是否处于当前主窗口活跃页面。
    /// 仅当主窗口可见且停留在功耗页、未休眠/未息屏时才轮询 Helper；
    /// 离开功耗页立即停表并取消在途 XPC，让 Helper 60 秒后自然空闲退出以停止 powermetrics。
    func setPowerPageVisible(_ visible: Bool) {
        guard visible != isPowerPageVisible else { return }
        isPowerPageVisible = visible
        if visible {
            if shouldPollComponentPower {
                restartComponentPowerTimer(sampleImmediately: true)
            }
        } else {
            stopComponentPowerTimer()
        }
        syncProcessEnergyMonitor()
    }

    private func syncProcessEnergyMonitor() {
        processEnergyMonitor.setActive(isStarted && isComponentPowerDemandActive)
    }

    private func syncThermalLevelFromProcessInfo() {
        let next = SystemThermalLevel(processInfoState: ProcessInfo.processInfo.thermalState)
        if next != thermalLevel {
            thermalLevel = next
        }
    }

    /// 当前界面与睡眠状态是否满足按需分项采样条件（不含 Helper 开关与生命周期状态）。
    var isComponentPowerDemandActive: Bool {
        isPowerPageVisible
            && liveReadingDemand.isVisible(.mainWindow)
            && !isSleeping
            && !areScreensSleeping
    }

    /// 供诊断与测试观测分项采样定时器是否处于运行态。
    var isComponentPowerPollingActive: Bool {
        componentPowerTimer != nil
    }

    private var shouldPollComponentPower: Bool {
        ComponentReadingGate.shouldApply(
            helperEnabled: helperEnabled,
            lifecycleState: helperLifecycle.state,
            isStarted: isStarted,
            isPowerPageVisible: isComponentPowerDemandActive
        )
    }

    private var effectiveRefreshInterval: TimeInterval {
        SamplingCadence.effectiveInterval(hasVisibleSurface: liveReadingDemand.hasVisibleSurface)
    }

    /// 重启基础读数定时器。前台 5 秒、后台 15 秒；间隔是兜底读取尝试频率，
    /// 不代表电池驱动每轮都会发布新值（驱动可能数秒至十余秒才批量发布）。
    private func restartTimer(firstDelay: TimeInterval? = nil) {
        dispatchTimer?.cancel()
        let interval = effectiveRefreshInterval

        let timer = DispatchSource.makeTimerSource(queue: .main)
        let leewayMilliseconds = isForegroundReadingActive ? 500 : 2_000
        timer.schedule(
            deadline: .now() + (firstDelay ?? interval),
            repeating: interval,
            leeway: .milliseconds(leewayMilliseconds)
        )
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.reusableReading == nil else { return }
                self.sampleUI()
            }
        }
        timer.resume()
        dispatchTimer = timer
    }

    /// 按需高级分项采样：仅在用户开启 Helper、服务处于 enabled、主窗口可见且停留在「功耗」页、
    /// 且系统/屏幕未休眠时向 Helper 拉取 CPU/GPU/DRAM 读数；
    /// 刚进入功耗页尚未拿到新鲜首帧时以 1 秒快查直到首帧落定，随后切回 4 秒稳态；
    /// 离开功耗页立即停表，Helper 在连续 60 秒无分项请求后的空闲检查中停止功耗采集。
    private func restartComponentPowerTimer(sampleImmediately: Bool) {
        stopComponentPowerTimer()
        guard shouldPollComponentPower else { return }
        let needsWarmup = Date().timeIntervalSince(lastComponentPowerAt) > 15
        isComponentWarmupPolling = needsWarmup
        componentWarmupAttempts = 0
        if sampleImmediately { sampleComponentPower() }
        scheduleComponentPowerTimer(interval: needsWarmup ? SamplingCadence.componentPowerWarmupRetryInterval : SamplingCadence.componentPowerInterval)
    }

    private func scheduleComponentPowerTimer(interval: TimeInterval) {
        componentPowerTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let leewayMs = interval <= 1.5 ? 150 : 500
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .milliseconds(leewayMs)
        )
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.sampleComponentPower()
            }
        }
        timer.resume()
        componentPowerTimer = timer
    }

    private func stopComponentPowerTimer() {
        componentGeneration &+= 1
        componentTask?.cancel()
        componentTask = nil
        isComponentPowerSampleInFlight = false
        isComponentWarmupPolling = false
        componentWarmupAttempts = 0
        componentPowerTimer?.cancel()
        componentPowerTimer = nil
    }

    private func sampleComponentPower() {
        // 开关、生命周期、主窗口功耗页可见性与唤醒态多重门控；不满足条件时绝不发起 XPC。
        guard shouldPollComponentPower, !isComponentPowerSampleInFlight else { return }
        isComponentPowerSampleInFlight = true
        let generation = componentGeneration
        componentTask = Task { @MainActor [weak self] in
            defer {
                if let self, generation == self.componentGeneration {
                    self.isComponentPowerSampleInFlight = false
                }
            }
            guard let self else { return }
            do {
                let component = try await self.helperClient.readComponentPower()
                guard generation == self.componentGeneration, !Task.isCancelled,
                      self.shouldPollComponentPower else { return }
                let age = Date().timeIntervalSince(component.receivedAt)
                guard age >= -2, age <= 30 else {
                    self.clearComponentReadings()
                    if self.isComponentWarmupPolling {
                        self.componentWarmupAttempts += 1
                        if self.componentWarmupAttempts >= 15 {
                            self.isComponentWarmupPolling = false
                            self.scheduleComponentPowerTimer(interval: SamplingCadence.componentPowerInterval)
                        }
                    }
                    return
                }
                if self.isComponentWarmupPolling {
                    self.isComponentWarmupPolling = false
                    self.scheduleComponentPowerTimer(interval: SamplingCadence.componentPowerInterval)
                }
                if self.componentPowerError != nil { self.componentPowerError = nil }
                if self.lastComponentPowerAt != component.receivedAt { self.lastComponentPowerAt = component.receivedAt }
                let cpuAvail = component.cpu != nil
                let gpuAvail = component.gpu != nil
                let dramAvail = component.dram != nil
                let cpuVal = component.cpu ?? 0
                let gpuVal = component.gpu ?? 0
                let dramVal = component.dram ?? 0
                if self.cpuPowerAvailable != cpuAvail { self.cpuPowerAvailable = cpuAvail }
                if self.gpuPowerAvailable != gpuAvail { self.gpuPowerAvailable = gpuAvail }
                if self.dramPowerAvailable != dramAvail { self.dramPowerAvailable = dramAvail }
                if Self.shouldPublishComponentPower(current: self.cpuPower, incoming: cpuVal) { self.cpuPower = cpuVal }
                if Self.shouldPublishComponentPower(current: self.gpuPower, incoming: gpuVal) { self.gpuPower = gpuVal }
                if Self.shouldPublishComponentPower(current: self.dramPower, incoming: dramVal) { self.dramPower = dramVal }
            } catch {
                guard generation == self.componentGeneration, !Task.isCancelled,
                      self.shouldPollComponentPower else { return }
                self.clearComponentReadings(clearError: false)
                if self.componentPowerError != error.localizedDescription {
                    self.componentPowerError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Sleep / Wake

    private func handleSleep() {
        guard isStarted, !isSleeping else { return }
        let now = Date()
        let monotonic = ProcessInfo.processInfo.systemUptime
        // 睡眠期间没有行为观测：不把睡前充电状态延伸到唤醒后的状态。
        invalidateChargingObservationContinuity(at: now)
        isSleeping = true
        awaitingPlugIn = false
        cancelChargeConfirmation()
        areScreensSleeping = true
        pendingTransientReconcileTask?.cancel()
        pendingTransientReconcileTask = nil
        hasRetriedTransientSourceMismatch = false
        stopComponentPowerTimer()
        syncProcessEnergyMonitor()
        usageAggregator.sleep(at: now, monotonicTime: monotonic)
        publishUsage(at: now, force: true)
        // 睡眠期间连续量立即截断，不得把睡前功率延伸进睡眠窗口
        reader.resetPowerAccumulators()
        persistCompletedBeforePause()
        onSystemWillSleep?()
    }

    private func handleScreensSleep() {
        guard isStarted else { return }
        areScreensSleeping = true
        stopComponentPowerTimer()
        syncProcessEnergyMonitor()
        let now = Date()
        usageScreenOn = false
        usageAggregator.changeScreen(on: false, at: now, monotonicTime: ProcessInfo.processInfo.systemUptime)
        publishUsage(at: now, force: true)
        if !isSleeping { sampleUI() }
        onScreensStateChanged?()
    }

    private func handleScreensWake() {
        guard isStarted, !isSleeping else { return }
        areScreensSleeping = false
        let now = Date()
        usageScreenOn = true
        usageAggregator.changeScreen(on: true, at: now, monotonicTime: ProcessInfo.processInfo.systemUptime)
        publishUsage(at: now, force: true)
        sampleUI()
        if shouldPollComponentPower {
            restartComponentPowerTimer(sampleImmediately: true)
        }
        syncProcessEnergyMonitor()
        onScreensStateChanged?()
    }

    private func handleWake() {
        guard isStarted else { return }
        let now = Date()
        usageAggregator.wake(at: now, monotonicTime: ProcessInfo.processInfo.systemUptime)
        // 开盖唤醒时 screensDidWake 可能早于 didWake 到达（当时 isSleeping 仍为 true 被忽略），
        // 直接按主显示器硬件休眠状态同步：暗唤醒（Power Nap）下 CGDisplayIsAsleep 仍为非 0，
        // 不会误计为亮屏；正常亮屏唤醒下立即恢复 screenOn=true。
        let displayAwake = isDisplayAwake()
        usageScreenOn = displayAwake
        areScreensSleeping = !displayAwake
        publishUsage(at: now, force: true)
        isSleeping = false
        // 唤醒后立即重新读取，不等下一个兜底 deadline；系统健康也按 TTL 刷新
        if isStarted {
            sampleUI()
            chargePolicyMonitor.refreshIfNeeded(force: true)
            refreshSystemHealthInBackground()
            if shouldPollComponentPower {
                restartComponentPowerTimer(sampleImmediately: true)
            }
            syncProcessEnergyMonitor()
        }
    }

    // MARK: - 基础读取

    /// 仅周期轮询与定时落盘可以复用同一分钟的新鲜读数。插拔、唤醒和显式刷新始终实读。
    private var reusableReading: BatteryReader.BatteryReading? {
        guard let lastReading, let lastBaseSampleMonotonic else { return nil }
        let age = ProcessInfo.processInfo.systemUptime - lastBaseSampleMonotonic
        let now = Date()
        guard (0..<Self.surfaceRefreshDedupInterval).contains(age),
              (0..<Self.surfaceRefreshDedupInterval).contains(now.timeIntervalSince(lastReading.readAt)),
              WindowTelemetryAggregator.floorToWindow(lastReading.readAt) == WindowTelemetryAggregator.floorToWindow(now)
        else { return nil }
        return lastReading
    }

    private func sampleUI() {
        guard isStarted, !isSleeping else { return }
        // IOPS 失败不伪造 0%/离电；旧百分比保留，实时遥测必须标记不可用。
        guard let reading = readBase() else {
            handleBaseReadingFailure(at: Date())
            return
        }
        applyBaseReading(reading)
    }

    private func handleBaseReadingFailure(at date: Date) {
        cancelChargeConfirmation()
        lastBaseSampleMonotonic = nil
        pendingTransientReconcileTask?.cancel()
        pendingTransientReconcileTask = nil
        let wasKnown = currentSourceKnown
        let wasLevelKnown = currentLevelKnown
        publishBaseTelemetry(nil, at: date)
        invalidateChargingObservationContinuity(at: date)
        usageAggregator.invalidate(at: date, monotonicTime: ProcessInfo.processInfo.systemUptime)
        publishUsage(at: date, force: true)
        if wasKnown != currentSourceKnown || wasLevelKnown != currentLevelKnown {
            NotificationCenter.default.post(name: .init("PowerSamplerDidUpdate"), object: nil)
        }
        if lastMenuBarPowerTenths != nil || lastMenuBarBatteryPowerTenths != nil || lastMenuBarAdapterInputTenths != nil {
            lastMenuBarPowerTenths = nil
            lastMenuBarBatteryPowerTenths = nil
            lastMenuBarAdapterInputTenths = nil
            onMenuBarPowerTick?()
        }
        onTelemetryUpdated?()
    }

    /// Publish only: no persistence, notifications, hardware access or integration.
    /// A failed read preserves the last level, but cannot keep old watts/temperature valid.
    func publishBaseTelemetry(_ reading: BatteryReader.BatteryReading?, at date: Date = Date()) {
        guard let reading else {
            if currentLevelKnown { currentLevelKnown = false }
            if currentSourceKnown { currentSourceKnown = false }
            if currentPowerAvailable { currentPowerAvailable = false }
            if currentBatteryPowerAvailable { currentBatteryPowerAvailable = false }
            if currentAdapterInputAvailable { currentAdapterInputAvailable = false }
            if currentPowerIsEstimated { currentPowerIsEstimated = false }
            if currentVoltage != 0 { currentVoltage = 0 }
            if currentAmperage != 0 { currentAmperage = 0 }
            if currentTemperature != nil { currentTemperature = nil }
            var loadChanged = false
            if let updated = updatedMetric(loadMetric, value: nil, source: .unavailable, readAt: date) {
                loadMetric = updated
                loadChanged = true
            }
            var batChanged = false
            if let updated = updatedMetric(batteryPowerMetric, value: nil, source: .unavailable, readAt: date) {
                batteryPowerMetric = updated
                batChanged = true
            }
            var inputChanged = false
            if let updated = updatedMetric(inputPowerMetric, value: nil, source: .unavailable, readAt: date) {
                inputPowerMetric = updated
                inputChanged = true
            }
            var tempChanged = false
            if let updated = updatedMetric(temperatureMetric, value: nil, source: .unavailable, readAt: date) {
                temperatureMetric = updated
                tempChanged = true
            }
            if isForegroundReadingActive {
                latestBackgroundReadAt = nil
            } else if !(loadChanged && batChanged && inputChanged && tempChanged) {
                latestBackgroundReadAt = date
            }
            return
        }
        let ps = reading.powerSource
        let info = reading.batteryInfo
        let external = reading.resolvedExternalConnected
        let known = external != nil
        let levelKnown = ps.level.isFinite
        let isPluggedIn = external ?? currentExternalConnected
        var publishedSemanticChange = false
        if levelKnown != currentLevelKnown { currentLevelKnown = levelKnown; publishedSemanticChange = true }
        if known != currentSourceKnown { currentSourceKnown = known; publishedSemanticChange = true }
        // 只在值真正变化时写 @Observable 属性：Observation 虽是属性级失效，
        // 无条件写仍会让读取该属性的视图逐 tick 重算。
        // 0.1W / 0.05°C 阈值滤掉遥测抖动；level/isCharging 等低频字段按相等门控。
        let wattage = reading.trustedSystemLoad ?? 0
        let validBattery = reading.validBatteryPower
        let validInput = reading.validInputPower
        let batteryPower = validBattery ?? 0
        let adapterInputPower = validInput ?? 0
        if ps.level != currentLevel { currentLevel = ps.level; publishedSemanticChange = true }
        if known && ps.isCharging != currentIsCharging { currentIsCharging = ps.isCharging; publishedSemanticChange = true }
        if isPluggedIn != currentExternalConnected { currentExternalConnected = isPluggedIn; publishedSemanticChange = true }
        if Self.shouldPublishPower(wattage, current: currentWattage, wasAvailable: currentPowerAvailable) {
            currentWattage = wattage
            publishedSemanticChange = true
        }
        if Self.shouldPublishPower(batteryPower, current: currentBatteryPower, wasAvailable: currentBatteryPowerAvailable) {
            currentBatteryPower = batteryPower
            publishedSemanticChange = true
        }
        // 电池包功率可用性（含可信 0W）与系统负载可用性分开发布：
        // UI 三处（弹窗功率行 / 侧栏状态 / 功耗页电池行）据此决定显示数值
        // 还是「不可用」，不得把启动初值 0.0W 冒充真实读数。
        if (validBattery != nil) != currentBatteryPowerAvailable {
            currentBatteryPowerAvailable = validBattery != nil
            publishedSemanticChange = true
        }
        let powerAvailable = reading.trustedSystemLoad != nil
        if powerAvailable != currentPowerAvailable { currentPowerAvailable = powerAvailable; publishedSemanticChange = true }
        if (info?.systemPowerIsEstimated ?? false) != currentPowerIsEstimated {
            currentPowerIsEstimated = info?.systemPowerIsEstimated ?? false
            publishedSemanticChange = true
        }
        if (info?.voltage ?? 0) != currentVoltage { currentVoltage = info?.voltage ?? 0; publishedSemanticChange = true }
        if (info?.instantAmperage ?? 0) != currentAmperage { currentAmperage = info?.instantAmperage ?? 0; publishedSemanticChange = true }
        if Self.shouldPublishPower(adapterInputPower, current: currentAdapterInputPower, wasAvailable: currentAdapterInputAvailable) {
            currentAdapterInputPower = adapterInputPower
            publishedSemanticChange = true
        }
        let inputAvailable = validInput != nil
        if inputAvailable != currentAdapterInputAvailable { currentAdapterInputAvailable = inputAvailable; publishedSemanticChange = true }
        let resolvedTemperature = reading.validTemperature
        switch (currentTemperature, resolvedTemperature) {
        case (nil, nil):
            break
        case let (old?, new?):
            if abs(new - old) >= 0.05 - 1e-9 {
                currentTemperature = new
                publishedSemanticChange = true
            }
        default:
            currentTemperature = resolvedTemperature
            publishedSemanticChange = true
        }
        let metricsChanged = updateQualityMetrics(reading)
        if isForegroundReadingActive || publishedSemanticChange || metricsChanged {
            if lastUpdateTime != reading.readAt {
                lastUpdateTime = reading.readAt
            }
            if isForegroundReadingActive {
                latestBackgroundSuccessAt = nil
                latestBackgroundReadAt = nil
            } else {
                latestBackgroundSuccessAt = nil
            }
        } else {
            latestBackgroundSuccessAt = reading.readAt
        }
    }

    /// 后台低频刷新系统健康度：启动一次、TTL 到期或唤醒后触发；
    /// system_profiler 在 detached 任务执行，绝不阻塞主线程、不进 5/15 秒路径。
    private func refreshSystemHealthInBackground() {
        guard BatteryHealthMetric.shouldRefresh(
            lastFetchAt: lastSystemHealthFetchAt, now: Date(), ttl: Self.systemHealthRefreshTTL
        ) else { return }
        lastSystemHealthFetchAt = Date()
        let reader = reader
        Task { @MainActor [weak self] in
            // system_profiler 为阻塞式子进程等待，放在 GCD utility 队列避免占用 Swift Concurrency 协作线程池。
            let reading = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: reader.readSystemHealth())
                }
            }
            guard let self, self.isStarted else { return }
            // 瞬时失败（spawn 失败/解析失败）不得降级既有口径：只有拿到新的
            // 系统读数才覆盖；失败时保留旧值（含启动时的回退口径），
            // TTL 到期后的下一次刷新自然重试，保持「系统值永远优先」口径一致。
            guard let reading else { return }
            self.applySystemHealth(reading)
        }
    }

    /// 应用后台 `system_profiler` 系统健康读数，并写入当日电池健康台账。
    func applySystemHealth(_ reading: SystemHealthReading) {
        let resolved = BatteryHealthMetric.resolved(
            systemReading: reading,
            maxCapacityMah: currentInfo?.maxCapacity ?? 0,
            designCapacityMah: currentInfo?.designCapacity ?? 0
        )
        if healthMetric != resolved { healthMetric = resolved }
        recordHealthTelemetry(at: reading.readAt)
    }

    /// 将当前已验证的电池硬件元数据与官方健康度写入永久本机日台账（零新增定时器，依赖既有事件驱动与防抖）。
    /// 跨日后若 `healthMetric.readAt` 仍属于前一日，绝不把昨日缓存健康度写入今日记录；
    /// 估算反推的满充容量同样不污染永久 mAh 趋势。
    func recordHealthTelemetry(info overrideInfo: BatteryInfo? = nil, at date: Date) {
        guard let info = overrideInfo ?? currentInfo, info.designCapacity > 0 else { return }
        let sameDaySystemHealth: (percent: Double, readAt: Date)? = if healthMetric.sourceIsSystem,
                                                                       healthMetric.percent > 0,
                                                                       let readAt = healthMetric.readAt,
                                                                       Calendar.current.isDate(readAt, inSameDayAs: date)
        {
            (healthMetric.percent, readAt)
        } else {
            nil
        }
        dataStore.recordHealthSample(
            date: date,
            systemHealthPercent: sameDaySystemHealth?.percent,
            systemHealthReadAt: sameDaySystemHealth?.readAt,
            fullChargeCapacityMah: (info.maxCapacity > 0 && !info.maxCapacityIsEstimated) ? info.maxCapacity : nil,
            nominalCapacityMah: info.nominalCapacity > 0 ? info.nominalCapacity : nil,
            designCapacityMah: info.designCapacity,
            cycleCount: info.cycleCount,
            designCycleCount: info.designCycleCount > 0 ? info.designCycleCount : nil,
            // 日峰值保留真实精度，不受界面 0.05°C 刷新门槛影响。
            temperatureC: temperatureMetric.value ?? currentTemperature
        )
    }

    /// 回退口径：FullChargeCapacity÷DesignCapacity，标注「容量比估算」；
    /// 全部缺失时保持不可用（percent=0），不默认 100。
    private func applyFallbackHealth() {
        let fallback = BatteryHealthMetric.resolved(
            systemReading: nil,
            maxCapacityMah: currentInfo?.maxCapacity ?? 0,
            designCapacityMah: currentInfo?.designCapacity ?? 0
        )
        if healthMetric.percent != fallback.percent || healthMetric.sourceIsSystem != fallback.sourceIsSystem {
            healthMetric = fallback
        }
    }

    /// 应用一轮成功的基础读取：发布可观察状态、更新质量样本、喂入聚合器。
    private func applyBaseReading(_ reading: BatteryReader.BatteryReading, storing: Bool = false) {
        lastReading = reading
        let ps = reading.powerSource
        let info = reading.batteryInfo
        let readAt = reading.readAt
        let external = reading.resolvedExternalConnected
        let known = external != nil
        lastBaseSampleMonotonic = known ? ProcessInfo.processInfo.systemUptime : nil
        let adapterChanged: Bool
        if external == true, ps.isCharging {
            adapterChanged = chargingSource.observe(port: info?.adapterDetails?.portKind,
                                                    number: info?.adapterDetails?.portNumber,
                                                    ratedWatts: info?.adapterWatts)
        } else {
            chargingSource = ChargingSourceTracker()
            adapterChanged = false
        }
        if adapterChanged {
            // 即使没采到拔线也切断旧充电速度。历史真实能量继续积分，估算只用换线后的完整分钟。
            estimateStateSince = readAt
        } else if known != currentSourceKnown || (known && (external != currentExternalConnected || ps.isCharging != currentIsCharging)) {
            if !hasEstablishedInitialContinuity, known, let external {
                hasEstablishedInitialContinuity = true
                estimateStateSince = RuntimeEstimator.restoredContinuityStart(
                    snapshots: dataStore.localSnapshots(limit: 120),
                    now: readAt,
                    externalConnected: external,
                    isCharging: ps.isCharging
                )
            } else {
                if known { hasEstablishedInitialContinuity = true }
                estimateStateSince = readAt
            }
        }
        if !known { invalidateChargingObservationContinuity(at: readAt) }
        if known {
            pendingTransientReconcileTask?.cancel()
            pendingTransientReconcileTask = nil
            hasRetriedTransientSourceMismatch = false
        } else {
            scheduleTransientSourceReconcileIfNeeded()
        }
        let isPluggedIn = external ?? currentExternalConnected
        let previousLevel = currentLevel
        let previousLevelKnown = currentLevelKnown
        let previousCharging = currentIsCharging
        let previousExternalConnected = currentExternalConnected
        let previousSourceKnown = currentSourceKnown
        let behavior = known ? ChargingBehaviorObservation.resolve(
            isPluggedIn: isPluggedIn,
            isCharging: ps.isCharging,
            chargeStatus: info?.chargeStatus ?? ps.chargeStatus,
            observedAt: readAt
        ) : nil

        publishBaseTelemetry(reading)
        // 仅在行为状态、暂停原因或来源变更时发布，避免每 5 秒因 observedAt 递增触发 5 个视图无效重绘。
        let behaviorChanged = behavior?.state != currentChargingBehaviorObservation?.state
            || behavior?.reason != currentChargingBehaviorObservation?.reason
            || behavior?.source != currentChargingBehaviorObservation?.source
        if behaviorChanged {
            currentChargingBehaviorObservation = behavior
        }
        let processInfo = ProcessInfo.processInfo
        if processInfo.isLowPowerModeEnabled != currentLowPowerModeEnabled {
            currentLowPowerModeEnabled = processInfo.isLowPowerModeEnabled
        }
        syncThermalLevelFromProcessInfo()
        // currentInfo 只承载界面使用的元数据。电压、电流、温度和功率已有独立
        // 可观察字段；若把这些高频值也纳入 BatteryInfo 等值比较，会平白多触发
        // 一次读取该属性的视图更新。
        publishMetadataIfNeeded(info)
        // 检查策略快照在当前采样时刻的有效性；一旦超过 TTL 立即降级为 stale，
        // 防止过期目标继续渗透到完成证据、通知和充电估算中。
        // chargePolicyRevision 由 ChargePolicyMonitor 单一维护，短暂 stale 后刷新同目标不破坏长充电会话的完成证据。
        let effectivePolicy = chargePolicySnapshot.expiring(at: readAt, ttl: ChargePolicyMonitor.cacheTTL)
        if let external {
            updateChargeConfirmation(external: external, target: effectivePolicy.targetPercent)
        }
        if effectivePolicy != chargePolicySnapshot {
            chargePolicySnapshot = effectivePolicy
            recalculateEstimates()
        }
        if ChargePolicySnapshot.shouldRefresh(lastReadAt: chargePolicySnapshot.readAt, now: readAt, ttl: ChargePolicyMonitor.cacheTTL) {
            chargePolicyMonitor.refreshIfNeeded(now: readAt)
        }

        let completionEvidence = known ? chargeCompletionTracker.observe(
            pluggedIn: isPluggedIn,
            isCharging: ps.isCharging,
            level: ps.level,
            targetPercent: effectivePolicy.completionNotificationTargetPercent,
            policyRevision: chargePolicyRevision
        ) : nil

        feedAggregator(reading)
        feedUsage(reading)
        recordHealthTelemetry(at: readAt)

        // IOPS 系统剩余时间作为独立证据保留（不透明值，不与 App 证据混算）
        lastSystemReportedMinutes = known && !adapterChanged ? ps.timeRemaining : -1

        // 状态栏与通知关心电量、充电态、接电态与来源可用性；相同数据不再每个轮询 tick 发通知。
        let statusChanged = previousLevel != currentLevel
            || previousLevelKnown != currentLevelKnown
            || previousCharging != currentIsCharging
            || previousExternalConnected != currentExternalConnected
            || previousSourceKnown != currentSourceKnown
        if statusChanged {
            NotificationCenter.default.post(name: .init("PowerSamplerDidUpdate"), object: nil)
            evaluateNotifications(
                level: currentLevel,
                externalConnected: external,
                isCharging: currentIsCharging,
                wasCharging: previousCharging,
                completionEvidence: completionEvidence
            )
        } else if external == false && !currentIsCharging && currentLevel <= 20 {
            // 启动时 NotificationManager 异步初始化完成或 30 分钟冷却到期后，即使整数电量尚未继续下降，也应评估低电量提醒。
            evaluateLowBatteryNotificationOnly(
                level: currentLevel,
                externalConnected: external,
                isCharging: currentIsCharging
            )
        }
        let nextPowerTenths: Int? = (currentPowerAvailable && currentWattage.isFinite && currentWattage >= 0)
            ? Int((currentWattage * 10.0).rounded())
            : nil
        let nextBatteryPowerTenths: Int? = (currentBatteryPowerAvailable && currentBatteryPower.isFinite && currentBatteryPower >= 0)
            ? Int((currentBatteryPower * 10.0).rounded())
            : nil
        let nextAdapterInputTenths: Int? = (currentAdapterInputAvailable && currentAdapterInputPower.isFinite && currentAdapterInputPower >= 0)
            ? Int((currentAdapterInputPower * 10.0).rounded())
            : nil
        let powerTickChanged = nextPowerTenths != lastMenuBarPowerTenths
            || nextBatteryPowerTenths != lastMenuBarBatteryPowerTenths
            || nextAdapterInputTenths != lastMenuBarAdapterInputTenths
        if powerTickChanged {
            lastMenuBarPowerTenths = nextPowerTenths
            lastMenuBarBatteryPowerTenths = nextBatteryPowerTenths
            lastMenuBarAdapterInputTenths = nextAdapterInputTenths
            if !statusChanged {
                onMenuBarPowerTick?()
            }
        }

        // 恢复已知来源后立即恢复估算。存储路径在并入最新分钟后统一重算。
        let reachedGoal = effectivePolicy.chargingEstimateTargetPercent.map {
            previousLevel < Double($0) && currentLevel >= Double($0)
        } ?? false
        if !storing, known, (adapterChanged || reachedGoal || !previousSourceKnown || isPluggedIn != previousExternalConnected
            || previousCharging != currentIsCharging
            || readAt.timeIntervalSince(lastEstimateRecalcAt) >= Self.estimateRecalcInterval) {
            recalculateEstimates()
        }
        onTelemetryUpdated?()
    }

    private func evaluateLowBatteryNotificationOnly(
        level: Double,
        externalConnected: Bool?,
        isCharging: Bool
    ) {
        let notifier = NotificationManager.shared
        let now = Date()
        if NotificationPolicy.shouldSendLowBattery(
            level: level,
            externalConnected: externalConnected,
            isCharging: isCharging,
            lowBatteryEnabled: notifier.lowBatteryEnabled,
            permissionValid: notifier.permissionValid,
            lastNotificationAt: notifier.lastLowBatteryNotificationAt,
            now: now
        ) {
            notifier.sendLowBattery(level: level)
        }
    }

    /// 通知策略接线：触发门槛与冷却窗口由纯策略裁决；
    /// 开关与授权状态来自 NotificationManager（持久化），启动/读取电量从不请求权限。
    private func evaluateNotifications(
        level: Double,
        externalConnected: Bool?,
        isCharging: Bool,
        wasCharging: Bool,
        completionEvidence: ChargeCompletionEvidence?
    ) {
        let notifier = NotificationManager.shared
        let now = Date()
        if NotificationPolicy.shouldSendLowBattery(
            level: level,
            externalConnected: externalConnected,
            isCharging: isCharging,
            lowBatteryEnabled: notifier.lowBatteryEnabled,
            permissionValid: notifier.permissionValid,
            lastNotificationAt: notifier.lastLowBatteryNotificationAt,
            now: now
        ) {
            notifier.sendLowBattery(level: level)
        }
        let effectivePolicy = chargePolicySnapshot.expiring(at: now, ttl: ChargePolicyMonitor.cacheTTL)
        if effectivePolicy != chargePolicySnapshot {
            chargePolicySnapshot = effectivePolicy
            recalculateEstimates()
        }
        if let targetPercent = effectivePolicy.completionNotificationTargetPercent,
           NotificationPolicy.shouldSendFullCharge(
            level: level,
            externalConnected: externalConnected,
            wasCharging: wasCharging,
            isCharging: isCharging,
            targetPercent: targetPercent,
            completionEvidence: completionEvidence,
            policyRevision: chargePolicyRevision,
            fullChargeEnabled: notifier.fullChargeEnabled,
            permissionValid: notifier.permissionValid,
            lastNotificationAt: notifier.lastFullChargeNotificationAt,
            now: now
        ) {
            notifier.sendChargeTargetReached(level: level, targetPercent: targetPercent)
        }
    }

    /// 更新数据质量样本。语义字段变化时始终发布；后台静默期若仅 `readAt` 推进则暂存，待前台可见时统一回写。
    /// 注意：先值拷贝再按需赋回 `@Observable` 属性，避免 `inout` 触发 `_modify` 无条件发出 Observation 失效通知。
    @discardableResult
    private func updateQualityMetrics(_ reading: BatteryReader.BatteryReading) -> Bool {
        let provenance = reading.provenance
        let readAt = reading.readAt
        let inputWatts = reading.validInputPower
        let resolvedInputSource = provenance.inputPowerSource != .unavailable
            ? provenance.inputPowerSource
            : .telemetrySystemInput
        var inputChanged = false
        if let updated = updatedMetric(
            inputPowerMetric,
            value: inputWatts,
            source: inputWatts != nil ? resolvedInputSource : .unavailable,
            readAt: readAt
        ) {
            inputPowerMetric = updated
            inputChanged = true
        }

        var loadChanged = false
        if let updated = updatedMetric(
            loadMetric,
            value: reading.trustedSystemLoad,
            source: provenance.systemLoadSource == .unavailable && reading.trustedSystemLoad == nil
                ? .unavailable : provenance.systemLoadSource,
            isEstimated: provenance.systemLoadIsEstimated,
            readAt: readAt
        ) {
            loadMetric = updated
            loadChanged = true
        }
        let batteryPowerValue = reading.validBatteryPower
        // 可信零瓦 = available + some(0)；没读到功率 = unavailable + nil。
        // 兼容哨兵 0（available=false 时的 batteryPower==0）不得进入质量模型。
        var batteryChanged = false
        if let updated = updatedMetric(
            batteryPowerMetric,
            value: batteryPowerValue,
            source: batteryPowerValue != nil ? provenance.batteryPowerSource : .unavailable,
            isEstimated: provenance.batteryPowerSource == .voltageCurrentDerived,
            readAt: readAt
        ) {
            batteryPowerMetric = updated
            batteryChanged = true
        }
        let temperature = reading.validTemperature
        // 合法负温度（冬季户外）必须计入覆盖；0 兼任「不可读」哨兵。
        var tempChanged = false
        if let updated = updatedMetric(
            temperatureMetric,
            value: temperature,
            source: temperature != nil ? provenance.temperatureSource ?? .unavailable : .unavailable,
            readAt: readAt
        ) {
            temperatureMetric = updated
            tempChanged = true
        }
        let allUpdated = inputChanged && loadChanged && batteryChanged && tempChanged
        if !isForegroundReadingActive && !allUpdated {
            latestBackgroundReadAt = readAt
        }
        return inputChanged || loadChanged || batteryChanged || tempChanged
    }

    private func updatedMetric<Value: Equatable>(
        _ metric: TelemetrySample<Value>,
        value newValue: Value?,
        source: TelemetrySource,
        isEstimated: Bool = false,
        readAt: Date,
        sourceSampleAt: Date? = nil
    ) -> TelemetrySample<Value>? {
        let newAvailability: TelemetryAvailability = newValue == nil ? .unavailable : .available
        let normalizedSampleAt = source == .powermetrics ? sourceSampleAt : nil
        let semanticChanged = metric.value != newValue
            || metric.availability != newAvailability
            || metric.source != source
            || metric.isEstimated != isEstimated
            || metric.sourceSampleAt != normalizedSampleAt
        guard semanticChanged || isForegroundReadingActive else { return nil }
        var copy = metric
        copy.observe(
            newValue,
            source: source,
            isEstimated: isEstimated,
            readAt: readAt,
            sourceSampleAt: sourceSampleAt
        )
        return copy
    }

    private func flushPendingBackgroundReadTimestamps() {
        if let pendingSuccess = latestBackgroundSuccessAt {
            latestBackgroundSuccessAt = nil
            if lastUpdateTime < pendingSuccess {
                lastUpdateTime = pendingSuccess
            }
        }
        if let pendingReadAt = latestBackgroundReadAt {
            latestBackgroundReadAt = nil
            if loadMetric.readAt < pendingReadAt { loadMetric.readAt = pendingReadAt }
            if batteryPowerMetric.readAt < pendingReadAt { batteryPowerMetric.readAt = pendingReadAt }
            if inputPowerMetric.readAt < pendingReadAt { inputPowerMetric.readAt = pendingReadAt }
            if temperatureMetric.readAt < pendingReadAt { temperatureMetric.readAt = pendingReadAt }
        }
    }

    /// 把本轮可信连续量观测喂入分钟聚合器。
    private func feedAggregator(_ reading: BatteryReader.BatteryReading) {
        let readAt = reading.readAt
        aggregator.observe(WindowTelemetryAggregator.Observation(
            date: readAt,
            trustedSystemLoad: reading.trustedSystemLoad,
            batteryChannel: reading.batteryChannel,
            // 合法负温度（冬季户外）必须计入温度覆盖与趋势；0 = 不可读哨兵
            temperatureCelsius: reading.validTemperature,
            expectedInterval: effectiveRefreshInterval,
            monotonicTime: ProcessInfo.processInfo.systemUptime
        ))
    }

    /// Fresh local usage only: no ChargeCycle input, no SOC-drop threshold.
    private func feedUsage(_ reading: BatteryReader.BatteryReading) {
        guard !isSleeping else { return }
        let ps = reading.powerSource
        let external = reading.resolvedExternalConnected
        var dischargePower: Double?
        if case .discharge(let watts) = reading.batteryChannel { dischargePower = watts }
        let changed = external != lastUsageExternal
        usageAggregator.observe(.init(
            date: reading.readAt,
            externalConnected: external,
            screenOn: usageScreenOn,
            level: ps.level,
            dischargePower: dischargePower,
            powerIsEstimated: reading.provenance.batteryPowerSource == .voltageCurrentDerived,
            expectedInterval: effectiveRefreshInterval,
            timeZone: TimeZone(identifier: TimeZone.autoupdatingCurrent.identifier) ?? .current,
            monotonicTime: ProcessInfo.processInfo.systemUptime
        ))
        lastUsageExternal = external
        publishUsage(at: reading.readAt, force: changed)
    }

    private func publishUsage(at date: Date, force: Bool) {
        let buckets = usageAggregator.takeCompleted()
        dataStore.saveUsageBuckets(buckets)
        let minute = Int(date.timeIntervalSince1970 / 60)
        if minute != lastUsagePublishMinute || force {
            lastUsagePublishMinute = minute
            if buckets.isEmpty {
                NotificationCenter.default.post(name: .batteryUsageDidChange, object: nil)
            }
        }
    }

    func liveUsageBuckets(at date: Date = Date()) -> [UsageBucket] {
        usageAggregator.preview(at: date)
    }

    /// 估算器重算：输入有界（最近 120 快照 + 最近 120 分钟聚合），
    /// 只在新分钟快照、电源状态切换或最多每 30 秒触发。
    private func recalculateEstimates() {
        lastEstimateRecalcAt = Date()
        var input = RuntimeEstimator.Inputs()
        input.now = Date()
        input.currentLevel = currentLevel
        input.isCharging = currentIsCharging
        input.externalConnected = currentSourceKnown ? currentExternalConnected : nil
        input.stateObservedSince = estimateStateSince
        input.snapshots = dataStore.localSnapshots(limit: 120)
        // 落盘计时器不一定对齐自然分钟。预览已完成的待写入分钟，避免每半分钟交替使用新旧负载。
        input.minuteAggregates = recentAggregates
        input.minuteAggregates.append(contentsOf: aggregator.completedAggregates)
        input.fullChargeCapacityMah = currentInfo?.maxCapacity ?? 0
        input.fullChargeCapacityIsEstimated = currentInfo?.maxCapacityIsEstimated ?? false
        input.voltageMV = currentVoltage
        input.systemReportedMinutes = lastSystemReportedMinutes
        let effectivePolicy = chargePolicySnapshot.expiring(at: input.now, ttl: ChargePolicyMonitor.cacheTTL)
        if effectivePolicy != chargePolicySnapshot {
            chargePolicySnapshot = effectivePolicy
        }
        input.chargeTargetPercent = effectivePolicy.chargingEstimateTargetPercent.map(Double.init)
        input.liveChargeWatts = (currentSourceKnown && currentExternalConnected && currentIsCharging && currentBatteryPowerAvailable && currentBatteryPower > 0)
            ? currentBatteryPower
            : nil

        let nextDischarge = RuntimeEstimator.dischargeEstimate(input)
        let nextCharge = RuntimeEstimator.chargeEstimate(input)
        let nextSystem = RuntimeEstimator.systemReportedEstimate(input)
        let nextSystemCharge = RuntimeEstimator.systemReportedChargeEstimate(input)
        if dischargeEstimate != nextDischarge { dischargeEstimate = nextDischarge }
        if chargeEstimate != nextCharge { chargeEstimate = nextCharge }
        if systemReportedEstimate != nextSystem { systemReportedEstimate = nextSystem }
        if systemReportedChargeEstimate != nextSystemCharge { systemReportedChargeEstimate = nextSystemCharge }
    }

    /// 读取缺口或睡眠会打断可证明的连续观察。
    private func invalidateChargingObservationContinuity(at date: Date = Date()) {
        estimateStateSince = date
        chargingSource = ChargingSourceTracker()
        lastSystemReportedMinutes = -1
        lastEstimateRecalcAt = .distantPast
        if dischargeEstimate != nil { dischargeEstimate = nil }
        if chargeEstimate != nil { chargeEstimate = nil }
        if systemReportedEstimate != nil { systemReportedEstimate = nil }
        if systemReportedChargeEstimate != nil { systemReportedChargeEstimate = nil }
        aggregator.truncateContinuity(at: estimateStateSince, monotonicTime: ProcessInfo.processInfo.systemUptime)
        if currentChargingBehaviorObservation != nil { currentChargingBehaviorObservation = nil }
        chargeCompletionTracker.reset()
    }

    func publishMetadataIfNeeded(_ info: BatteryInfo?) {
        guard shouldPublishMetadata(info) else { return }
        currentInfo = info
        // 容量信息更新时，若系统健康值尚未取得，同步刷新容量比估算占位
        if !healthMetric.sourceIsSystem { applyFallbackHealth() }
    }

    private func shouldPublishMetadata(_ info: BatteryInfo?) -> Bool {
        guard let info else { return currentInfo != nil }
        guard let currentInfo else { return true }
        return info.designCapacity != currentInfo.designCapacity
            || info.maxCapacity != currentInfo.maxCapacity
            || info.maxCapacityIsEstimated != currentInfo.maxCapacityIsEstimated
            || info.nominalCapacity != currentInfo.nominalCapacity
            || info.cycleCount != currentInfo.cycleCount
            || info.designCycleCount != currentInfo.designCycleCount
            || info.isCharging != currentInfo.isCharging
            || info.externalConnected != currentInfo.externalConnected
            || info.chargeStatus != currentInfo.chargeStatus
            || info.adapterWatts != currentInfo.adapterWatts
            || info.adapterProtocol != currentInfo.adapterProtocol
            || info.adapterDetails != currentInfo.adapterDetails
    }

    private func sampleStorage() {
        guard isStarted, !isSleeping else { return }
        let reading: BatteryReader.BatteryReading
        if let cached = reusableReading {
            reading = cached
        } else {
            guard let fresh = readBase() else {
                handleBaseReadingFailure(at: Date())
                return
            }
            reading = fresh
            applyBaseReading(fresh, storing: true)
        }
        persistSnapshots(reading, completedMinutes: aggregator.takeCompletedAggregates())
        recalculateEstimates()
        refreshSystemHealthInBackground()
    }

    /// 睡眠或退出前提交已经完成但尚未到落盘节拍的分钟，不额外采样，也不外推未完成的窗口。
    private func persistCompletedBeforePause() {
        let minutes = aggregator.takeCompletedAggregates()
        if let lastReading, !minutes.isEmpty {
            persistSnapshots(lastReading, completedMinutes: minutes)
        }
        lastReading = nil
        lastBaseSampleMonotonic = nil
    }

    private func persistSnapshots(_ reading: BatteryReader.BatteryReading, completedMinutes: [MinuteAggregate]) {
        let ps = reading.powerSource
        let info = reading.batteryInfo
        let isPluggedIn = reading.resolvedExternalConnected

        var snapshot = BatterySnapshot(
            timestamp: reading.readAt,
            level: ps.level,
            isCharging: ps.isCharging,
            wattage: reading.trustedSystemLoad ?? 0,
            systemPowerAvailable: reading.trustedSystemLoad != nil,
            systemPowerIsEstimated: info?.systemPowerIsEstimated ?? false,
            externalConnected: isPluggedIn
        )
        // 若定时抖动跨越了多个完整分钟，先把先前错过的完整分钟也独立落盘并入估算缓冲，避免静默丢点。
        if completedMinutes.count > 1 {
            for earlier in completedMinutes.dropLast() {
                var backfilled = BatterySnapshot(
                    timestamp: earlier.windowStart.addingTimeInterval(WindowTelemetryAggregator.windowLength),
                    level: ps.level,
                    isCharging: ps.isCharging,
                    wattage: earlier.systemPowerAverage ?? 0,
                    systemPowerAvailable: earlier.systemPowerAverage != nil,
                    systemPowerIsEstimated: false,
                    externalConnected: isPluggedIn
                )
                backfilled.apply(minuteAggregate: earlier)
                dataStore.saveSnapshot(backfilled)
            }
        }
        if let aggregate = completedMinutes.last {
            snapshot.apply(minuteAggregate: aggregate)
        }
        if !completedMinutes.isEmpty {
            appendRecentAggregates(completedMinutes)
        }
        dataStore.saveSnapshot(snapshot)
    }

    func openBatterySettings() {
        reader.openBatterySettings()
    }

    /// 用户开启/关闭「高级采样」。
    ///
    /// 开启：检查 Helper 状态，必要时安装/更新（osascript 弹一次管理员密码框在
    /// 后台线程执行）；成功后启动 CPU/GPU/内存分项采样。安装失败或用户取消管理员
    /// 授权时恢复真实关闭状态并保留错误原因（UI 提供重试入口），绝不假装已开启。
    /// 关闭：只停止分项定时器与后续 XPC、持久化关闭、清空分项读数；
    /// 绝不调用 uninstallHelper、绝不请求管理员密码。
    func setAdvancedSamplingEnabled(_ enabled: Bool) async {
        if enabled {
            guard !helperLifecycle.isBusy else { return }
            let ok = await helperLifecycle.beginEnable()
            if ok {
                persistAdvancedSamplingResumeAfterUpdate(false)
                persistAdvancedSamplingEnabled(true)
                helperEnabled = true
                if isStarted {
                    restartComponentPowerTimer(sampleImmediately: true)
                }
            } else {
                // 安装失败/授权取消/XPC 错误：恢复真实关闭状态
                persistAdvancedSamplingEnabled(false)
                helperEnabled = false
                stopComponentPowerTimer()
                clearComponentReadings()
            }
        } else {
            // 只停止采样：立即停定时器、持久化关闭并清除待恢复意图、清空分项读数
            persistAdvancedSamplingResumeAfterUpdate(false)
            persistAdvancedSamplingEnabled(false)
            helperEnabled = false
            helperLifecycle.setDisabled()
            stopComponentPowerTimer()
            clearComponentReadings()
        }
    }

    /// 唯一显式卸载入口（设置页「采样诊断 → 移除辅助服务…」二次确认后调用）。
    /// 先停止采样并清零，再请求管理员授权移除 root 守护进程；卸载失败/取消时
    /// 由 lifecycle 记录 error，采样保持关闭。
    func removeHelperService() async {
        guard !helperLifecycle.isBusy else { return }
        persistAdvancedSamplingResumeAfterUpdate(false)
        persistAdvancedSamplingEnabled(false)
        helperEnabled = false
        stopComponentPowerTimer()
        clearComponentReadings()
        _ = await helperLifecycle.remove()
    }

    /// 共用 Helper 更新就绪（例如合盖不休眠完成了更新）时，自动恢复此前因待更新暂停的高级采样。
    private func resumeAdvancedSamplingIfPendingUpdate() {
        guard userDefaults.bool(forKey: Self.helperResumeAfterUpdateKey),
              !helperEnabled,
              isHelperCurrentOnDisk,
              helperLifecycle.resumeEnabledFromCurrentHelper()
        else { return }
        persistAdvancedSamplingResumeAfterUpdate(false)
        persistAdvancedSamplingEnabled(true)
        helperEnabled = true
        if isStarted {
            restartComponentPowerTimer(sampleImmediately: true)
        }
    }

    private func persistAdvancedSamplingEnabled(_ on: Bool) {
        userDefaults.set(on, forKey: Self.helperEnabledKey)
    }

    private func persistAdvancedSamplingResumeAfterUpdate(_ pending: Bool) {
        if pending {
            userDefaults.set(true, forKey: Self.helperResumeAfterUpdateKey)
        } else {
            userDefaults.removeObject(forKey: Self.helperResumeAfterUpdateKey)
        }
    }

    private func appendRecentAggregates(_ items: [MinuteAggregate]) {
        recentAggregates.append(contentsOf: items)
        if recentAggregates.count > Self.recentAggregatesLimit {
            recentAggregates.removeFirst(recentAggregates.count - Self.recentAggregatesLimit)
        }
    }

    /// 清空分项读数并标记不可用：关闭高级采样后不得继续展示旧样本。
    private func clearComponentReadings(clearError: Bool = true) {
        if cpuPowerAvailable { cpuPowerAvailable = false }
        if gpuPowerAvailable { gpuPowerAvailable = false }
        if dramPowerAvailable { dramPowerAvailable = false }
        if clearError, componentPowerError != nil { componentPowerError = nil }
        if cpuPower != 0 { cpuPower = 0 }
        if gpuPower != 0 { gpuPower = 0 }
        if dramPower != 0 { dramPower = 0 }
        if lastComponentPowerAt != .distantPast { lastComponentPowerAt = .distantPast }
    }

    /// IOPS C 回调与 MainActor 采样器之间的弱引用桥。
    /// 盒子由 CFRunLoopSource 的 context 以 passRetained 持有：注册时创建，
    /// 注销（或 deinit 兜底清理）时 release。即使采样器未配对 stop() 释放，
    /// 回调经弱引用取不到 sampler 时安全返回，不存在悬挂指针。
    private final class WeakSamplerBox {
        weak var sampler: AnyObject?
        init(_ sampler: AnyObject) { self.sampler = sampler }
    }
}

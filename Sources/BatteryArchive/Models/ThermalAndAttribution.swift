import Foundation
import SwiftUI

/// 系统热压力与降频风险分级（基于公开的 `ProcessInfo.ThermalState`，零权限、零机型硬编码、零轮询开销）。
enum SystemThermalLevel: String, Equatable, Sendable, CaseIterable {
    case nominal
    case fair
    case serious
    case critical

    init(processInfoState: ProcessInfo.ThermalState) {
        switch processInfoState {
        case .nominal:
            self = .nominal
        case .fair:
            self = .fair
        case .serious:
            self = .serious
        case .critical:
            self = .critical
        @unknown default:
            self = .nominal
        }
    }

    var label: String {
        switch self {
        case .nominal: "正常"
        case .fair: "轻度升温"
        case .serious: "明显发热"
        case .critical: "严重过热"
        }
    }

    var throttlingBadge: String {
        switch self {
        case .nominal: "无降频风险"
        case .fair: "无明显降频"
        case .serious: "可能触发降频"
        case .critical: "已触发热降频"
        }
    }

    /// 状态栏浮窗温度行与顶栏预警共用的紧凑标签（确保 312pt 宽度下与温度数值同行零折行）。
    var compactPopoverBadge: String {
        switch self {
        case .nominal: "正常"
        case .fair: "轻度升温"
        case .serious: "可能降频"
        case .critical: "已降频"
        }
    }

    var detail: String {
        switch self {
        case .nominal: "散热余量充足，芯片可维持正常性能输出"
        case .fair: "温度有所上升，持续高负载时可能逐步控温，当前性能基本不受影响"
        case .serious: "热压力较高，系统可能主动限制 CPU / GPU 峰值性能以控温"
        case .critical: "系统处于严重热压力状态，性能已受限以保护硬件，建议降低负载并注意散热"
        }
    }

    var symbolName: String {
        switch self {
        case .nominal: "checkmark.shield.fill"
        case .fair: "thermometer.medium"
        case .serious: "flame.fill"
        case .critical: "exclamationmark.triangle.fill"
        }
    }

    var isElevated: Bool {
        self != .nominal
    }

    var mayThrottle: Bool {
        self == .serious || self == .critical
    }

    var tint: Color {
        switch self {
        case .nominal: .bbMint
        case .fair: .bbAmber
        case .serious: .orange
        case .critical: .red
        }
    }
}

/// 单进程原始资源计数器快照（供两次差分计算实时能耗与 CPU 占比）。
struct ProcessEnergySample: Sendable, Equatable {
    let pid: pid_t
    /// 进程启动时刻（`ri_proc_start_abstime`），用于防止短时间内 PID 复用导致的错误差分。
    let startTime: UInt64
    /// 累计 CPU 时间（用户态 + 内核态，单位：秒）。
    let cpuSeconds: Double
    /// 内核累计进程能耗（`ri_energy_nj`，单位：纳焦；不支持的平台为 0）。
    let energyNanojoules: UInt64
    /// 累计中断/定时唤醒次数（`ri_interrupt_wkups`，与活动监视器「闲置唤醒」同源；亮屏时依然有效）。
    let wakeups: UInt64
    /// 可执行文件完整路径（用于将嵌套 Helper 归并到外层 `.app`）。
    let executablePath: String
    /// 进程短名回退（路径不可读时使用）。
    let bsdName: String
}

/// 触发入选「高耗电应用」的主因，用于在 UI 上明确解释为何被点名。
enum ProcessEnergyTriggerReason: Equatable, Sendable {
    /// 持续 CPU 内核估算功耗达到阈值（默认 >= 1.0 W）。
    case highPower
    /// 持续高 CPU 占用（例如单能效核跑满但瓦数略低于 1.0 W，或无内核能耗时的 CPU 归因）。
    case highCPU
    /// 持续高频定时/中断唤醒，阻止芯片进入深度省电。
    case highWakeups
}

/// 高耗电严重程度分级，用于区分“较高”与“重度耗电”。
enum ProcessEnergySeverity: Equatable, Sendable {
    case elevated
    case heavy
}

/// 单次差分窗口内按应用归并的增量统计，用于组成多窗口滑动平均（不遗漏短命子进程）。
struct ProcessEnergyInterval: Equatable, Sendable {
    struct AppDelta: Equatable, Sendable {
        let identity: ProcessEnergyCalculator.GroupingIdentity
        let processCount: Int
        let cpuSeconds: Double
        let energyNanojoules: UInt64
        let hasEnergySignal: Bool
        let wakeups: UInt64
    }

    let duration: TimeInterval
    let hasKernelEnergy: Bool
    /// 本次末尾快照中仍然存活的应用分组 ID，用于识别已完全退出的应用并立即移出榜单。
    let liveIdentityIDs: Set<String>
    let deltasByID: [String: AppDelta]
}

/// 按应用归并后的单条高耗电归因项。
struct ProcessEnergyConsumer: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let appBundlePath: String?
    let processCount: Int
    /// 采样窗口内合计 CPU 占用（100% = 满载 1 个核心，与活动监视器口径一致）。
    let cpuPercent: Double
    /// 采样窗口内内核归因估算功率（瓦特）；若底层未上报 `ri_energy_nj` 则为 `nil`。
    let energyWatts: Double?
    /// 采样窗口内每秒中断/定时唤醒次数。
    let wakeupsPerSecond: Double
    /// 用于条形图展示的相对占比（0...1），带温和基准底限以防轻度超标误显满条。
    let relativeShare: Double
    /// 触发入选「高耗电应用」的主因。
    let triggerReason: ProcessEnergyTriggerReason
    /// 耗电严重程度（较高 / 重度）。
    let severity: ProcessEnergySeverity
}

struct ProcessEnergyRankingResult: Equatable, Sendable {
    let consumers: [ProcessEnergyConsumer]
    let hasKernelEnergy: Bool
    let windowSeconds: TimeInterval
}

/// 纯计算进程归因引擎：按外层 `.app` 归并 Helper 子进程、防护 PID 复用与计数器倒退、
/// 支持多步滑动窗口平滑并只筛出真正有感的高耗电应用。
enum ProcessEnergyCalculator {
    /// 滑动平滑窗口时长（约 3 次 3 秒采样），过滤点按窗口/切标签带来的 1 秒瞬时毛刺。
    static let rollingWindowSeconds: TimeInterval = 9.0
    /// 允许保留的最大滚动跨度（留少许抖动余量，避免刚满 9 秒就被过早裁掉）。
    static let maxRollingWindowSeconds: TimeInterval = 10.5

    // MARK: - 「高耗电应用」判定标准
    // 以 ~54 Wh、日常整机 ~5 W 的轻薄本为基准：
    // 1.0 W 持续 CPU 功耗即意味着整机耗电上涨约 20%（满电续航少 1.5~2 小时），属于真正有感的高耗电；
    // 普通前台交互（0.01~0.4 W）不会混入榜单。

    /// 有内核能耗时的主判定阈值：持续 CPU 估算功耗 >= 1.0 W。
    static let minimumHighPowerWatts: Double = 1.0
    /// 重度耗电阈值：持续 CPU 估算功耗 >= 2.5 W（无风扇机型会明显升温且续航显著下降）。
    static let heavyPowerWatts: Double = 2.5
    /// 有内核能耗时的持续高 CPU 兜底（防止单能效核跑满但瓦数略低于 1 W 的异常守护进程被漏掉）。
    static let minimumHighCPUPercentWithEnergy: Double = 60.0
    static let minimumEnergyWattsForHighCPU: Double = 0.3
    /// 无内核能耗时的回退阈值：持续 CPU >= 35%。
    static let minimumHighCPUPercentFallback: Double = 35.0
    /// 重度 CPU 占用阈值（超过 1.2 个核心持续满载）。
    static let heavyCPUPercent: Double = 120.0
    /// 高频唤醒判定阈值（每秒 >= 600 次中断唤醒，同时伴随明显活动，避免普通 60Hz/轻度 IPC 误报）。
    static let minimumHighWakeupsPerSecond: Double = 600.0
    static let minimumCPUForHighWakeups: Double = 5.0
    static let minimumEnergyWattsForHighWakeups: Double = 0.2
    static let heavyWakeupsPerSecond: Double = 1500.0

    /// 相对条形图归一化底限，避免刚过门槛（如 1.0 W）条形图就拉满。
    static let barScaleMinimumWatts: Double = 3.0
    static let barScaleMinimumCPUPercent: Double = 100.0
    static let barScaleMinimumWakeups: Double = 1500.0

    struct GroupingIdentity: Equatable, Sendable {
        let id: String
        let displayName: String
        let appBundlePath: String?
    }

    /// 提取路径中最外层的 `.app` 包路径，将浏览器 Renderer / Electron Helper / Xcode 工具链统一归并到所属应用。
    static func outerAppBundlePath(from executablePath: String) -> String? {
        guard !executablePath.isEmpty else { return nil }
        let components = (executablePath as NSString).pathComponents
        var current = ""
        for component in components {
            if component == "/" {
                current = "/"
                continue
            }
            current = current == "/" ? "/\(component)" : (current.isEmpty ? component : "\(current)/\(component)")
            if component.hasSuffix(".app"), component.count > 4 {
                return current
            }
        }
        return nil
    }

    /// 计算进程归属分组键与展示名称（纯路径逻辑，不依赖文件系统 I/O）。
    static func grouping(executablePath: String, bsdName: String) -> GroupingIdentity {
        if let appPath = outerAppBundlePath(from: executablePath) {
            let rawName = (appPath as NSString).lastPathComponent
            let cleanName = stripAppSuffix(rawName)
            return GroupingIdentity(
                id: "app:\(appPath)",
                displayName: cleanName.isEmpty ? rawName : cleanName,
                appBundlePath: appPath
            )
        }

        let trimmedPath = executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastComponent = trimmedPath.isEmpty ? "" : (trimmedPath as NSString).lastPathComponent
        let fallbackName = lastComponent.isEmpty
            ? bsdName.trimmingCharacters(in: .whitespacesAndNewlines)
            : lastComponent
        let finalName = fallbackName.isEmpty ? "未知进程" : fallbackName
        return GroupingIdentity(
            id: "bin:\(finalName)",
            displayName: finalName,
            appBundlePath: nil
        )
    }

    static func stripAppSuffix(_ name: String) -> String {
        if name.hasSuffix(".app"), name.count > 4 {
            return String(name.dropLast(4))
        }
        return name
    }

    /// 对相邻两次原始快照做单步差分，按外层应用聚合增量，供滑动窗口累加。
    static func makeInterval(
        previous: [ProcessEnergySample],
        current: [ProcessEnergySample],
        elapsedSeconds: TimeInterval
    ) -> ProcessEnergyInterval? {
        guard elapsedSeconds.isFinite, elapsedSeconds >= 0.2 else { return nil }

        var previousByPID: [pid_t: ProcessEnergySample] = [:]
        previousByPID.reserveCapacity(previous.count)
        for sample in previous {
            previousByPID[sample.pid] = sample
        }

        struct MutableBucket {
            let identity: GroupingIdentity
            var pids: Set<pid_t> = []
            var cpuSeconds: Double = 0
            var energyNanojoules: UInt64 = 0
            var hasEnergySignal: Bool = false
            var wakeups: UInt64 = 0
        }

        var buckets: [String: MutableBucket] = [:]
        var liveIdentityIDs: Set<String> = []
        liveIdentityIDs.reserveCapacity(current.count)
        var anyKernelEnergy = false

        for curr in current {
            let identity = grouping(executablePath: curr.executablePath, bsdName: curr.bsdName)
            liveIdentityIDs.insert(identity.id)

            guard let prev = previousByPID[curr.pid] else { continue }
            // PID 复用保护：进程启动时间变化则跳过本次差分。
            if prev.startTime != 0, curr.startTime != 0, prev.startTime != curr.startTime {
                continue
            }

            let deltaCPU = (curr.cpuSeconds.isFinite && prev.cpuSeconds.isFinite && curr.cpuSeconds >= prev.cpuSeconds)
                ? (curr.cpuSeconds - prev.cpuSeconds)
                : 0
            let deltaEnergyNJ: UInt64 = curr.energyNanojoules >= prev.energyNanojoules
                ? (curr.energyNanojoules - prev.energyNanojoules)
                : 0
            let deltaWakeups: UInt64 = curr.wakeups >= prev.wakeups
                ? (curr.wakeups - prev.wakeups)
                : 0

            let procHasEnergy = curr.energyNanojoules > 0 || prev.energyNanojoules > 0
            if procHasEnergy {
                anyKernelEnergy = true
            }

            var bucket = buckets[identity.id] ?? MutableBucket(identity: identity)
            bucket.pids.insert(curr.pid)
            bucket.cpuSeconds += deltaCPU
            if procHasEnergy {
                bucket.hasEnergySignal = true
                bucket.energyNanojoules &+= deltaEnergyNJ
            }
            bucket.wakeups &+= deltaWakeups
            buckets[identity.id] = bucket
        }

        var deltasByID: [String: ProcessEnergyInterval.AppDelta] = [:]
        deltasByID.reserveCapacity(buckets.count)
        for (id, bucket) in buckets {
            deltasByID[id] = ProcessEnergyInterval.AppDelta(
                identity: bucket.identity,
                processCount: bucket.pids.count,
                cpuSeconds: bucket.cpuSeconds,
                energyNanojoules: bucket.energyNanojoules,
                hasEnergySignal: bucket.hasEnergySignal,
                wakeups: bucket.wakeups
            )
        }

        return ProcessEnergyInterval(
            duration: elapsedSeconds,
            hasKernelEnergy: anyKernelEnergy,
            liveIdentityIDs: liveIdentityIDs,
            deltasByID: deltasByID
        )
    }

    /// 裁剪滑动窗口，只保留最近约 `maxWindowSeconds` 内的步进区间（至少保留最新 1 条）。
    static func trimmedIntervals(
        _ intervals: [ProcessEnergyInterval],
        maxWindowSeconds: TimeInterval = maxRollingWindowSeconds
    ) -> [ProcessEnergyInterval] {
        guard intervals.count > 1 else { return intervals }
        var kept: [ProcessEnergyInterval] = []
        kept.reserveCapacity(intervals.count)
        var totalDuration: TimeInterval = 0
        for interval in intervals.reversed() {
            guard interval.duration.isFinite, interval.duration > 0 else { continue }
            if !kept.isEmpty, totalDuration + interval.duration > maxWindowSeconds {
                break
            }
            kept.append(interval)
            totalDuration += interval.duration
        }
        return kept.reversed()
    }

    /// 对一段滑动窗口区间汇总并筛出真正的高耗电应用 Top N。
    static func rankConsumers(
        intervals: [ProcessEnergyInterval],
        limit: Int = 5
    ) -> ProcessEnergyRankingResult {
        guard limit > 0, let latestInterval = intervals.last else {
            return ProcessEnergyRankingResult(consumers: [], hasKernelEnergy: false, windowSeconds: 0)
        }

        let totalDuration = intervals.reduce(0.0) { $0 + max(0, $1.duration) }
        guard totalDuration.isFinite, totalDuration >= 0.2 else {
            return ProcessEnergyRankingResult(consumers: [], hasKernelEnergy: false, windowSeconds: 0)
        }

        struct WindowBucket {
            let identity: GroupingIdentity
            var latestProcessCount: Int = 0
            var maxProcessCount: Int = 0
            var cpuSeconds: Double = 0
            var energyNanojoules: UInt64 = 0
            var hasEnergySignal: Bool = false
            var wakeups: UInt64 = 0
        }

        var aggregated: [String: WindowBucket] = [:]
        var anyKernelEnergy = false

        for interval in intervals {
            if interval.hasKernelEnergy {
                anyKernelEnergy = true
            }
            for (id, delta) in interval.deltasByID {
                var bucket = aggregated[id] ?? WindowBucket(identity: delta.identity)
                bucket.latestProcessCount = delta.processCount
                bucket.maxProcessCount = max(bucket.maxProcessCount, delta.processCount)
                bucket.cpuSeconds += delta.cpuSeconds
                if delta.hasEnergySignal {
                    bucket.hasEnergySignal = true
                    bucket.energyNanojoules &+= delta.energyNanojoules
                }
                bucket.wakeups &+= delta.wakeups
                aggregated[id] = bucket
            }
        }

        struct RawEntry {
            let identity: GroupingIdentity
            let processCount: Int
            let cpuPercent: Double
            let energyWatts: Double?
            let wakeupsPerSecond: Double
            let triggerReason: ProcessEnergyTriggerReason
            let severity: ProcessEnergySeverity
            let sortScore: Double
        }

        let liveIDs = latestInterval.liveIdentityIDs
        var activeEntries: [RawEntry] = []
        activeEntries.reserveCapacity(aggregated.count)

        for (id, bucket) in aggregated {
            // 若该应用在最新快照中已完全退出（无存活进程），立即移出榜单，不在窗口里残留幻影。
            guard liveIDs.contains(id) else { continue }

            let cpuPercent = max(0, bucket.cpuSeconds / totalDuration * 100.0)
            let energyWatts: Double? = bucket.hasEnergySignal
                ? (Double(bucket.energyNanojoules) / 1_000_000_000.0 / totalDuration)
                : nil
            let wakeupsPerSec = Double(bucket.wakeups) / totalDuration

            guard let evaluation = evaluateConsumer(
                energyWatts: energyWatts,
                cpuPercent: cpuPercent,
                wakeupsPerSecond: wakeupsPerSec,
                anyKernelEnergy: anyKernelEnergy
            ) else {
                continue
            }

            let processCount = max(1, bucket.latestProcessCount > 0 ? bucket.latestProcessCount : bucket.maxProcessCount)
            activeEntries.append(RawEntry(
                identity: bucket.identity,
                processCount: processCount,
                cpuPercent: cpuPercent,
                energyWatts: energyWatts,
                wakeupsPerSecond: wakeupsPerSec,
                triggerReason: evaluation.reason,
                severity: evaluation.severity,
                sortScore: evaluation.sortScore
            ))
        }

        activeEntries.sort { lhs, rhs in
            if abs(lhs.sortScore - rhs.sortScore) > 1e-6 {
                return lhs.sortScore > rhs.sortScore
            }
            if abs(lhs.cpuPercent - rhs.cpuPercent) > 1e-6 {
                return lhs.cpuPercent > rhs.cpuPercent
            }
            return lhs.identity.id < rhs.identity.id
        }

        let topEntries = Array(activeEntries.prefix(limit))
        let maxWatts = max(topEntries.compactMap(\.energyWatts).max() ?? 0, barScaleMinimumWatts)
        let maxCPU = max(topEntries.map(\.cpuPercent).max() ?? 0, barScaleMinimumCPUPercent)
        let maxWakeups = max(topEntries.map(\.wakeupsPerSecond).max() ?? 0, barScaleMinimumWakeups)

        let consumers = topEntries.map { entry in
            let rawShare: Double
            if anyKernelEnergy, let watts = entry.energyWatts, entry.triggerReason == .highPower || watts >= minimumEnergyWattsForHighCPU {
                rawShare = watts / maxWatts
            } else if entry.triggerReason == .highWakeups {
                rawShare = entry.wakeupsPerSecond / maxWakeups
            } else {
                rawShare = entry.cpuPercent / maxCPU
            }
            let share = rawShare.isFinite ? min(1.0, max(0.08, rawShare)) : 0.08
            return ProcessEnergyConsumer(
                id: entry.identity.id,
                displayName: entry.identity.displayName,
                appBundlePath: entry.identity.appBundlePath,
                processCount: entry.processCount,
                cpuPercent: entry.cpuPercent,
                energyWatts: entry.energyWatts,
                wakeupsPerSecond: entry.wakeupsPerSecond,
                relativeShare: share,
                triggerReason: entry.triggerReason,
                severity: entry.severity
            )
        }

        return ProcessEnergyRankingResult(
            consumers: consumers,
            hasKernelEnergy: anyKernelEnergy,
            windowSeconds: totalDuration
        )
    }

    /// 便捷入口：直接差分两次快照并按高耗电标准输出 Top N。
    static func rankConsumers(
        previous: [ProcessEnergySample],
        current: [ProcessEnergySample],
        elapsedSeconds: TimeInterval,
        limit: Int = 5
    ) -> ProcessEnergyRankingResult {
        guard let interval = makeInterval(previous: previous, current: current, elapsedSeconds: elapsedSeconds) else {
            return ProcessEnergyRankingResult(consumers: [], hasKernelEnergy: false, windowSeconds: 0)
        }
        return rankConsumers(intervals: [interval], limit: limit)
    }

    private struct Evaluation {
        let reason: ProcessEnergyTriggerReason
        let severity: ProcessEnergySeverity
        let sortScore: Double
    }

    private static func evaluateConsumer(
        energyWatts: Double?,
        cpuPercent: Double,
        wakeupsPerSecond: Double,
        anyKernelEnergy: Bool
    ) -> Evaluation? {
        if anyKernelEnergy {
            let watts = energyWatts ?? 0
            let isHighPower = watts >= minimumHighPowerWatts
            let isHighCPU = cpuPercent >= minimumHighCPUPercentWithEnergy && watts >= minimumEnergyWattsForHighCPU
            let isHighWakeups = wakeupsPerSecond >= minimumHighWakeupsPerSecond
                && (watts >= minimumEnergyWattsForHighWakeups || cpuPercent >= minimumCPUForHighWakeups)

            guard isHighPower || isHighCPU || isHighWakeups else { return nil }

            let reason: ProcessEnergyTriggerReason
            if isHighPower {
                reason = .highPower
            } else if isHighCPU {
                reason = .highCPU
            } else {
                reason = .highWakeups
            }

            let isHeavy = watts >= heavyPowerWatts
                || cpuPercent >= heavyCPUPercent
                || wakeupsPerSecond >= heavyWakeupsPerSecond
            // 排序分值：以真实瓦数为基准，为高 CPU / 高频唤醒提供与瓦数可比的次序而不倒挂真正高瓦数进程。
            let equivalentWatts = max(
                watts,
                isHighCPU ? (cpuPercent / 100.0 * 0.8) : 0,
                isHighWakeups ? (wakeupsPerSecond / 1500.0 * 0.6) : 0
            )
            return Evaluation(
                reason: reason,
                severity: isHeavy ? .heavy : .elevated,
                sortScore: equivalentWatts
            )
        } else {
            let isHighCPU = cpuPercent >= minimumHighCPUPercentFallback
            let isHighWakeups = wakeupsPerSecond >= minimumHighWakeupsPerSecond && cpuPercent >= minimumCPUForHighWakeups
            guard isHighCPU || isHighWakeups else { return nil }

            let reason: ProcessEnergyTriggerReason = isHighCPU ? .highCPU : .highWakeups
            let isHeavy = cpuPercent >= heavyCPUPercent || wakeupsPerSecond >= heavyWakeupsPerSecond
            let score = isHighCPU ? cpuPercent : max(cpuPercent, wakeupsPerSecond / 30.0)
            return Evaluation(
                reason: reason,
                severity: isHeavy ? .heavy : .elevated,
                sortScore: score
            )
        }
    }
}

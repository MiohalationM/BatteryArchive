import AppKit
import Darwin
import Foundation
import Observation

/// 按需进程能耗归因监视器：
/// - 严格只在主窗口停留在「功耗」页且未息屏/未休眠时运行；
/// - 离开页面后立即取消任务并释放基线与图标缓存，做到零后台唤醒、零常驻开销；
/// - 基于公开 `libproc`（`proc_pid_rusage` + `RUSAGE_INFO_V6`）在后台队列完成差分采样，无需管理员权限。
@MainActor
@Observable
final class ProcessEnergyMonitor {
    enum State: Equatable {
        case idle
        case sampling
        case ready(
            consumers: [ProcessEnergyConsumer],
            hasKernelEnergy: Bool,
            windowSeconds: TimeInterval,
            updatedAt: Date
        )
    }

    private(set) var state: State = .idle

    @ObservationIgnored private let captureSnapshot: @Sendable () -> [ProcessEnergySample]
    @ObservationIgnored private let captureSystemProcesses: @Sendable () -> [SystemProcessCPUSample]
    @ObservationIgnored private let uptimeProvider: @Sendable () -> TimeInterval
    @ObservationIgnored private let initialSampleDelay: Duration
    @ObservationIgnored private let refreshInterval: Duration
    @ObservationIgnored private let maxRollingWindowSeconds: TimeInterval
    @ObservationIgnored private let maxConsumers: Int
    /// 由 PowerSampler 注入的实时功耗上下文（决定是否需要按需补扫系统级进程；默认 nil 表示不触发外部进程扫描）。
    @ObservationIgnored var shouldProbeSystemProcesses: (@MainActor (_ userTotalWatts: Double, _ hasUserConsumers: Bool) -> Bool)?

    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotInFlight = false
    @ObservationIgnored private var activeGeneration: UInt64 = 0
    @ObservationIgnored private var baseline: (samples: [ProcessEnergySample], uptime: TimeInterval)?
    @ObservationIgnored private var intervals: [ProcessEnergyInterval] = []
    @ObservationIgnored private var usersAwaitingProbe: [ProcessEnergyConsumer]?
    @ObservationIgnored private var cachedSystemConsumers: [ProcessEnergyConsumer] = []
    @ObservationIgnored private var lastSystemProbeUptime: TimeInterval = -.infinity
    @ObservationIgnored private var isSystemProbeInFlight = false
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]
    @ObservationIgnored private var localizedNameCache: [String: String] = [:]

    private static let systemProbeCooldown: TimeInterval = 6.0

    var isActive: Bool {
        loopTask != nil
    }

    init(
        captureSnapshot: @escaping @Sendable () -> [ProcessEnergySample] = ProcessEnergyMonitor.captureSystemSnapshot,
        captureSystemProcesses: @escaping @Sendable () -> [SystemProcessCPUSample] = ProcessEnergyMonitor.captureSystemProcessesViaPS,
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        initialSampleDelay: Duration = .milliseconds(1500),
        refreshInterval: Duration = .seconds(3),
        maxRollingWindowSeconds: TimeInterval = ProcessEnergyCalculator.maxRollingWindowSeconds,
        maxConsumers: Int = 5
    ) {
        self.captureSnapshot = captureSnapshot
        self.captureSystemProcesses = captureSystemProcesses
        self.uptimeProvider = uptimeProvider
        self.initialSampleDelay = initialSampleDelay
        self.refreshInterval = refreshInterval
        self.maxRollingWindowSeconds = maxRollingWindowSeconds
        self.maxConsumers = maxConsumers
    }

    func setActive(_ active: Bool) {
        if active {
            guard loopTask == nil else { return }
            activeGeneration &+= 1
            let generation = activeGeneration
            baseline = nil
            snapshotInFlight = false
            intervals.removeAll(keepingCapacity: false)
            usersAwaitingProbe = nil
            cachedSystemConsumers.removeAll(keepingCapacity: false)
            lastSystemProbeUptime = -.infinity
            isSystemProbeInFlight = false
            state = .sampling
            startLoop(generation: generation)
        } else {
            activeGeneration &+= 1
            loopTask?.cancel()
            loopTask = nil
            baseline = nil
            snapshotInFlight = false
            intervals.removeAll(keepingCapacity: false)
            usersAwaitingProbe = nil
            cachedSystemConsumers.removeAll(keepingCapacity: false)
            lastSystemProbeUptime = -.infinity
            isSystemProbeInFlight = false
            iconCache.removeAll(keepingCapacity: false)
            localizedNameCache.removeAll(keepingCapacity: false)
            if state != .idle {
                state = .idle
            }
        }
    }

    /// 手动立即刷新一次（至少距上次基线间隔 0.4 秒，防连点抖动，且保证区间单调不重叠）。
    func refreshNow() {
        guard loopTask != nil else { return }
        let generation = activeGeneration
        guard let currentBaseline = baseline else { return }
        let nowUptime = uptimeProvider()
        guard nowUptime - currentBaseline.uptime >= 0.4 else { return }

        guard !snapshotInFlight else { return }
        snapshotInFlight = true
        Task { @MainActor [weak self] in
            await self?.captureNext(generation: generation)
        }
    }

    /// 自动与手动刷新共用一次进程扫描，旧会话的迟到结果不改动新会话的门控。
    private func captureNext(generation: UInt64) async {
        guard activeGeneration == generation else { return }
        let capture = captureSnapshot
        let uptime = uptimeProvider
        let previous = baseline
        let window = intervals
        let maxSeconds = maxRollingWindowSeconds
        let limit = maxConsumers
        // 全进程路径分组、差分与排名也放到后台，主线程只发布有界的排名结果。
        let (next, updated, ranking) = await Task.detached(priority: .utility) {
            let next = (samples: capture(), uptime: uptime())
            guard let previous else { return (next, window, Optional<ProcessEnergyRankingResult>.none) }
            let dt = next.uptime - previous.uptime
            guard dt.isFinite, dt >= 0.2 else { return (previous, window, nil) }
            guard dt <= 30, let interval = ProcessEnergyCalculator.makeInterval(
                previous: previous.samples, current: next.samples, elapsedSeconds: dt
            ) else { return (next, [], nil) }
            let updated = ProcessEnergyCalculator.trimmedIntervals(window + [interval], maxWindowSeconds: maxSeconds)
            return (next, updated, ProcessEnergyCalculator.rankConsumers(intervals: updated, limit: limit))
        }.value
        guard activeGeneration == generation else { return }
        snapshotInFlight = false
        baseline = next
        intervals = updated
        if let ranking {
            publish(ranking, at: next.uptime, limit: limit)
        } else if updated.isEmpty {
            usersAwaitingProbe = nil
            cachedSystemConsumers.removeAll()
            state = .sampling
        }
    }

    /// 展示用本地化应用名称（带短时缓存，避免滚动与刷新重复触发文件系统读取）。
    func displayName(for consumer: ProcessEnergyConsumer) -> String {
        guard let appPath = consumer.appBundlePath else { return consumer.displayName }
        if let cached = localizedNameCache[appPath] {
            return cached
        }
        let rawLocalized = FileManager.default.displayName(atPath: appPath)
        let cleaned = ProcessEnergyCalculator.stripAppSuffix(rawLocalized)
        let resolved = cleaned.isEmpty ? consumer.displayName : cleaned
        if localizedNameCache.count < 48 {
            localizedNameCache[appPath] = resolved
        }
        return resolved
    }

    /// 获取 `.app` 应用图标（22pt 缓存，离开功耗页时自动释放）。
    func icon(for consumer: ProcessEnergyConsumer) -> NSImage? {
        guard let appPath = consumer.appBundlePath else { return nil }
        if let cached = iconCache[appPath] {
            return cached
        }
        let image = NSWorkspace.shared.icon(forFile: appPath)
        image.size = NSSize(width: 22, height: 22)
        if iconCache.count < 32 {
            iconCache[appPath] = image
        }
        return image
    }

    private func startLoop(generation: UInt64) {
        let initialDelay = initialSampleDelay
        let interval = refreshInterval
        loopTask = Task { @MainActor [weak self] in
            var sleepDuration = initialDelay
            while !Task.isCancelled, self?.activeGeneration == generation {
                if self?.snapshotInFlight == false {
                    self?.snapshotInFlight = true
                    await self?.captureNext(generation: generation)
                }
                // 不在整个轮询周期强持有监视器。
                try? await Task.sleep(for: sleepDuration)
                sleepDuration = interval
            }
        }
    }

    private func publish(_ ranked: ProcessEnergyRankingResult, at uptime: TimeInterval, limit: Int) {
        let userTotalWatts = ranked.consumers.compactMap(\.energyWatts).reduce(0, +)
        let shouldProbe = shouldProbeSystemProcesses?(userTotalWatts, !ranked.consumers.isEmpty) ?? false

        usersAwaitingProbe = shouldProbe ? ranked.consumers : nil
        if !shouldProbe {
            cachedSystemConsumers.removeAll(keepingCapacity: true)
        } else if !isSystemProbeInFlight,
                  uptime - lastSystemProbeUptime >= Self.systemProbeCooldown
        {
            isSystemProbeInFlight = true
            lastSystemProbeUptime = uptime
            let generation = activeGeneration
            let captureSys = captureSystemProcesses
            let minCPU = ranked.consumers.isEmpty
                ? ProcessEnergyCalculator.minimumSystemFallbackCPUPercent
                : 35.0
            Task { @MainActor [weak self] in
                let samples = await Task.detached(priority: .utility) {
                    captureSys()
                }.value
                guard let self, self.activeGeneration == generation, self.loopTask != nil else { return }
                self.isSystemProbeInFlight = false
                guard let users = self.usersAwaitingProbe else { return }
                let sysConsumers = ProcessEnergyCalculator.rankSystemFallbackConsumers(
                    from: samples,
                    minimumCPUPercent: minCPU,
                    limit: 3
                )
                self.cachedSystemConsumers = sysConsumers
                if case .ready(_, let hasKernel, let windowSec, _) = self.state {
                    let merged = ProcessEnergyCalculator.mergeConsumers(
                        userConsumers: users,
                        systemConsumers: sysConsumers,
                        limit: limit
                    )
                    self.state = .ready(
                        consumers: merged,
                        hasKernelEnergy: hasKernel,
                        windowSeconds: windowSec,
                        updatedAt: Date()
                    )
                }
            }
        }

        let merged = shouldProbe
            ? ProcessEnergyCalculator.mergeConsumers(
                userConsumers: ranked.consumers,
                systemConsumers: cachedSystemConsumers,
                limit: limit
            )
            : ranked.consumers
        state = .ready(
            consumers: merged,
            hasKernelEnergy: ranked.hasKernelEnergy,
            windowSeconds: ranked.windowSeconds,
            updatedAt: Date()
        )
    }

    // MARK: - Darwin libproc 零权限快照采集

    private nonisolated static let tickToSeconds: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom > 0 else { return 1.0 / 1_000_000_000.0 }
        return Double(info.numer) / Double(info.denom) / 1_000_000_000.0
    }()

    nonisolated static func captureSystemSnapshot() -> [ProcessEnergySample] {
        // 注意：proc_listallpids(nil, 0) 与 proc_listallpids(&pids, bufferBytes) 返回的都是 PID 数量，而非字节数。
        // 切勿再除以 MemoryLayout<pid_t>.stride，否则会静默截断 75% 的进程。
        let estimatedCount = max(256, Int(proc_listallpids(nil, 0)))
        var pids = [pid_t](repeating: 0, count: estimatedCount + 128)
        let bufferBytes = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let returnedCount = Int(proc_listallpids(&pids, bufferBytes))
        guard returnedCount > 0 else { return [] }

        let count = min(returnedCount, pids.count)
        let scale = tickToSeconds
        var samples: [ProcessEnergySample] = []
        samples.reserveCapacity(count)

        var pathBuffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)

        for index in 0..<count {
            let pid = pids[index]
            guard pid > 0 else { continue }

            var rusage = rusage_info_v6()
            let rusageResult = withUnsafeMutablePointer(to: &rusage) { pointer -> Int32 in
                proc_pid_rusage(
                    pid,
                    RUSAGE_INFO_V6,
                    UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: rusage_info_t?.self)
                )
            }
            guard rusageResult == 0 else { continue }

            let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            let executablePath: String
            if pathLength > 0 {
                let validLength = min(Int(pathLength), pathBuffer.count)
                let endIndex = pathBuffer[..<validLength].firstIndex(of: 0) ?? validLength
                executablePath = String(decoding: pathBuffer[..<endIndex], as: UTF8.self)
            } else {
                executablePath = ""
            }

            let bsdName: String
            if executablePath.isEmpty {
                var shortInfo = proc_bsdshortinfo()
                let infoSize = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
                let infoResult = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &shortInfo, infoSize)
                if infoResult > 0 {
                    bsdName = withUnsafeBytes(of: shortInfo.pbsi_comm) { raw in
                        let bytes = raw.prefix { $0 != 0 }
                        return String(decoding: bytes, as: UTF8.self)
                    }
                } else {
                    bsdName = ""
                }
            } else {
                bsdName = ""
            }

            let cpuTicks = rusage.ri_user_time &+ rusage.ri_system_time
            let cpuSeconds = Double(cpuTicks) * scale
            samples.append(ProcessEnergySample(
                pid: pid,
                startTime: rusage.ri_proc_start_abstime,
                cpuSeconds: cpuSeconds,
                energyNanojoules: rusage.ri_energy_nj,
                wakeups: rusage.ri_interrupt_wkups,
                executablePath: executablePath,
                bsdName: bsdName
            ))
        }

        return samples
    }

    /// 零特权按需系统进程 CPU 补扫（仅在功耗页可见且高功耗未被用户应用完全解释时调用，带 2 秒超时保护）。
    nonisolated static func captureSystemProcessesViaPS() -> [SystemProcessCPUSample] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,uid=,pcpu=,comm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let sem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in sem.signal() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            return []
        }

        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
            func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
        }
        let box = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            box.set(pipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        var timedOut = false
        if sem.wait(timeout: .now() + 2.0) == .timedOut, process.isRunning {
            timedOut = true
            process.terminate()
            if sem.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 0.5)
        guard !timedOut, let text = String(data: box.get(), encoding: .utf8) else { return [] }
        return ProcessEnergyCalculator.parseSystemProcessesFromPSOutput(text, excludingUID: getuid())
    }
}

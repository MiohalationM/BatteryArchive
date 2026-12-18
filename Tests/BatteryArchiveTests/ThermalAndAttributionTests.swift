import Darwin
import Foundation
import Testing
@testable import BatteryArchive

@Suite struct ThermalAndAttributionTests {
    @Test func thermalLevelMapsAllFourStatesWithThrottlingSemantics() {
        let nominal = SystemThermalLevel(processInfoState: .nominal)
        #expect(nominal == .nominal)
        #expect(nominal.label == "正常")
        #expect(nominal.throttlingBadge == "无降频风险")
        #expect(nominal.compactPopoverBadge == "正常")
        #expect(!nominal.isElevated)
        #expect(!nominal.mayThrottle)

        let fair = SystemThermalLevel(processInfoState: .fair)
        #expect(fair == .fair)
        #expect(fair.label == "轻度升温")
        #expect(fair.compactPopoverBadge == "轻度升温")
        #expect(fair.isElevated)
        #expect(!fair.mayThrottle)

        let serious = SystemThermalLevel(processInfoState: .serious)
        #expect(serious == .serious)
        #expect(serious.label == "明显发热")
        #expect(serious.throttlingBadge == "可能触发降频")
        #expect(serious.compactPopoverBadge == "可能降频")
        #expect(serious.isElevated)
        #expect(serious.mayThrottle)

        let critical = SystemThermalLevel(processInfoState: .critical)
        #expect(critical == .critical)
        #expect(critical.label == "严重过热")
        #expect(critical.throttlingBadge == "已触发热降频")
        #expect(critical.compactPopoverBadge == "已降频")
        #expect(critical.isElevated)
        #expect(critical.mayThrottle)
    }

    @Test func groupingMergesNestedHelpersAndToolchainBinariesIntoOuterApp() {
        let chromeHelper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/130/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        let chromeGroup = ProcessEnergyCalculator.grouping(executablePath: chromeHelper, bsdName: "Google Chrome He")
        #expect(chromeGroup.appBundlePath == "/Applications/Google Chrome.app")
        #expect(chromeGroup.displayName == "Google Chrome")

        let swiftCompiler = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend"
        let xcodeGroup = ProcessEnergyCalculator.grouping(executablePath: swiftCompiler, bsdName: "swift-frontend")
        #expect(xcodeGroup.appBundlePath == "/Applications/Xcode.app")
        #expect(xcodeGroup.displayName == "Xcode")

        let cliGroup = ProcessEnergyCalculator.grouping(executablePath: "/opt/homebrew/bin/node", bsdName: "node")
        #expect(cliGroup.appBundlePath == nil)
        #expect(cliGroup.displayName == "node")
        #expect(cliGroup.id == "bin:node")

        let fallbackGroup = ProcessEnergyCalculator.grouping(executablePath: "", bsdName: "suggestd")
        #expect(fallbackGroup.appBundlePath == nil)
        #expect(fallbackGroup.displayName == "suggestd")
    }

    @Test func rankConsumersAggregatesByAppRanksByKernelEnergyAndGuardsPIDReuse() throws {
        let chromeMain = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let chromeRenderer = "/Applications/Google Chrome.app/Contents/Frameworks/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        let xcodeCompiler = "/Applications/Xcode.app/Contents/Developer/usr/bin/swift-frontend"
        let idleTool = "/usr/libexec/idle-daemon"

        let prev: [ProcessEnergySample] = [
            // Chrome 主进程 + 渲染进程（合并后 2 秒共耗 8 J = 4.0 W，CPU 60%）
            ProcessEnergySample(pid: 100, startTime: 10, cpuSeconds: 10.0, energyNanojoules: 1_000_000_000, wakeups: 100, executablePath: chromeMain, bsdName: ""),
            ProcessEnergySample(pid: 101, startTime: 11, cpuSeconds: 20.0, energyNanojoules: 2_000_000_000, wakeups: 200, executablePath: chromeRenderer, bsdName: ""),
            // Xcode（2 秒耗 14 J = 7.0 W，CPU 150%）
            ProcessEnergySample(pid: 200, startTime: 20, cpuSeconds: 5.0, energyNanojoules: 5_000_000_000, wakeups: 50, executablePath: xcodeCompiler, bsdName: ""),
            // 空闲进程（应被过滤）
            ProcessEnergySample(pid: 300, startTime: 30, cpuSeconds: 1.0, energyNanojoules: 100_000_000, wakeups: 10, executablePath: idleTool, bsdName: ""),
            // PID 复用测试（startTime 改变应跳过差分）
            ProcessEnergySample(pid: 400, startTime: 40, cpuSeconds: 1.0, energyNanojoules: 1_000_000_000, wakeups: 10, executablePath: "/opt/homebrew/bin/node", bsdName: "node"),
        ]

        let curr: [ProcessEnergySample] = [
            ProcessEnergySample(pid: 100, startTime: 10, cpuSeconds: 10.4, energyNanojoules: 3_000_000_000, wakeups: 150, executablePath: chromeMain, bsdName: ""),
            ProcessEnergySample(pid: 101, startTime: 11, cpuSeconds: 20.8, energyNanojoules: 8_000_000_000, wakeups: 450, executablePath: chromeRenderer, bsdName: ""),
            ProcessEnergySample(pid: 200, startTime: 20, cpuSeconds: 8.0, energyNanojoules: 19_000_000_000, wakeups: 90, executablePath: xcodeCompiler, bsdName: ""),
            ProcessEnergySample(pid: 300, startTime: 30, cpuSeconds: 1.005, energyNanojoules: 120_000_000, wakeups: 11, executablePath: idleTool, bsdName: ""),
            // 同一 PID 但 startTime 已变（新进程），绝不能算成巨量正差分
            ProcessEnergySample(pid: 400, startTime: 999, cpuSeconds: 50.0, energyNanojoules: 90_000_000_000, wakeups: 9000, executablePath: "/opt/homebrew/bin/node", bsdName: "node"),
        ]

        let result = ProcessEnergyCalculator.rankConsumers(
            previous: prev,
            current: curr,
            elapsedSeconds: 2.0,
            limit: 5
        )
        #expect(result.hasKernelEnergy)
        #expect(result.consumers.count == 2)

        let first = try #require(result.consumers.first)
        #expect(first.displayName == "Xcode")
        #expect(first.processCount == 1)
        #expect(abs((first.energyWatts ?? 0) - 7.0) < 1e-6)
        #expect(abs(first.cpuPercent - 150.0) < 1e-6)
        #expect(abs(first.relativeShare - 1.0) < 1e-6)
        #expect(first.triggerReason == .highPower)
        #expect(first.severity == .heavy)

        let second = result.consumers[1]
        #expect(second.displayName == "Google Chrome")
        #expect(second.processCount == 2)
        #expect(abs((second.energyWatts ?? 0) - 4.0) < 1e-6)
        #expect(abs(second.cpuPercent - 60.0) < 1e-6)
        #expect(abs(second.wakeupsPerSecond - 150.0) < 1e-6)
        #expect(abs(second.relativeShare - (4.0 / 7.0)) < 1e-6)
        #expect(second.triggerReason == .highPower)
        #expect(second.severity == .heavy)
    }

    @Test func mixedEnergyAvailabilityUsesCPUForEachUnmeteredApp() throws {
        func sample(_ pid: pid_t, cpu: Double = 0, energy: UInt64 = 0) -> ProcessEnergySample {
            ProcessEnergySample(pid: pid, startTime: 1, cpuSeconds: cpu, energyNanojoules: energy,
                                wakeups: 0, executablePath: "/bin/test\(pid)", bsdName: "")
        }
        let ranking = ProcessEnergyCalculator.rankConsumers(
            previous: [sample(1), sample(2), sample(3, energy: 9_000_000_000)],
            current: [sample(1, cpu: 8.1), sample(2, cpu: 0.4, energy: 900_000_000),
                      sample(3, cpu: 5.4, energy: 10)], elapsedSeconds: 9
        )
        #expect(ranking.hasKernelEnergy)
        #expect(ranking.consumers.map(\.displayName) == ["test1", "test3"])
        #expect(ranking.consumers.allSatisfy { $0.energyWatts == nil && $0.triggerReason == .highCPU })
    }

    @Test func unmeteredChildAndMeteredParentShareOneRowAndConsistentBars() throws {
        func sample(_ pid: pid_t, path: String, cpu: Double, nj: UInt64) -> ProcessEnergySample {
            ProcessEnergySample(pid: pid, startTime: 1, cpuSeconds: cpu, energyNanojoules: nj,
                                wakeups: 0, executablePath: path, bsdName: "")
        }
        let parent = "/Applications/Build.app/Contents/MacOS/Build"
        let helper = "/Applications/Build.app/Contents/Helpers/Job.app/Contents/MacOS/Job"
        let initial = [sample(1, path: parent, cpu: 0, nj: 0), sample(2, path: helper, cpu: 0, nj: 123),
                       sample(3, path: "/usr/bin/task", cpu: 0, nj: 0)]
        let next = [sample(1, path: parent, cpu: 0.1, nj: 100_000_000),
                    sample(2, path: helper, cpu: 2.5, nj: 123),
                    sample(3, path: "/usr/bin/task", cpu: 1.5, nj: 4_200_000_000)]
        let users = ProcessEnergyCalculator.rankConsumers(previous: initial, current: next, elapsedSeconds: 3)
        let app = try #require(users.consumers.first { $0.displayName == "Build" })
        #expect(app.processCount == 2)
        #expect(app.energyWatts == nil && app.triggerReason == .highCPU)
        let system = ProcessEnergyCalculator.rankSystemFallbackConsumers(from: [
            .init(pid: 99, uid: 0, cpuPercent: 98, executablePath: "/usr/bin/sys")
        ])
        let merged = ProcessEnergyCalculator.mergeConsumers(userConsumers: users.consumers, systemConsumers: system)
        #expect(merged.count == 3)
        #expect(merged.map(\.relativeShare) == merged.map(\.relativeShare).sorted(by: >))
        #expect(merged.first?.displayName == "task")
    }

    @Test func rankConsumersFiltersOutLightBackgroundAndNormalUIUsage() throws {
        // 模拟真实 M5 日常轻中度使用：
        // - 微信/后台守护进程：3% CPU、0.01 W
        // - 浏览器轻度浏览：15% CPU、0.08 W
        // - 点开应用窗口的一瞬间 UI 渲染：30% CPU、0.26 W
        // - 正常中度播放/索引：25% CPU、0.65 W、200 次唤醒/秒
        // 以上均不应混入「高耗电应用」
        let prev: [ProcessEnergySample] = [
            ProcessEnergySample(pid: 10, startTime: 1, cpuSeconds: 1.0, energyNanojoules: 1_000_000_000, wakeups: 100, executablePath: "/Applications/WeChat.app/Contents/MacOS/WeChat", bsdName: ""),
            ProcessEnergySample(pid: 11, startTime: 2, cpuSeconds: 2.0, energyNanojoules: 2_000_000_000, wakeups: 200, executablePath: "/Applications/Safari.app/Contents/MacOS/Safari", bsdName: ""),
            ProcessEnergySample(pid: 12, startTime: 3, cpuSeconds: 3.0, energyNanojoules: 3_000_000_000, wakeups: 300, executablePath: "/Applications/BatteryArchive.app/Contents/MacOS/BatteryArchive", bsdName: ""),
            ProcessEnergySample(pid: 13, startTime: 4, cpuSeconds: 4.0, energyNanojoules: 4_000_000_000, wakeups: 400, executablePath: "/Applications/Music.app/Contents/MacOS/Music", bsdName: ""),
        ]
        let curr: [ProcessEnergySample] = [
            ProcessEnergySample(pid: 10, startTime: 1, cpuSeconds: 1.09, energyNanojoules: 1_030_000_000, wakeups: 130, executablePath: "/Applications/WeChat.app/Contents/MacOS/WeChat", bsdName: ""),
            ProcessEnergySample(pid: 11, startTime: 2, cpuSeconds: 2.45, energyNanojoules: 2_240_000_000, wakeups: 450, executablePath: "/Applications/Safari.app/Contents/MacOS/Safari", bsdName: ""),
            ProcessEnergySample(pid: 12, startTime: 3, cpuSeconds: 3.90, energyNanojoules: 3_780_000_000, wakeups: 310, executablePath: "/Applications/BatteryArchive.app/Contents/MacOS/BatteryArchive", bsdName: ""),
            ProcessEnergySample(pid: 13, startTime: 4, cpuSeconds: 4.75, energyNanojoules: 5_950_000_000, wakeups: 1000, executablePath: "/Applications/Music.app/Contents/MacOS/Music", bsdName: ""),
        ]

        let result = ProcessEnergyCalculator.rankConsumers(previous: prev, current: curr, elapsedSeconds: 3.0, limit: 5)
        #expect(result.hasKernelEnergy)
        #expect(result.consumers.isEmpty)
    }

    @Test func rankConsumersCatchesPinnedECoreAndRunawayWakeupsWhileGradingSeverity() throws {
        let prev: [ProcessEnergySample] = [
            // 1. 较高功耗应用（1.4 W，应为 .elevated + .highPower）
            ProcessEnergySample(pid: 1, startTime: 1, cpuSeconds: 1.0, energyNanojoules: 1_000_000_000, wakeups: 100, executablePath: "/Applications/Zoom.app/Contents/MacOS/Zoom", bsdName: ""),
            // 2. 跑满单颗能效核的异常后台进程（85% CPU，0.45 W -> .highCPU）
            ProcessEnergySample(pid: 2, startTime: 2, cpuSeconds: 1.0, energyNanojoules: 1_000_000_000, wakeups: 50, executablePath: "/opt/homebrew/bin/stuck-sync", bsdName: "stuck-sync"),
            // 3. 高频唤醒破坏深睡（800 次/秒，8% CPU，0.06 W -> .highWakeups）
            ProcessEnergySample(pid: 3, startTime: 3, cpuSeconds: 1.0, energyNanojoules: 1_000_000_000, wakeups: 100, executablePath: "/Applications/BadPoller.app/Contents/MacOS/BadPoller", bsdName: ""),
            // 4. 极轻 CPU 的高唤醒噪声（0.5% CPU，0.01 W，700 次/秒 -> 未达双门限，不误报）
            ProcessEnergySample(pid: 4, startTime: 4, cpuSeconds: 1.0, energyNanojoules: 1_000_000_000, wakeups: 100, executablePath: "/usr/libexec/benign-ipc", bsdName: "benign-ipc"),
        ]
        let curr: [ProcessEnergySample] = [
            ProcessEnergySample(pid: 1, startTime: 1, cpuSeconds: 2.2, energyNanojoules: 5_200_000_000, wakeups: 400, executablePath: "/Applications/Zoom.app/Contents/MacOS/Zoom", bsdName: ""),
            ProcessEnergySample(pid: 2, startTime: 2, cpuSeconds: 3.55, energyNanojoules: 2_350_000_000, wakeups: 120, executablePath: "/opt/homebrew/bin/stuck-sync", bsdName: "stuck-sync"),
            ProcessEnergySample(pid: 3, startTime: 3, cpuSeconds: 1.24, energyNanojoules: 1_180_000_000, wakeups: 2500, executablePath: "/Applications/BadPoller.app/Contents/MacOS/BadPoller", bsdName: ""),
            ProcessEnergySample(pid: 4, startTime: 4, cpuSeconds: 1.015, energyNanojoules: 1_030_000_000, wakeups: 2200, executablePath: "/usr/libexec/benign-ipc", bsdName: "benign-ipc"),
        ]

        let result = ProcessEnergyCalculator.rankConsumers(previous: prev, current: curr, elapsedSeconds: 3.0, limit: 5)
        #expect(result.hasKernelEnergy)
        #expect(result.consumers.count == 3)

        let zoom = try #require(result.consumers.first(where: { $0.displayName == "Zoom" }))
        #expect(zoom.triggerReason == .highPower)
        #expect(zoom.severity == .elevated)
        // 1.4 W 相对 3.0 W 基准条底限，条长约 0.467，不会误显满条
        #expect(abs(zoom.relativeShare - (1.4 / 3.0)) < 1e-3)

        let stuck = try #require(result.consumers.first(where: { $0.displayName == "stuck-sync" }))
        #expect(stuck.triggerReason == .highCPU)
        #expect(stuck.severity == .elevated)

        let poller = try #require(result.consumers.first(where: { $0.displayName == "BadPoller" }))
        #expect(poller.triggerReason == .highWakeups)
        #expect(poller.severity == .elevated)
        #expect(abs(poller.wakeupsPerSecond - 800.0) < 1e-6)
    }

    @Test func rollingWindowSmoothsBriefSpikesAndImmediatelyEvictsExitedApps() throws {
        // 场景：
        // - SpikeApp：第 1 段短暂飙到 2.0 W（3s），后两段回落到 0.05 W（6s）→ 9 秒均值仅 0.70 W，被平滑过滤
        // - SteadyApp：3 段持续 1.8 W → 9 秒均值 1.8 W，稳定保留
        // - QuitApp：前两段 4.0 W，但第 3 段已退出（不在 liveIdentityIDs 中）→ 立即移除，不留幻影
        let spikePath = "/Applications/SpikeApp.app/Contents/MacOS/SpikeApp"
        let steadyPath = "/Applications/SteadyApp.app/Contents/MacOS/SteadyApp"
        let quitPath = "/opt/homebrew/bin/quit-worker"

        let s0: [ProcessEnergySample] = [
            ProcessEnergySample(pid: 1, startTime: 1, cpuSeconds: 0, energyNanojoules: 1_000_000_000, wakeups: 0, executablePath: spikePath, bsdName: ""),
            ProcessEnergySample(pid: 2, startTime: 2, cpuSeconds: 0, energyNanojoules: 1_000_000_000, wakeups: 0, executablePath: steadyPath, bsdName: ""),
            ProcessEnergySample(pid: 3, startTime: 3, cpuSeconds: 0, energyNanojoules: 1_000_000_000, wakeups: 0, executablePath: quitPath, bsdName: "quit-worker"),
        ]
        let s1: [ProcessEnergySample] = [
            ProcessEnergySample(pid: 1, startTime: 1, cpuSeconds: 1.0, energyNanojoules: 7_000_000_000, wakeups: 50, executablePath: spikePath, bsdName: ""),
            ProcessEnergySample(pid: 2, startTime: 2, cpuSeconds: 1.2, energyNanojoules: 6_400_000_000, wakeups: 50, executablePath: steadyPath, bsdName: ""),
            ProcessEnergySample(pid: 3, startTime: 3, cpuSeconds: 2.5, energyNanojoules: 13_000_000_000, wakeups: 50, executablePath: quitPath, bsdName: "quit-worker"),
        ]
        let s2: [ProcessEnergySample] = [
            ProcessEnergySample(pid: 1, startTime: 1, cpuSeconds: 1.05, energyNanojoules: 7_150_000_000, wakeups: 60, executablePath: spikePath, bsdName: ""),
            ProcessEnergySample(pid: 2, startTime: 2, cpuSeconds: 2.4, energyNanojoules: 11_800_000_000, wakeups: 100, executablePath: steadyPath, bsdName: ""),
            ProcessEnergySample(pid: 3, startTime: 3, cpuSeconds: 5.0, energyNanojoules: 25_000_000_000, wakeups: 100, executablePath: quitPath, bsdName: "quit-worker"),
        ]
        let s3: [ProcessEnergySample] = [
            ProcessEnergySample(pid: 1, startTime: 1, cpuSeconds: 1.10, energyNanojoules: 7_300_000_000, wakeups: 70, executablePath: spikePath, bsdName: ""),
            ProcessEnergySample(pid: 2, startTime: 2, cpuSeconds: 3.6, energyNanojoules: 17_200_000_000, wakeups: 150, executablePath: steadyPath, bsdName: ""),
            // pid 3 已退出，不再出现在 s3
        ]

        let i1 = try #require(ProcessEnergyCalculator.makeInterval(previous: s0, current: s1, elapsedSeconds: 3.0))
        let i2 = try #require(ProcessEnergyCalculator.makeInterval(previous: s1, current: s2, elapsedSeconds: 3.0))
        let i3 = try #require(ProcessEnergyCalculator.makeInterval(previous: s2, current: s3, elapsedSeconds: 3.0))

        let trimmed = ProcessEnergyCalculator.trimmedIntervals([i1, i2, i3])
        #expect(trimmed.count == 3)

        let ranked = ProcessEnergyCalculator.rankConsumers(intervals: trimmed, limit: 5)
        #expect(abs(ranked.windowSeconds - 9.0) < 1e-6)
        #expect(ranked.consumers.count == 1)
        let steady = try #require(ranked.consumers.first)
        #expect(steady.displayName == "SteadyApp")
        #expect(abs((steady.energyWatts ?? 0) - 1.8) < 1e-6)
        #expect(steady.severity == .elevated)
    }

    @Test func rankConsumersFallsBackToHighCPUWhenKernelEnergyUnavailableAndCapsBar() throws {
        let prev = [
            ProcessEnergySample(pid: 1, startTime: 1, cpuSeconds: 1.0, energyNanojoules: 0, wakeups: 0, executablePath: "/usr/bin/python3", bsdName: "python3"),
            ProcessEnergySample(pid: 2, startTime: 2, cpuSeconds: 1.0, energyNanojoules: 0, wakeups: 0, executablePath: "/usr/bin/git", bsdName: "git"),
        ]
        let curr = [
            // python3: 2s 内用 0.9s CPU = 45%（高于 35% 回退门槛，应入选）
            ProcessEnergySample(pid: 1, startTime: 1, cpuSeconds: 1.9, energyNanojoules: 0, wakeups: 20, executablePath: "/usr/bin/python3", bsdName: "python3"),
            // git: 2s 内用 0.2s CPU = 10%（轻负载，应过滤）
            ProcessEnergySample(pid: 2, startTime: 2, cpuSeconds: 1.2, energyNanojoules: 0, wakeups: 0, executablePath: "/usr/bin/git", bsdName: "git"),
        ]

        let result = ProcessEnergyCalculator.rankConsumers(
            previous: prev,
            current: curr,
            elapsedSeconds: 2.0,
            limit: 5
        )
        #expect(!result.hasKernelEnergy)
        #expect(result.consumers.count == 1)
        let top = try #require(result.consumers.first)
        #expect(top.displayName == "python3")
        #expect(top.energyWatts == nil)
        #expect(top.triggerReason == .highCPU)
        #expect(abs(top.cpuPercent - 45.0) < 1e-6)
        // 45% CPU 按 100% 基准缩放，不会把整条拉满吓人
        #expect(abs(top.relativeShare - 0.45) < 1e-6)
    }

    @MainActor
    @Test func processRefreshBurstUsesOneCaptureAndActiveMonitorCanDeallocate() async throws {
        final class Probe: @unchecked Sendable {
            let lock = NSLock()
            private var count = 0
            private var time = 0.0
            func capture() -> [ProcessEnergySample] {
                lock.withLock { count += 1 }
                return []
            }
            var calls: Int { lock.withLock { count } }
            var uptime: Double { lock.withLock { time += 1; return time } }
        }
        let probe = Probe()
        var monitor: ProcessEnergyMonitor? = ProcessEnergyMonitor(
            captureSnapshot: { probe.capture() }, uptimeProvider: { probe.uptime },
            initialSampleDelay: .seconds(20)
        )
        let hasMonitor = { [weak monitor] in monitor != nil }
        monitor?.setActive(true)
        for _ in 0..<100 {
            if probe.calls >= 2 { break }
            if probe.calls == 1 { monitor?.refreshNow() }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(10))
        let previous = probe.calls
        #expect(previous == 2)
        for _ in 0..<32 { monitor?.refreshNow() }
        for _ in 0..<100 where probe.calls == previous {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(probe.calls == previous + 1)
        monitor = nil
        for _ in 0..<100 where hasMonitor() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!hasMonitor())
    }

    @MainActor
    @Test func processEnergyMonitorRunsStrictlyOnDemandWithPowerPageGating() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            func nextSnapshot() -> [ProcessEnergySample] {
                lock.lock()
                calls += 1
                let n = calls
                lock.unlock()
                return [
                    ProcessEnergySample(
                        pid: 42,
                        startTime: 1,
                        cpuSeconds: Double(n) * 0.6,
                        energyNanojoules: UInt64(n) * 3_000_000_000,
                        wakeups: UInt64(n) * 50,
                        executablePath: "/Applications/Xcode.app/Contents/MacOS/Xcode",
                        bsdName: "Xcode"
                    )
                ]
            }
            func nextUptime() -> TimeInterval {
                lock.lock()
                let n = calls
                lock.unlock()
                return 100.0 + Double(n) * 1.0
            }
        }

        let counter = Counter()
        let monitor = ProcessEnergyMonitor(
            captureSnapshot: { counter.nextSnapshot() },
            uptimeProvider: { counter.nextUptime() },
            initialSampleDelay: .milliseconds(30),
            refreshInterval: .milliseconds(200)
        )

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ProcessAttr-\(UUID())")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sampler = PowerSampler(
            dataStore: DataStore(directory: tmpDir),
            processEnergyMonitor: monitor,
            isDisplayAwake: { true }
        )
        defer { sampler.stop() }

        // 默认未启动，零后台采样
        #expect(!monitor.isActive)
        #expect(monitor.state == .idle)

        sampler.start()
        // 仅打开状态栏弹窗或主窗口停在概览页，不得启动进程归因
        sampler.setReadingSurface(.statusPopover, visible: true)
        #expect(!monitor.isActive)
        sampler.setReadingSurface(.mainWindow, visible: true)
        #expect(!monitor.isActive)

        // 切入「功耗」页后按需启动，并在首个差分窗口后产出结果
        sampler.setPowerPageVisible(true)
        #expect(monitor.isActive)

        var readyConsumers: [ProcessEnergyConsumer] = []
        var readyWindow: TimeInterval = 0
        for _ in 0..<40 {
            if case .ready(let consumers, _, let windowSeconds, _) = monitor.state {
                readyConsumers = consumers
                readyWindow = windowSeconds
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(readyConsumers.count == 1)
        #expect(readyConsumers.first?.displayName == "Xcode")
        #expect(readyWindow >= 0.9)

        // 离开功耗页立即停止并清空回 .idle
        sampler.setPowerPageVisible(false)
        #expect(!monitor.isActive)
        #expect(monitor.state == .idle)

        // 再次进入功耗页，随后关闭主窗口 → 同样立即停止
        sampler.setPowerPageVisible(true)
        #expect(monitor.isActive)
        sampler.setReadingSurface(.mainWindow, visible: false)
        #expect(!monitor.isActive)
        #expect(monitor.state == .idle)
    }

    @Test func liveSystemSnapshotIncludesCurrentProcess() {
        let samples = ProcessEnergyMonitor.captureSystemSnapshot()
        let selfPID = getpid()
        #expect(!samples.isEmpty)
        #expect(samples.contains(where: { $0.pid == selfPID }))
        // 修复 proc_listallpids 返回 PID 数量误除 stride 的 Bug 后，应能采到当前用户的绝大多数进程（不会截断至 25%）
        #expect(samples.count >= 5)
    }

    @Test func systemFallbackParsesGroupsAndDiagnosesUnexplainedHighPower() {
        let psOutput = """
          480    88  14.2 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
          910     0  62.5 /System/Library/Frameworks/CoreServices.framework/Frameworks/Metadata.framework/Versions/A/Support/mds_stores
          911     0  48.0 /System/Library/Frameworks/CoreServices.framework/Frameworks/Metadata.framework/Versions/A/Support/mdworker_shared
         4084     0  28.4 /Library/SystemExtensions/UUID/com.loon.Loon.LoonTunnelExtension.systemextension/Contents/MacOS/com.loon.Loon.LoonTunnelExtension
         5001   501 180.0 /Applications/Xcode.app/Contents/MacOS/Xcode
         6002     0  12.0 /usr/bin/powermetrics
        """
        let parsed = ProcessEnergyCalculator.parseSystemProcessesFromPSOutput(psOutput, excludingUID: 501)
        // 排除当前用户 (501) 与 powermetrics
        #expect(parsed.count == 4)
        #expect(!parsed.contains(where: { $0.pid == 5001 || $0.pid == 6002 }))

        let ranked = ProcessEnergyCalculator.rankSystemFallbackConsumers(from: parsed, limit: 3)
        // Spotlight (62.5 + 48.0 = 110.5% -> heavy) 与 LoonTunnelExtension (28.4% -> elevated) 入榜，WindowServer (14.2%) 低于 25% 过滤
        #expect(ranked.count == 2)
        #expect(ranked[0].displayName == "Spotlight 索引")
        #expect(ranked[0].processCount == 2)
        #expect(ranked[0].isSystemProcess)
        #expect(ranked[0].severity == .heavy)
        #expect(abs(ranked[0].cpuPercent - 110.5) < 0.01)

        #expect(ranked[1].displayName == "LoonTunnelExtension")
        #expect(ranked[1].isSystemProcess)
        #expect(ranked[1].severity == .elevated)

        // 无高功耗场景不给出异常诊断
        let normalDiag = ProcessEnergyCalculator.unexplainedPowerDiagnosis(
            systemWattage: 4.5, systemPowerAvailable: true,
            cpuPower: 0.8, cpuPowerAvailable: true,
            gpuPower: 0.1, gpuPowerAvailable: true,
            componentSampleFresh: true
        )
        #expect(normalDiag == nil)

        // GPU 主导高功耗
        let gpuDiag = ProcessEnergyCalculator.unexplainedPowerDiagnosis(
            systemWattage: 16.0, systemPowerAvailable: true,
            cpuPower: 1.5, cpuPowerAvailable: true,
            gpuPower: 9.2, gpuPowerAvailable: true,
            componentSampleFresh: true
        )
        #expect(gpuDiag == .gpuDriven(gpuWatts: 9.2))

        // CPU 高但无常驻高耗电进程（如短命编译子进程）
        let cpuDiag = ProcessEnergyCalculator.unexplainedPowerDiagnosis(
            systemWattage: 18.3, systemPowerAvailable: true,
            cpuPower: 11.5, cpuPowerAvailable: true,
            gpuPower: 0.1, gpuPowerAvailable: true,
            componentSampleFresh: true
        )
        #expect(cpuDiag == .cpuTransientOrUnattributed(cpuWatts: 11.5))

        // 无分项但整机 >= 10W
        let sysDiag = ProcessEnergyCalculator.unexplainedPowerDiagnosis(
            systemWattage: 14.2, systemPowerAvailable: true,
            cpuPower: 0, cpuPowerAvailable: false,
            gpuPower: 0, gpuPowerAvailable: false,
            componentSampleFresh: false
        )
        #expect(sysDiag == .systemHardwareOrNonCPU(systemWatts: 14.2))
    }

    @Test func smcDecoderAndSystemLoadAccumulatorTrackerWorkAccurately() throws {
        // 4CC 编码与 80 字节包主机字节序读写
        let pstr = try #require(SMCPowerDecoder.fourCC("PSTR"))
        #expect(SMCPowerDecoder.fourCCString(pstr) == "PSTR")
        var buf = [UInt8](repeating: 0, count: SMCPowerDecoder.packetSize)
        SMCPowerDecoder.storeHostUInt32(pstr, into: &buf, at: SMCPowerDecoder.offsetKey)
        #expect(SMCPowerDecoder.loadHostUInt32(from: buf, at: SMCPowerDecoder.offsetKey) == pstr)

        // Apple Silicon flt (IEEE-754 little-endian float): 5.554 W
        let bits = Float(5.554).bitPattern
        let fltBytes: [UInt8] = [
            UInt8(bits & 0xff), UInt8((bits >> 8) & 0xff),
            UInt8((bits >> 16) & 0xff), UInt8((bits >> 24) & 0xff),
        ]
        let decodedFlt = try #require(SMCPowerDecoder.decodeValue(type: SMCPowerDecoder.typeFloat, bytes: fltBytes[...]))
        #expect(abs(decodedFlt - 5.554) < 0.001)

        // sp78 大端定点: 10.5 W = 2688 (0x0A80)
        let sp78Bytes: [UInt8] = [0x0A, 0x80]
        #expect(SMCPowerDecoder.decodeValue(type: SMCPowerDecoder.typeSP78, bytes: sp78Bytes[...]) == 10.5)

        // fpe2 大端定点: 12.25 W = 49 (0x0031)
        let fpe2Bytes: [UInt8] = [0x00, 0x31]
        #expect(SMCPowerDecoder.decodeValue(type: SMCPowerDecoder.typeFPE2, bytes: fpe2Bytes[...]) == 12.25)

        // 边界合法性过滤
        #expect(SMCPowerDecoder.normalizedSystemPower(0.01) == nil)
        #expect(SMCPowerDecoder.normalizedSystemPower(-2.0) == nil)
        #expect(SMCPowerDecoder.normalizedSystemPower(600.0) == nil)
        #expect(SMCPowerDecoder.normalizedSystemPower(4.2) == 4.2)
        #expect(SMCPowerDecoder.normalizedAdapterInputPower(0.0) == 0.0)

        // 硬件 1Hz 累加器差分测试（使用 M5 实测样本：60 秒增量 333,219 mW·s -> 5.55365 W）
        var tracker = SystemLoadAccumulatorTracker()
        let baseline = tracker.observe(accumulatedMilliwattSeconds: 813_841_826, count: 136_883, monotonic: 1000)
        #expect(baseline == nil)
        let rawAvg1 = tracker.observe(accumulatedMilliwattSeconds: 814_175_045, count: 136_943, monotonic: 1060)
        let avg1 = try #require(rawAvg1)
        #expect(abs(avg1 - 5.55365) < 0.001)
        // 批次未刷新时在新鲜期内保持硬件均瓦
        let rawHeld = tracker.observe(accumulatedMilliwattSeconds: 814_175_045, count: 136_943, monotonic: 1090)
        let held = try #require(rawHeld)
        #expect(abs(held - avg1) < 0.0001)
        // 超过 120s 过期后不再返回陈旧均瓦
        let expired = tracker.observe(accumulatedMilliwattSeconds: 814_175_045, count: 136_943, monotonic: 1200)
        #expect(expired == nil)
        // 跨长时间休眠（单调时钟跳变远大于 count 步长）拒绝伪造均瓦
        let sleepJump = tracker.observe(accumulatedMilliwattSeconds: 814_462_985, count: 137_003, monotonic: 5000)
        #expect(sleepJump == nil)
        // 计数器重置安全恢复
        let reset = tracker.observe(accumulatedMilliwattSeconds: 10_000, count: 10, monotonic: 5010)
        #expect(reset == nil)
        let rawRecovered = tracker.observe(accumulatedMilliwattSeconds: 250_000, count: 70, monotonic: 5070)
        let recovered = try #require(rawRecovered)
        #expect(abs(recovered - 4.0) < 0.001)
    }
}

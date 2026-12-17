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
    }
}

import Foundation
import Testing
@testable import BatteryArchive

@Suite @MainActor struct PowerSamplerPublicationTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(at date: Date, systemPower: Double = 13, batteryPower: Double = 12,
                         inputPower: Double = 25, temperature: Double = 30,
                         plugged: Bool = true, charging: Bool = true, level: Double = 72,
                         status: String? = nil) -> BatteryReader.BatteryReading {
        let info = BatteryInfo(
            designCapacity: 4000, maxCapacity: 3800, cycleCount: 10,
            voltage: 11500, instantAmperage: 1000, temperature: temperature,
            isCharging: charging, externalConnected: plugged, chargeStatus: status,
            systemPower: systemPower, batteryPower: batteryPower, batteryPowerAvailable: true,
            adapterInputPower: inputPower, adapterInputPowerAvailable: true,
            systemPowerAvailable: true, systemPowerIsEstimated: false,
            adapterWatts: 65, adapterProtocol: "USB-PD"
        )
        return .init(
            powerSource: .init(level: level, isCharging: charging, isPluggedIn: plugged,
                               chargeStatus: status, timeRemaining: 90),
            batteryInfo: info,
            provenance: .init(systemLoadSource: .telemetrySystemLoad,
                              systemLoadIsEstimated: false,
                              batteryPowerSource: .batteryPowerTelemetry,
                              temperatureSource: .smartBatteryTemperature),
            readAt: date
        )
    }

    @Test func plugConfirmationOnlyFollowsAnObservedConnectionAndRespectsRealState() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DataStore(directory: directory)
        let watcher = SleepWatcher()
        var next = reading(at: Date(), charging: false)
        let sampler = PowerSampler(dataStore: store, sleepWatcher: watcher, readBase: { next })
        sampler.start()
        defer { sampler.stop(); store.flushNow() }
        #expect(!sampler.isConfirmingCharge)
        func unplug() {
            next = reading(at: Date(), plugged: false, charging: false)
            sampler.sampleNow()
            #expect(!sampler.isConfirmingCharge)
            #expect(sampler.statePresentation.mode == .battery)
        }
        func connect() {
            next = reading(at: Date(), systemPower: 14.1, inputPower: 28.6, charging: false, level: 58)
            sampler.sampleNow()
            #expect(sampler.isConfirmingCharge)
            #expect(sampler.statePresentation.detail == L("正在确认充电状态"))
            #expect(!sampler.currentIsCharging)
            #expect(sampler.chargeEstimate == nil)
        }
        unplug()
        connect()
        next = reading(at: Date())
        sampler.sampleNow()
        #expect(!sampler.isConfirmingCharge)
        #expect(sampler.statePresentation.mode == .charging)
        next = reading(at: Date(), charging: false)
        sampler.sampleNow()
        #expect(!sampler.isConfirmingCharge)
        unplug()
        connect()
        unplug()
        next = reading(at: Date(), charging: false, level: 100)
        sampler.sampleNow()
        #expect(!sampler.isConfirmingCharge)
        unplug()
        connect()
        next = reading(at: Date(), charging: false, status: "HighTemperature")
        sampler.sampleNow()
        #expect(!sampler.isConfirmingCharge)
        #expect(sampler.statePresentation.detail == L("系统因温度保护暂停充电"))
        unplug()
        connect()
        watcher.onSleep?()
        #expect(!sampler.isConfirmingCharge)
    }

    @Test func plugConfirmationExpiresWithoutRestartingOnRepeatedReadings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DataStore(directory: directory)
        var plugged = false
        var reads = 0
        let sampler = PowerSampler(dataStore: store, readBase: {
            reads += 1
            return reading(at: Date(), plugged: plugged, charging: false)
        })
        sampler.start()
        defer { sampler.stop(); store.flushNow() }
        plugged = true
        sampler.sampleNow()
        #expect(sampler.isConfirmingCharge)
        let initial = reads
        try await Task.sleep(for: .milliseconds(3400))
        #expect(reads >= initial + 2)
        #expect(!sampler.isConfirmingCharge)
        sampler.sampleNow()
        #expect(!sampler.isConfirmingCharge)
        #expect(sampler.statePresentation.mode == .external)
    }

    @Test func failureInvalidatesPublishedReadingsWithoutInventingBatteryState() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SamplerPublication-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DataStore(directory: directory)
        let sampler = PowerSampler(dataStore: store)
        // Foreground surface enabled without start(): tests never launch timers or hardware services.
        sampler.setReadingSurface(.statusPopover, visible: true)
        sampler.publishBaseTelemetry(reading(at: t0))
        #expect(sampler.currentPowerAvailable)
        #expect(sampler.currentBatteryPowerAvailable)
        #expect(sampler.currentAdapterInputAvailable)
        #expect(sampler.currentTemperature == 30)
        #expect(sampler.temperatureMetric.value == 30)

        let failureAt = t0.addingTimeInterval(5)
        sampler.publishBaseTelemetry(nil, at: failureAt)
        #expect(!sampler.currentSourceKnown)
        #expect(!sampler.currentLevelKnown)
        #expect(!sampler.currentPowerAvailable)
        #expect(!sampler.currentBatteryPowerAvailable)
        #expect(!sampler.currentAdapterInputAvailable)
        #expect(sampler.currentTemperature == nil)
        #expect(sampler.currentLevel == 72)
        #expect(sampler.currentIsCharging)
        #expect(sampler.currentExternalConnected)
        #expect(sampler.lastUpdateTime == t0)
        #expect(sampler.currentVoltage == 0)
        #expect(sampler.currentAmperage == 0)
        for metric in [sampler.loadMetric, sampler.batteryPowerMetric,
                       sampler.inputPowerMetric, sampler.temperatureMetric] {
            #expect(metric.value == nil)
            #expect(metric.availability == .unavailable)
            #expect(metric.source == .unavailable)
            #expect(metric.readAt == failureAt)
            #expect(metric.changedAt == failureAt)
            #expect(metric.sourceSampleAt == nil)
        }
        sampler.publishBaseTelemetry(nil, at: failureAt.addingTimeInterval(5))
        #expect(sampler.loadMetric.changedAt == failureAt)
        #expect(sampler.loadMetric.readAt == failureAt.addingTimeInterval(5))
        #expect(store.allSnapshots().isEmpty)
    }

    @Test func successfulReadAfterFailureRestoresAvailabilityIncludingTrueZero() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SamplerRecovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = PowerSampler(dataStore: DataStore(directory: directory))
        sampler.publishBaseTelemetry(reading(at: t0))
        sampler.publishBaseTelemetry(nil, at: t0.addingTimeInterval(5))
        let recoveredAt = t0.addingTimeInterval(10)
        sampler.publishBaseTelemetry(reading(at: recoveredAt, batteryPower: 0, inputPower: 0))
        #expect(sampler.currentSourceKnown)
        #expect(sampler.currentPowerAvailable)
        #expect(sampler.loadMetric.value == 13)
        #expect(sampler.currentBatteryPowerAvailable)
        #expect(sampler.currentBatteryPower == 0)
        #expect(sampler.batteryPowerMetric.value == 0)
        #expect(sampler.currentAdapterInputAvailable)
        #expect(sampler.currentAdapterInputPower == 0)
        #expect(sampler.inputPowerMetric.value == 0)
        #expect(sampler.inputPowerMetric.changedAt == recoveredAt)
        #expect(sampler.currentTemperature == 30)
        #expect(sampler.temperatureMetric.value == 30)
        #expect(sampler.lastUpdateTime == recoveredAt)
    }

    @Test func invalidTelemetryCannotEnterTheMetricsOrEnergyChannels() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = PowerSampler(dataStore: DataStore(directory: directory))
        let invalid = reading(at: t0, systemPower: .infinity, batteryPower: -7, inputPower: .nan, temperature: 800)
        sampler.publishBaseTelemetry(invalid)
        #expect(!sampler.currentPowerAvailable && sampler.loadMetric.value == nil)
        #expect(!sampler.currentBatteryPowerAvailable && sampler.batteryPowerMetric.value == nil)
        #expect(!sampler.currentAdapterInputAvailable && sampler.inputPowerMetric.value == nil)
        #expect(sampler.currentTemperature == nil && sampler.temperatureMetric.value == nil)
        if case .unknown = invalid.batteryChannel {} else { Issue.record("无效功率不可参与电量积分") }
    }

    @Test func dailyPeakUsesRawTemperatureEvenWhenDisplayDoesNotChange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DataStore(directory: directory)
        let sampler = PowerSampler(dataStore: store)
        let now = Date()
        for temperature in [30.10, 30.14] {
            let sample = reading(at: now, temperature: temperature)
            sampler.publishBaseTelemetry(sample)
            sampler.recordHealthTelemetry(info: sample.batteryInfo, at: now)
        }
        store.flushNow()
        #expect(sampler.currentTemperature == 30.10)
        #expect(store.healthHistory().last?.peakTemperatureC == 30.14)
    }

    @Test func currentTemperatureUsesThresholdGatingAndClearsOnUnavailableOrFailure() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SamplerTemperature-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = PowerSampler(dataStore: DataStore(directory: directory))

        sampler.publishBaseTelemetry(reading(at: t0, temperature: 30.10))
        #expect(sampler.currentTemperature == 30.10)

        // Sub-0.05°C jitter is gated out
        sampler.publishBaseTelemetry(reading(at: t0.addingTimeInterval(5), temperature: 30.14))
        #expect(sampler.currentTemperature == 30.10)

        // Exact 0.05°C delta publishes (including binary64 rounding pair 30.10 -> 30.15)
        sampler.publishBaseTelemetry(reading(at: t0.addingTimeInterval(10), temperature: 30.15))
        #expect(sampler.currentTemperature == 30.15)

        // Unreadable sentinel (<= 0.25°C around 0) clears to nil
        sampler.publishBaseTelemetry(reading(at: t0.addingTimeInterval(15), temperature: 0.1))
        #expect(sampler.currentTemperature == nil)

        // Negative winter temperature publishes cleanly
        sampler.publishBaseTelemetry(reading(at: t0.addingTimeInterval(20), temperature: -5.0))
        #expect(sampler.currentTemperature == -5.0)

        // Failed base reading clears temperature to nil
        sampler.publishBaseTelemetry(nil, at: t0.addingTimeInterval(25))
        #expect(sampler.currentTemperature == nil)
    }

    @Test func backgroundReadAtOnlyTicksSkipRedundantWritesAndFlushOnForeground() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SamplerBackgroundGate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = PowerSampler(dataStore: DataStore(directory: directory))
        #expect(!sampler.isForegroundReadingActive)

        // Initial semantic publish in background updates metrics and lastUpdateTime
        sampler.publishBaseTelemetry(reading(at: t0))
        #expect(sampler.lastUpdateTime == t0)
        #expect(sampler.loadMetric.readAt == t0)
        #expect(sampler.batteryPowerMetric.readAt == t0)
        #expect(sampler.inputPowerMetric.readAt == t0)
        #expect(sampler.temperatureMetric.readAt == t0)

        // Identical reading in background (only readAt advances) skips redundant @Observable writes
        let t1 = t0.addingTimeInterval(15)
        sampler.publishBaseTelemetry(reading(at: t1))
        #expect(sampler.lastUpdateTime == t0)
        #expect(sampler.loadMetric.readAt == t0)
        #expect(sampler.batteryPowerMetric.readAt == t0)
        #expect(sampler.inputPowerMetric.readAt == t0)
        #expect(sampler.temperatureMetric.readAt == t0)

        // Semantic change in background publishes the changed metric immediately while leaving unchanged metrics untouched
        let t2 = t0.addingTimeInterval(30)
        sampler.publishBaseTelemetry(reading(at: t2, batteryPower: 18))
        #expect(sampler.batteryPowerMetric.value == 18)
        #expect(sampler.batteryPowerMetric.readAt == t2)
        #expect(sampler.lastUpdateTime == t2)
        #expect(sampler.loadMetric.readAt == t0)

        // Another readAt-only background tick defers timestamps until foreground opens
        let t3 = t0.addingTimeInterval(45)
        sampler.publishBaseTelemetry(reading(at: t3, batteryPower: 18))
        #expect(sampler.lastUpdateTime == t2)
        #expect(sampler.batteryPowerMetric.readAt == t2)

        // Entering foreground flushes deferred timestamps into lastUpdateTime and all 4 metrics
        sampler.setReadingSurface(.statusPopover, visible: true)
        #expect(sampler.isForegroundReadingActive)
        #expect(sampler.lastUpdateTime == t3)
        #expect(sampler.loadMetric.readAt == t3)
        #expect(sampler.batteryPowerMetric.readAt == t3)
        #expect(sampler.inputPowerMetric.readAt == t3)
        #expect(sampler.temperatureMetric.readAt == t3)

        // While foreground is active, readAt-only ticks update immediately
        let t4 = t0.addingTimeInterval(50)
        sampler.publishBaseTelemetry(reading(at: t4, batteryPower: 18))
        #expect(sampler.lastUpdateTime == t4)
        #expect(sampler.loadMetric.readAt == t4)
        #expect(sampler.batteryPowerMetric.readAt == t4)
    }

    @Test func liveWattDisplayUsesPointOneWattDeadbandAndPreservesTrueZero() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SamplerWattDeadband-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = PowerSampler(dataStore: DataStore(directory: directory))

        sampler.publishBaseTelemetry(reading(at: t0, systemPower: 13.1, batteryPower: 12.1, inputPower: 25.1))
        #expect(sampler.currentWattage == 13.1)
        #expect(sampler.currentBatteryPower == 12.1)
        #expect(sampler.currentAdapterInputPower == 25.1)

        // Sub-0.1W jitter (0.09W) is gated out from @Observable live display properties
        sampler.publishBaseTelemetry(
            reading(at: t0.addingTimeInterval(5), systemPower: 13.19, batteryPower: 12.19, inputPower: 25.19)
        )
        #expect(sampler.currentWattage == 13.1)
        #expect(sampler.currentBatteryPower == 12.1)
        #expect(sampler.currentAdapterInputPower == 25.1)

        // Exact 0.1W change (including IEEE 754 binary64 rounding pairs) publishes immediately
        sampler.publishBaseTelemetry(
            reading(at: t0.addingTimeInterval(10), systemPower: 13.2, batteryPower: 12.2, inputPower: 25.2)
        )
        #expect(sampler.currentWattage == 13.2)
        #expect(sampler.currentBatteryPower == 12.2)
        #expect(sampler.currentAdapterInputPower == 25.2)

        // Small change to exact true zero (e.g. 0.04W -> 0.0W) still publishes
        sampler.publishBaseTelemetry(
            reading(at: t0.addingTimeInterval(15), systemPower: 0.04, batteryPower: 0.04, inputPower: 0.04)
        )
        #expect(sampler.currentWattage == 0.04)
        #expect(sampler.currentBatteryPower == 0.04)
        #expect(sampler.currentAdapterInputPower == 0.04)
        sampler.publishBaseTelemetry(
            reading(at: t0.addingTimeInterval(20), systemPower: 0, batteryPower: 0, inputPower: 0)
        )
        #expect(sampler.currentWattage == 0)
        #expect(sampler.currentBatteryPower == 0)
        #expect(sampler.currentAdapterInputPower == 0)
    }

    @Test func onDemandComponentPowerGatingRequiresVisibleMainWindowAndPowerPage() throws {
        var demand = LiveReadingDemand()
        #expect(!demand.isVisible(.mainWindow))
        #expect(!demand.isVisible(.statusPopover))
        demand.set(.statusPopover, visible: true)
        #expect(demand.hasVisibleSurface)
        #expect(demand.isVisible(.statusPopover))
        #expect(!demand.isVisible(.mainWindow))
        demand.set(.mainWindow, visible: true)
        #expect(demand.isVisible(.mainWindow))
        demand.set(.mainWindow, visible: false)
        #expect(!demand.isVisible(.mainWindow))
        #expect(demand.isVisible(.statusPopover))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SamplerPowerPageGate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = PowerSampler(dataStore: DataStore(directory: directory))
        #expect(!sampler.isComponentPowerDemandActive)
        #expect(!sampler.isComponentPowerPollingActive)

        // Menu bar popover alone never activates component power demand
        sampler.setReadingSurface(.statusPopover, visible: true)
        #expect(sampler.isForegroundReadingActive)
        #expect(!sampler.isComponentPowerDemandActive)
        #expect(!sampler.isComponentPowerPollingActive)

        // Power page flag without visible main window stays inactive
        sampler.setPowerPageVisible(true)
        #expect(!sampler.isComponentPowerDemandActive)
        #expect(!sampler.isComponentPowerPollingActive)

        // Main window visible + Power page active enables demand
        sampler.setReadingSurface(.mainWindow, visible: true)
        #expect(sampler.isComponentPowerDemandActive)
        #expect(ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .enabled,
            isStarted: true,
            isPowerPageVisible: sampler.isComponentPowerDemandActive
        ))
        // Without start(), no timer or XPC is started
        #expect(!sampler.isComponentPowerPollingActive)

        // Closing or minimizing main window disables demand even while Power page stays selected and popover stays open
        sampler.setReadingSurface(.mainWindow, visible: false)
        #expect(!sampler.isComponentPowerDemandActive)
        #expect(!ComponentReadingGate.shouldApply(
            helperEnabled: true,
            lifecycleState: .enabled,
            isStarted: true,
            isPowerPageVisible: sampler.isComponentPowerDemandActive
        ))

        // Re-opening main window while still on Power page restores demand
        sampler.setReadingSurface(.mainWindow, visible: true)
        #expect(sampler.isComponentPowerDemandActive)

        // Navigating away from Power page disables demand while main window stays open
        sampler.setPowerPageVisible(false)
        #expect(!sampler.isComponentPowerDemandActive)
        #expect(sampler.isForegroundReadingActive)
        #expect(!sampler.isComponentPowerPollingActive)
    }

    @Test func surfaceRefreshDecisionDefersFreshReadingsDedupsHandoffAndSamplesStaleOrUnknownImmediately() {
        // Unknown power source always samples immediately regardless of sample age
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: false, lastSampleAge: nil) == .sampleImmediately)
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: false, lastSampleAge: 0.2) == .sampleImmediately)

        // Missing, negative, or non-finite age samples immediately
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: nil) == .sampleImmediately)
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: -0.5) == .sampleImmediately)
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: .nan) == .sampleImmediately)
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: .infinity) == .sampleImmediately)

        // Ultra-recent reading (< 1.5s, e.g. Popover -> MainWindow handoff) skips duplicate sample
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: 0.0) == .skipDuplicate)
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: 1.49) == .skipDuplicate)

        // Fresh reading (1.5s ..< 20s) defers async so frame 0 renders immediately
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: 1.5) == .deferAsync)
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: 10.0) == .deferAsync)
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: 19.99) == .deferAsync)

        // Stale reading (>= 20s) samples immediately
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: 20.0) == .sampleImmediately)
        #expect(PowerSampler.surfaceRefreshDecision(sourceKnown: true, lastSampleAge: 45.0) == .sampleImmediately)
    }

    @Test func transientPlugHandshakeMismatchPreservesKnownBatteryPercentWithoutFlashingDash() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SamplerHandshake-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = PowerSampler(dataStore: DataStore(directory: directory))

        sampler.publishBaseTelemetry(reading(at: t0))
        #expect(sampler.currentSourceKnown)
        #expect(sampler.currentLevelKnown)
        #expect(sampler.currentLevel == 72)

        // Simulate plug/unplug transition where IOPS reports charging=true while AppleSmartBattery still reports charging=false.
        let mismatchedInfo = BatteryInfo(
            designCapacity: 4000, maxCapacity: 3800, cycleCount: 10,
            voltage: 11500, instantAmperage: 0, temperature: 30,
            isCharging: false, externalConnected: true, chargeStatus: nil,
            systemPower: 11, batteryPower: 0, batteryPowerAvailable: true,
            adapterInputPower: 11, adapterInputPowerAvailable: true,
            systemPowerAvailable: true, systemPowerIsEstimated: false,
            adapterWatts: 65, adapterProtocol: "USB-PD"
        )
        let handshakeReading = BatteryReader.BatteryReading(
            powerSource: .init(level: 67, isCharging: true, isPluggedIn: true, chargeStatus: nil, timeRemaining: 90),
            batteryInfo: mismatchedInfo,
            provenance: .init(systemLoadSource: .smcSystemTotalPower, systemLoadIsEstimated: false),
            readAt: t0.addingTimeInterval(2)
        )
        #expect(handshakeReading.resolvedExternalConnected == nil)

        sampler.publishBaseTelemetry(handshakeReading)
        // Energy accounting stays strict (sourceKnown == false), while UI percentage stays valid and never flashes "—".
        #expect(!sampler.currentSourceKnown)
        #expect(sampler.currentLevelKnown)
        #expect(sampler.currentLevel == 67)
        let menuBarState = MenuBarRenderState(
            style: .percentageOnly,
            sourceKnown: sampler.currentLevelKnown,
            levelPercent: BatteryLevelPresentation.percent(sampler.currentLevel),
            powerAvailable: sampler.currentPowerAvailable,
            wattage: sampler.currentWattage,
            indicator: .none
        )
        #expect(menuBarState.percentageText == "67%")
    }

    @Test func componentPowerPublicationNeverTrapsLowGPUPowerAtZero() {
        // 0.0W -> 0.08W (rounds to 0.1W) MUST publish rather than getting trapped by a 0.1W deadband.
        #expect(PowerSampler.shouldPublishComponentPower(current: 0.0, incoming: 0.08))
        // 0.0W -> 0.03W (30mW idle GPU) flips tiny-active state so "< 0.1 W" renders instead of "0.0 W".
        #expect(PowerSampler.shouldPublishComponentPower(current: 0.0, incoming: 0.03))
        // 0.12W -> 0.03W crosses rounded tenths boundary and drops cleanly.
        #expect(PowerSampler.shouldPublishComponentPower(current: 0.12, incoming: 0.03))
        // 0.03W -> 0.0W clears cleanly.
        #expect(PowerSampler.shouldPublishComponentPower(current: 0.03, incoming: 0.0))
        // Tiny sub-display jitter within the same rounded tenth stays quiet.
        #expect(!PowerSampler.shouldPublishComponentPower(current: 1.21, incoming: 1.23))
        #expect(!PowerSampler.shouldPublishComponentPower(current: 0.02, incoming: 0.03))
    }

    @Test func runningTimersDoNotKeepAbandonedSamplerAlive() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DataStore(directory: directory)
        var sampler: PowerSampler? = PowerSampler(dataStore: store, readBase: { nil })
        let abandoned = { [weak sampler] in sampler }
        defer {
            abandoned()?.stop()
            store.flushNow()
        }
        sampler?.start()
        sampler = nil
        let deadline = ContinuousClock.now + .seconds(2)
        while abandoned() != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(abandoned() == nil)
    }

    @Test func startupReadsOnceAndSleepPersistsPendingMinuteWithoutSampling() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DataStore(directory: directory)
        let watcher = SleepWatcher()
        let boundary = WindowTelemetryAggregator.floorToWindow(Date())
        var reads = 0
        let sampler = PowerSampler(dataStore: store, sleepWatcher: watcher, readBase: {
            reads += 1
            return reading(at: boundary.addingTimeInterval(Double(reads - 7) * 10))
        })
        sampler.start()
        #expect(reads == 1)
        for _ in 0..<6 { sampler.sampleNow() }
        #expect(store.snapshotCount() == 1)
        watcher.onSleep?()
        sampler.sampleNow()
        #expect(reads == 7)
        watcher.onSleep?()
        let minutes = store.allSnapshots().filter { $0.aggregateWindowStart == boundary.addingTimeInterval(-60) }
        #expect(minutes.count == 1)
        #expect(minutes.first?.systemCoverage == 1)
        #expect(abs((minutes.first?.systemPowerAverage ?? 0) - 13) < 1e-8)
        watcher.onWake?()
        #expect(reads == 8)
        sampler.stop()
        store.flushNow()
        #expect(DataStore(directory: directory).allSnapshots().filter { $0.aggregateWindowStart == boundary.addingTimeInterval(-60) }.count == 1)
    }

    @Test func smallPositivePowerPublishesOnFirstReadAndAfterZero() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampler = PowerSampler(dataStore: DataStore(directory: directory))
        for watts in [0.08, 0, 0.09] {
            sampler.publishBaseTelemetry(reading(at: t0, systemPower: watts, batteryPower: watts, inputPower: watts))
            #expect(sampler.currentBatteryPower == watts)
            #expect(sampler.currentAdapterInputPower == watts)
            #expect(sampler.currentWattage == watts)
        }
    }
}

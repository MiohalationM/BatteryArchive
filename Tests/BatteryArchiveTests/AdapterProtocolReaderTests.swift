import AppKit
import Foundation
import SwiftUI
import Testing
@testable import BatteryArchive

@Suite("AdapterProtocolReader 充电接口、协议与档位解析")
struct AdapterProtocolReaderTests {
    @Test("USB-C 端口 + USB-PD 3.0（SOP=3）+ E-Marker + 5 档 PDO 精准解析并按电压升序排序")
    func parsesUSBCWithPD3AndSortedOptions() throws {
        let port = AdapterProtocolReader.PortPowerSnapshot(
            portTypeDescription: "USB-C",
            portNumber: 2,
            powerSourceName: "USB-PD",
            winningVoltageMV: 20_000,
            winningCurrentMA: 2_250,
            winningPowerMW: 45_000,
            winningClass: "IOPortFeaturePowerSourceOptionFixed",
            winningUUID: "win-20v",
            options: [
                .init(voltageMV: 12_000, maxCurrentMA: 3_000, maxPowerMW: 36_000, optionClass: "IOPortFeaturePowerSourceOptionFixed", uuid: "u12"),
                .init(voltageMV: 20_000, maxCurrentMA: 2_250, maxPowerMW: 45_000, optionClass: "IOPortFeaturePowerSourceOptionFixed", uuid: "win-20v"),
                .init(voltageMV: 5_000, maxCurrentMA: 3_000, maxPowerMW: 15_000, optionClass: "IOPortFeaturePowerSourceOptionFixed", uuid: "u5"),
                .init(voltageMV: 9_000, maxCurrentMA: 3_000, maxPowerMW: 27_000, optionClass: "IOPortFeaturePowerSourceOptionFixed", uuid: "u9"),
                .init(voltageMV: 15_000, maxCurrentMA: 3_000, maxPowerMW: 45_000, optionClass: "IOPortFeaturePowerSourceOptionFixed", uuid: "u15"),
            ],
            sopSpecRevision: 3,
            hasEMarkerCable: true
        )
        let battery = AdapterProtocolReader.SmartBatteryAdapterSnapshot(
            watts: 45,
            voltageMV: 20_000,
            currentMA: 2_250,
            description: "pd charger",
            fedPdSpecRevision: 2, // 0-based PD 3.0
            hasEprPDOs: false,
            hvcMenu: [],
            activeHvcIndex: nil
        )

        let details = try #require(AdapterProtocolReader.resolve(port: port, battery: battery))
        #expect(details.portKind == .usbC)
        #expect(details.portLabel == "USB-C（端口 2）")
        #expect(details.protocolName == "USB-PD 3.0")
        #expect(details.negotiatedLabel == "20V · 2.25A")
        #expect(details.negotiatedWattsLabel == "45W")
        #expect(details.negotiatedWithWattsLabel == "45W (20V/2.25A)")
        #expect(details.conciseInlineSummary == "USB-C · USB-PD 3.0 · 45W (20V/2.25A)")
        #expect(details.compactPopoverBadge == "USB-C · 45W")
        #expect(details.compactPopoverSubtitle == "USB-C · PD 3.0 · 45W")
        #expect(details.compactPopoverInlinePortPower == "USB-C 45W")
        #expect(details.hasEMarkerCable)
        #expect(!details.isEPR)
        #expect(details.supportedOptions.map(\.voltageMillivolts) == [5_000, 9_000, 12_000, 15_000, 20_000])
        #expect(details.supportedOptions.filter(\.isActive).map(\.voltageMillivolts) == [20_000])
    }

    @Test("MagSafe 3 + 140W 28V/5A 准确识别为 USB-PD 3.1 EPR，并区分 PPS 可编程电源")
    func parsesMagSafe3EPRAndPPS() throws {
        let magSafePort = AdapterProtocolReader.PortPowerSnapshot(
            portTypeDescription: "MagSafe 3",
            portNumber: 1,
            powerSourceName: "USB-PD",
            winningVoltageMV: 28_000,
            winningCurrentMA: 5_000,
            winningPowerMW: 140_000,
            winningClass: "IOPortFeaturePowerSourceOptionFixed",
            winningUUID: "win-28v",
            options: [
                .init(voltageMV: 9_000, maxCurrentMA: 3_000, maxPowerMW: 27_000, optionClass: "IOPortFeaturePowerSourceOptionFixed", uuid: "u9"),
                .init(voltageMV: 20_000, maxCurrentMA: 5_000, maxPowerMW: 100_000, optionClass: "IOPortFeaturePowerSourceOptionFixed", uuid: "u20"),
                .init(voltageMV: 28_000, maxCurrentMA: 5_000, maxPowerMW: 140_000, optionClass: "IOPortFeaturePowerSourceOptionFixed", uuid: "win-28v"),
            ],
            sopSpecRevision: 3,
            hasEMarkerCable: true
        )
        let eprDetails = try #require(AdapterProtocolReader.resolve(port: magSafePort, battery: nil))
        #expect(eprDetails.portKind == .magSafe3)
        #expect(eprDetails.portLabel == "MagSafe 3")
        #expect(eprDetails.protocolName == "USB-PD 3.1 EPR")
        #expect(eprDetails.isEPR)
        #expect(eprDetails.ratedWatts == 140)
        #expect(eprDetails.conciseInlineSummary == "MagSafe 3 · USB-PD 3.1 EPR · 140W (28V/5A)")
        #expect(eprDetails.compactPopoverBadge == "MagSafe 3 · 140W")
        #expect(eprDetails.compactPopoverSubtitle == "MagSafe 3 · PD 3.1 EPR · 140W")
        #expect(eprDetails.compactPopoverInlinePortPower == "MagSafe 3 140W")

        let ppsPort = AdapterProtocolReader.PortPowerSnapshot(
            portTypeDescription: "USB-C",
            portNumber: 1,
            powerSourceName: "USB-PD",
            winningVoltageMV: 11_000,
            winningCurrentMA: 3_000,
            winningPowerMW: 33_000,
            winningClass: "IOPortFeaturePowerSourceOptionProgrammable",
            winningUUID: "win-pps",
            options: [
                .init(voltageMV: 11_000, maxCurrentMA: 3_000, maxPowerMW: 33_000, optionClass: "IOPortFeaturePowerSourceOptionProgrammable", uuid: "win-pps"),
            ],
            sopSpecRevision: 3,
            hasEMarkerCable: false
        )
        let ppsDetails = try #require(AdapterProtocolReader.resolve(port: ppsPort, battery: nil))
        #expect(ppsDetails.isPPS)
        #expect(ppsDetails.protocolName == "USB-PD 3.0 PPS")
        #expect(ppsDetails.compactPopoverSubtitle == "USB-C · PD 3.0 PPS · 33W")

        let brickPort = AdapterProtocolReader.PortPowerSnapshot(
            portTypeDescription: "USB-C",
            portNumber: 1,
            powerSourceName: "BrickID",
            winningVoltageMV: 5_000,
            winningCurrentMA: 2_400,
            winningPowerMW: 12_000,
            winningClass: nil,
            winningUUID: nil,
            options: [],
            sopSpecRevision: nil,
            hasEMarkerCable: false
        )
        let brickDetails = try #require(AdapterProtocolReader.resolve(port: brickPort, battery: nil))
        #expect(brickDetails.protocolName == "Apple Brick ID")
        #expect(brickDetails.compactPopoverSubtitle == "USB-C · Brick ID · 12W")
    }

    @Test("非 PD 协议（Type-C / Brick ID）与无 IOPort 回退 AppleSmartBattery（修正 0-based FedPdSpecRevision）")
    func parsesNonPDAndSmartBatteryFallback() throws {
        let typeCPort = AdapterProtocolReader.PortPowerSnapshot(
            portTypeDescription: "USB-C",
            portNumber: 1,
            powerSourceName: "TypeC",
            winningVoltageMV: 5_000,
            winningCurrentMA: 3_000,
            winningPowerMW: 15_000,
            winningClass: "IOPortFeaturePowerSourceOptionFixed",
            winningUUID: nil,
            options: [
                .init(voltageMV: 5_000, maxCurrentMA: 3_000, maxPowerMW: 15_000, optionClass: nil, uuid: nil),
            ],
            sopSpecRevision: nil,
            hasEMarkerCable: false
        )
        let typeCDetails = try #require(AdapterProtocolReader.resolve(port: typeCPort, battery: nil))
        #expect(typeCDetails.protocolName == "Type-C")
        #expect(typeCDetails.negotiatedWithWattsLabel == "15W (5V/3A)")
        #expect(typeCDetails.compactPopoverSubtitle == "USB-C · 15W")

        // 无 IOPort 时回退 AppleSmartBattery：FedPdSpecRevision == 2 必须映射为 USB-PD 3.0（修正旧版差一代错误）
        let batteryOnly = AdapterProtocolReader.SmartBatteryAdapterSnapshot(
            watts: 67,
            voltageMV: 20_000,
            currentMA: 3_350,
            description: "pd charger",
            fedPdSpecRevision: 2,
            hasEprPDOs: false,
            hvcMenu: [
                .init(voltageMV: 5_000, maxCurrentMA: 3_000, maxPowerMW: 15_000, optionClass: nil, uuid: nil),
                .init(voltageMV: 20_000, maxCurrentMA: 3_350, maxPowerMW: 67_000, optionClass: nil, uuid: nil),
            ],
            activeHvcIndex: 1
        )
        let fallbackDetails = try #require(AdapterProtocolReader.resolve(port: nil, battery: batteryOnly))
        #expect(fallbackDetails.protocolName == "USB-PD 3.0")
        #expect(fallbackDetails.compactPopoverSubtitle == "PD 3.0 · 67W")
        #expect(fallbackDetails.negotiatedWithWattsLabel == "67W (20V/3.35A)")
        #expect(fallbackDetails.supportedOptions.count == 2)
        #expect(fallbackDetails.supportedOptions.last?.isActive == true)
    }

    @Test("本机实时读取不崩溃；接电时能返回完整一致的握手摘要")
    func liveReadSmokeCheck() {
        let live = AdapterProtocolReader.readCurrentHandshake(smartBatteryService: 0)
        if let live {
            #expect(!live.protocolName.isEmpty)
            if let mv = live.negotiatedVoltageMillivolts {
                #expect(mv >= 3_000 && mv <= 60_000)
            }
        }
    }

    @MainActor
    @Test("状态栏小窗接电握手精简版在 USB-C 45W 与 MagSafe 3 140W 场景均严格贴合 312pt 且零高度增高")
    func statusPopoverCompactHandshakeFits312ptWithZeroHeightGrowth() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PopoverHandshake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "AdapterProtocolPopoverTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sampler = PowerSampler(dataStore: DataStore(directory: tmpDir))
        sampler.setReadingSurface(.statusPopover, visible: true)
        let sleepControl = SleepControlController(
            preferences: SleepControlPreferences(defaults: defaults),
            helperLifecycle: sampler.helperLifecycle,
            telemetryProvider: {
                .init(sourceKnown: true, batteryPercent: 64, externalConnected: true, isCharging: true, thermal: .nominal)
            }
        )
        let now = Date()
        let todayStart = Calendar.current.startOfDay(for: now)
        var bucket = UsageBucket(
            measurementEpoch: UUID(),
            runID: UUID(),
            timeZoneID: TimeZone.current.identifier,
            start: todayStart.addingTimeInterval(3600),
            end: todayStart.addingTimeInterval(3900)
        )
        bucket.screenOnSeconds = 300
        var summary = UsageDailySummary(bucket: bucket)
        summary.include(bucket)
        summary.screenOnSeconds = 14_520 // 4h 2m
        let stored = [summary]
        let reports = UsageReportModel(synchronousSummaries: { stored })
        reports.refreshTodayTotalOnly(live: [], now: now)
        #expect(reports.displayTodayBatterySeconds == 14_520)

        #expect(UsageTimeFormat.durationSegments(0).map { "\($0.value)|\($0.unit)" } == ["0|m"])
        #expect(UsageTimeFormat.durationSegments(30).map { "\($0.value)|\($0.unit)" } == ["<1|m"])
        #expect(UsageTimeFormat.durationSegments(14_520).map { "\($0.value)|\($0.unit)" } == ["4|h", "2|m"])

        func makeReading(
            watts: Double,
            inputPower: Double,
            isCharging: Bool = true,
            level: Double = 74,
            details: AdapterHandshakeDetails?
        ) -> BatteryReader.BatteryReading {
            let info = BatteryInfo(
                designCapacity: 5000, maxCapacity: 4900, cycleCount: 18,
                voltage: 12200, instantAmperage: isCharging ? 2900 : 0, temperature: 30.9,
                isCharging: isCharging, externalConnected: true, chargeStatus: nil,
                systemPower: 5.2, batteryPower: isCharging ? max(0, inputPower - 5.2) : 0, batteryPowerAvailable: true,
                adapterInputPower: inputPower, adapterInputPowerAvailable: true,
                systemPowerAvailable: true, systemPowerIsEstimated: false,
                adapterWatts: watts, adapterProtocol: details?.protocolName ?? "USB-PD",
                adapterDetails: details
            )
            return .init(
                powerSource: .init(level: level, isCharging: isCharging, isPluggedIn: true, chargeStatus: nil, timeRemaining: isCharging ? 18 : -1),
                batteryInfo: info,
                provenance: .init(
                    systemLoadSource: .telemetrySystemLoad,
                    systemLoadIsEstimated: false,
                    batteryPowerSource: .batteryPowerTelemetry,
                    temperatureSource: .smartBatteryTemperature
                ),
                readAt: now
            )
        }

        func measureAndOptionallyRender(name: String) throws -> CGSize {
            let view = StatusPopover(
                sampler: sampler,
                sleepControl: sleepControl,
                requestOpenMainWindow: { _ in }
            )
            .environment(reports)
            let host = NSHostingController(rootView: view)
            host.sizingOptions = .preferredContentSize
            let size = host.view.fittingSize

            if ProcessInfo.processInfo.environment["BA_RENDER_PRODUCT_QA"] == "1" {
                let output = URL(fileURLWithPath: #filePath)
                    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent(".build/qa-glass-brand")
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                let appearance = try #require(NSAppearance(named: .aqua))
                let card = view
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, ColorScheme.light)
                var cgImage: CGImage?
                appearance.performAsCurrentDrawingAppearance {
                    let renderer = ImageRenderer(content: card)
                    renderer.scale = 2
                    cgImage = renderer.cgImage
                }
                if let cgImage,
                   let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
                {
                    try data.write(to: output.appendingPathComponent("\(name).png"))
                }
            }
            return size
        }

        // 基线：充电但无 adapterDetails
        let baseReading = makeReading(watts: 45, inputPower: 42.4, details: nil)
        sampler.publishBaseTelemetry(baseReading)
        sampler.publishMetadataIfNeeded(baseReading.batteryInfo)
        let baseSize = try measureAndOptionallyRender(name: "popover-handshake-base")
        #expect(baseSize.width == 312)

        // 场景 A：USB-C 45W PD 3.0
        let usbcDetails = AdapterHandshakeDetails(
            portKind: .usbC,
            portNumber: 2,
            protocolName: "USB-PD 3.0",
            negotiatedVoltageMillivolts: 20_000,
            negotiatedCurrentMilliamps: 2_250,
            ratedWatts: 45,
            isEPR: false,
            isPPS: false,
            hasEMarkerCable: true,
            supportedOptions: []
        )
        let usbcReading = makeReading(watts: 45, inputPower: 42.4, details: usbcDetails)
        sampler.publishBaseTelemetry(usbcReading)
        sampler.publishMetadataIfNeeded(usbcReading.batteryInfo)
        let usbcSize = try measureAndOptionallyRender(name: "popover-handshake-usbc")
        #expect(usbcSize.width == 312)
        #expect(abs(usbcSize.height - baseSize.height) < 0.5)

        // 场景 B：极限长文 MagSafe 3 · 140W EPR + 140.0 W 实测输入
        let magSafeDetails = AdapterHandshakeDetails(
            portKind: .magSafe3,
            portNumber: 1,
            protocolName: "USB-PD 3.1 EPR",
            negotiatedVoltageMillivolts: 28_000,
            negotiatedCurrentMilliamps: 5_000,
            ratedWatts: 140,
            isEPR: true,
            isPPS: false,
            hasEMarkerCable: true,
            supportedOptions: []
        )
        let magSafeReading = makeReading(watts: 140, inputPower: 140.0, details: magSafeDetails)
        sampler.publishBaseTelemetry(magSafeReading)
        sampler.publishMetadataIfNeeded(magSafeReading.batteryInfo)
        let magSafeSize = try measureAndOptionallyRender(name: "popover-handshake-magsafe")
        #expect(magSafeSize.width == 312)
        #expect(abs(magSafeSize.height - baseSize.height) < 0.5)

        // 场景 C：外接电源直供（未充电，满上限停充）在进度条下方展示精简接口与功率，与同状态无握手基线保持零增高
        let externalBaseReading = makeReading(watts: 45, inputPower: 5.2, isCharging: false, level: 90, details: nil)
        sampler.publishBaseTelemetry(externalBaseReading)
        sampler.publishMetadataIfNeeded(externalBaseReading.batteryInfo)
        let externalBaseSize = try measureAndOptionallyRender(name: "popover-handshake-external-base")
        #expect(externalBaseSize.width == 312)

        let externalReading = makeReading(watts: 45, inputPower: 5.2, isCharging: false, level: 90, details: usbcDetails)
        sampler.publishBaseTelemetry(externalReading)
        sampler.publishMetadataIfNeeded(externalReading.batteryInfo)
        let externalSize = try measureAndOptionallyRender(name: "popover-handshake-external")
        #expect(externalSize.width == 312)
        #expect(abs(externalSize.height - externalBaseSize.height) < 0.5)
    }

    @Test func winningIDOverridesAmbiguousVoltageAndCurrent() {
        let options: [AdapterProtocolReader.RawPowerOption] = [
            .init(voltageMV: 9000, maxCurrentMA: 3000, maxPowerMW: 27000, optionClass: nil, uuid: nil),
            .init(voltageMV: 9000, maxCurrentMA: 3000, maxPowerMW: 27000, optionClass: "PPS", uuid: "win")
        ]
        let result = AdapterProtocolReader.normalizeOptions(
            options, winningUUID: "win", winningVoltageMV: 9000, winningCurrentMA: 3000, activeHvcIndex: nil
        )
        #expect(result.filter(\.isActive).map(\.isPPS) == [true])
    }

    @Test func nearestCurrentWinsAndInvalidVoltageIsIgnored() {
        let options: [AdapterProtocolReader.RawPowerOption] = [
            .init(voltageMV: 20000, maxCurrentMA: 2250, maxPowerMW: 0, optionClass: nil, uuid: nil),
            .init(voltageMV: 20000, maxCurrentMA: 5000, maxPowerMW: 0, optionClass: nil, uuid: nil),
            .init(voltageMV: Int.max, maxCurrentMA: 5000, maxPowerMW: 10000, optionClass: nil, uuid: nil)
        ]
        let result = AdapterProtocolReader.normalizeOptions(
            options, winningUUID: nil, winningVoltageMV: 20000, winningCurrentMA: 2249, activeHvcIndex: nil
        )
        #expect(result.count == 2)
        #expect(result.filter(\.isActive).map(\.maxPowerMilliwatts) == [45000])
    }
}

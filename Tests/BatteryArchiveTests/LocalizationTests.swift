import AppKit
import Foundation
import SwiftUI
import Testing
@testable import BatteryArchive

@Suite("Localization 中英双语本地化与英文排版回归", .serialized)
struct LocalizationTests {
    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
        }
    }

    private static func formatSpecifiers(in template: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"%(\d+\$)?([0-9.]*[@dDuUxXfFeEgG%])"#) else {
            return []
        }
        let ns = template as NSString
        return regex.matches(in: template, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let token = ns.substring(with: match.range(at: 2))
            return token == "%" ? nil : token
        }
    }

    @Test("en.lproj/Localizable.strings 覆盖源码中全部 L/Lf 词条，且无中文残留或占位符错配")
    func englishCatalogCoversAllSourceKeysWithoutLeaks() throws {
        let table = L10n.loadedEnglishTable
        #expect(table.count >= 700)

        let sourcesRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/BatteryArchive")

        let regex = try NSRegularExpression(pattern: #"\bLf?\(\s*"((?:[^"\\]|\\.)*)""#, options: [.dotMatchesLineSeparators])
        let enumerator = try #require(FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil))

        var extractedKeys: Set<String> = [
            "日", "月", "累计",
            "1小时", "6小时", "24小时",
            "按时长", "到时间",
            "健康度", "满充容量", "循环次数",
            "30天", "90天", "1年", "全部",
            "未知", "未连接", "正常",
        ]

        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: match.range(at: 1))
                let unescaped = raw
                    .replacingOccurrences(of: #"\""#, with: "\"")
                    .replacingOccurrences(of: #"\\"#, with: "\\")
                    .replacingOccurrences(of: #"\n"#, with: "\n")
                extractedKeys.insert(unescaped)
            }
        }

        var missing: [String] = []
        var leaked: [String] = []
        var mismatched: [String] = []

        for key in extractedKeys.sorted() {
            guard let translated = table[key], !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                missing.append(key)
                continue
            }
            if Self.containsCJK(translated) {
                leaked.append("\(key) -> \(translated)")
            }
            if Self.formatSpecifiers(in: key) != Self.formatSpecifiers(in: translated) {
                mismatched.append("\(key) -> \(translated)")
            }
        }

        #expect(missing.isEmpty, "Missing English keys: \(missing.prefix(10))")
        #expect(leaked.isEmpty, "CJK leaked into English translations: \(leaked.prefix(10))")
        #expect(mismatched.isEmpty, "Format specifier mismatch: \(mismatched.prefix(10))")
    }

    @Test("英文模式下核心模型、热状态、握手协议、休眠控制与日期格式化均输出纯英文无中文泄漏")
    func coreModelsAndFormattersProducePureEnglish() {
        L10n.withLanguage(.en) {
            #expect(L10n.isEnglish)
            #expect(L10n.localeIdentifier == "en_US")

            let charging = PowerStatePresentation.resolve(
                external: true, charging: true, level: 74, target: 90, behavior: nil
            )
            let battery = PowerStatePresentation.resolve(
                external: false, charging: false, level: 55, target: nil, behavior: nil
            )
            let paused = PowerStatePresentation.resolve(
                external: true, charging: false, level: 90, target: 90, behavior: nil
            )
            for item in [charging, battery, paused] {
                #expect(!Self.containsCJK(item.title), "CJK in title: \(item.title)")
                #expect(!Self.containsCJK(item.detail), "CJK in detail: \(item.detail)")
            }

            for thermal in SystemThermalLevel.allCases {
                for text in [thermal.label, thermal.throttlingBadge, thermal.compactPopoverBadge, thermal.detail] {
                    #expect(!Self.containsCJK(text), "CJK in thermal: \(text)")
                }
            }

            for mode in SleepControlMode.allCases {
                for text in [mode.title, mode.shortLabel, mode.detail] {
                    #expect(!Self.containsCJK(text), "CJK in mode: \(text)")
                }
            }
            for duration in WakeDuration.allCases {
                #expect(!Self.containsCJK(duration.label))
                #expect(!Self.containsCJK(duration.shortLabel))
            }
            for scope in SleepControlPowerScope.allCases {
                #expect(!Self.containsCJK(scope.title))
                #expect(!Self.containsCJK(scope.shortLabel))
                #expect(!Self.containsCJK(scope.detail))
            }
            for style in MenuBarDisplayStyle.allCases {
                #expect(!Self.containsCJK(style.title))
                #expect(!Self.containsCJK(style.subtitle))
            }

            let details = AdapterHandshakeDetails(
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
            #expect(details.portLabel == "USB-C (Port 2)")
            #expect(details.compactPopoverSubtitle == "USB-C · PD 3.0 · 45W")

            let sampleDate = Date(timeIntervalSince1970: 1_800_000_000)
            let formattedDay = ProductDateFormatting.localizedDayWithWeekday(from: sampleDate, timeZone: TimeZone(identifier: "GMT")!)
            let formattedMonth = ProductDateFormatting.localizedYearMonth(from: sampleDate, timeZone: TimeZone(identifier: "GMT")!)
            #expect(!Self.containsCJK(formattedDay))
            #expect(!Self.containsCJK(formattedMonth))
            #expect(!Self.containsCJK(AppBrand.tagline))
            #expect(!Self.containsCJK(AppBrand.summary))
        }
        // 退出作用域后自动恢复测试默认中文环境，确保不影响后续单测
        #expect(!L10n.isEnglish)
    }

    @MainActor
    @Test("AppLanguagePreferences 持久化与 revision 响应正常")
    func languagePreferencesPersistAndBumpRevision() throws {
        let suite = "LocalizationPrefsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let previous = L10n.selection
        defer { L10n.setSelection(previous) }

        let prefs = AppLanguagePreferences(defaults: defaults)
        #expect(prefs.selection == .system)
        let r0 = prefs.revision

        prefs.selection = .en
        #expect(prefs.revision == r0 + 1)
        #expect(defaults.string(forKey: L10n.storageKey) == "en")

        prefs.selection = .zhHans
        #expect(prefs.revision == r0 + 2)
        #expect(defaults.string(forKey: L10n.storageKey) == "zh-Hans")
    }

    @MainActor
    @Test("英文模式下状态栏小窗在充电、MagSafe 140W、接电直供与展开休眠控制下严格保持 312pt 宽度")
    func englishStatusPopoverFits312ptAcrossStates() throws {
        try L10n.withMainActorLanguage(.en) {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("EnglishPopover-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let suiteName = "EnglishPopoverTests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let sampler = PowerSampler(dataStore: DataStore(directory: tmpDir))
            sampler.setReadingSurface(.statusPopover, visible: true)
            let sleepControl = SleepControlController(
                preferences: SleepControlPreferences(defaults: defaults),
                helperLifecycle: sampler.helperLifecycle,
                telemetryProvider: {
                    .init(sourceKnown: true, batteryPercent: 74, externalConnected: true, isCharging: true, thermal: .nominal)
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

            func makeReading(
                watts: Double,
                inputPower: Double,
                isCharging: Bool,
                level: Double,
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

            @MainActor func verifyAndOptionallyRender(name: String, uiState: PopoverUIState? = nil) throws -> CGSize {
                let view = StatusPopover(
                    sampler: sampler,
                    sleepControl: sleepControl,
                    uiState: uiState,
                    requestOpenMainWindow: { _ in }
                )
                .environment(reports)
                let host = NSHostingController(rootView: view)
                host.sizingOptions = .preferredContentSize
                let size = host.view.fittingSize
                #expect(size.width == 312)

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

            let usbcDetails = AdapterHandshakeDetails(
                portKind: .usbC, portNumber: 2, protocolName: "USB-PD 3.0",
                negotiatedVoltageMillivolts: 20_000, negotiatedCurrentMilliamps: 2_250,
                ratedWatts: 45, isEPR: false, isPPS: false, hasEMarkerCable: true, supportedOptions: []
            )
            let usbcReading = makeReading(watts: 45, inputPower: 42.4, isCharging: true, level: 74, details: usbcDetails)
            sampler.publishBaseTelemetry(usbcReading)
            sampler.publishMetadataIfNeeded(usbcReading.batteryInfo)
            _ = try verifyAndOptionallyRender(name: "popover-en-usbc")

            let expandedState = PopoverUIState()
            expandedState.expanded = true
            _ = try verifyAndOptionallyRender(name: "popover-en-sleep-expanded", uiState: expandedState)

            let magSafeDetails = AdapterHandshakeDetails(
                portKind: .magSafe3, portNumber: 1, protocolName: "USB-PD 3.1 EPR",
                negotiatedVoltageMillivolts: 28_000, negotiatedCurrentMilliamps: 5_000,
                ratedWatts: 140, isEPR: true, isPPS: false, hasEMarkerCable: true, supportedOptions: []
            )
            let magSafeReading = makeReading(watts: 140, inputPower: 140.0, isCharging: true, level: 74, details: magSafeDetails)
            sampler.publishBaseTelemetry(magSafeReading)
            sampler.publishMetadataIfNeeded(magSafeReading.batteryInfo)
            _ = try verifyAndOptionallyRender(name: "popover-en-magsafe")

            let externalReading = makeReading(watts: 45, inputPower: 5.2, isCharging: false, level: 90, details: usbcDetails)
            sampler.publishBaseTelemetry(externalReading)
            sampler.publishMetadataIfNeeded(externalReading.batteryInfo)
            _ = try verifyAndOptionallyRender(name: "popover-en-external")
        }
    }
}

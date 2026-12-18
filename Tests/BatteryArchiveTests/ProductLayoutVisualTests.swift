import AppKit
import Charts
import Foundation
import SwiftUI
import TelemetryCore
import Testing

@testable import BatteryArchive

@Suite(.serialized) struct ProductLayoutVisualTests {
  @Test func subsecondUsageIsNotPresentedAsZero() {
    #expect(UsageTimeFormat.duration(0) == "0m")
    #expect(UsageTimeFormat.duration(0.2) == "<1m")
    #expect(UsageTimeFormat.duration(59.9) == "<1m")
    #expect(UsageTimeFormat.duration(60) == "1m")
  }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BA_RENDER_PRODUCT_QA"] == "1"))
    @MainActor func powerStatesFitCompactAndDesktopSurfaces() throws {
      let output = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/qa-ui-refresh")
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
      let states: [(Bool?, Bool, Double, Int?)] = [
        (true, false, 80, 80), (true, true, 79, 80),
        (false, false, 42, nil), (nil, false, 0, nil), (true, false, 100, 100),
      ]
      for width in [340.0, 604.0] {
        for scheme in [ColorScheme.light, .dark] {
          let content = VStack(spacing: 16) {
            ForEach(states.indices, id: \.self) { index in
              let state = states[index]
              let presentation = PowerStatePresentation.resolve(
                external: state.0, charging: state.1,
                level: state.2, target: state.3, behavior: nil)
              VStack(alignment: .leading, spacing: 10) {
                PowerStatusHeading(
                  presentation: presentation,
                  level: state.0 == nil ? nil : state.2,
                  compact: width == 340
                )
                BatteryChargeGauge(
                  level: state.0 == nil ? nil : state.2,
                  mode: presentation.mode,
                  targetPercent: state.3,
                  height: width == 340 ? 7 : 9
                )
              }
              .productCard(accent: presentation.tint, tier: .hero)
            }
          }
          .padding(16).frame(width: width)
          .background { AppBackdrop() }
          .environment(\.colorScheme, scheme)
          let appearance = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
          var image: CGImage?
          appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            image = renderer.cgImage
          }
          let rendered = try #require(image)
          #expect(rendered.width == Int(width * 2))
          let data = try #require(
            NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]))
          try data.write(
            to: output.appendingPathComponent(
              "states-\(Int(width))-\(scheme == .dark ? "dark" : "light").png"))
        }
      }
    }

    /// Render shared branded surfaces offscreen by default (no foreground window flashing);
    /// set BA_RENDER_NATIVE_WINDOW=1 alongside BA_RENDER_PRODUCT_QA=1 to capture real NSWindow frames.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BA_RENDER_PRODUCT_QA"] == "1"))
    @MainActor func brandedSurfacesInNativeWindow() async throws {
      let useNativeWindow = ProcessInfo.processInfo.environment["BA_RENDER_NATIVE_WINDOW"] == "1"
      let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      let output = root.appendingPathComponent(".build/qa-glass-brand")
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
      let app = NSApplication.shared
      let previousIcon = app.applicationIconImage
      let previousPolicy = app.activationPolicy()
      if useNativeWindow {
        app.setActivationPolicy(.regular)
      }
      app.applicationIconImage = NSImage(contentsOf: root.appendingPathComponent("Sources/BatteryArchive/Resources/AppIcon.png"))
      defer {
        app.applicationIconImage = previousIcon
        if useNativeWindow {
          app.setActivationPolicy(previousPolicy)
        }
      }

      let scenarios: [(String, BrandPreviewMode, Double, Double, ColorScheme)] = [
        ("overview-light", .overview, 940.0, 712.0, .light),
        ("overview-dark", .overview, 940.0, 712.0, .dark),
        ("overview-compact", .overview, 840.0, 580.0, .light),
        ("history-compact", .history, 840.0, 580.0, .light),
        ("power-light", .power, 940.0, 760.0, .light),
        ("health-light", .health, 940.0, 704.0, .light),
        ("settings-light", .settings, 940.0, 660.0, .light),
      ]

      @MainActor func renderOffscreen(
        name: String, mode: BrandPreviewMode, width: Double, height: Double, scheme: ColorScheme
      ) throws {
        let appearance = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        let renderContent = BrandOverviewFixture(mode: mode, scrollable: false)
          .environment(\.colorScheme, scheme)
          .frame(width: width, height: height, alignment: .topLeading)
          .clipped()
        var cgImage: CGImage?
        appearance.performAsCurrentDrawingAppearance {
          let renderer = ImageRenderer(content: renderContent)
          renderer.scale = 2
          cgImage = renderer.cgImage
        }
        let rendered = try #require(cgImage)
        let data = try #require(
          NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]))
        try data.write(to: output.appendingPathComponent("\(name).png"))
      }

      for (name, mode, width, height, scheme) in scenarios {
        if useNativeWindow {
          let content = BrandOverviewFixture(mode: mode)
            .environment(\.colorScheme, scheme)
            .frame(width: width, height: height)
          let hosting = NSHostingView(rootView: content)
          let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
          window.isReleasedWhenClosed = false
          window.title = "BatteryArchive · 视觉预览（示例数据）"
          window.titleVisibility = .hidden
          window.titlebarAppearsTransparent = true
          window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
          window.contentView = hosting
          window.center()
          window.makeKeyAndOrderFront(nil)
          app.activate(ignoringOtherApps: true)
          defer { window.close() }
          try await Task.sleep(for: .milliseconds(500))
          hosting.layoutSubtreeIfNeeded()
          #expect(window.titleVisibility == .hidden)
          #expect(window.titlebarAppearsTransparent)
          #expect(window.styleMask.contains(.fullSizeContentView))
          #expect(abs(hosting.frame.height - window.frame.height) < 1)
          for buttonType in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = try #require(window.standardWindowButton(buttonType))
            #expect(!button.isHidden)
          }
          let capture = Process()
          capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
          capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)",
                               output.appendingPathComponent("\(name).png").path]
          try capture.run()
          capture.waitUntilExit()
          if capture.terminationStatus != 0 {
            // 命令行会话无屏幕录制 TCC 权限时，回退至同外观高分 ImageRenderer 导出视觉预览
            try renderOffscreen(name: name, mode: mode, width: width, height: height, scheme: scheme)
          }
        } else {
          try renderOffscreen(name: name, mode: mode, width: width, height: height, scheme: scheme)
        }
        let image = try #require(NSImage(contentsOf: output.appendingPathComponent("\(name).png")))
        #expect(image.size.width >= width)
      }

      // Render 340pt Popover (light/dark) & About panel previews via ImageRenderer
      for scheme in [ColorScheme.light, .dark] {
        let appearance = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        let popoverPreview = PopoverPreviewFixture()
          .environment(\.colorScheme, scheme)
        var popImage: CGImage?
        appearance.performAsCurrentDrawingAppearance {
          let renderer = ImageRenderer(content: popoverPreview)
          renderer.scale = 2
          popImage = renderer.cgImage
        }
        let renderedPop = try #require(popImage)
        let popData = try #require(
          NSBitmapImageRep(cgImage: renderedPop).representation(using: .png, properties: [:]))
        try popData.write(
          to: output.appendingPathComponent("popover-\(scheme == .dark ? "dark" : "light").png"))
      }

      let lightAppearance = try #require(NSAppearance(named: .aqua))
      var chargingPopImage: CGImage?
      lightAppearance.performAsCurrentDrawingAppearance {
        let renderer = ImageRenderer(
          content: PopoverPreviewFixture(charging: true).environment(\.colorScheme, .light)
        )
        renderer.scale = 2
        chargingPopImage = renderer.cgImage
      }
      let renderedChargingPop = try #require(chargingPopImage)
      let chargingPopData = try #require(
        NSBitmapImageRep(cgImage: renderedChargingPop).representation(using: .png, properties: [:]))
      try chargingPopData.write(to: output.appendingPathComponent("popover-charging-light.png"))

      var aboutImage: CGImage?
      lightAppearance.performAsCurrentDrawingAppearance {
        let renderer = ImageRenderer(content: AboutPanelView().environment(\.colorScheme, .light))
        renderer.scale = 2
        aboutImage = renderer.cgImage
      }
      if let aboutImage,
         let aboutData = NSBitmapImageRep(cgImage: aboutImage).representation(using: .png, properties: [:]) {
        try aboutData.write(to: output.appendingPathComponent("about-light.png"))
      }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BA_RENDER_PRODUCT_QA"] == "1"))
    @MainActor func sleepControlOptionBPopoverVisualQA() async throws {
      final class QAAssertions: WakeAssertionManaging, @unchecked Sendable {
        private let lock = NSLock()
        private var nextID: UInt32 = 1
        func create(kind: WakeAssertionKind, name: String, timeoutSeconds: Int) -> UInt32? {
          lock.withLock { nextID += 1; return nextID }
        }
        func release(_ id: UInt32) {}
      }
      final class QAActivity: ProcessActivityManaging, @unchecked Sendable {
        func beginActivity(reason: String) -> NSObjectProtocol { NSObject() }
        func endActivity(_ token: NSObjectProtocol) {}
      }
      final class QADisplaySleep: DisplaySleepTriggering, @unchecked Sendable {
        func requestDisplaySleep() async -> Bool { true }
      }
      @MainActor final class QALidMonitor: LidDisplayEventMonitoring {
        var snapshot = ClosedLidDisplaySnapshot(
          lidClosed: false, internalAvailable: true, externalAvailable: false, onlineDisplayCount: 1, displaysAsleep: false
        )
        func readSnapshot() -> ClosedLidDisplaySnapshot { snapshot }
        func start(onChange: @escaping @MainActor (ClosedLidDisplaySnapshot) -> Void) {}
        func stop() {}
      }
      final class QALeaseSession: SleepOverrideClientSession, @unchecked Sendable {
        var onDisconnect: (@Sendable () -> Void)?
        func request(_ action: SleepOverrideAction, token: UUID, seconds: Int, policy: SleepOverridePolicy) async throws -> SleepOverrideReply {
          switch action {
          case .start, .renew, .updatePolicy:
            return SleepOverrideReply(status: .active, activeSessionID: token, sleepDisabled: true, needsRecovery: true)
          case .stop, .status:
            return SleepOverrideReply(status: .stopped, activeSessionID: nil, sleepDisabled: false, needsRecovery: false)
          }
        }
        func invalidate() {}
      }
      final class QATransport: SleepOverrideTransport, @unchecked Sendable {
        func makeLeaseSession() -> any SleepOverrideClientSession { QALeaseSession() }
        func readSleepOverrideStatus(token: UUID) async throws -> SleepOverrideReply {
          SleepOverrideReply(status: .stopped, sleepDisabled: false, needsRecovery: false)
        }
      }
      final class QAHelperOps: HelperLifecycleOps, @unchecked Sendable {
        func installOrUpdate() async -> Bool { true }
        func installForClosedLid() async -> Bool { true }
        func uninstall() async -> Bool { true }
        func installedHelperState() async -> InstalledHelperState { .current }
      }

      let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      let output = root.appendingPathComponent(".build/qa-sleep-control")
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

      let suite = "io.github.miohalationm.batteryarchive.tests.visual.sleepcontrol.\(UUID().uuidString)"
      let defaults = UserDefaults(suiteName: suite)!
      defaults.removePersistentDomain(forName: suite)
      defer { defaults.removePersistentDomain(forName: suite) }
      let prefs = SleepControlPreferences(defaults: defaults)
      let monitor = QALidMonitor()
      final class QATelemetryBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = PowerTelemetryInput(
          sourceKnown: true, batteryPercent: 93, externalConnected: false, isCharging: false, thermal: .nominal
        )
        var value: PowerTelemetryInput {
          get { lock.withLock { _value } }
          set { lock.withLock { _value = newValue } }
        }
      }
      final class QAClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _uptime: TimeInterval = 1_000
        private var _date: Date
        init(date: Date) { self._date = date }
        var uptime: TimeInterval {
          get { lock.withLock { _uptime } }
          set { lock.withLock { _uptime = newValue } }
        }
        var date: Date {
          get { lock.withLock { _date } }
          set { lock.withLock { _date = newValue } }
        }
      }

      let baseDate = Calendar.current.date(from: DateComponents(
        year: 2026, month: 12, day: 8, hour: 1, minute: 18, second: 0
      ))!
      let clock = QAClockBox(date: baseDate)
      let telemetry = QATelemetryBox()
      let controller = SleepControlController(
        preferences: prefs,
        capability: .init(hasInternalBattery: true, hasClamshellSensor: true),
        helperLifecycle: HelperLifecycleController(ops: QAHelperOps()),
        transport: QATransport(),
        assertions: QAAssertions(),
        activityManager: QAActivity(),
        displaySleepTrigger: QADisplaySleep(),
        lidDisplayMonitor: monitor,
        telemetryProvider: { telemetry.value },
        noticeSender: { _, _, _ in },
        uptimeProvider: { clock.uptime },
        dateProvider: { clock.date }
      )

      // 1. 电池供电 · 无外接屏：折叠空闲态 & 展开态（浅色 + 深色）
      var offExpandedHeights: [ColorScheme: Int] = [:]
      for scheme in [ColorScheme.light, .dark] {
        let suffix = scheme == .dark ? "dark" : "light"
        try renderOptionBPopover(
          controller: controller, charging: false, expanded: false, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-collapsed-off-\(suffix).png")
        )
        offExpandedHeights[scheme] = try renderOptionBPopover(
          controller: controller, charging: false, expanded: true, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-expanded-no-external-\(suffix).png")
        )
      }

      // 2. 电池供电 · 零特权「保持屏幕常亮」运行态（折叠，浅色 + 深色）
      await controller.start(mode: .keepDisplayOn, duration: .indefinite)
      for scheme in [ColorScheme.light, .dark] {
        let suffix = scheme == .dark ? "dark" : "light"
        try renderOptionBPopover(
          controller: controller, charging: false, expanded: false, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-running-wake-\(suffix).png")
        )
      }
      await controller.stop(reason: .manual)

      // 2B. Timer Tier 2：定时运行态展开 3×2 网格（顶栏「剩 42 分钟 · 02:18」、+15分/+30分 胶囊与 0px 高度一致性）
      await controller.start(mode: .preventIdle, duration: .oneHour)
      clock.uptime += 18 * 60
      clock.date = baseDate.addingTimeInterval(18 * 60) // 01:36 -> 剩 42 分钟 · 02:18
      await controller.refresh()
      for scheme in [ColorScheme.light, .dark] {
        let suffix = scheme == .dark ? "dark" : "light"
        let timedHeight = try renderOptionBPopover(
          controller: controller, charging: false, expanded: true, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-timed-expanded-\(suffix).png")
        )
        #expect(timedHeight == offExpandedHeights[scheme])

        // 内联「自定义…」子面板：按时长（15 分钟 / 8 小时快捷胶囊 + 小时/分钟步进器 + 应用）
        try renderOptionBPopover(
          controller: controller, charging: false, expanded: true,
          customTimerExpanded: true, customTab: .duration, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-custom-duration-\(suffix).png")
        )
      }

      // 2C. Timer Tier 2：内联「自定义…」子面板（到时间）+ 第 6 格「至 18:00」激活态
      let target1800 = SleepControlPolicy.resolveNextClockTarget(hour: 18, minute: 0, now: clock.date)
      await controller.updateRunningSession(
        to: .init(mode: .preventIdle, schedule: .until(targetDate: target1800)),
        preserveDeadline: false
      )
      for scheme in [ColorScheme.light, .dark] {
        let suffix = scheme == .dark ? "dark" : "light"
        try renderOptionBPopover(
          controller: controller, charging: false, expanded: true,
          customTimerExpanded: true, customTab: .clockTarget, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-custom-clock-\(suffix).png")
        )
      }
      await controller.stop(reason: .manual)

      // 3. 外接电源 + 外接显示器：展开态（浅色 + 深色，展示原生合盖模式提示）
      telemetry.value = PowerTelemetryInput(
        sourceKnown: true, batteryPercent: 78, externalConnected: true, isCharging: true, thermal: .nominal
      )
      monitor.snapshot = ClosedLidDisplaySnapshot(
        lidClosed: false, internalAvailable: true, externalAvailable: true, onlineDisplayCount: 2, displaysAsleep: false
      )
      await controller.refresh()
      var externalOffExpandedHeights: [ColorScheme: Int] = [:]
      for scheme in [ColorScheme.light, .dark] {
        let suffix = scheme == .dark ? "dark" : "light"
        externalOffExpandedHeights[scheme] = try renderOptionBPopover(
          controller: controller, charging: true, expanded: true, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-expanded-external-\(suffix).png")
        )
      }

      // 4. 外接电源 + 外接显示器：「合盖继续运行」定时激活态（折叠 + 展开含外接屏息屏开关与 +15分/+30分 + 设置卡片完整 ETA 与 +15分，浅色 + 深色）
      await controller.start(.init(mode: .keepAwakeClosedLid, closedLidSleepExternalDisplay: false, duration: .fourHours))
      clock.uptime += 45 * 60
      clock.date = clock.date.addingTimeInterval(45 * 60) // 02:21 -> 剩 3 小时 15 分钟 · 预计 05:36 结束
      await controller.refresh()
      for scheme in [ColorScheme.light, .dark] {
        let suffix = scheme == .dark ? "dark" : "light"
        try renderOptionBPopover(
          controller: controller, charging: true, expanded: false, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-closed-lid-collapsed-\(suffix).png")
        )
        let closedLidExpandedHeight = try renderOptionBPopover(
          controller: controller, charging: true, expanded: true, scheme: scheme,
          to: output.appendingPathComponent("popover-optionb-closed-lid-expanded-external-\(suffix).png")
        )
        #expect(closedLidExpandedHeight == externalOffExpandedHeights[scheme])
        try renderSettingsSleepControlCard(
          controller: controller, scheme: scheme,
          to: output.appendingPathComponent("settings-sleep-control-\(suffix).png")
        )
      }
      await controller.stop(reason: .manual)
    }

    @MainActor
    private func renderSettingsSleepControlCard(
      controller: SleepControlController,
      scheme: ColorScheme,
      to outputURL: URL
    ) throws {
      let appearance = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
      let width: CGFloat = 680
      let content = SleepControlSettingsCard(sleepControl: controller)
        .padding(20)
        .frame(width: width)
        .environment(\.colorScheme, scheme)

      let hosting = NSHostingView(rootView: content)
      hosting.appearance = appearance
      let initialHeight = max(200, ceil(hosting.fittingSize.height))
      let initialBounds = NSRect(x: 0, y: 0, width: width, height: initialHeight)
      hosting.frame = initialBounds

      let window = NSWindow(
        contentRect: initialBounds,
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
      )
      window.isReleasedWhenClosed = false
      window.isOpaque = true
      window.backgroundColor = scheme == .dark
        ? NSColor(calibratedWhite: 0.11, alpha: 1)
        : NSColor(calibratedWhite: 0.96, alpha: 1)
      window.appearance = appearance
      window.contentView = hosting
      defer { window.close() }

      window.layoutIfNeeded()
      hosting.layoutSubtreeIfNeeded()
      let settledHeight = max(initialHeight, ceil(hosting.fittingSize.height))
      let settledBounds = NSRect(x: 0, y: 0, width: width, height: settledHeight)
      if settledBounds.height != initialBounds.height {
        window.setContentSize(settledBounds.size)
        hosting.frame = settledBounds
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
      }

      guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(width * 2),
        pixelsHigh: Int(settledHeight * 2),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
      ) else {
        Issue.record("Failed to allocate bitmap rep for settings QA")
        return
      }
      rep.size = settledBounds.size
      appearance.performAsCurrentDrawingAppearance {
        hosting.cacheDisplay(in: settledBounds, to: rep)
      }
      let pngData = try #require(rep.representation(using: .png, properties: [:]))
      try pngData.write(to: outputURL, options: .atomic)
    }

    @MainActor
    @discardableResult
    private func renderOptionBPopover(
      controller: SleepControlController,
      charging: Bool,
      expanded: Bool,
      customTimerExpanded: Bool = false,
      customTab: CustomTimerTab = .duration,
      scheme: ColorScheme,
      to outputURL: URL
    ) throws -> Int {
      let appearance = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
      let content = PopoverPreviewFixture(
        charging: charging,
        sleepControl: controller,
        sleepControlExpanded: expanded,
        sleepControlCustomTimerExpanded: customTimerExpanded,
        sleepControlCustomTab: customTab
      )
      .environment(\.colorScheme, scheme)

      let width: CGFloat = 312
      let hosting = NSHostingView(rootView: content)
      hosting.appearance = appearance
      let initialHeight = max(1, ceil(hosting.fittingSize.height))
      let initialBounds = NSRect(x: 0, y: 0, width: width, height: initialHeight)
      hosting.frame = initialBounds

      // Offscreen NSWindow (never ordered front) so native AppKit Toggle(.switch) controls render crisply.
      let window = NSWindow(
        contentRect: initialBounds,
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
      )
      window.isReleasedWhenClosed = false
      window.isOpaque = true
      window.backgroundColor = scheme == .dark
        ? NSColor(calibratedWhite: 0.13, alpha: 1)
        : NSColor(calibratedWhite: 0.96, alpha: 1)
      window.appearance = appearance
      window.contentView = hosting
      defer { window.close() }

      window.layoutIfNeeded()
      hosting.layoutSubtreeIfNeeded()
      let settledHeight = max(initialHeight, ceil(hosting.fittingSize.height))
      let settledBounds = NSRect(x: 0, y: 0, width: width, height: settledHeight)
      if settledBounds.height != initialBounds.height {
        window.setContentSize(settledBounds.size)
        hosting.frame = settledBounds
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
      }

      var pngData: Data?
      var renderedPixelHeight = Int(settledHeight * 2)
      if let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(width * 2),
        pixelsHigh: Int(settledHeight * 2),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
      ) {
        rep.size = settledBounds.size
        appearance.performAsCurrentDrawingAppearance {
          hosting.cacheDisplay(in: settledBounds, to: rep)
        }
        #expect(rep.pixelsWide == 624)
        renderedPixelHeight = rep.pixelsHigh
        pngData = rep.representation(using: .png, properties: [:])
      }

      if pngData == nil {
        var cgImage: CGImage?
        appearance.performAsCurrentDrawingAppearance {
          let renderer = ImageRenderer(content: content)
          renderer.scale = 2
          cgImage = renderer.cgImage
        }
        let rendered = try #require(cgImage)
        #expect(rendered.width == 624)
        renderedPixelHeight = rendered.height
        pngData = NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:])
      }

      let data = try #require(pngData)
      try data.write(to: outputURL)
      return renderedPixelHeight
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BA_RENDER_PRODUCT_QA"] == "1"))
    @MainActor func aboutPageVisualQA() async throws {
      let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".build/qa-about", isDirectory: true)
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

      let fixedCheckDate = Calendar.current.date(bySettingHour: 3, minute: 25, second: 0, of: Date()) ?? Date()
      let fixedPublishDate = Date(timeIntervalSince1970: 1_796_688_000)

      let upToDateChecker = UpdateChecker(currentVersionString: AppBrand.version)
      upToDateChecker.setPreviewState(
        .upToDate(
          latestVersion: SemanticVersion(parsing: AppBrand.version)!,
          releaseURL: AppBrand.releasesURL,
          checkedAt: fixedCheckDate
        ),
        lastCheckedAt: fixedCheckDate
      )

      let updateRelease = ReleaseInfo(
        tagName: "v1.4.0",
        version: SemanticVersion(major: 1, minor: 4, patch: 0),
        title: "BatteryArchive v1.4.0",
        notes: """
        ### 主要更新
        - 菜单栏弹窗改为 mouseDown 瞬时响应，消除切换主窗口延时，静置内存降至 ~16 MB
        - 休眠控制定时升级：支持 15 分钟 / 8 小时、自定义时长、按结束时刻定时与 +15/+30 分钟快捷延签
        - 新增独立「关于」页面，集成 GitHub 仓库入口与隐私优先的软件更新检查
        """,
        publishedAt: fixedPublishDate,
        releasePageURL: URL(string: "https://github.com/MiohalationM/BatteryArchive/releases/tag/v1.4.0")!,
        dmgDownloadURL: URL(string: "https://github.com/MiohalationM/BatteryArchive/releases/download/v1.4.0/BatteryArchive-v1.4.0.dmg")!,
        dmgAssetName: "BatteryArchive-v1.4.0.dmg",
        dmgAssetSize: 4_820_000
      )
      let updateAvailableChecker = UpdateChecker(currentVersionString: AppBrand.version)
      updateAvailableChecker.setPreviewState(
        .updateAvailable(updateRelease, checkedAt: fixedCheckDate),
        lastCheckedAt: fixedCheckDate
      )

      let appIconURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Sources/BatteryArchive/Resources/AppIcon.png")
      let previousAppIcon = NSApplication.shared.applicationIconImage
      if let realIcon = NSImage(contentsOf: appIconURL) {
        NSApplication.shared.applicationIconImage = realIcon
      }
      defer {
        if let previousAppIcon {
          NSApplication.shared.applicationIconImage = previousAppIcon
        }
      }

      func renderAboutScene(
        checker: UpdateChecker,
        name: String,
        scheme: ColorScheme,
        appearanceName: NSAppearance.Name
      ) throws {
        let appearance = try #require(NSAppearance(named: appearanceName))
        let height: CGFloat = checker.hasUnacknowledgedUpdate ? 880 : 760
        let canvasNSColor = scheme == .dark
          ? NSColor(srgbRed: 0.102, green: 0.106, blue: 0.118, alpha: 1)
          : NSColor(srgbRed: 0.957, green: 0.961, blue: 0.969, alpha: 1)
        let sidebarColor = scheme == .dark
          ? Color(red: 0.086, green: 0.090, blue: 0.102)
          : Color(red: 0.935, green: 0.940, blue: 0.950)
        let canvasColor = Color(nsColor: canvasNSColor)

        let view = HStack(spacing: 0) {
          ProductSidebar(
            selection: .constant(.about),
            hasUpdateBadge: checker.hasUnacknowledgedUpdate
          ) {
            VStack(alignment: .leading, spacing: 7) {
              HStack(spacing: 7) {
                Image(systemName: "powerplug.fill")
                  .font(.system(size: 13, weight: .semibold))
                  .foregroundStyle(Color.bbBlue)
                Text("95%")
                  .font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
                  .foregroundStyle(Color.bbInk)
                Spacer(minLength: 4)
                Circle().fill(Color.bbBlue).frame(width: 6, height: 6)
              }
              BatteryChargeGauge(level: 95, mode: .external, targetPercent: 95, height: 5)
              Text("电源供电").font(BBType.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
          }
          .background(sidebarColor)

          VStack(spacing: 0) {
            ProductPageHeader(
              title: "关于",
              subtitle: "版本信息、软件更新与开源项目",
              systemImage: "info.circle.fill",
              tint: .bbBlue
            )
            AboutContentStack(updateChecker: checker)
              .padding(.horizontal, BBDesign.pagePadding)
              .padding(.top, 10)
              .padding(.bottom, 24)
              .frame(maxWidth: BBDesign.formMaxWidth, alignment: .leading)
              .frame(maxWidth: .infinity, alignment: .topLeading)
            Spacer(minLength: 0)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .background(canvasColor)
        }
        .background(canvasColor)
        .frame(width: 960, height: height)
        .environment(\.colorScheme, scheme)

        let window = NSWindow(
          contentRect: NSRect(x: -10_000, y: -10_000, width: 960, height: height),
          styleMask: [.borderless],
          backing: .buffered,
          defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.backgroundColor = canvasNSColor
        window.appearance = appearance
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = appearance
        hosting.frame = NSRect(x: 0, y: 0, width: 960, height: height)
        window.contentView = hosting
        defer { window.close() }
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        let rep = try #require(NSBitmapImageRep(
          bitmapDataPlanes: nil,
          pixelsWide: 1920,
          pixelsHigh: Int(height * 2),
          bitsPerSample: 8,
          samplesPerPixel: 4,
          hasAlpha: true,
          isPlanar: false,
          colorSpaceName: .deviceRGB,
          bytesPerRow: 0,
          bitsPerPixel: 0
        ))
        rep.size = NSSize(width: 960, height: height)
        appearance.performAsCurrentDrawingAppearance {
          hosting.cacheDisplay(in: hosting.bounds, to: rep)
        }
        let sidebarNSColor = scheme == .dark
          ? NSColor(srgbRed: 0.086, green: 0.090, blue: 0.102, alpha: 1)
          : NSColor(srgbRed: 0.935, green: 0.940, blue: 0.950, alpha: 1)
        let cgImage = try #require(rep.cgImage)
        let widthPx = 1920
        let heightPx = Int(height * 2)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cgCtx = try #require(CGContext(
          data: nil,
          width: widthPx,
          height: heightPx,
          bitsPerComponent: 8,
          bytesPerRow: 0,
          space: colorSpace,
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        cgCtx.setFillColor(canvasNSColor.cgColor)
        cgCtx.fill(CGRect(x: 0, y: 0, width: widthPx, height: heightPx))
        cgCtx.setFillColor(sidebarNSColor.cgColor)
        cgCtx.fill(CGRect(x: 0, y: 0, width: Int(BBDesign.sidebarWidth * 2), height: heightPx))
        cgCtx.draw(cgImage, in: CGRect(x: 0, y: 0, width: widthPx, height: heightPx))
        let flattened = try #require(cgCtx.makeImage())
        let data = try #require(
          NSBitmapImageRep(cgImage: flattened).representation(using: .png, properties: [:])
        )
        try data.write(to: output.appendingPathComponent(name))
      }

      try renderAboutScene(checker: upToDateChecker, name: "about-page-uptodate-light.png", scheme: .light, appearanceName: .aqua)
      try renderAboutScene(checker: upToDateChecker, name: "about-page-uptodate-dark.png", scheme: .dark, appearanceName: .darkAqua)
      try renderAboutScene(checker: updateAvailableChecker, name: "about-page-update-available-light.png", scheme: .light, appearanceName: .aqua)
      try renderAboutScene(checker: updateAvailableChecker, name: "about-page-update-available-dark.png", scheme: .dark, appearanceName: .darkAqua)
    }
  }

  private enum BrandPreviewMode {
    case overview, history, power, health, settings
  }

  private struct BrandOverviewFixture: View {
    var mode: BrandPreviewMode
    var scrollable = true

    @ViewBuilder
    private func scrollContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
      if scrollable {
        ScrollView { content() }.productScrollEdges()
      } else {
        Color.clear
          .overlay(alignment: .topLeading) {
            content()
              .padding(.top, 10)
              .frame(maxWidth: .infinity, alignment: .topLeading)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .clipped()
      }
    }

    private var section: ProductSection {
      switch mode {
      case .overview: .overview
      case .power: .energy
      case .history, .health: .battery
      case .settings: .settings
      }
    }

    private static var sampleHealthRecords: [BatteryHealthRecord] {
      let calendar = Calendar.current
      let today = calendar.startOfDay(for: Date())
      return (0..<45).map { idx in
        let dayOffset = idx - 44
        let date = calendar.date(byAdding: .day, value: dayOffset, to: today) ?? today
        let systemHealth: Double = idx < 22 ? 96 : (idx < 36 ? 95 : 94)
        let fcc = 4088 - idx * 3 - (idx % 3 == 0 ? 4 : 0)
        let cycles = 156 + (idx * 17) / 44
        let peakTemp = 31.2 + Double(idx % 6) * 0.9
        return BatteryHealthRecord(
          dayKey: BatteryHealthRecord.dayKey(for: date, calendar: calendar),
          recordedAt: date.addingTimeInterval(36_000),
          systemHealthPercent: systemHealth,
          fullChargeCapacityMah: fcc,
          nominalCapacityMah: fcc + 18,
          designCapacityMah: 4382,
          cycleCount: cycles,
          designCycleCount: 1000,
          peakTemperatureC: peakTemp
        )
      }
    }

    var body: some View {
      HStack(spacing: 0) {
        ProductSidebar(selection: .constant(section), useStaticPill: !scrollable) {
          VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
              Image(systemName: "powerplug.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.bbBlue)
              Text("95%")
                .font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.bbInk)
              Spacer(minLength: 4)
              Circle().fill(Color.bbBlue).frame(width: 6, height: 6)
            }
            BatteryChargeGauge(level: 95, mode: .external, targetPercent: 95, height: 5)
            Text("电源供电").font(BBType.caption).foregroundStyle(.secondary)
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 6)
        }

        VStack(spacing: 0) {
          switch mode {
          case .overview:
            overviewBody
          case .history:
            historyBody
          case .power:
            powerBody
          case .health:
            healthBody
          case .settings:
            settingsBody
          }
        }
      }
      .background { AppBackdrop() }
    }

    private func fixtureLegendDot(color: Color, text: String) -> some View {
      HStack(spacing: 5) {
        Circle().fill(color).frame(width: 6, height: 6)
        Text(text).font(BBType.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
      }
    }

    private var overviewBody: some View {
      VStack(spacing: 0) {
        ProductPageHeader(title: "概览", subtitle: "此刻的状态，今天的记录")
        scrollContainer {
          VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
            VStack(alignment: .leading, spacing: 16) {
              PowerStatusHeading(
                presentation: PowerStatePresentation(
                  mode: .external,
                  title: "电源供电",
                  detail: "已达充电上限 95% · 电池未充电",
                  symbol: "powerplug.fill"
                ),
                level: 95
              )
              VStack(alignment: .leading, spacing: 8) {
                BatteryChargeGauge(level: 95, mode: .external, targetPercent: 95, height: 10)
                HStack(spacing: 8) {
                  Spacer(minLength: 8)
                  Text("充电上限 95%")
                    .font(BBType.captionMedium.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
              }
              HStack(spacing: 10) {
                StatTile(icon: "bolt.fill", tint: .bbAmber, value: "22.8", unit: "W", label: "电源输入")
                StatTile(icon: "waveform.path.ecg", tint: .bbBlue, value: "22.8", unit: "W", label: "整机功耗")
                VStack(alignment: .leading, spacing: 6) {
                  HStack(spacing: 6) {
                    BrandSymbol(systemImage: "pause.circle.fill", tint: .bbTeal, size: 20)
                    Text("电池状态").font(BBType.captionMedium).foregroundStyle(.secondary)
                  }
                  StatusPillBadge(text: "已达上限 · 停充", tint: .bbTeal)
                }
                .productWell(tint: .bbTeal, padding: 11)
              }
            }
            .padding(BBDesign.heroPadding)
            .productSurface(.hero, tint: .bbBlue, cornerRadius: BBDesign.heroRadius)

            HStack {
              Text("今日记录").font(BBType.sectionTitle).foregroundStyle(Color.bbInk)
              Spacer()
              StatusPillBadge(text: "今天", systemImage: "calendar", tint: .bbBlue)
            }

            HStack(alignment: .top, spacing: BBDesign.sectionSpacing) {
              VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "今日功耗", systemImage: "waveform.path.ecg", tint: .bbAmber) {
                  CardActionChip(title: "详情", tint: .bbBlue) {}
                }
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                  Text("11.4").font(BBType.metricLarge.monospacedDigit()).foregroundStyle(Color.bbInk)
                  Text("W").font(BBType.bodyMedium).foregroundStyle(.secondary)
                  Text("今日平均").font(BBType.caption).foregroundStyle(.secondary).padding(.leading, 2)
                }
                HStack(spacing: 8) {
                  StatusPillBadge(text: "峰值 18.6 W", tint: .bbAmber)
                  StatusPillBadge(text: "已记录 15h 56m", tint: .bbBlue)
                }
              }
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
              .productCard(accent: .bbAmber)

              VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "电池使用", systemImage: "battery.75percent", tint: .bbMint) {
                  CardActionChip(title: "详情", tint: .bbBlue) {}
                }
                Text("2h 15m").font(BBType.metricLarge.monospacedDigit()).foregroundStyle(Color.bbInk)
                VStack(alignment: .leading, spacing: 7) {
                  GeometryReader { geo in
                    HStack(spacing: 2) {
                      Capsule().fill(Color.bbMint).frame(width: geo.size.width * 0.78)
                      Capsule().fill(Color.bbSlateBlue.opacity(0.65))
                    }
                  }.frame(height: 6)
                  HStack(spacing: 12) {
                    fixtureLegendDot(color: .bbMint, text: "亮屏 1h 45m")
                    fixtureLegendDot(color: .bbSlateBlue, text: "息屏 30m")
                  }
                }
              }
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
              .productCard(accent: .bbMint)
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
              SectionHeader(title: "电池状况", systemImage: "battery.100percent", tint: .bbMint) {
                CardActionChip(title: "健康详情", tint: .bbBlue) {}
              }
              LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                spacing: 10
              ) {
                StatTile(icon: "heart.fill", tint: .bbMint, value: "94", unit: "%", label: "最大容量")
                StatTile(icon: "arrow.2.circlepath", tint: .bbBlue, value: "173", unit: "次", label: "循环次数")
                StatTile(icon: "thermometer.medium", tint: .bbAmber, value: "28.7", unit: "°C", label: "电池温度")
                StatTile(icon: "shield.lefthalf.filled", tint: .bbTeal, value: "95", unit: "%", label: "充电上限")
              }
            }
            .productCard(accent: .bbMint)
          }
          .padding(.horizontal, BBDesign.pagePadding).padding(.bottom, 24)
        }
      }
    }

    private var historyBody: some View {
      VStack(spacing: 0) {
        ProductPageHeader(title: "电池", subtitle: "离电使用与电池健康", systemImage: "battery.75percent", tint: .bbMint) {
          ProductSegmentedControl(
            title: "页面",
            selection: .constant(false),
            options: [.init(false, "使用"), .init(true, "健康")],
            tint: .bbBlue
          )
          .frame(width: 196)
        }
        scrollContainer {
          VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
            HistoryDateNavigator(
              date: .constant(Date()), period: .constant(.day),
              first: Date().addingTimeInterval(-86_400 * 5), calendar: .current,
              allowsPeriods: false, tint: .bbMint
            )
            VStack(alignment: .leading, spacing: 12) {
              SectionHeader(title: "当天回顾", systemImage: "battery.75percent", tint: .bbMint)
              LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                spacing: 10
              ) {
                StatTile(icon: "sun.max.fill", tint: .bbMint, value: "1h 45m", unit: "", label: "离电亮屏")
                StatTile(icon: "moon.zzz.fill", tint: .bbSlateBlue, value: "30m", unit: "", label: "离电息屏")
                StatTile(icon: "waveform.path.ecg", tint: .bbTeal, value: "5.5", unit: "W", label: "平均离电功耗")
              }
            }
            .productCard(accent: .bbMint)
          }
          .padding(.horizontal, BBDesign.pagePadding)
          .padding(.bottom, 24)
        }
      }
    }

    private var powerBody: some View {
      let now = Date()
      let sleepStart = now.addingTimeInterval(-3.5 * 3_600)
      let sleepEnd = now.addingTimeInterval(-2.0 * 3_600)
      let sleepSpan = ChartSleepSpan(start: sleepStart, end: sleepEnd)
      let beforeSleep: [TrendPoint] = (0..<16).map { idx in
        let t = now.addingTimeInterval(-6.0 * 3_600 + Double(idx) * 540)
        return TrendPoint(
          time: t,
          value: 8.2 + sin(Double(idx) * 0.55) * 3.4 + Double(idx % 3) * 0.6,
          coverage: 1.0
        )
      }
      let afterSleep: [TrendPoint] = (0..<14).map { idx in
        let t = sleepEnd.addingTimeInterval(Double(idx) * 540)
        return TrendPoint(
          time: t,
          value: 7.4 + cos(Double(idx) * 0.5) * 3.8 + Double(idx % 2) * 0.7,
          coverage: 1.0,
          breakBefore: idx == 0
        )
      }
      let points = beforeSleep + afterSleep
      return VStack(spacing: 0) {
        ProductPageHeader(title: "功耗", subtitle: "整机功耗、分项估算与趋势", systemImage: "bolt.fill", tint: .bbAmber)
        scrollContainer {
          VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
            HStack(spacing: 20) {
              VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                  BrandSymbol(systemImage: "waveform.path.ecg", tint: .bbBlue, size: 28)
                  Text("整机功耗").font(BBType.cardTitle).foregroundStyle(Color.bbInk)
                  StatusPillBadge(text: "实测", tint: .bbMint, showDot: true)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                  Text("8.4").font(BBType.heroNumber().monospacedDigit()).foregroundStyle(Color.bbInk)
                  Text("W").font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                }
                Text("外接电源直供").font(BBType.bodyMedium).foregroundStyle(.secondary)
              }
              Spacer()
              LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                MetricWellCell(title: "电源输入", value: "8.4 W", systemImage: "bolt.fill", tint: .bbAmber)
                MetricWellCell(title: "电池功率", value: "未充电", systemImage: "battery.75percent", tint: .bbMint)
                MetricWellCell(title: "低电量模式", value: "关闭", systemImage: "leaf.fill", tint: .bbTeal)
                MetricWellCell(title: "系统热压力", value: "正常", systemImage: "checkmark.shield.fill", tint: .bbMint)
              }
              .frame(maxWidth: 360)
            }
            .padding(BBDesign.heroPadding)
            .productSurface(.hero, tint: .bbBlue, cornerRadius: BBDesign.heroRadius)

            HStack(spacing: 11) {
              BrandSymbol(systemImage: "checkmark.shield.fill", tint: .bbMint, size: 28)
              VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                  Text("系统热压力：正常")
                    .font(BBType.bodyMedium)
                    .foregroundStyle(Color.bbInk)
                  StatusPillBadge(text: "无降频风险", tint: .bbMint, showDot: true)
                }
                Text("散热余量充足，芯片可维持正常性能输出")
                  .font(BBType.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
            }
            .productCard(padding: 13, accent: .bbMint)

            VStack(alignment: .leading, spacing: 14) {
              SectionHeader(title: "功耗趋势", systemImage: "waveform.path.ecg", tint: .bbAmber) {
                ProductSegmentedControl(
                  title: "时间范围",
                  selection: .constant(TimeRange.day6),
                  options: TimeRange.allCases.map { .init($0, $0.rawValue) },
                  tint: .bbBlue
                )
                .frame(width: 210)
              }
              HStack(spacing: 10) {
                StatTile(icon: "chart.bar.fill", tint: .bbBlue, value: "8.1", unit: "W", label: "平均功耗")
                StatTile(icon: "arrow.up.circle.fill", tint: .bbAmber, value: "13.2", unit: "W", label: "峰值功耗")
                StatTile(icon: "arrow.down.circle.fill", tint: .bbMint, value: "3.8", unit: "W", label: "最低功耗")
              }
              HStack(spacing: 12) {
                ChartLegendItem(label: "整机功耗", color: .bbAmber, value: "8.4 W")
                ChartLegendItem(label: "休眠", color: .bbPurple, value: "1h 30m")
                Spacer()
                StatusPillBadge(text: "活跃已记录 4h 30m", tint: .bbBlue)
              }
              TrendChartPlot(
                points: points,
                timeRange: .day6,
                unit: "W",
                tintColor: .bbAmber,
                sleepSpans: [sleepSpan]
              )
            }
            .productCard(accent: .bbAmber)
          }
          .padding(.horizontal, BBDesign.pagePadding)
          .padding(.bottom, 24)
        }
      }
    }

    private var healthBody: some View {
      VStack(spacing: 0) {
        ProductPageHeader(title: "电池", subtitle: "离电使用与电池健康", systemImage: "battery.75percent", tint: .bbMint) {
          ProductSegmentedControl(
            title: "页面",
            selection: .constant(true),
            options: [.init(false, "使用"), .init(true, "健康")],
            tint: .bbBlue
          )
          .frame(width: 196)
        }
        scrollContainer {
          VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
            HStack(spacing: 20) {
              HStack(spacing: 16) {
                ZStack {
                  Circle().stroke(Color.bbMint.opacity(0.16), lineWidth: 7)
                  Circle().trim(from: 0, to: 0.94)
                    .stroke(Color.bbMint, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                  Image(systemName: "heart.fill").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.bbMint)
                }
                .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 5) {
                  StatusPillBadge(text: "最大容量", tint: .bbMint)
                  HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("94").font(BBType.heroNumber().monospacedDigit()).foregroundStyle(Color.bbInk)
                    Text("%").font(.system(size: 17, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                  }
                }
              }
              Spacer()
              HStack(spacing: 10) {
                StatTile(icon: "arrow.2.circlepath", tint: .bbBlue, value: "173", unit: "次", label: "循环次数").frame(width: 148)
                StatTile(icon: "thermometer.medium", tint: .bbAmber, value: "32.4", unit: "°C", label: "电池温度").frame(width: 148)
              }
            }
            .padding(BBDesign.heroPadding)
            .productSurface(.hero, tint: .bbMint, cornerRadius: BBDesign.heroRadius)

            BatteryHealthTrendCard(records: Self.sampleHealthRecords)

            VStack(alignment: .leading, spacing: 14) {
              SectionHeader(title: "容量与电源", systemImage: "battery.100percent", tint: .bbMint) {
                Button("打开系统电池设置") {}.adaptiveGlassButton().controlSize(.small)
              }
              CapacityComparisonBar(maxCapacity: 3944, designCapacity: 4382)
              LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                MetricWellCell(title: "当前满充容量", value: "3944 mAh", systemImage: "battery.100percent", tint: .bbMint)
                MetricWellCell(title: "设计容量", value: "4382 mAh", systemImage: "ruler", tint: .bbBlue)
                MetricWellCell(title: "电池标称容量", value: "3962 mAh", systemImage: "gauge.with.dots.needle.67percent", tint: .bbTeal)
                MetricWellCell(title: "设计循环上限", value: "1000 次", systemImage: "arrow.2.circlepath", tint: .bbBlue)
                MetricWellCell(title: "适配器额定功率", value: "45 W", systemImage: "powerplug.fill", tint: .bbAmber)
                MetricWellCell(title: "系统充电上限", value: "95%", systemImage: "shield.lefthalf.filled", tint: .bbTeal)
              }
            }
            .productCard(accent: .bbMint)
            .padding(.top, 12)
          }
          .padding(.horizontal, BBDesign.pagePadding)
          .padding(.bottom, 24)
        }
      }
    }

    private var settingsBody: some View {
      VStack(spacing: 0) {
        ProductPageHeader(title: "设置", subtitle: "应用行为、休眠控制、采样与本机数据", systemImage: "gearshape.fill", tint: .bbBlue)
        scrollContainer {
          VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
            VStack(alignment: .leading, spacing: 14) {
              SectionHeader(title: "常规与提醒", systemImage: "bell.badge.fill", tint: .bbBlue)
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("开机时自动启动").font(BBType.bodyMedium).foregroundStyle(Color.bbInk)
                  Text("已在登录项中启用").font(BBType.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: .constant(true)).labelsHidden().toggleStyle(.switch).controlSize(.small)
              }
              Divider().opacity(0.45)
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("低电量提醒").font(BBType.bodyMedium).foregroundStyle(Color.bbInk)
                  Text("电量 ≤ 20% 且未接电时提醒").font(BBType.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: .constant(true)).labelsHidden().toggleStyle(.switch).controlSize(.small)
              }
            }
            .productCard(accent: .bbBlue)

            VStack(alignment: .leading, spacing: 12) {
              SectionHeader(title: "休眠控制", systemImage: "moon.zzz.fill", tint: .bbBlue)
              HStack(spacing: 10) {
                BrandSymbol(systemImage: "cup.and.saucer.fill", tint: .bbBlue, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                  Text("防闲置休眠").font(BBType.captionMedium).foregroundStyle(Color.bbInk)
                  Text("剩 45 分钟").font(BBType.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("停止") {}
                  .adaptiveGlassButton(tint: .bbBlue)
                  .controlSize(.small)
              }
              .productWell(tint: .bbBlue, padding: 10)
            }
            .productCard(accent: .bbBlue)

            VStack(alignment: .leading, spacing: 12) {
              HStack(spacing: 12) {
                BrandSymbol(systemImage: "shield.checkered", tint: .bbMint, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                  Text("高级采样").font(BBType.cardTitle).foregroundStyle(Color.bbInk)
                  Text("已开启 · 每 10 秒更新分项估算").font(BBType.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: .constant(true)).labelsHidden().toggleStyle(.switch).controlSize(.small)
              }
              Text("开启后每 10 秒采样 CPU / GPU / 内存分项功耗（首次需管理员授权）；关闭后不运行后台服务，基础电量与记录照常工作。")
                .font(BBType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
              Divider().opacity(0.4)
              HStack(spacing: 8) {
                Text("辅助服务状态").font(BBType.captionMedium).foregroundStyle(.secondary)
                Spacer()
                StatusPillBadge(text: "已启用", tint: .bbMint, showDot: true)
              }
              HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                  Text("后台辅助服务").font(BBType.captionMedium).foregroundStyle(Color.bbInk)
                  Text("移除需管理员授权，再次开启高级采样时将重新安装")
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button {
                } label: {
                  HStack(spacing: 5) {
                    Image(systemName: "trash").font(.system(size: 10.5, weight: .semibold))
                    Text("移除辅助服务…")
                  }
                }
                .adaptiveGlassButton(tint: .red)
                .controlSize(.small)
              }
              .productWell(tint: .red, padding: 10)
            }
            .productCard(accent: .bbMint)

            VStack(alignment: .leading, spacing: 12) {
              SectionHeader(title: "本机数据", systemImage: "internaldrive.fill", tint: .bbTeal)
              LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                spacing: 10
              ) {
                StatTile(icon: "heart.fill", tint: .bbMint, value: "45", unit: "天", label: "健康记录")
                StatTile(icon: "calendar", tint: .bbTeal, value: "30", unit: "天", label: "使用明细")
                StatTile(icon: "clock.arrow.circlepath", tint: .bbAmber, value: "24", unit: "小时", label: "功耗趋势")
              }
              Text("电池健康与每日汇总永久保留，详细使用曲线保留 30 天，近期功耗与温度曲线保留 24 小时。全部数据仅保存在本机。")
                .font(BBType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
              ProductDisclosure("采样与存储诊断") { EmptyView() }
            }
            .productCard(accent: .bbTeal)
          }
          .padding(.horizontal, BBDesign.pagePadding)
          .padding(.bottom, 24)
          .frame(maxWidth: BBDesign.formMaxWidth, alignment: .leading)
          .frame(maxWidth: .infinity, alignment: .topLeading)
        }
      }
    }
  }

  private struct PopoverPreviewFixture: View {
    var charging = false
    var sleepControl: SleepControlController? = nil
    var sleepControlExpanded = false
    var sleepControlCustomTimerExpanded = false
    var sleepControlCustomTab: CustomTimerTab = .duration
    @Environment(\.colorScheme) private var scheme

    var body: some View {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 7) {
          BrandSymbol(systemImage: "battery.100percent.bolt", tint: .bbBlue, size: 17)
          Text(AppBrand.displayName)
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .foregroundStyle(Color.bbInk)
          Spacer()
          if let session = sleepControl?.activeSession, session.isClosedLidActive {
            StatusPillBadge(text: session.compactModeLabel, systemImage: session.mode.symbolName, tint: .bbAmber)
          } else if charging {
            StatusPillBadge(text: "充电中", tint: .bbAmber, showDot: true)
          } else if let session = sleepControl?.activeSession {
            StatusPillBadge(text: session.compactModeLabel, systemImage: session.mode.symbolName, tint: .bbBlue)
          } else {
            StatusPillBadge(text: "健康 94%", systemImage: "battery.100percent", tint: .bbMint)
          }
        }

        VStack(alignment: .leading, spacing: 9) {
          HStack(alignment: .center, spacing: 10) {
            BrandSymbol(
              systemImage: charging ? "battery.100percent.bolt" : "battery.75percent",
              tint: charging ? .bbAmber : .bbMint,
              size: 32
            )
            VStack(alignment: .leading, spacing: 2) {
              Text(charging ? "电源供电 · 正在充电" : "电池供电")
                .font(.system(size: 14.5, weight: .bold))
                .foregroundStyle(Color.bbInk)
              Text(charging ? "USB-C · PD 3.0 · 45W" : "正在使用电池")
                .font(BBType.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
              Text(charging ? "78" : "93")
                .font(.system(size: 30, weight: .light, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.bbInk)
              Text("%")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
            }
          }

          BatteryChargeGauge(
            level: charging ? 78 : 93,
            mode: charging ? .charging : .battery,
            targetPercent: 95,
            height: 7
          )

          HStack(spacing: 6) {
            if charging {
              Label("预计 42m 后达 95%", systemImage: "bolt.badge.clock")
                .font(BBType.caption)
                .foregroundStyle(Color.bbAmber)
                .lineLimit(1)
            } else {
              Label("预计可用 3h 44m · 系统估算", systemImage: "clock")
                .font(BBType.caption)
                .foregroundStyle(Color.bbMint)
                .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text("上限 95%")
              .font(BBType.caption.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }

        hairlineDivider

        VStack(spacing: 6) {
          telemetryRow("waveform.path.ecg", .bbBlue, "整机功耗", charging ? "14.2" : "12.1", "W")
          if charging {
            telemetryRow("bolt.fill", .bbAmber, "电源输入", "45.6", "W")
          } else {
            telemetryRow("battery.75percent", .bbMint, "电池放出", "12.1", "W")
          }
          telemetryRow(
            "thermometer.medium",
            .bbAmber,
            "电池温度",
            charging ? "33.4" : "31.2",
            "°C",
            badgeText: "正常",
            badgeTint: .bbMint
          )
          telemetryRow("clock.fill", .bbMint, "今日离电", charging ? "2h 15m" : "3h 38m", "")
          if sleepControl == nil {
            telemetryRow("moon.zzz.fill", .bbBlue, "休眠控制", "已关闭", "")
          }
        }

        if let sleepControl {
          SleepControlPopoverSection(
            sleepControl: sleepControl,
            expanded: sleepControlExpanded,
            customTimerExpanded: sleepControlCustomTimerExpanded,
            initialCustomTab: sleepControlCustomTab
          )
        }

        hairlineDivider

        HStack(spacing: 8) {
          Button {} label: {
            HStack(spacing: 5) {
              Image(systemName: "macwindow").font(.system(size: 11, weight: .semibold))
              Text("打开概览").font(.system(size: 12, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 1)
          }
          .adaptiveCapsuleGlassButton(tint: .bbBlue)

          Button {} label: {
            HStack(spacing: 5) {
              Image(systemName: "bolt.fill").font(.system(size: 10.5, weight: .semibold))
              Text("功耗分析").font(.system(size: 12, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 1)
          }
          .adaptiveCapsuleGlassButton()

          Button {} label: {
            Image(systemName: "gearshape.fill")
              .font(.system(size: 12, weight: .medium))
              .frame(width: 18, height: 18)
          }
          .adaptiveCapsuleGlassButton()
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 13)
      .frame(width: 312)
      .background { AppBackdrop() }
    }

    private func telemetryRow(
      _ icon: String,
      _ tint: Color,
      _ label: String,
      _ value: String,
      _ unit: String,
      badgeText: String? = nil,
      badgeTint: Color = .bbMint
    ) -> some View {
      HStack(spacing: 8) {
        Image(systemName: icon)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(tint)
          .frame(width: 20, height: 20)
          .background(tint.opacity(scheme == .dark ? 0.16 : 0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        Text(label)
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(Color.bbInk.opacity(0.84))
        Spacer(minLength: 8)
        HStack(alignment: .center, spacing: 6) {
          if let badgeText {
            Text(badgeText)
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(badgeTint)
              .padding(.horizontal, 5.5)
              .padding(.vertical, 2)
              .background(badgeTint.opacity(scheme == .dark ? 0.16 : 0.10), in: Capsule())
          }
          HStack(alignment: .firstTextBaseline, spacing: 2.5) {
            Text(value)
              .font(.system(size: 13.5, weight: .semibold, design: .rounded).monospacedDigit())
              .foregroundStyle(Color.bbInk)
            if !unit.isEmpty {
              Text(unit).font(BBType.caption).foregroundStyle(.secondary)
            }
          }
        }
      }
      .padding(.vertical, 2.5)
    }

    private var hairlineDivider: some View {
      Rectangle()
        .fill(Color.primary.opacity(scheme == .dark ? 0.12 : 0.08))
        .frame(height: 0.75)
    }
  }

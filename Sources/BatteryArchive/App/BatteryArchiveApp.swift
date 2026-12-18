import SwiftUI
import AppKit
import Darwin
import QuartzCore
import TelemetryCore

@main
@MainActor
enum BatteryArchiveApp {
    private static var retainedDelegate: AppDelegate?

    static func main() {
        AppBrand.migrateLegacyPreferencesIfNeeded()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// AppDelegate — 状态栏（左键瞬开悬浮面板 / 右键菜单）、开机自启与按需窗口生命周期管理。
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("BatteryArchiveMainWindow")
    /// 所有可见界面关闭后保留暖缓存的时长；到期后彻底释放 SwiftUI 视图树与明细缓存并归还堆内存。
    private static let deepIdleTeardownDelay: Duration = .seconds(90)

    private var statusItem: NSStatusItem?
    private let statusPanel = StatusBarPanelController()
    private let popoverUIState = PopoverUIState()
    private var observer: NSObjectProtocol?
    private var sleepControlObserver: NSObjectProtocol?
    private var loginItemActivationObserver: NSObjectProtocol?
    private var usageObserver: NSObjectProtocol?
    private var timeZoneObserver: NSObjectProtocol?
    private var clockDidChangeObserver: NSObjectProtocol?
    private var languageObserver: NSObjectProtocol?
    private var mainWindowObservers: [NSObjectProtocol] = []
    private var mainWindow: NSWindow?
    private var reclaimMemoryTask: Task<Void, Never>?
    // refreshTitle 门控：渲染状态未变时直接跳过，杜绝冗余绘制与菜单栏重排
    private var lastRenderState: MenuBarRenderState?
    private var closedLidDotOverlay: MenuBarClosedLidDotOverlayView?
    private var hasDeferredTitleUpdate = false
    private var isOpeningMainWindowFromPopover = false

    private var isMainWindowVisible: Bool {
        mainWindow.map { $0.isVisible && !$0.isMiniaturized } ?? false
    }

    let sampler = PowerSampler()
    let sleepControl: SleepControlController
    let usageReport = UsageReportModel()
    let navigation = ProductNavigation()
    /// 开机自启动共享状态：右键菜单与设置页 Toggle 共用，禁止两套逻辑漂移
    let loginItem = LoginItemState()
    /// 状态栏样式偏好：设置页与菜单栏共享，修改后即时重绘
    let menuBarAppearance = MenuBarAppearancePreferences()
    /// 软件更新检查器（默认不主动联网，仅在用户手动触发或开启自动检查时访问 GitHub Releases）
    let updateChecker = UpdateChecker()

    override init() {
        let sampler = self.sampler
        self.sleepControl = SleepControlController(
            helperLifecycle: sampler.helperLifecycle,
            transport: sampler.sharedHelperClient,
            telemetryProvider: { [weak sampler] in
                Self.makeTelemetryInput(from: sampler)
            }
        )
        super.init()
        self.sleepControl.attachToSampler(sampler)
    }

    private static func makeTelemetryInput(from sampler: PowerSampler?) -> PowerTelemetryInput {
        let thermal: SleepProtectionSnapshot.ThermalLevel = switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
        guard let sampler else {
            return PowerTelemetryInput(
                sourceKnown: false,
                batteryPercent: 0,
                externalConnected: false,
                isCharging: false,
                thermal: thermal
            )
        }
        return PowerTelemetryInput(
            sourceKnown: sampler.currentSourceKnown,
            batteryPercent: BatteryLevelPresentation.percent(sampler.currentLevel),
            externalConnected: sampler.currentExternalConnected,
            isCharging: sampler.currentIsCharging,
            thermal: thermal
        )
    }

    func mainWindowContent() -> some View {
        MainWindowView()
            .environment(sampler)
            .environment(sleepControl)
            .environment(loginItem)
            .environment(usageReport)
            .environment(navigation)
            .environment(menuBarAppearance)
            .environment(updateChecker)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        presentMainWindow()
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        sampler.start()
        usageObserver = NotificationCenter.default.addObserver(
            forName: .batteryUsageDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.sampler.isForegroundReadingActive else { return }
                if self.isMainWindowVisible {
                    self.refreshUsageReport()
                } else {
                    self.usageReport.refreshTodayTotalOnly(live: self.sampler.liveUsageBuckets())
                }
            }
        }
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.usageReport.syncSystemTimeZoneIfFollowing()
                if self.sampler.isForegroundReadingActive {
                    if self.isMainWindowVisible {
                        self.refreshUsageReport()
                    } else {
                        self.usageReport.refreshTodayTotalOnly(live: self.sampler.liveUsageBuckets())
                    }
                }
                Task { @MainActor [weak self] in
                    await self?.sleepControl.handleWallClockOrTimeZoneDidChange()
                }
            }
        }
        clockDidChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                _ = Task { @MainActor [weak self] in
                    await self?.sleepControl.handleWallClockOrTimeZoneDidChange()
                }
            }
        }
        loginItem.refreshAsync()

        // 通知设置初始化：只查询授权状态、绝不请求权限（策略见 NotificationManager）
        NotificationManager.shared.attachSystemPresentationDelegate()
        Task { @MainActor in
            await NotificationManager.shared.start()
        }

        // 应用重新激活后异步刷新系统设置中的真实状态。通知路径只查询授权，绝不请求权限。
        loginItemActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.loginItem.refreshAsync()
                Task { @MainActor in
                    await NotificationManager.shared.refreshAuthorization()
                }
            }
        }

        // 使用原生 variableLength + 静态模板图像，享有系统控制中心同款点击圆角底囊与壁纸混合
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem

        if let button = statusItem.button {
            button.title = ""
            button.attributedTitle = NSAttributedString()
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.setAccessibilityLabel(AppBrand.displayName)
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            // MouseDown 立即响应：左键瞬开悬浮面板，右键瞬弹菜单（对齐原生控制中心手感）
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])

            let dotOverlay = MenuBarClosedLidDotOverlayView(frame: button.bounds)
            dotOverlay.autoresizingMask = [.width, .height]
            button.addSubview(dotOverlay)
            closedLidDotOverlay = dotOverlay
        }

        menuBarAppearance.onStyleChanged = { [weak self] in
            self?.refreshTitle(force: true)
        }
        sampler.onMenuBarPowerTick = { [weak self] in
            self?.refreshTitle()
        }

        // 监听 sampler 与休眠控制状态变化，更新状态栏指示
        observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("PowerSamplerDidUpdate"),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshTitle()
            }
        }
        sleepControlObserver = NotificationCenter.default.addObserver(
            forName: .sleepControlStateDidChange,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshTitle()
            }
        }
        languageObserver = NotificationCenter.default.addObserver(
            forName: .appLanguageDidChange,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleLanguageDidChange()
            }
        }

        // 检查上次异常退出或重启残留的合盖恢复状态（仅在有标记且磁盘已装 Helper 时查询）
        Task { @MainActor [weak self] in
            await self?.sleepControl.checkPreviousSessionRecoveryOnLaunch()
        }

        // 状态栏无动画悬浮面板回调：首次打开挂载 SwiftUI 视图树，短时关闭暖复用，90 秒无可见界面后彻底卸载释放内存
        statusPanel.onWillShow = { [weak self] in
            self?.handleStatusPanelWillShow()
        }
        statusPanel.onDidClose = { [weak self] in
            self?.handleStatusPanelDidClose()
        }
        if let button = statusItem.button {
            statusPanel.attachTrigger(
                button: button,
                onOptionClick: { [weak self] in
                    guard let self else { return }
                    if self.statusPanel.isShown {
                        self.openMainWindowFromPopover()
                    } else {
                        self.presentMainWindow()
                    }
                },
                makeContent: { [weak self] in
                    guard let self else {
                        return PopoverTopPinnedHost(content: AnyView(EmptyView()), onHeightChange: { _ in })
                    }
                    return self.makeStatusPanelRootView()
                }
            )
        }

        // 启动时 sampler.start() 已同步完成首次读数，立即刷新状态栏；1 秒后保底再同步一次。
        refreshTitle()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshTitle()
        }

        // 若用户已手动开启「自动检查更新」，启动 5 秒后静默检查一次（默认关闭，零网络开销）。
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.updateChecker.checkAutomaticallyIfNeeded()
        }
    }

    private func handleLanguageDidChange() {
        setupMainMenu()
        mainWindow?.title = AppBrand.displayName
        statusItem?.button?.setAccessibilityLabel(AppBrand.displayName)
        refreshTitle(force: true)
        if !statusPanel.isShown {
            statusPanel.releaseContentViewController()
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: AppBrand.displayName)
        let aboutItem = appMenu.addItem(
            withTitle: Lf("关于 %@", AppBrand.displayName),
            action: #selector(showAbout(_:)),
            keyEquivalent: ""
        )
        aboutItem.target = self
        let updateItem = appMenu.addItem(
            withTitle: L("检查更新…"),
            action: #selector(checkForUpdatesFromMenu(_:)),
            keyEquivalent: ""
        )
        updateItem.target = self
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(
            withTitle: L("设置…"),
            action: #selector(openSettingsFromMenu(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: Lf("隐藏 %@", AppBrand.displayName),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthersItem = appMenu.addItem(
            withTitle: L("隐藏其他"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: L("全部显示"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: Lf("退出 %@", AppBrand.displayName),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: L("编辑"))
        editMenu.addItem(withTitle: L("撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: L("重做"), action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: L("窗口"))
        windowMenu.addItem(withTitle: L("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: L("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func openSettingsFromMenu(_ sender: Any?) {
        navigation.go(.settings)
        presentMainWindow()
    }

    private func refreshUsageReport() {
        let live = sampler.liveUsageBuckets()
        Task { @MainActor in await usageReport.refresh(live: live) }
    }

    private func cancelPendingMemoryReclaim() {
        reclaimMemoryTask?.cancel()
        reclaimMemoryTask = nil
    }

    /// 分级空闲内存回收：全部界面关闭后保留 90 秒暖缓存（重开 <20ms），
    /// 90 秒内无任何可见界面则彻底卸载 Popover/主窗口视图树与明细缓存，并触发 malloc 堆归还。
    private func scheduleDeepIdleTeardownIfIdle() {
        guard !sampler.isForegroundReadingActive, !isOpeningMainWindowFromPopover else { return }
        cancelPendingMemoryReclaim()
        reclaimMemoryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.deepIdleTeardownDelay)
            guard let self,
                  !Task.isCancelled,
                  !self.sampler.isForegroundReadingActive,
                  !self.isOpeningMainWindowFromPopover
            else { return }
            self.reclaimMemoryTask = nil
            self.performDeepIdleTeardown()
        }
    }

    private func performDeepIdleTeardown() {
        if !statusPanel.isShown {
            statusPanel.releaseContentViewController()
        }
        if let window = mainWindow, !window.isVisible, !window.isMiniaturized {
            clearMainWindowObservers()
            window.delegate = nil
            window.contentViewController = nil
            mainWindow = nil
        }
        usageReport.releaseDetailedCache()
        _ = malloc_zone_pressure_relief(nil, 0)
    }

    // MARK: - 状态栏点击分流（左键瞬开浮窗 / 右键菜单）

    @objc func statusItemClicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }
        switch event.type {
        case .rightMouseUp, .rightMouseDown:
            guard let item = statusItem else { return }
            if statusPanel.isShown {
                statusPanel.close()
            }
            // 临时挂载菜单让系统显示它，显示完移除，恢复左键浮窗行为
            item.menu = buildStatusMenu()
            item.button?.performClick(nil)
            item.menu = nil
        default:
            // Option+左键直达主窗口，普通左键切换轻量悬浮面板
            if event.modifierFlags.contains(.option) {
                if statusPanel.isShown {
                    openMainWindowFromPopover()
                } else {
                    presentMainWindow()
                }
            } else {
                togglePopover(sender)
            }
        }
    }

    private func buildStatusMenu() -> NSMenu {
        self.loginItem.refreshAsync()
        let menu = NSMenu()

        let openItem = menu.addItem(withTitle: L("打开主窗口"), action: #selector(openMainWindowFromMenu(_:)), keyEquivalent: "")
        openItem.target = self

        menu.addItem(.separator())

        if let session = sleepControl.activeSession {
            let timeDetail = session.detailedTimeLabel(at: sleepControl.currentUptime, nowDate: sleepControl.currentDate)
            let statusRow = menu.addItem(
                withTitle: "\(session.compactModeLabel) · \(session.screenBehaviorLabel) · \(timeDetail)",
                action: nil,
                keyEquivalent: ""
            )
            statusRow.isEnabled = false
            if session.isTimed {
                let extend15 = menu.addItem(
                    withTitle: L("延长 15 分钟"),
                    action: #selector(extendSleepControl15MinutesFromMenu(_:)),
                    keyEquivalent: ""
                )
                extend15.target = self
                extend15.isEnabled = sleepControl.canExtendRunningSession

                let extend30 = menu.addItem(
                    withTitle: L("延长 30 分钟"),
                    action: #selector(extendSleepControl30MinutesFromMenu(_:)),
                    keyEquivalent: ""
                )
                extend30.target = self
                extend30.isEnabled = sleepControl.canExtendRunningSession
            }
            let stopItem = menu.addItem(
                withTitle: L("停止保持唤醒"),
                action: #selector(stopSleepControlFromMenu(_:)),
                keyEquivalent: ""
            )
            stopItem.target = self
        } else {
            let quickMode = sleepControl.preferences.defaultQuickMode
            let quickDuration = sleepControl.preferences.defaultDuration
            let quickItem = menu.addItem(
                withTitle: Lf("开启%@ · %@", quickMode.shortLabel, quickDuration.shortLabel),
                action: #selector(quickStartSleepControlFromMenu(_:)),
                keyEquivalent: ""
            )
            quickItem.target = self

            let timedItem = menu.addItem(withTitle: L("定时开启"), action: nil, keyEquivalent: "")
            let timedSubmenu = NSMenu(title: L("定时开启"))
            for duration in [WakeDuration.fifteenMinutes, .halfHour, .oneHour, .twoHours, .fourHours, .eightHours] {
                let option = timedSubmenu.addItem(
                    withTitle: duration.label,
                    action: #selector(startTimedSleepControlFromMenu(_:)),
                    keyEquivalent: ""
                )
                option.target = self
                option.tag = duration.rawValue
            }
            timedItem.submenu = timedSubmenu
        }

        menu.addItem(.separator())

        let styleMenuItem = menu.addItem(withTitle: L("状态栏显示"), action: nil, keyEquivalent: "")
        let styleSubmenu = NSMenu(title: L("状态栏显示"))
        for style in MenuBarDisplayStyle.allCases {
            let item = styleSubmenu.addItem(
                withTitle: style.title,
                action: #selector(selectMenuBarStyleFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = style.rawValue
            item.state = menuBarAppearance.style == style ? .on : .off
        }
        styleMenuItem.submenu = styleSubmenu

        let loginItem = menu.addItem(withTitle: L("开机自启动"), action: #selector(toggleLoginItem(_:)), keyEquivalent: "")
        loginItem.target = self
        // 与设置页 Toggle 共用同一 LoginItemState；requiresApproval 不得假装已开启
        if self.loginItem.isOn {
            loginItem.state = .on
        } else {
            loginItem.state = .off
            if self.loginItem.needsApproval {
                loginItem.title = L("开机自启动（需要在系统设置中允许）")
            }
        }

        menu.addItem(.separator())

        let settingsItem = menu.addItem(withTitle: L("系统电池设置…"), action: #selector(openBatterySettingsFromMenu(_:)), keyEquivalent: "")
        settingsItem.target = self

        let updateTitle: String = if let release = updateChecker.availableRelease, updateChecker.hasUnacknowledgedUpdate {
            Lf("发现新版本 %@…", release.tagName)
        } else {
            L("检查更新…")
        }
        let checkUpdateItem = menu.addItem(
            withTitle: updateTitle,
            action: #selector(checkForUpdatesFromMenu(_:)),
            keyEquivalent: ""
        )
        checkUpdateItem.target = self

        let aboutItem = menu.addItem(withTitle: Lf("关于 %@", AppBrand.displayName), action: #selector(showAbout(_:)), keyEquivalent: "")
        aboutItem.target = self

        menu.addItem(.separator())

        // target 为 nil 走响应链，最终由 NSApplication 处理 terminate
        menu.addItem(withTitle: Lf("退出 %@", AppBrand.displayName), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    @objc private func openMainWindowFromMenu(_ sender: Any?) {
        presentMainWindow()
    }

    @objc private func selectMenuBarStyleFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = MenuBarDisplayStyle(rawValue: raw)
        else { return }
        menuBarAppearance.style = style
    }

    @objc private func stopSleepControlFromMenu(_ sender: Any?) {
        Task { @MainActor [weak self] in
            await self?.sleepControl.stop(reason: .manual)
        }
    }

    @objc private func quickStartSleepControlFromMenu(_ sender: Any?) {
        let config = sleepControl.preferences.makeQuickSessionConfig()
        Task { @MainActor [weak self] in
            await self?.sleepControl.start(config)
        }
    }

    @objc private func startTimedSleepControlFromMenu(_ sender: NSMenuItem) {
        guard let duration = WakeDuration(rawValue: sender.tag) else { return }
        let config = sleepControl.preferences.makeQuickSessionConfig(duration: duration)
        Task { @MainActor [weak self] in
            await self?.sleepControl.start(config)
        }
    }

    @objc private func extendSleepControl15MinutesFromMenu(_ sender: Any?) {
        Task { @MainActor [weak self] in
            await self?.sleepControl.extendRunningSession(by: 900)
        }
    }

    @objc private func extendSleepControl30MinutesFromMenu(_ sender: Any?) {
        Task { @MainActor [weak self] in
            await self?.sleepControl.extendRunningSession(by: 1800)
        }
    }

    /// 状态栏菜单与 Popover 共用：已显示则前置，最小化则还原，暖隐藏则瞬显，否则按需创建原生主窗口。
    private func presentMainWindow() {
        cancelPendingMemoryReclaim()
        let hasVisible = mainWindow.map { $0.isVisible && !$0.isMiniaturized } ?? false
        let hasMinimized = mainWindow?.isMiniaturized ?? false
        let route = MainWindowPresentationStrategy.route(
            hasVisibleWindow: hasVisible,
            hasMinimizedWindow: hasMinimized
        )

        switch route {
        case .focusVisibleWindow, .deminiaturizeWindow:
            guard let mainWindow else {
                presentNativeMainWindow()
                return
            }
            showMainWindow(mainWindow)
        case .createNativeWindow:
            if let warmWindow = mainWindow {
                showMainWindow(warmWindow)
            } else {
                presentNativeMainWindow()
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === mainWindow else { return true }
        hideMainWindowForWarmReuse(sender)
        return false
    }

    private func hideMainWindowForWarmReuse(_ window: NSWindow) {
        sampler.setPowerPageVisible(false)
        sampler.setReadingSurface(.mainWindow, visible: false)
        sleepControl.setUISurfaceVisible(.mainWindow, visible: false)
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        scheduleDeepIdleTeardownIfIdle()
    }

    private func clearMainWindowObservers() {
        let center = NotificationCenter.default
        for token in mainWindowObservers {
            center.removeObserver(token)
        }
        mainWindowObservers.removeAll(keepingCapacity: false)
    }

    private func observeMainWindowLifecycle(_ window: NSWindow) {
        clearMainWindowObservers()
        let center = NotificationCenter.default
        mainWindowObservers.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.clearMainWindowObservers()
                self.sampler.setPowerPageVisible(false)
                self.sampler.setReadingSurface(.mainWindow, visible: false)
                self.sleepControl.setUISurfaceVisible(.mainWindow, visible: false)
                window?.delegate = nil
                window?.contentViewController = nil
                if self.mainWindow === window {
                    self.mainWindow = nil
                }
                NSApp.setActivationPolicy(.accessory)
                self.scheduleDeepIdleTeardownIfIdle()
            }
        })
        mainWindowObservers.append(center.addObserver(
            forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sampler.setPowerPageVisible(false)
                self.sampler.setReadingSurface(.mainWindow, visible: false)
                self.sleepControl.setUISurfaceVisible(.mainWindow, visible: false)
                self.scheduleDeepIdleTeardownIfIdle()
            }
        })
        mainWindowObservers.append(center.addObserver(
            forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.cancelPendingMemoryReclaim()
                self.sampler.setReadingSurface(.mainWindow, visible: true)
                self.sleepControl.setUISurfaceVisible(.mainWindow, visible: true)
                self.sampler.setPowerPageVisible(self.navigation.section == .energy)
                self.refreshUsageReport()
            }
        })
    }

    private func showMainWindow(_ window: NSWindow) {
        cancelPendingMemoryReclaim()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        sampler.start()
        sampler.setReadingSurface(.mainWindow, visible: true)
        sleepControl.setUISurfaceVisible(.mainWindow, visible: true)
        sampler.setPowerPageVisible(navigation.section == .energy)
        refreshUsageReport()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func presentNativeMainWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 940, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = Self.mainWindowIdentifier
        window.title = AppBrand.displayName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentMinSize = NSSize(width: 840, height: 580)
        // ARC 强引用由 willCloseNotification 主动清零释放，必须设为 false 避免 AppKit 重复 release 崩溃；
        // 清空 contentViewController 与 self.mainWindow 后 NSWindow 会立即 deinit。
        window.isReleasedWhenClosed = false
        window.delegate = self
        if !window.setFrameUsingName("BatteryArchiveMainWindow") {
            window.center()
        }
        window.setFrameAutosaveName("BatteryArchiveMainWindow")
        window.contentViewController = NSHostingController(rootView: mainWindowContent())
        mainWindow = window
        observeMainWindowLifecycle(window)
        showMainWindow(window)
    }

    /// 浮窗跳转入口：零延迟瞬时切入主窗口（用交接守卫避免中途掉出前台或触发空闲回收）。
    func openMainWindowFromPopover() {
        cancelPendingMemoryReclaim()
        isOpeningMainWindowFromPopover = true
        defer { isOpeningMainWindowFromPopover = false }
        if statusPanel.isShown {
            statusPanel.close()
        }
        presentMainWindow()
        // statusPanel.close() 同步触发的 handleStatusPanelDidClose 因交接守卫跳过了撤销 .statusPopover；
        // 此刻 .mainWindow 已登记可见，补清 .statusPopover 防止表面集合泄漏。
        if !statusPanel.isShown {
            sampler.setReadingSurface(.statusPopover, visible: false)
            sleepControl.setUISurfaceVisible(.statusPopover, visible: false)
        }
    }

    @objc private func openBatterySettingsFromMenu(_ sender: Any?) {
        sampler.openBatterySettings()
    }

    @objc private func showAbout(_ sender: Any?) {
        navigation.go(.about)
        if statusPanel.isShown {
            openMainWindowFromPopover()
        } else {
            presentMainWindow()
        }
    }

    @objc private func checkForUpdatesFromMenu(_ sender: Any?) {
        showAbout(sender)
        Task { @MainActor [weak self] in
            await self?.updateChecker.checkForUpdates(userInitiated: true)
        }
    }

    // MARK: - 开机自启动（与设置页共用 LoginItemState）

    @objc private func toggleLoginItem(_ sender: Any?) {
        loginItem.refresh()
        if let message = loginItem.setEnabled(!loginItem.isOn) {
            let alert = NSAlert()
            alert.messageText = L("开机自启动设置失败")
            alert.informativeText = "\(message)\n" + Lf("若系统要求批准，请在「系统设置 → 通用 → 登录项」中允许%@。", AppBrand.displayName)
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    // MARK: - 状态栏悬浮面板

    private func makeStatusPanelRootView() -> PopoverTopPinnedHost<AnyView> {
        let popoverView = StatusPopover(
            sampler: sampler,
            sleepControl: sleepControl,
            uiState: popoverUIState,
            requestOpenMainWindow: { [weak self] destination in
                self?.navigation.go(destination)
                self?.openMainWindowFromPopover()
            }
        )
        .environment(usageReport)
        return PopoverTopPinnedHost(content: AnyView(popoverView)) { [weak self] newHeight in
            self?.statusPanel.updateHeight(newHeight)
        }
    }

    @objc func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        statusPanel.toggle(relativeTo: button) {
            makeStatusPanelRootView()
        }
    }

    private func handleStatusPanelWillShow() {
        cancelPendingMemoryReclaim()
        popoverUIState.resetCollapsed()
        sampler.setReadingSurface(.statusPopover, visible: true)
        sleepControl.setUISurfaceVisible(.statusPopover, visible: true)
        // 同步刷新一次外接屏/机盖快照，确保浮窗初高与首帧抽屉布局在打开瞬间就准确，杜绝异步 refresh 触发二次跳高。
        sleepControl.refreshEnvironment()
        usageReport.refreshTodayTotalOnly(live: sampler.liveUsageBuckets())
        Task { await sleepControl.refresh(refreshEnvironment: false) }
    }

    private func handleStatusPanelDidClose() {
        popoverUIState.resetCollapsed()
        if !isOpeningMainWindowFromPopover {
            sampler.setReadingSurface(.statusPopover, visible: false)
            sleepControl.setUISurfaceVisible(.statusPopover, visible: false)
        }
        if hasDeferredTitleUpdate || sleepControl.menuBarIndicator != lastRenderState?.indicator {
            hasDeferredTitleUpdate = false
            refreshTitle(force: true)
        }
        if !isOpeningMainWindowFromPopover {
            scheduleDeepIdleTeardownIfIdle()
        }
    }

    /// 更新状态栏图像（苹果控制中心级模板渲染，定位为系统电池图标旁的伴侣读数：仅百分比 / 百分比与功耗）。
    ///
    /// 采用静态绘制 `NSImage` + `NSStatusItem.variableLength`：
    /// - 12pt .medium 等宽数字 + CoreText 光学居中，对齐系统官方电池百分比；
    /// - 百分比文字始终保持单色原生混合；
    /// - 零 `NSTextField` 子视图布局重排，空闲 CPU 保持 0%。
    private func refreshTitle(force: Bool = false) {
        let level = BatteryLevelPresentation.percent(sampler.currentLevel)
        let desiredIndicator = sleepControl.menuBarIndicator

        guard let button = statusItem?.button else { return }

        let livePower = resolvedMenuBarPower()
        let desiredPower: (available: Bool, watts: Double, sign: MenuBarPowerSign) =
            menuBarAppearance.style == .percentageOnly ? (false, 0, .unsigned) : livePower

        // 动态 Tooltip 与图标渲染门控解耦：
        // 无论「仅百分比」还是「仅功耗」，悬停均可一眼看到完整电量、功耗与休眠控制倒计时。
        let nextToolTip = Self.menuBarToolTip(
            levelKnown: sampler.currentLevelKnown,
            levelPercent: level,
            powerAvailable: livePower.available,
            wattage: livePower.watts,
            powerSign: livePower.sign,
            indicator: desiredIndicator,
            session: sleepControl.activeSession,
            uptime: sleepControl.currentUptime,
            nowDate: sleepControl.currentDate
        )
        if button.toolTip != nextToolTip {
            button.toolTip = nextToolTip
        }

        let desiredState = MenuBarRenderState(
            style: menuBarAppearance.style,
            sourceKnown: sampler.currentLevelKnown,
            levelPercent: level,
            powerAvailable: desiredPower.available,
            wattage: desiredPower.watts,
            powerSign: desiredPower.sign,
            indicator: desiredIndicator
        )

        guard force || desiredState != lastRenderState else { return }

        // 浮窗打开期间禁止变更状态栏宽度（右对齐状态栏宽度变化会使锚定位置错位）：
        // 功率区已采用定宽槽位，浮窗打开时可实时同步最新功率；仅休眠指示微标或跨档宽度变化延迟到浮窗关闭后生效。
        let isPanelOpen = statusPanel.isShown
        var renderState = desiredState
        if isPanelOpen, let previousState = lastRenderState {
            if desiredState.indicator != previousState.indicator {
                hasDeferredTitleUpdate = true
                renderState = desiredState.withIndicator(previousState.indicator)
            }
            let previousWidth = MenuBarIconRenderer.measureLayout(for: previousState).totalWidth
            let nextWidth = MenuBarIconRenderer.measureLayout(for: renderState).totalWidth
            if abs(previousWidth - nextWidth) > 0.5 {
                hasDeferredTitleUpdate = true
                return
            }
            guard force || renderState != previousState else { return }
        }

        lastRenderState = renderState
        let layout = MenuBarIconRenderer.measureLayout(for: renderState)
        let image = MenuBarIconRenderer.renderImage(for: renderState)
        if isPanelOpen {
            // 浮窗打开期间按钮保持 highlight(true)；在禁用隐式动画的同一事务内重置高亮与图像，
            // 避免 AppKit 缓存高亮态旧图直到收起浮窗取消高亮才重绘。
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            button.highlight(false)
            button.image = image
            button.highlight(true)
            button.needsDisplay = true
            button.layer?.setNeedsDisplay()
            CATransaction.commit()
        } else {
            button.image = image
            hasDeferredTitleUpdate = false
        }
        closedLidDotOverlay?.update(imageSize: image.size, dotRectInImage: layout.closedLidDotRect)
        button.setAccessibilityValue(renderState.accessibilityText)
    }

    private func resolvedMenuBarPower() -> (available: Bool, watts: Double, sign: MenuBarPowerSign) {
        if sampler.currentSourceKnown && sampler.currentExternalConnected && sampler.currentIsCharging {
            if sampler.currentBatteryPowerAvailable && sampler.currentBatteryPower > 0 {
                return (true, sampler.currentBatteryPower, .charging)
            }
            if sampler.currentAdapterInputAvailable && sampler.currentAdapterInputPower > 0 {
                return (true, sampler.currentAdapterInputPower, .charging)
            }
            return (false, 0, .charging)
        }
        if sampler.currentSourceKnown && !sampler.currentExternalConnected {
            if sampler.currentPowerAvailable {
                return (true, sampler.currentWattage, .discharging)
            }
            if sampler.currentBatteryPowerAvailable {
                return (true, sampler.currentBatteryPower, .discharging)
            }
            return (false, 0, .discharging)
        }
        return (sampler.currentPowerAvailable, sampler.currentWattage, .unsigned)
    }

    private static func menuBarIndicatorDescription(for indicator: SleepControlController.MenuBarIndicator) -> String? {
        switch indicator {
        case .none: return nil
        case .keepAwake: return L("保持唤醒进行中")
        case .closedLid: return L("合盖不休眠运行中")
        }
    }

    private static func menuBarToolTip(
        levelKnown: Bool,
        levelPercent: Int,
        powerAvailable: Bool,
        wattage: Double,
        powerSign: MenuBarPowerSign,
        indicator: SleepControlController.MenuBarIndicator,
        session: SleepControlController.Session?,
        uptime: TimeInterval,
        nowDate: Date
    ) -> String {
        var parts: [String] = [AppBrand.displayName]
        if levelKnown {
            parts.append(Lf("电量 %d%%", min(100, max(0, levelPercent))))
        }
        if powerAvailable, wattage.isFinite, wattage >= 0 {
            let tenths = Int((wattage * 10.0).rounded())
            let formatted = String(format: "%.1fW", Double(tenths) / 10.0)
            if tenths == 0 {
                parts.append(Lf("功耗 %@", "0.0W"))
            } else {
                switch powerSign {
                case .charging: parts.append(Lf("充电 +%@", formatted))
                case .discharging: parts.append(Lf("耗电 -%@", formatted))
                case .unsigned: parts.append(Lf("整机 %@", formatted))
                }
            }
        }
        if let session {
            let timeDetail = session.detailedTimeLabel(at: uptime, nowDate: nowDate)
            parts.append("\(session.activeModeTitle) · \(session.screenBehaviorLabel) · \(timeDetail)")
        } else if let desc = menuBarIndicatorDescription(for: indicator) {
            parts.append(desc)
        }
        return parts.joined(separator: " · ")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard sleepControl.needsTerminationCleanup else { return .terminateNow }
        Task { @MainActor [weak self] in
            await self?.sleepControl.prepareForTermination(timeout: 2.0)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelPendingMemoryReclaim()
        sleepControl.releaseLocalResourcesSynchronously()
        sampler.stop()
        // stop 触发的最后一次 async 落盘必须赶在进程结束前完成：
        // 串行队列排空后再放行终止，防止退出丢 usage-history/journal 尾行
        DataStore.shared.flushNow()
        if let o = observer {
            NotificationCenter.default.removeObserver(o)
        }
        if let o = sleepControlObserver {
            NotificationCenter.default.removeObserver(o)
        }
        if let o = loginItemActivationObserver {
            NotificationCenter.default.removeObserver(o)
        }
        if let o = usageObserver { NotificationCenter.default.removeObserver(o) }
        if let o = timeZoneObserver { NotificationCenter.default.removeObserver(o) }
        if let o = clockDidChangeObserver { NotificationCenter.default.removeObserver(o) }
        if let o = languageObserver { NotificationCenter.default.removeObserver(o) }
        clearMainWindowObservers()
        statusPanel.invalidate()
        mainWindow?.delegate = nil
        mainWindow?.contentViewController = nil
        mainWindow = nil
    }
}

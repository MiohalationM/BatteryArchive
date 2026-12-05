import SwiftUI
import AppKit
import QuartzCore
import Darwin
import TelemetryCore

@main
@MainActor
enum BatteryArchiveApp {
    private static var retainedDelegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// AppDelegate — 状态栏（左键 Popover / 右键菜单）、开机自启与按需窗口生命周期管理。
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("BatteryArchiveMainWindow")

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var aboutWindow: NSWindow?
    private var aboutWindowObserver: NSObjectProtocol?
    private var observer: NSObjectProtocol?
    private var sleepControlObserver: NSObjectProtocol?
    private var loginItemActivationObserver: NSObjectProtocol?
    private var usageObserver: NSObjectProtocol?
    private var timeZoneObserver: NSObjectProtocol?
    private var mainWindowObservers: [NSObjectProtocol] = []
    private var mainWindow: NSWindow?
    private var reclaimMemoryTask: Task<Void, Never>?
    // refreshTitle 门控：文字、低电量态与休眠控制激活态都没变时跳过（title/length 赋值会触发菜单栏重排）
    private var lastTitleText: String?
    private var lastTitleLowBattery = false
    private var lastTitleIndicator: SleepControlController.MenuBarIndicator = .none
    private var isPopoverOpen = false
    private var lastPopoverHeight: CGFloat = 0
    private var popoverChromeHeight: CGFloat = 0
    private var popoverResizeGeneration: UInt64 = 0

    let sampler = PowerSampler()
    let sleepControl: SleepControlController
    let usageReport = UsageReportModel()
    let navigation = ProductNavigation()
    /// 开机自启动共享状态：右键菜单与设置页 Toggle 共用，禁止两套逻辑漂移
    let loginItem = LoginItemState()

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
                self.refreshUsageReport()
            }
        }
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.usageReport.syncSystemTimeZoneIfFollowing()
                if self.sampler.isForegroundReadingActive {
                    self.refreshUsageReport()
                }
            }
        }
        loginItem.refresh()

        // 通知设置初始化：只查询授权状态、绝不请求权限（策略见 NotificationManager）
        NotificationManager.shared.attachSystemPresentationDelegate()
        Task { @MainActor in
            await NotificationManager.shared.start()
        }

        // 应用重新激活后刷新系统设置中的真实状态。通知路径只查询授权，绝不请求权限。
        loginItemActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.loginItem.refresh()
                Task { @MainActor in
                    await NotificationManager.shared.refreshAuthorization()
                }
            }
        }

        // 初始用 variableLength，后续在 refreshTitle 中改为固定值
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem

        if let button = statusItem.button {
            button.title = "—"
            button.image = nil
            button.font = NSFont.menuBarFont(ofSize: 0)
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            // 左键弹 Popover，右键弹菜单（在 statusItemClicked 中按事件类型分流）
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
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

        // 检查上次异常退出或重启残留的合盖恢复状态（仅在有标记且磁盘已装 Helper 时查询）
        Task { @MainActor [weak self] in
            await self?.sleepControl.checkPreviousSessionRecoveryOnLaunch()
        }

        // 仅保留轻量 NSPopover 外壳，按需打开时才挂载 SwiftUI 视图树，关闭后立即销毁释放内存
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentSize = NSSize(width: 312, height: 310)
        self.popover = popover

        // 启动时 sampler.start() 已同步完成首次读数，立即刷新状态栏；1 秒后保底再同步一次。
        refreshTitle()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshTitle()
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: AppBrand.displayName)
        let aboutItem = appMenu.addItem(
            withTitle: "关于 \(AppBrand.displayName)",
            action: #selector(showAbout(_:)),
            keyEquivalent: ""
        )
        aboutItem.target = self
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(
            withTitle: "设置…",
            action: #selector(openSettingsFromMenu(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "隐藏 \(AppBrand.displayName)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthersItem = appMenu.addItem(
            withTitle: "隐藏其他",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: "全部显示",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "退出 \(AppBrand.displayName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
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

    private func releaseIdleUICachesAndReclaimMemory() {
        guard !sampler.isForegroundReadingActive else { return }
        usageReport.releaseDetailedCache()
        cancelPendingMemoryReclaim()
        reclaimMemoryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, !self.sampler.isForegroundReadingActive else { return }
            self.reclaimMemoryTask = nil
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }

    // MARK: - 状态栏点击分流（左键 Popover / 右键菜单）

    @objc func statusItemClicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }
        switch event.type {
        case .rightMouseUp, .rightMouseDown:
            guard let item = statusItem else { return }
            // 临时挂载菜单让系统显示它，显示完移除，恢复左键 Popover 行为
            item.menu = buildStatusMenu()
            item.button?.performClick(nil)
            item.menu = nil
        default:
            // Option+左键直达主窗口，普通左键切换轻量 Popover
            if event.modifierFlags.contains(.option) {
                popover?.performClose(nil)
                presentMainWindow()
            } else {
                togglePopover(sender)
            }
        }
    }

    private func buildStatusMenu() -> NSMenu {
        self.loginItem.refresh()
        let menu = NSMenu()

        // 主窗口由 AppDelegate 按需创建，关闭时彻底释放视图树
        let openItem = menu.addItem(withTitle: "打开主窗口", action: #selector(openMainWindowFromMenu(_:)), keyEquivalent: "")
        openItem.target = self

        menu.addItem(.separator())

        if let session = sleepControl.activeSession {
            let statusRow = menu.addItem(
                withTitle: "休眠控制：\(session.statusLabel(at: sleepControl.currentUptime))",
                action: nil,
                keyEquivalent: ""
            )
            statusRow.isEnabled = false
            let stopItem = menu.addItem(
                withTitle: "停止休眠控制",
                action: #selector(stopSleepControlFromMenu(_:)),
                keyEquivalent: ""
            )
            stopItem.target = self
        } else {
            let quickMode = sleepControl.preferences.defaultQuickMode
            let quickDuration = sleepControl.preferences.defaultDuration
            let quickItem = menu.addItem(
                withTitle: "快速开启：\(quickMode.shortLabel)（\(quickDuration.shortLabel)）",
                action: #selector(quickStartSleepControlFromMenu(_:)),
                keyEquivalent: ""
            )
            quickItem.target = self
        }

        menu.addItem(.separator())

        let loginItem = menu.addItem(withTitle: "开机自启动", action: #selector(toggleLoginItem(_:)), keyEquivalent: "")
        loginItem.target = self
        // 与设置页 Toggle 共用同一 LoginItemState；requiresApproval 不得假装已开启
        if self.loginItem.isOn {
            loginItem.state = .on
        } else {
            loginItem.state = .off
            if self.loginItem.needsApproval {
                loginItem.title = "开机自启动（需要在系统设置中允许）"
            }
        }

        menu.addItem(.separator())

        let settingsItem = menu.addItem(withTitle: "系统电池设置…", action: #selector(openBatterySettingsFromMenu(_:)), keyEquivalent: "")
        settingsItem.target = self

        let aboutItem = menu.addItem(withTitle: "关于 \(AppBrand.displayName)", action: #selector(showAbout(_:)), keyEquivalent: "")
        aboutItem.target = self

        menu.addItem(.separator())

        // target 为 nil 走响应链，最终由 NSApplication 处理 terminate
        menu.addItem(withTitle: "退出 \(AppBrand.displayName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    @objc private func openMainWindowFromMenu(_ sender: Any?) {
        presentMainWindow()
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

    /// 状态栏菜单与 Popover 共用：已显示则前置，最小化则还原，否则按需创建原生主窗口。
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
            presentNativeMainWindow()
        }
    }

    private func clearMainWindowObservers() {
        let center = NotificationCenter.default
        for token in mainWindowObservers {
            center.removeObserver(token)
        }
        mainWindowObservers.removeAll(keepingCapacity: false)
    }

    private func clearAboutWindowObserver() {
        if let token = aboutWindowObserver {
            NotificationCenter.default.removeObserver(token)
            aboutWindowObserver = nil
        }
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
                window?.contentViewController = nil
                if self.mainWindow === window {
                    self.mainWindow = nil
                }
                NSApp.setActivationPolicy(.accessory)
                self.releaseIdleUICachesAndReclaimMemory()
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
                self.releaseIdleUICachesAndReclaimMemory()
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
        if !window.setFrameUsingName("BatteryArchiveMainWindow") {
            window.center()
        }
        window.setFrameAutosaveName("BatteryArchiveMainWindow")
        window.contentViewController = NSHostingController(rootView: mainWindowContent())
        mainWindow = window
        observeMainWindowLifecycle(window)
        showMainWindow(window)
    }

    /// Popover 跳转入口：先收起弹窗再呈现主窗口（同一权威路径）
    func openMainWindowFromPopover() {
        cancelPendingMemoryReclaim()
        popover?.performClose(nil)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            self?.presentMainWindow()
        }
    }

    @objc private func openBatterySettingsFromMenu(_ sender: Any?) {
        sampler.openBatterySettings()
    }

    @objc private func showAbout(_ sender: Any?) {
        cancelPendingMemoryReclaim()
        NSApp.activate(ignoringOtherApps: true)
        if aboutWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 380, height: 240),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "关于 \(AppBrand.displayName)"
            // 同主窗口：由 ARC 强引用配合 willCloseNotification 清零实现安全释放
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: AboutPanelView())
            window.center()
            aboutWindow = window
            clearAboutWindowObserver()
            aboutWindowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.clearAboutWindowObserver()
                    window?.contentViewController = nil
                    if self.aboutWindow === window {
                        self.aboutWindow = nil
                    }
                    self.releaseIdleUICachesAndReclaimMemory()
                }
            }
        }
        aboutWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - 开机自启动（与设置页共用 LoginItemState）

    @objc private func toggleLoginItem(_ sender: Any?) {
        loginItem.refresh()
        if let message = loginItem.setEnabled(!loginItem.isOn) {
            let alert = NSAlert()
            alert.messageText = "开机自启动设置失败"
            alert.informativeText = "\(message)\n若系统要求批准，请在「系统设置 → 通用 → 登录项」中允许\(AppBrand.displayName)。"
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    // MARK: - Popover

    @objc func togglePopover(_ sender: Any?) {
        guard let popover = popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            cancelPendingMemoryReclaim()
            sleepControl.setUISurfaceVisible(.statusPopover, visible: true)
            // 同步刷新一次外接屏/机盖快照，确保弹窗初高与首帧抽屉布局在打开瞬间就准确，杜绝异步 refresh 触发二次跳高。
            sleepControl.refreshEnvironment()
            let popoverView = StatusPopover(
                sampler: sampler,
                sleepControl: sleepControl,
                requestOpenMainWindow: { [weak self] destination in
                    self?.navigation.go(destination)
                    self?.openMainWindowFromPopover()
                }
            )
            .environment(usageReport)

            // 复用单一顶对齐宿主 NSHostingController：先取自然初高再关闭自动 sizingOptions，
            // 既避免打开 Popover 时构建双份 SwiftUI 视图树，又确保展开/收起时顶栏零垂直位移。
            let hostedRoot = PopoverTopPinnedHost(content: popoverView) { [weak self] newHeight in
                self?.updatePopoverHeight(newHeight)
            }
            let popoverController = NSHostingController(rootView: hostedRoot)
            let initialHeight = max(310, ceil(popoverController.view.fittingSize.height))
            lastPopoverHeight = initialHeight
            popoverResizeGeneration &+= 1

            popoverController.sizingOptions = []
            popover.animates = true
            popover.contentViewController = popoverController
            popover.contentSize = NSSize(width: 312, height: initialHeight)
            isPopoverOpen = true
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if let window = popover.contentViewController?.view.window {
                popoverChromeHeight = max(0, window.frame.height - initialHeight)
                window.makeKey()
            }
        }
    }

    private func updatePopoverHeight(_ newHeight: CGFloat) {
        let clamped = max(240, ceil(newHeight))
        // 2pt 死区过滤文本重排产生的 1pt 次像素微抖，避免中途打断正在进行的缩放动画。
        guard abs(clamped - lastPopoverHeight) >= 2.0 else { return }
        lastPopoverHeight = clamped
        guard let popover else { return }
        let target = NSSize(width: 312, height: clamped)
        guard popover.isShown, let window = popover.contentViewController?.view.window else {
            popover.contentSize = target
            return
        }

        popoverResizeGeneration &+= 1
        let resizeGen = popoverResizeGeneration

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let savedAnimates = popover.animates
            popover.animates = false
            popover.contentSize = target
            popover.animates = savedAnimates
            return
        }

        // 用绝对目标高度（clamped + popoverChromeHeight）配合固定顶边（topY = frame.maxY），
        // 即使动画中途快速连续点击展开/收起也绝不累计误差；同时关闭 allowsImplicitAnimation 杜绝双动画抽动。
        let topY = window.frame.maxY
        var nextFrame = window.frame
        nextFrame.size.height = clamped + popoverChromeHeight
        nextFrame.origin.y = topY - nextFrame.size.height

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = PopoverMotion.drawerDuration
            context.timingFunction = CAMediaTimingFunction(
                controlPoints: PopoverMotion.timingPoints.0,
                PopoverMotion.timingPoints.1,
                PopoverMotion.timingPoints.2,
                PopoverMotion.timingPoints.3
            )
            context.allowsImplicitAnimation = false
            window.animator().setFrame(nextFrame, display: false)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      self.popoverResizeGeneration == resizeGen,
                      let popover = self.popover,
                      popover.isShown
                else { return }
                let savedAnimates = popover.animates
                popover.animates = false
                popover.contentSize = target
                popover.animates = savedAnimates
            }
        })
    }

    func popoverWillShow(_ notification: Notification) {
        cancelPendingMemoryReclaim()
        isPopoverOpen = true
        sampler.setReadingSurface(.statusPopover, visible: true)
        sleepControl.setUISurfaceVisible(.statusPopover, visible: true)
        refreshUsageReport()
        Task { await sleepControl.refresh() }
    }

    func popoverDidClose(_ notification: Notification) {
        isPopoverOpen = false
        popoverResizeGeneration &+= 1
        sampler.setReadingSurface(.statusPopover, visible: false)
        sleepControl.setUISurfaceVisible(.statusPopover, visible: false)
        popover?.contentViewController = nil
        refreshTitle(force: true)
        releaseIdleUICachesAndReclaimMemory()
    }

    /// 更新状态栏文字（跟随系统逻辑：纯百分比，不显示预估时间）
    /// 低电量（≤20% 且未充电）时文字变红。
    ///
    /// 宽度控制：button.attributedTitle + 固定 statusItem.length（NSAttributedString 精确测宽 + ceil + 2pt）。
    /// 不再用 NSTextField 子视图方案——macOS 27 上 NSTextField 嵌入 NSStatusBarButton
    /// 会触发 AppKit 布局引擎持续重排，造成明显的空闲 CPU 占用。
    private func refreshTitle(force: Bool = false) {
        let level = BatteryLevelPresentation.percent(sampler.currentLevel)
        let text = sampler.currentSourceKnown ? "\(level)%" : "—"
        let lowBattery = sampler.currentSourceKnown && level <= 20 && !sampler.currentExternalConnected
        let desiredIndicator = sleepControl.menuBarIndicator

        // Popover 打开期间禁止变更状态栏图标与 statusItem.length（右对齐状态栏宽度变化会把锚定中的
        // NSPopover 横向推偏）；等 popoverDidClose 关闭后再一次性同步最新图标与精确宽度。
        let effectiveIndicator = isPopoverOpen ? lastTitleIndicator : desiredIndicator

        // 内容、低电量与休眠控制激活态均未变时跳过：title/length 赋值会触发菜单栏重排
        guard force
            || text != lastTitleText
            || lowBattery != lastTitleLowBattery
            || effectiveIndicator != lastTitleIndicator
        else { return }
        lastTitleText = text
        lastTitleLowBattery = lowBattery
        lastTitleIndicator = effectiveIndicator

        guard let button = statusItem?.button else { return }
        let font = NSFont.menuBarFont(ofSize: 0)
        // 低电量变红；labelColor 为动态色，自动跟随系统深浅模式
        let color: NSColor = lowBattery ? .systemRed : .labelColor

        let attributed = NSMutableAttributedString()
        if let symbolAttachment = Self.menuBarIndicatorAttachment(for: effectiveIndicator, font: font) {
            attributed.append(NSAttributedString(attachment: symbolAttachment))
            attributed.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        attributed.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))

        button.attributedTitle = attributed
        button.toolTip = Self.menuBarToolTip(for: desiredIndicator)
        if !isPopoverOpen {
            // 精确宽度：attributed size（含字体与前置图标）→ ceil 防小数裁切 + 2pt 余量防 % 边缘被裁
            let width = ceil(attributed.size().width) + 2
            statusItem?.length = width
        }
    }

    private static func menuBarIndicatorAttachment(
        for indicator: SleepControlController.MenuBarIndicator,
        font: NSFont
    ) -> NSTextAttachment? {
        let symbolName: String
        let tintColor: NSColor?
        switch indicator {
        case .none:
            return nil
        case .keepAwake:
            symbolName = "cup.and.saucer.fill"
            tintColor = nil
        case .closedLid:
            symbolName = "laptopcomputer"
            tintColor = .systemOrange
        }

        let baseConfig = NSImage.SymbolConfiguration(pointSize: max(11, font.pointSize - 1.5), weight: .semibold)
        let config: NSImage.SymbolConfiguration = if let tintColor {
            baseConfig.applying(NSImage.SymbolConfiguration(paletteColors: [tintColor]))
        } else {
            baseConfig
        }
        guard let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: menuBarToolTip(for: indicator))?
            .withSymbolConfiguration(config) else {
            return nil
        }
        image.isTemplate = (tintColor == nil)
        let attachment = NSTextAttachment()
        attachment.image = image
        let yOffset = (font.capHeight - image.size.height) / 2.0
        attachment.bounds = CGRect(x: 0, y: yOffset, width: image.size.width, height: image.size.height)
        return attachment
    }

    private static func menuBarToolTip(for indicator: SleepControlController.MenuBarIndicator) -> String? {
        switch indicator {
        case .none: return nil
        case .keepAwake: return "\(AppBrand.displayName) · 保持唤醒进行中"
        case .closedLid: return "\(AppBrand.displayName) · 合盖继续运行中（请留意散热）"
        }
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
        clearMainWindowObservers()
        clearAboutWindowObserver()
    }
}

/// 将 Popover 内容严格锚定在窗口顶部（`alignment: .top`），避免 `NSPopover` 高度变化时
/// AppKit 底部原点坐标变化导致顶栏与展开箭头垂直飞动。
struct PopoverTopPinnedHost<Content: View>: View {
    let content: Content
    let onHeightChange: @MainActor (CGFloat) -> Void

    var body: some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 312, maxWidth: 312, maxHeight: .infinity, alignment: .top)
            .clipped()
            .onPreferenceChange(PopoverContentHeightKey.self) { height in
                guard height > 100 else { return }
                onHeightChange(height)
            }
    }
}

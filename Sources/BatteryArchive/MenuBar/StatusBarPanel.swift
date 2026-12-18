import AppKit
import QuartzCore
import SwiftUI

/// 状态栏悬浮面板的尺寸、间距与圆角令牌（对齐 macOS 控制中心与原生系统电池浮窗）。
enum StatusBarPanelLayout {
    static let width: CGFloat = 312
    static let minInitialHeight: CGFloat = 310
    static let minResizedHeight: CGFloat = 240
    /// 浮窗顶边与菜单栏底边的视觉间距。
    static let topGap: CGFloat = 5
    /// 贴近屏幕边缘时的最小留白，防止靠右状态栏或多屏环境下浮窗越界裁切。
    static let screenEdgeMargin: CGFloat = 8

    static var cornerRadius: CGFloat {
        if #available(macOS 26.0, *) {
            return 18
        }
        return 14
    }
}

/// 纯几何计算：确定浮窗相对状态栏按钮的屏幕位置与抽屉缩放时的锁顶矩形，便于单测全覆盖。
enum StatusBarPanelGeometry {
    /// 计算浮窗相对状态栏按钮的屏幕绝对坐标：
    /// - 水平居中于按钮并严格钳制在当前屏幕 `visibleFrame` 安全边距内；
    /// - 顶边取按钮底边与状态栏窗口底边的较小值再下移 `topGap`，同时兼容刘海屏（按钮在 37pt 菜单栏中居中）与全屏下滑菜单栏；
    /// - 底边受屏幕可见底边留白保护，防止极端矮屏裁切。
    static func panelFrame(
        size: NSSize,
        anchorRect: NSRect,
        anchorWindowRect: NSRect,
        visibleFrame: NSRect,
        topGap: CGFloat = StatusBarPanelLayout.topGap,
        edgeMargin: CGFloat = StatusBarPanelLayout.screenEdgeMargin
    ) -> NSRect {
        let width = ceil(size.width)
        let height = ceil(size.height)

        let minX = visibleFrame.minX + edgeMargin
        let maxX = visibleFrame.maxX - width - edgeMargin
        let centeredX = anchorRect.midX - width / 2.0
        let clampedX: CGFloat = if maxX >= minX {
            min(max(centeredX, minX), maxX)
        } else {
            minX
        }

        let menuBarBottomY = min(anchorRect.minY, anchorWindowRect.minY)
        let desiredTopY = menuBarBottomY - topGap
        let minY = visibleFrame.minY + edgeMargin
        let originY = max(minY, desiredTopY - height)

        return NSRect(
            x: round(clampedX),
            y: round(originY),
            width: width,
            height: height
        )
    }

    /// 抽屉展开/收起时严格锁定初始顶边 `anchoredTopY`，仅让底边向下伸缩，彻底杜绝连续点击累计误差。
    static func resizedFrame(
        currentFrame: NSRect,
        anchoredTopY: CGFloat,
        newHeight: CGFloat,
        visibleFrame: NSRect?,
        edgeMargin: CGFloat = StatusBarPanelLayout.screenEdgeMargin
    ) -> NSRect {
        let height = ceil(newHeight)
        var originY = anchoredTopY - height
        if let visibleFrame {
            let minY = visibleFrame.minY + edgeMargin
            if originY < minY {
                originY = minY
            }
        }
        return NSRect(
            x: currentFrame.origin.x,
            y: round(originY),
            width: currentFrame.size.width,
            height: height
        )
    }
}

/// 无边框、无开关动画的状态栏悬浮面板：
/// - `animationBehavior = .none` 实现零延迟瞬开瞬关（对齐原生控制中心 / 系统电池浮窗）；
/// - `.nonactivatingPanel` 避免打开时抢占当前应用焦点或打断全屏空间，同时允许成为 key 窗口以响应 Esc 与定时输入。
@MainActor
final class StatusBarPanel: NSPanel {
    var onCancel: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // 位置已由 StatusBarPanelGeometry 精确贴齐屏幕与菜单栏，禁止 AppKit 在全屏或多屏下静默偏移。
        frameRect
    }
}

/// macOS 14–15 降级原生磨砂表面：提供 `.popover` 材质、连续圆角与随深浅模式更新的细边框。
@MainActor
private final class VibrancyPanelSurfaceView: NSVisualEffectView {
    init(frame: NSRect, cornerRadius: CGFloat) {
        super.init(frame: frame)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        updateBorderColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderColor()
    }

    private func updateBorderColor() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.10)).cgColor
    }
}

/// 承载 SwiftUI 根视图与系统原生玻璃/磨砂底面的容器控制器：
/// - macOS 26+ 采用 `NSGlassEffectView(.regular)`；macOS 14–15 回退 `NSVisualEffectView(.popover)`；
/// - 挂载前清空 `sizingOptions` 防止 SwiftUI 反向争抢窗口高度，仅在显式测量自然高度时临时启用 `.intrinsicContentSize`。
@MainActor
final class StatusBarPanelSurfaceController<Content: View>: NSViewController {
    private let hostingController: NSHostingController<Content>
    private let cornerRadius: CGFloat

    init(rootView: Content, cornerRadius: CGFloat = StatusBarPanelLayout.cornerRadius) {
        self.hostingController = NSHostingController(rootView: rootView)
        self.cornerRadius = cornerRadius
        super.init(nibName: nil, bundle: nil)
        self.hostingController.sizingOptions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let initialFrame = NSRect(
            x: 0,
            y: 0,
            width: StatusBarPanelLayout.width,
            height: StatusBarPanelLayout.minInitialHeight
        )

        let hostedView = hostingController.view
        hostedView.frame = initialFrame
        hostedView.autoresizingMask = [.width, .height]
        hostedView.wantsLayer = true
        hostedView.layer?.backgroundColor = NSColor.clear.cgColor
        hostedView.layer?.cornerRadius = cornerRadius
        hostedView.layer?.cornerCurve = .continuous
        hostedView.layer?.masksToBounds = true

        addChild(hostingController)

        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: initialFrame)
            glassView.style = .regular
            glassView.cornerRadius = cornerRadius
            glassView.autoresizingMask = [.width, .height]
            // 无边框 NSPanel 成为 key 窗口时，NSGlassEffectView 内部 CABackdropLayer 会扩展到完整矩形边界；
            // 显式裁剪宿主图层为同一连续圆角，防止四角漏出直角灰底/边线，同时保留系统原生圆角投影。
            glassView.wantsLayer = true
            glassView.layer?.cornerRadius = cornerRadius
            glassView.layer?.cornerCurve = .continuous
            glassView.layer?.masksToBounds = true
            glassView.contentView = hostedView
            self.view = glassView
        } else {
            let vibrancyView = VibrancyPanelSurfaceView(frame: initialFrame, cornerRadius: cornerRadius)
            vibrancyView.autoresizingMask = [.width, .height]
            vibrancyView.addSubview(hostedView)
            self.view = vibrancyView
        }
    }

    func measureNaturalHeight() -> CGFloat {
        _ = view
        hostingController.sizingOptions = [.intrinsicContentSize]
        hostingController.view.needsLayout = true
        hostingController.view.layoutSubtreeIfNeeded()
        let height = hostingController.view.fittingSize.height
        hostingController.sizingOptions = []
        return height
    }
}

/// 防止「点击状态栏按钮收起浮窗」时因外部关闭信号（`didResignKey` / 全局点击监听）先于
/// `statusItemClicked` 到达而把同一次点击误判为“重新打开”。
struct StatusBarPanelReboundGuard {
    static let externalCloseSuppressionWindow: TimeInterval = 0.08

    private var lastCloseEventNumber: Int?
    private var lastExternalCloseUptime: TimeInterval?
    private var lastExternalCloseInAnchor = false

    mutating func recordClose(
        eventNumber: Int?,
        isExternalDismiss: Bool,
        pointerInsideAnchor: Bool,
        uptime: TimeInterval
    ) {
        lastCloseEventNumber = eventNumber
        if isExternalDismiss {
            lastExternalCloseUptime = uptime
            lastExternalCloseInAnchor = pointerInsideAnchor
        } else {
            lastExternalCloseUptime = nil
            lastExternalCloseInAnchor = false
        }
    }

    mutating func shouldSuppressReopen(
        currentEventNumber: Int?,
        uptime: TimeInterval
    ) -> Bool {
        defer { reset() }
        if let currentEventNumber,
           let lastCloseEventNumber,
           currentEventNumber == lastCloseEventNumber
        {
            return true
        }
        if lastExternalCloseInAnchor,
           let lastExternalCloseUptime,
           uptime - lastExternalCloseUptime >= 0,
           uptime - lastExternalCloseUptime < Self.externalCloseSuppressionWindow
        {
            return true
        }
        return false
    }

    mutating func reset() {
        lastCloseEventNumber = nil
        lastExternalCloseUptime = nil
        lastExternalCloseInAnchor = false
    }
}

/// 状态栏浮窗生命周期控制器：
/// - 瞬开瞬关（零弹窗进出动画）；
/// - 保留内部抽屉展开/收起时的同频高度平滑动画；
/// - 负责外部点击/Esc/切空间/失焦自动收起、状态栏按钮高亮同步，以及 90 秒深空闲视图树回收。
@MainActor
final class StatusBarPanelController {
    private var panel: StatusBarPanel?
    private var surfaceMeasureHeight: (() -> CGFloat)?
    private weak var anchoredButton: NSStatusBarButton?
    private weak var triggerButton: NSStatusBarButton?
    private var triggerMonitor: Any?
    private var globalMouseMonitor: Any?
    private var localEventMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var activeSpaceObserver: NSObjectProtocol?
    private var screenParamsObserver: NSObjectProtocol?

    private var lastHeight: CGFloat = 0
    private var anchoredTopY: CGFloat = 0
    private var presentationGeneration: UInt64 = 0
    private var resizeGeneration: UInt64 = 0
    private var reboundGuard = StatusBarPanelReboundGuard()

    private(set) var isShown = false
    var onWillShow: (() -> Void)?
    var onDidClose: (() -> Void)?

    /// 绑定状态栏按钮的本地点击拦截器：
    /// 直接在 `NSButtonCell.trackMouse` 之前消费 `.leftMouseDown`（保留 `Cmd+拖拽` 调整图标顺序与右键菜单），
    /// 彻底消除快点时的按钮高亮闪烁、关闭回弹以及失焦竞态。
    func attachTrigger<Content: View>(
        button: NSStatusBarButton,
        onOptionClick: @escaping @MainActor () -> Void,
        makeContent: @escaping @MainActor () -> Content
    ) {
        if let existing = triggerMonitor {
            NSEvent.removeMonitor(existing)
            triggerMonitor = nil
        }
        triggerButton = button

        triggerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            let eventType = event.type
            let eventNumber = event.eventNumber
            let modifierFlags = event.modifierFlags
            let locationInWindow = event.locationInWindow
            let eventWindowNumber = event.windowNumber

            let shouldConsume = MainActor.assumeIsolated { () -> Bool in
                guard let self,
                      let button = self.triggerButton,
                      self.isWindowPoint(locationInWindow, windowNumber: eventWindowNumber, inside: button)
                else {
                    return false
                }
                // Cmd+拖拽用于在系统菜单栏中调整图标位置，原样放行给 AppKit。
                if modifierFlags.contains(.command) {
                    return false
                }
                if eventType == .rightMouseDown {
                    if self.isShown {
                        self.close(isExternalDismiss: false, eventNumber: eventNumber)
                    }
                    return false
                }
                // 普通左键或 Option+左键：消费事件跳过 NSButtonCell.trackMouse，避免高亮倒错与连点抖动。
                if modifierFlags.contains(.option) {
                    onOptionClick()
                } else {
                    self.toggle(relativeTo: button, eventNumber: eventNumber, makeContent: makeContent)
                }
                return true
            }
            return shouldConsume ? nil : event
        }
    }

    func toggle<Content: View>(
        relativeTo button: NSStatusBarButton,
        eventNumber: Int? = nil,
        makeContent: () -> Content
    ) {
        let resolvedEventNumber = eventNumber ?? NSApp.currentEvent?.eventNumber
        if isShown {
            close(isExternalDismiss: false, eventNumber: resolvedEventNumber)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if reboundGuard.shouldSuppressReopen(
            currentEventNumber: resolvedEventNumber,
            uptime: now
        ) {
            return
        }
        show(relativeTo: button, makeContent: makeContent)
    }

    func show<Content: View>(
        relativeTo button: NSStatusBarButton,
        makeContent: () -> Content
    ) {
        guard let buttonWindow = button.window else { return }

        onWillShow?()

        let panel = ensurePanel()
        if panel.contentViewController == nil {
            let surface = StatusBarPanelSurfaceController(rootView: makeContent())
            panel.contentViewController = surface
            surfaceMeasureHeight = { [weak surface] in
                surface?.measureNaturalHeight() ?? StatusBarPanelLayout.minInitialHeight
            }
        }

        let initialHeight = max(
            StatusBarPanelLayout.minInitialHeight,
            ceil(surfaceMeasureHeight?() ?? StatusBarPanelLayout.minInitialHeight)
        )
        lastHeight = initialHeight
        presentationGeneration &+= 1
        resizeGeneration &+= 1

        let anchorRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let anchorWindowRect = buttonWindow.frame
        let screen = buttonWindow.screen
            ?? NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: anchorRect.midX, y: anchorRect.midY)) })
            ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let targetFrame = StatusBarPanelGeometry.panelFrame(
            size: NSSize(width: StatusBarPanelLayout.width, height: initialHeight),
            anchorRect: anchorRect,
            anchorWindowRect: anchorWindowRect,
            visibleFrame: visibleFrame
        )
        anchoredTopY = targetFrame.maxY

        panel.level = NSWindow.Level(
            rawValue: max(NSWindow.Level.statusBar.rawValue, buttonWindow.level.rawValue)
        )
        if panel.frame != targetFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.setFrame(targetFrame, display: false)
            CATransaction.commit()
            panel.invalidateShadow()
        }

        anchoredButton = button
        isShown = true
        installDismissMonitors(for: panel, generation: presentationGeneration)

        // 原子前置并成为 key 窗口（无非活跃->活跃首帧闪烁），且不抢占前台应用激活态。
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        button.highlight(true)
    }

    func close(
        isExternalDismiss: Bool = false,
        pointerLocation: NSPoint? = nil,
        eventNumber: Int? = nil
    ) {
        guard isShown else { return }
        let closeEventNumber: Int?
        if let eventNumber {
            closeEventNumber = eventNumber
        } else if let event = NSApp.currentEvent,
           event.type == .leftMouseDown
            || event.type == .leftMouseUp
            || event.type == .rightMouseDown
            || event.type == .rightMouseUp
        {
            closeEventNumber = event.eventNumber
        } else {
            closeEventNumber = nil
        }

        let effectivePointer = pointerLocation ?? NSEvent.mouseLocation
        let pointerInsideAnchor = isScreenPointInsideAnchor(effectivePointer)
        reboundGuard.recordClose(
            eventNumber: closeEventNumber,
            isExternalDismiss: isExternalDismiss,
            pointerInsideAnchor: pointerInsideAnchor,
            uptime: ProcessInfo.processInfo.systemUptime
        )

        isShown = false
        presentationGeneration &+= 1
        resizeGeneration &+= 1
        removeDismissMonitors()

        panel?.orderOut(nil)
        anchoredButton?.highlight(false)
        anchoredButton = nil

        onDidClose?()
    }

    func updateHeight(_ newHeight: CGFloat) {
        guard isShown, let panel else { return }
        let clamped = max(StatusBarPanelLayout.minResizedHeight, ceil(newHeight))
        // 2pt 死区过滤文本重排产生的 1pt 次像素微抖，避免中途打断正在进行的缩放动画。
        guard abs(clamped - lastHeight) >= 2.0 else { return }
        lastHeight = clamped

        resizeGeneration &+= 1
        let resizeGen = resizeGeneration

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let nextFrame = StatusBarPanelGeometry.resizedFrame(
                currentFrame: panel.frame,
                anchoredTopY: anchoredTopY,
                newHeight: clamped,
                visibleFrame: panel.screen?.visibleFrame
            )
            panel.setFrame(nextFrame, display: true)
            panel.invalidateShadow()
            return
        }

        // 推迟到下一轮 RunLoop（脱离 SwiftUI onPreferenceChange 布局事务）再启动 AppKit 窗口缩放动画，
        // 避免与当前 SwiftUI 事务冲突导致窗口高度卡滞；按代际守卫确保快速连点时只执行最新目标高度。
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      self.isShown,
                      self.resizeGeneration == resizeGen,
                      let panel = self.panel
                else { return }

                let nextFrame = StatusBarPanelGeometry.resizedFrame(
                    currentFrame: panel.frame,
                    anchoredTopY: self.anchoredTopY,
                    newHeight: clamped,
                    visibleFrame: panel.screen?.visibleFrame
                )

                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = PopoverMotion.drawerDuration
                    context.timingFunction = CAMediaTimingFunction(
                        controlPoints: PopoverMotion.timingPoints.0,
                        PopoverMotion.timingPoints.1,
                        PopoverMotion.timingPoints.2,
                        PopoverMotion.timingPoints.3
                    )
                    context.allowsImplicitAnimation = false
                    panel.animator().setFrame(nextFrame, display: true)
                }, completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self,
                              self.isShown,
                              self.resizeGeneration == resizeGen,
                              let panel = self.panel
                        else { return }
                        panel.invalidateShadow()
                    }
                })
            }
        }
    }

    /// 深空闲回收：释放内部 SwiftUI 视图树，保留极轻量的未显示 NSPanel 外壳。
    func releaseContentViewController() {
        guard !isShown else { return }
        panel?.contentViewController = nil
        surfaceMeasureHeight = nil
    }

    /// 进程退出前彻底移除所有事件监听与窗口引用。
    func invalidate() {
        removeDismissMonitors()
        if let monitor = triggerMonitor {
            NSEvent.removeMonitor(monitor)
            triggerMonitor = nil
        }
        triggerButton = nil
        isShown = false
        presentationGeneration &+= 1
        resizeGeneration &+= 1
        anchoredButton?.highlight(false)
        anchoredButton = nil
        panel?.orderOut(nil)
        panel?.onCancel = nil
        panel?.contentViewController = nil
        panel = nil
        surfaceMeasureHeight = nil
    }

    private func ensurePanel() -> StatusBarPanel {
        if let panel { return panel }
        let created = StatusBarPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: StatusBarPanelLayout.width,
                height: StatusBarPanelLayout.minInitialHeight
            )
        )
        created.onCancel = { [weak self] in
            self?.close()
        }
        panel = created
        return created
    }

    private func installDismissMonitors(for panel: StatusBarPanel, generation: UInt64) {
        removeDismissMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            let mouseLocation = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                guard let self,
                      self.isShown,
                      self.presentationGeneration == generation
                else { return }
                // 非激活浮窗下，点击状态栏图标或浮窗自身也可能先触发全局监听：
                // 点击状态栏图标交由触发拦截器统一开关，点击浮窗自身则保持开启。
                if self.isScreenPointInsidePanelOrAnchor(mouseLocation) {
                    return
                }
                self.close(isExternalDismiss: true, pointerLocation: mouseLocation)
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self, weak panel] event in
            let eventType = event.type
            let keyCode: UInt16 = eventType == .keyDown ? event.keyCode : 0
            let locationInWindow = event.locationInWindow
            let eventWindowNumber = event.windowNumber

            let shouldConsume = MainActor.assumeIsolated { () -> Bool in
                guard let self,
                      self.isShown,
                      self.presentationGeneration == generation,
                      let panel
                else { return false }
                if eventType == .keyDown {
                    if keyCode == 53 { // Escape
                        self.close()
                        return true
                    }
                    return false
                }
                if let eventWindow = NSApp.window(withWindowNumber: eventWindowNumber),
                   eventWindow === panel || eventWindow.parent === panel
                {
                    return false
                }
                if self.isWindowPoint(locationInWindow, windowNumber: eventWindowNumber, inside: self.anchoredButton) {
                    return false
                }
                self.close(isExternalDismiss: true)
                return false
            }
            return shouldConsume ? nil : event
        }

        // queue: nil 同步派发 + generation 守卫，杜绝连点时上一轮异步排队的 didResignKey 误关刚打开的新面板。
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.isShown,
                      self.presentationGeneration == generation
                else { return }
                let mouseLocation = NSEvent.mouseLocation
                if self.isScreenPointInsideAnchor(mouseLocation), NSEvent.pressedMouseButtons != 0 {
                    return
                }
                if let event = NSApp.currentEvent, self.isEvent(event, inside: self.anchoredButton) {
                    return
                }
                self.close(isExternalDismiss: true, pointerLocation: mouseLocation)
            }
        }

        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.presentationGeneration == generation else { return }
                self.close()
            }
        }

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.presentationGeneration == generation else { return }
                self.close()
            }
        }
    }

    private func removeDismissMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        if let observer = resignKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            resignKeyObserver = nil
        }
        if let observer = activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            activeSpaceObserver = nil
        }
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParamsObserver = nil
        }
    }

    private func anchorScreenRect(for button: NSStatusBarButton?) -> NSRect? {
        guard let button, let buttonWindow = button.window else { return nil }
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        return buttonWindow.frame.union(buttonRect)
    }

    private func isScreenPointInsideAnchor(_ point: NSPoint) -> Bool {
        anchorScreenRect(for: anchoredButton)?.contains(point) ?? false
    }

    private func isScreenPointInsidePanelOrAnchor(_ point: NSPoint) -> Bool {
        if panel?.frame.contains(point) == true {
            return true
        }
        return isScreenPointInsideAnchor(point)
    }

    private func isEvent(_ event: NSEvent, inside button: NSStatusBarButton?) -> Bool {
        isWindowPoint(event.locationInWindow, windowNumber: event.windowNumber, inside: button)
    }

    private func isWindowPoint(
        _ locationInWindow: NSPoint,
        windowNumber: Int,
        inside button: NSStatusBarButton?
    ) -> Bool {
        guard let button, let buttonWindow = button.window, buttonWindow.windowNumber == windowNumber else {
            return false
        }
        let point = button.convert(locationInWindow, from: nil)
        return button.bounds.contains(point) || buttonWindow.contentView?.bounds.contains(locationInWindow) == true
    }
}

/// 将状态栏浮窗内容严格锚定在窗口顶部（`minHeight: 0, maxHeight: .infinity, alignment: .top`）：
/// 必须显式指定 `minHeight: 0`，否则展开瞬间内容高于尚未缩放完成的 `NSHostingView` 时，
/// AppKit 会将超出高度的根视图垂直居中，导致顶栏与主行瞬间上跳 `-ΔH/2`（呈现“往上展开”）。
struct PopoverTopPinnedHost<Content: View>: View {
    let content: Content
    let onHeightChange: @MainActor (CGFloat) -> Void

    var body: some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .frame(
                minWidth: StatusBarPanelLayout.width,
                maxWidth: StatusBarPanelLayout.width,
                minHeight: 0,
                maxHeight: .infinity,
                alignment: .top
            )
            .clipped()
            .onPreferenceChange(PopoverContentHeightKey.self) { height in
                guard height > 100 else { return }
                onHeightChange(height)
            }
    }
}

import AppKit
import SwiftUI
import Testing
@testable import BatteryArchive

@Suite struct StatusBarPanelTests {
    @Test func centersHorizontallyAndPlacesTopGapBelowMenuBar() {
        let visibleFrame = NSRect(x: 0, y: 70, width: 1470, height: 849) // M5 Air 13" 类可见区（顶部 37pt 刘海栏）
        let anchorWindowRect = NSRect(x: 1120, y: 919, width: 42, height: 37)
        // 刘海屏菜单栏中 NSStatusBarButton 往往垂直居中于 37pt 菜单栏内，按钮 minY 高于菜单栏底边
        let anchorRect = NSRect(x: 1120, y: 926, width: 42, height: 23)

        let frame = StatusBarPanelGeometry.panelFrame(
            size: NSSize(width: 312, height: 340),
            anchorRect: anchorRect,
            anchorWindowRect: anchorWindowRect,
            visibleFrame: visibleFrame
        )

        // 按钮中线 1141 -> 左边 1141 - 156 = 985，未越界
        #expect(frame.origin.x == 985)
        // 必须锚定在菜单栏底边 919 下方 5pt（914），不可贴到按钮底边 926 导致压进菜单栏
        #expect(frame.maxY == 914)
        #expect(frame.origin.y == 574)
        #expect(frame.size == NSSize(width: 312, height: 340))
    }

    @Test func clampsRightAndLeftEdgesIncludingSecondaryDisplayCoordinates() {
        // 右侧外接屏或负坐标副屏
        let secondaryVisible = NSRect(x: -1920, y: 0, width: 1920, height: 1055)

        // 靠近屏幕最右侧的状态栏图标
        let rightAnchor = NSRect(x: -40, y: 1055, width: 32, height: 25)
        let rightFrame = StatusBarPanelGeometry.panelFrame(
            size: NSSize(width: 312, height: 320),
            anchorRect: rightAnchor,
            anchorWindowRect: rightAnchor,
            visibleFrame: secondaryVisible
        )
        #expect(rightFrame.maxX == secondaryVisible.maxX - StatusBarPanelLayout.screenEdgeMargin)
        #expect(rightFrame.maxY == 1050)

        // 靠近屏幕最左侧的极端锚点
        let leftAnchor = NSRect(x: -1910, y: 1055, width: 30, height: 25)
        let leftFrame = StatusBarPanelGeometry.panelFrame(
            size: NSSize(width: 312, height: 320),
            anchorRect: leftAnchor,
            anchorWindowRect: leftAnchor,
            visibleFrame: secondaryVisible
        )
        #expect(leftFrame.minX == secondaryVisible.minX + StatusBarPanelLayout.screenEdgeMargin)
    }

    @Test func anchorsBelowSlidDownFullScreenMenuBar() {
        // 全屏空间下菜单栏隐藏，visibleFrame.maxY == screen.maxY，但下滑后的 NSStatusBarWindow 位于顶部 24pt
        let fullScreenVisible = NSRect(x: 0, y: 0, width: 1470, height: 956)
        let slidDownBarWindow = NSRect(x: 1200, y: 932, width: 44, height: 24)
        let frame = StatusBarPanelGeometry.panelFrame(
            size: NSSize(width: 312, height: 330),
            anchorRect: slidDownBarWindow,
            anchorWindowRect: slidDownBarWindow,
            visibleFrame: fullScreenVisible
        )
        #expect(frame.maxY == 927)
        #expect(frame.origin.y == 597)
    }

    @Test func resizedFrameLocksAnchoredTopAcrossDrawerToggleCycles() {
        let visibleFrame = NSRect(x: 0, y: 70, width: 1470, height: 849)
        let initial = NSRect(x: 985, y: 574, width: 312, height: 340) // maxY = 914
        let anchoredTopY = initial.maxY

        // 展开抽屉（+220pt）
        let expanded = StatusBarPanelGeometry.resizedFrame(
            currentFrame: initial,
            anchoredTopY: anchoredTopY,
            newHeight: 560,
            visibleFrame: visibleFrame
        )
        #expect(expanded.origin.x == 985)
        #expect(expanded.maxY == 914)
        #expect(expanded.height == 560)
        #expect(expanded.origin.y == 354)

        // 模拟动画中途帧（带轻微非整数插值），再次收起仍严格回归 914 零累计误差
        let midFlight = NSRect(x: 985, y: 462.4, width: 312, height: 451.1)
        let collapsed = StatusBarPanelGeometry.resizedFrame(
            currentFrame: midFlight,
            anchoredTopY: anchoredTopY,
            newHeight: 340,
            visibleFrame: visibleFrame
        )
        #expect(collapsed == initial)
    }

    @MainActor
    @Test func statusBarPanelHasInstantNonActivatingConfigurationAndCancelHook() {
        let panel = StatusBarPanel(contentRect: NSRect(x: 100, y: 100, width: 312, height: 340))
        defer { panel.close() }

        #expect(panel.animationBehavior == .none)
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(!panel.isOpaque)
        #expect(panel.hasShadow)
        #expect(!panel.isReleasedWhenClosed)

        let desired = NSRect(x: 985, y: 574, width: 312, height: 340)
        #expect(panel.constrainFrameRect(desired, to: nil) == desired)

        var cancelled = false
        panel.onCancel = { cancelled = true }
        panel.cancelOperation(nil)
        #expect(cancelled)
    }

    @MainActor
    @Test func surfaceControllerMeasuresNaturalHeightWithoutMutatingPanelFrame() {
        let panel = StatusBarPanel(contentRect: NSRect(x: 120, y: 200, width: 312, height: 340))
        defer { panel.close() }

        let root = PopoverTopPinnedHost(
            content: Color.clear.frame(width: 312, height: 428),
            onHeightChange: { _ in }
        )
        let surface = StatusBarPanelSurfaceController(rootView: root)
        panel.contentViewController = surface

        let beforeFrame = panel.frame
        let measured = surface.measureNaturalHeight()

        #expect(ceil(measured) == 428)
        #expect(panel.frame == beforeFrame)
    }

    @Test func reboundGuardSuppressesSameTapReopenButAllowsNormalToggle() {
        var guardState = StatusBarPanelReboundGuard()

        // 1. 外部关闭（didResignKey）发生在锚定按钮区域内，即使 eventNumber 不同，20ms 内到达的点击也不得重开
        guardState.recordClose(
            eventNumber: nil,
            isExternalDismiss: true,
            pointerInsideAnchor: true,
            uptime: 100.0
        )
        let suppressed1 = guardState.shouldSuppressReopen(currentEventNumber: 42, uptime: 100.02)
        #expect(suppressed1)
        // 消费一次后，下一次正常点击立即允许重新打开
        let suppressed2 = guardState.shouldSuppressReopen(currentEventNumber: 43, uptime: 100.12)
        #expect(!suppressed2)

        // 1b. 超过 80ms 的刻意快速再次点击不得被误吞
        guardState.recordClose(
            eventNumber: nil,
            isExternalDismiss: true,
            pointerInsideAnchor: true,
            uptime: 150.0
        )
        let suppressedAfterWindow = guardState.shouldSuppressReopen(currentEventNumber: 44, uptime: 150.09)
        #expect(!suppressedAfterWindow)

        // 2. 外部点击发生在其他应用区域（不在状态栏按钮内），紧接着点状态栏按钮应立即打开
        guardState.recordClose(
            eventNumber: nil,
            isExternalDismiss: true,
            pointerInsideAnchor: false,
            uptime: 200.0
        )
        let suppressed3 = guardState.shouldSuppressReopen(currentEventNumber: 55, uptime: 200.05)
        #expect(!suppressed3)

        // 3. 按钮直接切换关闭后，下一次不同事件编号的快速连点应立即重新打开
        guardState.recordClose(
            eventNumber: 60,
            isExternalDismiss: false,
            pointerInsideAnchor: true,
            uptime: 300.0
        )
        let suppressed4 = guardState.shouldSuppressReopen(currentEventNumber: 61, uptime: 300.08)
        #expect(!suppressed4)

        // 4. 同一 eventNumber 重复触发始终抑制
        guardState.recordClose(
            eventNumber: 70,
            isExternalDismiss: false,
            pointerInsideAnchor: true,
            uptime: 400.0
        )
        let suppressed5 = guardState.shouldSuppressReopen(currentEventNumber: 70, uptime: 400.001)
        #expect(suppressed5)
    }

    @MainActor
    @Test func surfaceControllerClipsSurfaceLayerToContinuousCornerRadius() throws {
        let root = PopoverTopPinnedHost(
            content: Color.clear.frame(width: 312, height: 320),
            onHeightChange: { _ in }
        )
        let cornerRadius = StatusBarPanelLayout.cornerRadius
        let surface = StatusBarPanelSurfaceController(rootView: root, cornerRadius: cornerRadius)
        let surfaceView = surface.view
        let layer = try #require(surfaceView.layer)

        #expect(surfaceView.wantsLayer)
        #expect(layer.cornerRadius == cornerRadius)
        #expect(layer.cornerCurve == .continuous)
        #expect(layer.masksToBounds)
    }
}

import AppKit
import Foundation
import Testing
@testable import BatteryArchive

@Suite struct MenuBarIconTests {
    @MainActor
    @Test func menuBarPreferencesDefaultPersistFallbackAndNotify() throws {
        let suiteName = "BA.MenuBarPrefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MenuBarAppearancePreferences(defaults: defaults)
        #expect(prefs.style == .percentageOnly)

        var notifications = 0
        prefs.onStyleChanged = { notifications += 1 }

        // 写入相同值不触发冗余通知
        prefs.style = .percentageOnly
        #expect(notifications == 0)

        prefs.style = .powerOnly
        #expect(notifications == 1)
        #expect(defaults.string(forKey: MenuBarAppearancePreferences.styleDefaultsKey) == MenuBarDisplayStyle.powerOnly.rawValue)

        prefs.style = .percentageAndPower
        #expect(notifications == 2)
        #expect(defaults.string(forKey: MenuBarAppearancePreferences.styleDefaultsKey) == MenuBarDisplayStyle.percentageAndPower.rawValue)

        let reloaded = MenuBarAppearancePreferences(defaults: defaults)
        #expect(reloaded.style == .percentageAndPower)

        // 已移除的旧样式键值安全回退到默认「仅百分比」
        defaults.set("batteryAndPercentage", forKey: MenuBarAppearancePreferences.styleDefaultsKey)
        let migrated = MenuBarAppearancePreferences(defaults: defaults)
        #expect(migrated.style == .percentageOnly)
    }

    @Test func renderStateKeepsPercentageMonochromeAtLowBatteryAndNormalizesUnusedFields() {
        // 仅百分比：低电量也走纯单色模板，绝不变红；忽略瓦数变化避免冗余重绘
        let lowPercentA = MenuBarRenderState(
            style: .percentageOnly,
            sourceKnown: true,
            levelPercent: 12,
            powerAvailable: true,
            wattage: 5.2,
            indicator: .none
        )
        let lowPercentB = MenuBarRenderState(
            style: .percentageOnly,
            sourceKnown: true,
            levelPercent: 12,
            powerAvailable: true,
            wattage: 18.7,
            indicator: .none
        )
        #expect(lowPercentA == lowPercentB)
        #expect(lowPercentA.isTemplateCompatible)
        #expect(lowPercentA.percentageText == "12%")
        #expect(lowPercentA.powerText == nil)

        // 百分比与功耗：按 0.1 W 舍入，同步支持充电 +W / 耗电 -W / 直供无符号，保持唤醒态依然是纯单色模板
        let powerState = MenuBarRenderState(
            style: .percentageAndPower,
            sourceKnown: true,
            levelPercent: 15,
            powerAvailable: true,
            wattage: 6.34,
            powerSign: .discharging,
            indicator: .keepAwake
        )
        #expect(powerState.powerText == "-6.3W")
        #expect(powerState.accessibilityText == "15% 耗电 6.3W")
        #expect(powerState.isTemplateCompatible)

        let powerChargingState = MenuBarRenderState(
            style: .percentageAndPower,
            sourceKnown: true,
            levelPercent: 72,
            powerAvailable: true,
            wattage: 28.44,
            powerSign: .charging,
            indicator: .none
        )
        #expect(powerChargingState.powerText == "+28.4W")
        #expect(powerChargingState.accessibilityText == "72% 充电 28.4W")

        let powerPassthroughState = MenuBarRenderState(
            style: .percentageAndPower,
            sourceKnown: true,
            levelPercent: 90,
            powerAvailable: true,
            wattage: 5.2,
            powerSign: .unsigned,
            indicator: .none
        )
        #expect(powerPassthroughState.powerText == "5.2W")
        #expect(powerPassthroughState.accessibilityText == "90% 功耗 5.2W")

        // 仅功耗：不显示百分比（电量跳变不引起冗余重绘），支持充电 +W / 耗电 -W / 直供无符号，0.0W 绝不显示 -0.0W
        let powerOnlyChargeA = MenuBarRenderState(
            style: .powerOnly,
            sourceKnown: true,
            levelPercent: 62,
            powerAvailable: true,
            wattage: 28.46,
            powerSign: .charging,
            indicator: .none
        )
        let powerOnlyChargeB = MenuBarRenderState(
            style: .powerOnly,
            sourceKnown: true,
            levelPercent: 98,
            powerAvailable: true,
            wattage: 28.48,
            powerSign: .charging,
            indicator: .none
        )
        #expect(powerOnlyChargeA == powerOnlyChargeB)
        #expect(!powerOnlyChargeA.showsPercentage)
        #expect(powerOnlyChargeA.powerText == "+28.5W")
        #expect(powerOnlyChargeA.accessibilityText == "充电 28.5W")

        let powerOnlyDischarge = MenuBarRenderState(
            style: .powerOnly,
            sourceKnown: true,
            levelPercent: 70,
            powerAvailable: true,
            wattage: 5.2,
            powerSign: .discharging,
            indicator: .none
        )
        #expect(powerOnlyDischarge.powerText == "-5.2W")
        #expect(powerOnlyDischarge.accessibilityText == "耗电 5.2W")

        let powerOnlyZero = MenuBarRenderState(
            style: .powerOnly,
            sourceKnown: true,
            levelPercent: 100,
            powerAvailable: true,
            wattage: 0.0,
            powerSign: .discharging,
            indicator: .none
        )
        #expect(powerOnlyZero.powerText == "0.0W")

        let powerOnlyUnavailable = MenuBarRenderState(
            style: .powerOnly,
            sourceKnown: true,
            levelPercent: 70,
            powerAvailable: false,
            wattage: 0,
            powerSign: .discharging,
            indicator: .none
        )
        #expect(powerOnlyUnavailable.powerText == "—")

        // 合盖不休眠：主图像仍走纯模板图，橙色圆点由独立覆盖层绘制，彻底保证百分比壁纸黑白同步
        let closedLid = MenuBarRenderState(
            style: .percentageOnly,
            sourceKnown: true,
            levelPercent: 90,
            powerAvailable: false,
            wattage: 0,
            indicator: .closedLid
        )
        #expect(closedLid.isTemplateCompatible)
        #expect(closedLid.showsClosedLidDot)
        #expect(!lowPercentA.showsClosedLidDot)
        #expect(!powerState.showsClosedLidDot)
    }

    @MainActor
    @Test func rendererUsesStableTabularWidthsAndPureTemplateAcrossAllStates() throws {
        // 等宽数字保证 10%–99% 间宽度恒定，状态栏零左右抖动
        let widths = [11, 18, 42, 88, 90].map { level in
            MenuBarIconRenderer.measureLayout(for: MenuBarRenderState(
                style: .percentageOnly,
                sourceKnown: true,
                levelPercent: level,
                powerAvailable: false,
                wattage: 0,
                indicator: .none
            )).totalWidth
        }
        #expect(Set(widths).count == 1)

        let states: [MenuBarRenderState] = [
            MenuBarRenderState(style: .percentageOnly, sourceKnown: true, levelPercent: 90, powerAvailable: false, wattage: 0, indicator: .none),
            MenuBarRenderState(style: .percentageOnly, sourceKnown: false, levelPercent: 0, powerAvailable: false, wattage: 0, indicator: .keepAwake),
            MenuBarRenderState(style: .percentageAndPower, sourceKnown: true, levelPercent: 75, powerAvailable: true, wattage: 5.4, indicator: .none),
            MenuBarRenderState(style: .percentageAndPower, sourceKnown: true, levelPercent: 75, powerAvailable: true, wattage: 5.4, indicator: .closedLid),
            MenuBarRenderState(style: .powerOnly, sourceKnown: true, levelPercent: 75, powerAvailable: true, wattage: 5.4, powerSign: .discharging, indicator: .none),
            MenuBarRenderState(style: .powerOnly, sourceKnown: true, levelPercent: 75, powerAvailable: true, wattage: 28.5, powerSign: .charging, indicator: .closedLid),
        ]

        for state in states {
            let image = MenuBarIconRenderer.renderImage(for: state)
            #expect(image.size.height == MenuBarIconRenderer.canvasHeight)
            #expect(image.size.width >= 10)
            #expect(image.isTemplate)
            var rect = NSRect(origin: .zero, size: image.size)
            let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            #expect(cgImage != nil)
        }

        let noneLayout = MenuBarIconRenderer.measureLayout(for: states[0])
        let keepAwakeLayout = MenuBarIconRenderer.measureLayout(for: states[1])
        let powerLayout = MenuBarIconRenderer.measureLayout(for: states[2])
        let closedLidLayout = MenuBarIconRenderer.measureLayout(for: states[3])

        #expect(noneLayout.templateIndicatorRect == nil)
        #expect(noneLayout.closedLidDotRect == nil)
        #expect(keepAwakeLayout.templateIndicatorRect != nil)
        #expect(keepAwakeLayout.closedLidDotRect == nil)
        #expect(powerLayout.totalWidth > noneLayout.totalWidth)

        // 合盖不休眠：模板图预留透明圆点槽位，不画黑色占位图，且覆盖层圆点垂直居中
        #expect(closedLidLayout.templateIndicatorRect == nil)
        let dotRect = try #require(closedLidLayout.closedLidDotRect)
        #expect(dotRect.width == MenuBarIconRenderer.closedLidDotDiameter)
        #expect(dotRect.height == MenuBarIconRenderer.closedLidDotDiameter)
        #expect(abs(dotRect.midY - MenuBarIconRenderer.canvasHeight / 2.0) <= 0.5)
        let closedLidPercentX = try #require(closedLidLayout.percentageX)
        #expect(closedLidPercentX > dotRect.maxX)
        #expect(closedLidLayout.totalWidth > powerLayout.totalWidth)

        let powerOnlyLayout = MenuBarIconRenderer.measureLayout(for: states[4])
        let powerOnlyClosedLidLayout = MenuBarIconRenderer.measureLayout(for: states[5])
        #expect(powerOnlyLayout.percentageX == nil)
        #expect(powerOnlyLayout.powerX != nil)
        let powerOnlyDotRect = try #require(powerOnlyClosedLidLayout.closedLidDotRect)
        let powerOnlyTextX = try #require(powerOnlyClosedLidLayout.powerX)
        #expect(powerOnlyTextX > powerOnlyDotRect.maxX)

        // 验证模板图左侧圆点槽位内像素保持完全透明（alpha == 0），避免橙点背后透出黑影
        let closedLidImage = MenuBarIconRenderer.renderImage(for: states[3])
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(closedLidImage.size.width * 2),
            pixelsHigh: Int(closedLidImage.size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = closedLidImage.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        closedLidImage.draw(in: NSRect(origin: .zero, size: closedLidImage.size))
        NSGraphicsContext.restoreGraphicsState()

        let dotCenterPixelX = Int((dotRect.midX * 2).rounded())
        let dotCenterPixelY = Int(((closedLidImage.size.height - dotRect.midY) * 2).rounded())
        let dotPixelColor = try #require(rep.colorAt(x: dotCenterPixelX, y: dotCenterPixelY))
        #expect(dotPixelColor.alphaComponent == 0)
    }

    @MainActor
    @Test func closedLidDotOverlayIgnoresHitTestTogglesVisibilityAndCentersOnNotchedAndStandardBars() throws {
        let overlay = MenuBarClosedLidDotOverlayView(frame: NSRect(x: 0, y: 0, width: 48, height: 37))
        #expect(overlay.isHidden)
        #expect(overlay.hitTest(NSPoint(x: 10, y: 18)) == nil)

        let dotInImage = CGRect(x: 1.0, y: 8.5, width: 5.0, height: 5.0)
        let imageSize = NSSize(width: 38.0, height: 22.0)
        overlay.update(imageSize: imageSize, dotRectInImage: dotInImage)
        #expect(!overlay.isHidden)
        #expect(overlay.hitTest(NSPoint(x: 10, y: 18)) == nil)

        // 刘海屏 37pt 高菜单栏（按钮带左右内边距）
        let notchedRect = MenuBarClosedLidDotOverlayView.resolveDotRect(
            in: CGRect(x: 0, y: 0, width: 54, height: 37),
            cellImageRect: CGRect(x: 0, y: 0, width: 54, height: 37),
            imageSize: imageSize,
            dotRectInImage: dotInImage
        )
        #expect(notchedRect.width == 5.0)
        #expect(notchedRect.height == 5.0)
        #expect(notchedRect.minX == 9.0)
        #expect(abs(notchedRect.midY - 18.5) <= 0.5)

        // 外接屏 24pt 标准菜单栏（cellImageRect 紧贴 imageSize）
        let standardRect = MenuBarClosedLidDotOverlayView.resolveDotRect(
            in: CGRect(x: 0, y: 0, width: 50, height: 24),
            cellImageRect: CGRect(x: 6, y: 1, width: 38, height: 22),
            imageSize: imageSize,
            dotRectInImage: dotInImage
        )
        #expect(standardRect.minX == 7.0)
        #expect(abs(standardRect.midY - 12.0) <= 0.5)

        overlay.update(imageSize: imageSize, dotRectInImage: nil)
        #expect(overlay.isHidden)
    }

    @MainActor
    @Test func powerStylesUseStrictlyFixedWidthsAcrossDigitsSignsAndHighWattage() throws {
        // 仅功耗：无论不可用「—」、0.0W、一位/二位/三位数、充放符号（+/-）还是直供无符号，总宽度必须完全恒定
        let powerOnlySamples: [(Bool, Double, MenuBarPowerSign, String)] = [
            (false, 0, .unsigned, "—"),
            (true, 0.0, .discharging, "0.0W"),
            (true, 5.2, .unsigned, "5.2W"),
            (true, 5.2, .discharging, "-5.2W"),
            (true, 5.2, .charging, "+5.2W"),
            (true, 12.4, .discharging, "-12.4W"),
            (true, 42.4, .charging, "+42.4W"),
            (true, 99.9, .charging, "+99.9W"),
            (true, 100.0, .charging, "+100W"),
            (true, 140.0, .charging, "+140W"),
            (true, 120.0, .discharging, "-120W"),
        ]
        let powerOnlyStates = powerOnlySamples.map { available, watts, sign, expectedText in
            let state = MenuBarRenderState(
                style: .powerOnly,
                sourceKnown: true,
                levelPercent: 75,
                powerAvailable: available,
                wattage: watts,
                powerSign: sign,
                indicator: .none
            )
            #expect(state.powerText == expectedText)
            return state
        }
        let powerOnlyLayouts = powerOnlyStates.map { MenuBarIconRenderer.measureLayout(for: $0) }
        #expect(Set(powerOnlyLayouts.map(\.totalWidth)).count == 1)

        // ≥ 100W 规整到整瓦，避免 0.1W 抖动引发无意义重绘
        let highA = MenuBarRenderState(
            style: .powerOnly, sourceKnown: true, levelPercent: 50,
            powerAvailable: true, wattage: 100.1, powerSign: .charging, indicator: .none
        )
        let highB = MenuBarRenderState(
            style: .powerOnly, sourceKnown: true, levelPercent: 50,
            powerAvailable: true, wattage: 100.2, powerSign: .charging, indicator: .none
        )
        #expect(highA == highB)
        #expect(highA.powerText == "+100W")

        // 百分比与功耗：同位数电量下，不同功率位数与充放符号的总宽度同样严格固定，且短数值右对齐锁住右端 W
        let comboStates = [
            (0.0, MenuBarPowerSign.unsigned),
            (5.2, .unsigned),
            (5.2, .discharging),
            (5.2, .charging),
            (12.4, .discharging),
            (42.4, .charging),
            (99.9, .charging),
            (140.0, .charging),
        ].map { watts, sign in
            MenuBarRenderState(
                style: .percentageAndPower,
                sourceKnown: true,
                levelPercent: 85,
                powerAvailable: true,
                wattage: watts,
                powerSign: sign,
                indicator: .none
            )
        }
        let comboLayouts = comboStates.map { MenuBarIconRenderer.measureLayout(for: $0) }
        #expect(Set(comboLayouts.map(\.totalWidth)).count == 1)
        let shortPowerX = try #require(comboLayouts[2].powerX) // -5.2W
        let widePowerX = try #require(comboLayouts[5].powerX)  // +42.4W
        #expect(shortPowerX > widePowerX)

        // withIndicator 仅替换微标字段，保留其余渲染态
        let withAwake = comboStates[2].withIndicator(.keepAwake)
        #expect(withAwake.indicator == .keepAwake)
        #expect(withAwake.powerText == comboStates[2].powerText)
        #expect(withAwake.percentageText == comboStates[2].percentageText)
    }
}

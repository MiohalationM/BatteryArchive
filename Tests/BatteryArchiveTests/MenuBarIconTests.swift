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

        prefs.style = .percentageAndPower
        #expect(notifications == 1)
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

        // 百分比与功耗：按 0.1 W 舍入，保持唤醒态依然是纯单色模板
        let powerState = MenuBarRenderState(
            style: .percentageAndPower,
            sourceKnown: true,
            levelPercent: 15,
            powerAvailable: true,
            wattage: 6.34,
            indicator: .keepAwake
        )
        #expect(powerState.powerText == "6.3W")
        #expect(powerState.isTemplateCompatible)

        // 合盖不休眠需要橙色安全微标，走动态色绘制
        let closedLid = MenuBarRenderState(
            style: .percentageOnly,
            sourceKnown: true,
            levelPercent: 90,
            powerAvailable: false,
            wattage: 0,
            indicator: .closedLid
        )
        #expect(!closedLid.isTemplateCompatible)
    }

    @MainActor
    @Test func rendererUsesStableTabularWidthsAndProducesValidImagesAcrossStyles() throws {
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
        ]

        for state in states {
            let image = MenuBarIconRenderer.renderImage(for: state)
            #expect(image.size.height == MenuBarIconRenderer.canvasHeight)
            #expect(image.size.width >= 10)
            #expect(image.isTemplate == state.isTemplateCompatible)
            var rect = NSRect(origin: .zero, size: image.size)
            let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            #expect(cgImage != nil)
        }

        let wPercent = MenuBarIconRenderer.measureLayout(for: states[0]).totalWidth
        let wPower = MenuBarIconRenderer.measureLayout(for: states[2]).totalWidth
        #expect(wPower > wPercent)
    }
}

import AppKit
import CoreText
import Foundation
import Observation

/// 状态栏显示样式（定位为系统官方电池图标旁的原生伴侣读数，默认「仅百分比」）。
enum MenuBarDisplayStyle: String, CaseIterable, Identifiable, Sendable {
    /// 仅百分比：对齐系统官方电池百分比字型、基线与模板质感，放在官方电池图标左侧自然成组。
    case percentageOnly
    /// 百分比与功耗：在百分比右侧紧凑附加实时整机功耗（如 `90% 5.2W`）。
    case percentageAndPower

    var id: String { rawValue }

    var title: String {
        switch self {
        case .percentageOnly: "仅百分比"
        case .percentageAndPower: "百分比与功耗"
        }
    }

    var subtitle: String {
        switch self {
        case .percentageOnly: "放在系统电池图标旁，对齐官方字型与基线"
        case .percentageAndPower: "在电量百分比旁紧凑附带当前整机功耗（W）"
        }
    }
}

/// 状态栏显示偏好（UserDefaults 持久化，修改后即时同步菜单栏与设置页；未知旧值自动回退到 `.percentageOnly`）。
@MainActor
@Observable
final class MenuBarAppearancePreferences {
    static let styleDefaultsKey = "BatteryArchiveMenuBarStyle"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var onStyleChanged: (() -> Void)?

    var style: MenuBarDisplayStyle {
        didSet {
            guard style != oldValue else { return }
            defaults.set(style.rawValue, forKey: Self.styleDefaultsKey)
            onStyleChanged?()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Self.styleDefaultsKey),
           let saved = MenuBarDisplayStyle(rawValue: raw)
        {
            self.style = saved
        } else {
            self.style = .percentageOnly
        }
    }
}

/// 状态栏图标纯值渲染快照：只有渲染状态真正变化时才重绘，杜绝空闲重排与冗余绘制。
struct MenuBarRenderState: Equatable, Sendable {
    let style: MenuBarDisplayStyle
    /// 标准化电量百分比（0...100）；来源未知时为 nil（显示 `—`）。
    let levelPercent: Int?
    /// 仅 `.percentageAndPower` 使用（十分之一瓦整数，如 52 = 5.2W）；仅百分比样式统一归一为 nil。
    let powerTenths: Int?
    let indicator: SleepControlController.MenuBarIndicator

    init(
        style: MenuBarDisplayStyle,
        sourceKnown: Bool,
        levelPercent: Int,
        powerAvailable: Bool,
        wattage: Double,
        indicator: SleepControlController.MenuBarIndicator
    ) {
        self.style = style
        self.levelPercent = sourceKnown ? min(100, max(0, levelPercent)) : nil
        if style == .percentageAndPower, powerAvailable, wattage.isFinite, wattage >= 0 {
            self.powerTenths = Int((wattage * 10.0).rounded())
        } else {
            self.powerTenths = nil
        }
        self.indicator = indicator
    }

    var percentageText: String {
        if let levelPercent {
            return "\(levelPercent)%"
        }
        return "—"
    }

    var powerText: String? {
        guard let powerTenths else { return nil }
        return String(format: "%.1fW", Double(powerTenths) / 10.0)
    }

    /// 常态与保持唤醒走纯模板图（`isTemplate = true`），全权交由 macOS 做壁纸混合、高亮与副屏淡化；
    /// 仅合盖不休眠橙色安全微标走动态色绘制。百分比文字在任何电量下始终保持原生单色。
    var isTemplateCompatible: Bool {
        indicator != .closedLid
    }
}

/// 苹果控制中心级状态栏百分比渲染器：
/// - 采用 `12pt .medium` 等宽数字，字高、笔画与系统官方电池百分比一致；
/// - 基于 CoreText `CTLineGetBoundsWithOptions(.useGlyphPathBounds)` 做像素级光学垂直居中；
/// - 静态渲染为 `NSImage` 交给 `NSStatusBarButton.image`，彻底规避 `NSTextField` 布局重排开销。
enum MenuBarIconRenderer {
    static let canvasHeight: CGFloat = 22.0

    private static let edgeBleed: CGFloat = 1.0
    private static let indicatorGap: CGFloat = 3.0
    private static let closedLidIndicatorGap: CGFloat = 3.5
    private static let powerGap: CGFloat = 4.0

    private static var percentageFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
    }

    private static var powerFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    }

    static func renderImage(for state: MenuBarRenderState) -> NSImage {
        let isTemplate = state.isTemplateCompatible
        let layout = measureLayout(for: state)
        let imageSize = NSSize(width: layout.totalWidth, height: canvasHeight)

        let image = NSImage(size: imageSize, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let primaryInk: NSColor = isTemplate ? .black : .labelColor

            // 1. 休眠控制前置紧凑微标（保持唤醒单色模板，合盖不休眠橙色醒目提示）
            if let indicatorRect = layout.indicatorRect {
                drawIndicator(state.indicator, in: indicatorRect, primaryInk: primaryInk)
            }

            // 2. 主百分比文字（CoreText 光学垂直居中，与官方电池中线齐平）
            let percentLine = makePercentageLine(text: state.percentageText, color: primaryInk)
            drawOpticalCenteredLine(percentLine, atX: layout.percentageX, in: ctx)

            // 3. 实时功耗副文字（百分比与功耗样式，0.76 透明层级自然区分主次）
            if let powerText = state.powerText, let powerX = layout.powerX {
                let powerLine = makePowerLine(text: powerText, color: primaryInk.withAlphaComponent(0.76))
                drawOpticalCenteredLine(powerLine, atX: powerX, in: ctx)
            }

            return true
        }
        image.isTemplate = isTemplate
        return image
    }

    // MARK: - 精确测量与排版

    struct LayoutMetrics: Equatable {
        let totalWidth: CGFloat
        let indicatorRect: CGRect?
        let percentageX: CGFloat
        let powerX: CGFloat?
    }

    static func measureLayout(for state: MenuBarRenderState) -> LayoutMetrics {
        var cursorX = edgeBleed

        var indicatorRect: CGRect?
        if let size = indicatorSize(for: state.indicator) {
            let y = snapHalfPoint((canvasHeight - size.height) / 2.0)
            indicatorRect = CGRect(x: snapHalfPoint(cursorX), y: y, width: size.width, height: size.height)
            let gap = state.indicator == .closedLid ? closedLidIndicatorGap : indicatorGap
            cursorX += size.width + gap
        }

        let percentageX = snapHalfPoint(cursorX)
        let percentLine = makePercentageLine(text: state.percentageText, color: .black)
        let percentWidth = measureLineWidth(percentLine)
        cursorX = percentageX + percentWidth

        var powerX: CGFloat?
        if let powerText = state.powerText {
            cursorX += powerGap
            let x = snapHalfPoint(cursorX)
            powerX = x
            let powerLine = makePowerLine(text: powerText, color: .black)
            cursorX = x + measureLineWidth(powerLine)
        }

        let totalWidth = ceil(cursorX + edgeBleed)
        return LayoutMetrics(
            totalWidth: totalWidth,
            indicatorRect: indicatorRect,
            percentageX: percentageX,
            powerX: powerX
        )
    }

    // MARK: - CoreText 文本行构造与光学居中

    private static func makePercentageLine(text: String, color: NSColor) -> CTLine {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: percentageFont,
                .foregroundColor: color,
            ]
        )
        if text.hasSuffix("%"), text.count >= 2 {
            let lastDigitIndex = text.utf16.count - 2
            attributed.addAttribute(.kern, value: NSNumber(value: -0.35), range: NSRange(location: lastDigitIndex, length: 1))
        }
        return CTLineCreateWithAttributedString(attributed)
    }

    private static func makePowerLine(text: String, color: NSColor) -> CTLine {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: powerFont,
                .foregroundColor: color,
            ]
        )
        if text.hasSuffix("W"), text.count >= 2 {
            let lastDigitIndex = text.utf16.count - 2
            attributed.addAttribute(.kern, value: NSNumber(value: -0.2), range: NSRange(location: lastDigitIndex, length: 1))
        }
        return CTLineCreateWithAttributedString(attributed)
    }

    private static func measureLineWidth(_ line: CTLine) -> CGFloat {
        let typographic = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        return max(typographic, glyphBounds.maxX)
    }

    private static func drawOpticalCenteredLine(_ line: CTLine, atX x: CGFloat, in ctx: CGContext) {
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let baselineY = snapHalfPoint((canvasHeight - glyphBounds.height) / 2.0 - glyphBounds.origin.y)
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - 休眠控制前置微标

    private static func indicatorSymbolName(for indicator: SleepControlController.MenuBarIndicator) -> String? {
        switch indicator {
        case .none: nil
        case .keepAwake: "cup.and.saucer.fill"
        case .closedLid: "laptopcomputer"
        }
    }

    private static func indicatorSize(for indicator: SleepControlController.MenuBarIndicator) -> CGSize? {
        guard let name = indicatorSymbolName(for: indicator) else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else { return nil }
        return symbol.size
    }

    private static func drawIndicator(
        _ indicator: SleepControlController.MenuBarIndicator,
        in rect: CGRect,
        primaryInk: NSColor
    ) {
        guard let name = indicatorSymbolName(for: indicator) else { return }
        let tint: NSColor = indicator == .closedLid ? .systemOrange : primaryInk
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else { return }
        symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    private static func snapHalfPoint(_ value: CGFloat) -> CGFloat {
        (value * 2.0).rounded() / 2.0
    }
}

import AppKit
import CoreText
import Foundation
import Observation

/// 状态栏显示样式（定位为系统官方电池图标旁的原生读数，默认「仅百分比」）。
enum MenuBarDisplayStyle: String, CaseIterable, Identifiable, Sendable {
    /// 仅百分比：对齐系统官方电池百分比字型、基线与模板质感，推荐放在官方电池图标旁边。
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

    /// 全状态主图像均走纯模板图（`isTemplate = true`），全权交由 macOS 做壁纸黑白同步、高亮与副屏淡化；
    /// 合盖不休眠的橙色安全圆点由独立透明覆盖层绘制，与主模板文字解耦。
    var isTemplateCompatible: Bool {
        true
    }

    var showsClosedLidDot: Bool {
        indicator == .closedLid
    }
}

/// 苹果控制中心级状态栏百分比渲染器：
/// - 采用 `13pt .regular` 等宽数字，字高（19px）、笔画与系统状态栏时钟完全一致；
/// - 基于 CoreText `CTLineGetBoundsWithOptions(.useGlyphPathBounds)` 做像素级光学垂直居中；
/// - 全状态静态渲染为纯模板 `NSImage`（`isTemplate = true`）交给 `NSStatusBarButton.image`；
/// - 合盖不休眠时在模板图左侧预留透明圆点槽位，由 `MenuBarClosedLidDotOverlayView` 叠加原生橙色指示点。
enum MenuBarIconRenderer {
    static let canvasHeight: CGFloat = 22.0
    static let closedLidDotDiameter: CGFloat = 5.0

    private static let edgeBleed: CGFloat = 1.0
    private static let indicatorGap: CGFloat = 3.0
    private static let closedLidDotGap: CGFloat = 4.0
    private static let powerGap: CGFloat = 4.0

    private static var percentageFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: 13.0, weight: .medium)
    }

    private static var powerFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
    }

    static func renderImage(for state: MenuBarRenderState) -> NSImage {
        let layout = measureLayout(for: state)
        let imageSize = NSSize(width: layout.totalWidth, height: canvasHeight)

        let image = NSImage(size: imageSize, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let primaryInk: NSColor = .black

            // 1. 普通保持唤醒前置紧凑模板微标（合盖不休眠槽位在模板图中留白，由独立橙色圆点层绘制）
            if let indicatorRect = layout.templateIndicatorRect {
                drawTemplateIndicator(state.indicator, in: indicatorRect)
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
        image.isTemplate = true
        return image
    }

    // MARK: - 精确测量与排版

    struct LayoutMetrics: Equatable {
        let totalWidth: CGFloat
        /// 普通保持唤醒的模板微标区域（绘制在主模板图内）。
        let templateIndicatorRect: CGRect?
        /// 合盖不休眠的橙色圆点预留区域（位于画布底部原点坐标系；主模板图此处留透明，由覆盖层绘制橙点）。
        let closedLidDotRect: CGRect?
        let percentageX: CGFloat
        let powerX: CGFloat?
    }

    static func measureLayout(for state: MenuBarRenderState) -> LayoutMetrics {
        var cursorX = edgeBleed

        var templateIndicatorRect: CGRect?
        var closedLidDotRect: CGRect?
        switch state.indicator {
        case .none:
            break
        case .keepAwake:
            if let size = templateIndicatorSize(for: .keepAwake) {
                let y = snapHalfPoint((canvasHeight - size.height) / 2.0)
                templateIndicatorRect = CGRect(x: snapHalfPoint(cursorX), y: y, width: size.width, height: size.height)
                cursorX += size.width + indicatorGap
            }
        case .closedLid:
            let y = snapHalfPoint((canvasHeight - closedLidDotDiameter) / 2.0)
            closedLidDotRect = CGRect(
                x: snapHalfPoint(cursorX),
                y: y,
                width: closedLidDotDiameter,
                height: closedLidDotDiameter
            )
            cursorX += closedLidDotDiameter + closedLidDotGap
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
            templateIndicatorRect: templateIndicatorRect,
            closedLidDotRect: closedLidDotRect,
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
        // 非翻转坐标系向上 +0.5pt（1px Retina），使数字顶底边精确对齐系统状态栏时钟（y=22..40）
        let baselineY = snapHalfPoint((canvasHeight - glyphBounds.height) / 2.0 - glyphBounds.origin.y + 0.5)
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - 休眠控制前置微标

    private static func templateIndicatorSymbolName(for indicator: SleepControlController.MenuBarIndicator) -> String? {
        switch indicator {
        case .keepAwake: "cup.and.saucer.fill"
        case .none, .closedLid: nil
        }
    }

    private static func templateIndicatorSize(for indicator: SleepControlController.MenuBarIndicator) -> CGSize? {
        guard let name = templateIndicatorSymbolName(for: indicator) else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else { return nil }
        return symbol.size
    }

    private static func drawTemplateIndicator(
        _ indicator: SleepControlController.MenuBarIndicator,
        in rect: CGRect
    ) {
        guard let name = templateIndicatorSymbolName(for: indicator) else { return }
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.black]))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else { return }
        symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    static func snapHalfPoint(_ value: CGFloat) -> CGFloat {
        (value * 2.0).rounded() / 2.0
    }
}

/// 叠在 `NSStatusBarButton` 上的透明无交互覆盖层：
/// 仅在开启「合盖不休眠」时绘制一颗 macOS 风格橙色小圆点，其余状态自动隐藏（零绘制开销），
/// 让主百分比与功耗文字永远保持 `isTemplate = true` 原生壁纸黑白同步。
@MainActor
final class MenuBarClosedLidDotOverlayView: NSView {
    private var imageSize: NSSize = .zero
    private var dotRectInImage: CGRect?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if !isHidden {
            needsDisplay = true
        }
    }

    func update(imageSize: NSSize, dotRectInImage: CGRect?) {
        self.imageSize = imageSize
        self.dotRectInImage = dotRectInImage
        let shouldHide = dotRectInImage == nil
        if isHidden != shouldHide {
            isHidden = shouldHide
        }
        if !shouldHide {
            needsDisplay = true
        }
    }

    static func resolveDotRect(
        in buttonBounds: CGRect,
        cellImageRect: CGRect?,
        imageSize: NSSize,
        dotRectInImage: CGRect
    ) -> CGRect {
        let container: CGRect
        if let cellImageRect, !cellImageRect.isEmpty {
            container = cellImageRect
        } else {
            container = buttonBounds
        }
        let imageOriginX = MenuBarIconRenderer.snapHalfPoint(container.minX + (container.width - imageSize.width) / 2.0)
        let imageOriginY = MenuBarIconRenderer.snapHalfPoint(container.minY + (container.height - imageSize.height) / 2.0)
        let flippedDotY = imageOriginY + (imageSize.height - dotRectInImage.maxY)
        return CGRect(
            x: MenuBarIconRenderer.snapHalfPoint(imageOriginX + dotRectInImage.minX),
            y: MenuBarIconRenderer.snapHalfPoint(flippedDotY),
            width: dotRectInImage.width,
            height: dotRectInImage.height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let dotRectInImage, imageSize.width > 0, imageSize.height > 0 else { return }
        let cellRect = (superview as? NSButton)?.cell?.imageRect(forBounds: bounds)
        let dotRect = Self.resolveDotRect(
            in: bounds,
            cellImageRect: cellRect,
            imageSize: imageSize,
            dotRectInImage: dotRectInImage
        )
        NSColor.systemOrange.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
    }
}

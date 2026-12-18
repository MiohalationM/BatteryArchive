import AppKit
import CoreText
import Foundation
import Observation

/// 状态栏显示样式（定位为系统官方电池图标旁的原生读数，默认「仅百分比」）。
enum MenuBarDisplayStyle: String, CaseIterable, Identifiable, Sendable {
    /// 仅百分比：对齐系统官方电池百分比字型、基线与模板质感，推荐放在官方电池图标旁边。
    case percentageOnly
    /// 仅功耗：不显示百分比，充电显示充入功耗（+W），离电显示耗电功耗（-W），满电直供显示整机功耗。
    case powerOnly
    /// 百分比与功耗：在百分比右侧紧凑附加实时功耗（充电 +W / 耗电 -W / 满电直供 W，如 `90% -5.2W`）。
    case percentageAndPower

    var id: String { rawValue }

    var title: String {
        switch self {
        case .percentageOnly: L("仅百分比")
        case .powerOnly: L("仅功耗")
        case .percentageAndPower: L("百分比与功耗")
        }
    }

    var subtitle: String {
        switch self {
        case .percentageOnly: L("放在系统电池图标旁，对齐官方字型与基线")
        case .powerOnly: L("不显示百分比；充电显示 +W，离电耗电显示 -W，满电直供显示整机功耗")
        case .percentageAndPower: L("在电量百分比旁附带实时功耗（充电 +W / 耗电 -W / 满电直供 W）")
        }
    }
}

/// 状态栏功耗读数的充放方向前缀（统一用于「仅功耗」与「百分比与功耗」样式）。
enum MenuBarPowerSign: Equatable, Sendable {
    /// 无符号（外接电源直供整机负载，或 0.0W）
    case unsigned
    /// 充电中：电池净充入功率（+XX.XW）
    case charging
    /// 离电放电：耗电功率（-XX.XW）
    case discharging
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
    /// 标准化电量百分比（0...100）；来源未知或「仅功耗」样式时为 nil。
    let levelPercent: Int?
    /// 仅 `.powerOnly` / `.percentageAndPower` 使用（十分之一瓦整数，如 52 = 5.2W）；仅百分比样式统一归一为 nil。
    let powerTenths: Int?
    /// 仅 `.powerOnly` / `.percentageAndPower` 使用的充放方向符号（0.0W 归一为无符号，避免 `-0.0W` / `+0.0W`）。
    let powerSign: MenuBarPowerSign
    let indicator: SleepControlController.MenuBarIndicator

    private init(
        style: MenuBarDisplayStyle,
        levelPercent: Int?,
        powerTenths: Int?,
        powerSign: MenuBarPowerSign,
        indicator: SleepControlController.MenuBarIndicator
    ) {
        self.style = style
        self.levelPercent = levelPercent
        self.powerTenths = powerTenths
        self.powerSign = powerSign
        self.indicator = indicator
    }

    init(
        style: MenuBarDisplayStyle,
        sourceKnown: Bool,
        levelPercent: Int,
        powerAvailable: Bool,
        wattage: Double,
        powerSign: MenuBarPowerSign = .unsigned,
        indicator: SleepControlController.MenuBarIndicator
    ) {
        self.style = style
        self.levelPercent = (style != .powerOnly && sourceKnown) ? min(100, max(0, levelPercent)) : nil
        if style != .percentageOnly, powerAvailable, wattage.isFinite, wattage >= 0 {
            let rawTenths = Int((wattage * 10.0).rounded())
            // ≥ 100 W 展示为整数瓦（如 +140W），规整到整瓦避免 0.1 W 抖动引发无意义重绘，并保证永不超出定宽槽位。
            let normalizedTenths = rawTenths >= 1000 ? ((rawTenths + 5) / 10) * 10 : rawTenths
            self.powerTenths = normalizedTenths
            self.powerSign = normalizedTenths > 0 ? powerSign : .unsigned
        } else {
            self.powerTenths = nil
            self.powerSign = .unsigned
        }
        self.indicator = indicator
    }

    func withIndicator(_ indicator: SleepControlController.MenuBarIndicator) -> MenuBarRenderState {
        MenuBarRenderState(
            style: style,
            levelPercent: levelPercent,
            powerTenths: powerTenths,
            powerSign: powerSign,
            indicator: indicator
        )
    }

    var showsPercentage: Bool {
        style != .powerOnly
    }

    var percentageText: String {
        if let levelPercent {
            return "\(levelPercent)%"
        }
        return "—"
    }

    private func formattedPowerMagnitude(tenths: Int) -> String {
        if tenths >= 1000 {
            return String(format: "%dW", (tenths + 5) / 10)
        }
        return String(format: "%.1fW", Double(tenths) / 10.0)
    }

    private func formattedSignedPower(tenths: Int) -> String {
        let prefix: String = switch powerSign {
        case .charging: "+"
        case .discharging: "-"
        case .unsigned: ""
        }
        return "\(prefix)\(formattedPowerMagnitude(tenths: tenths))"
    }

    private func accessibilityPowerPhrase(tenths: Int) -> String {
        let watts = formattedPowerMagnitude(tenths: tenths)
        switch powerSign {
        case .charging: return Lf("充电 %@", watts)
        case .discharging: return Lf("耗电 %@", watts)
        case .unsigned: return Lf("功耗 %@", watts)
        }
    }

    var powerText: String? {
        switch style {
        case .percentageOnly:
            return nil
        case .powerOnly:
            guard let powerTenths else { return "—" }
            return formattedSignedPower(tenths: powerTenths)
        case .percentageAndPower:
            guard let powerTenths else { return nil }
            return formattedSignedPower(tenths: powerTenths)
        }
    }

    var accessibilityText: String {
        switch style {
        case .percentageOnly:
            return percentageText
        case .powerOnly:
            guard let powerTenths else { return "—" }
            return accessibilityPowerPhrase(tenths: powerTenths)
        case .percentageAndPower:
            if let powerTenths {
                return "\(percentageText) \(accessibilityPowerPhrase(tenths: powerTenths))"
            }
            return percentageText
        }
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

            // 2. 主百分比文字（CoreText 光学垂直居中，与官方电池中线齐平；「仅功耗」样式跳过）
            if state.showsPercentage, let percentageX = layout.percentageX {
                let percentLine = makePercentageLine(text: state.percentageText, color: primaryInk)
                drawOpticalCenteredLine(percentLine, atX: percentageX, in: ctx)
            }

            // 3. 实时功耗文字（「仅功耗」作为主读数用 13pt 全黑对齐系统时钟；「百分比与功耗」用 12pt 0.76 区分主次）
            if let powerText = state.powerText, let powerX = layout.powerX {
                let isPrimaryPower = !state.showsPercentage
                let powerLine = makePowerLine(
                    text: powerText,
                    color: isPrimaryPower ? primaryInk : primaryInk.withAlphaComponent(0.76),
                    primary: isPrimaryPower
                )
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
        let percentageX: CGFloat?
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

        var percentageX: CGFloat?
        if state.showsPercentage {
            let x = snapHalfPoint(cursorX)
            percentageX = x
            let percentLine = makePercentageLine(text: state.percentageText, color: .black)
            cursorX = x + measureLineWidth(percentLine)
        }

        var powerX: CGFloat?
        if let powerText = state.powerText {
            if state.showsPercentage {
                cursorX += powerGap
            }
            let slotStart = snapHalfPoint(cursorX)
            let isPrimaryPower = !state.showsPercentage
            let powerLine = makePowerLine(text: powerText, color: .black, primary: isPrimaryPower)
            let textWidth = measureLineWidth(powerLine)
            // 功率区按「+88.8W」定宽：0.0W–99.9W、≥100W（整数瓦）、+/-、无符号与「—」全部维持同一宽度，
            // 彻底消除数字位数与充放符号切换导致的状态栏左右跳动；「仅功耗」槽内居中以保持点击高亮囊对称，
            // 「百分比与功耗」槽内右对齐使百分比贴左、单位 W 贴右。
            let slotWidth = max(fixedPowerSlotWidth(primary: isPrimaryPower), textWidth)
            powerX = isPrimaryPower
                ? snapHalfPoint(slotStart + (slotWidth - textWidth) / 2.0)
                : snapHalfPoint(slotStart + (slotWidth - textWidth))
            cursorX = slotStart + slotWidth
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

    private static func makePowerLine(text: String, color: NSColor, primary: Bool = false) -> CTLine {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: primary ? percentageFont : powerFont,
                .foregroundColor: color,
            ]
        )
        if (text.hasPrefix("+") || text.hasPrefix("-")), text.utf16.count >= 2 {
            attributed.addAttribute(.kern, value: NSNumber(value: -0.25), range: NSRange(location: 0, length: 1))
        }
        if text.hasSuffix("W"), text.utf16.count >= 2 {
            let lastDigitIndex = text.utf16.count - 2
            attributed.addAttribute(.kern, value: NSNumber(value: -0.2), range: NSRange(location: lastDigitIndex, length: 1))
        }
        return CTLineCreateWithAttributedString(attributed)
    }

    private static func fixedPowerSlotWidth(primary: Bool) -> CGFloat {
        let reference = makePowerLine(text: "+88.8W", color: .black, primary: primary)
        return measureLineWidth(reference)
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

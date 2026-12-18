import SwiftUI

/// `TrendChartPlot` 按需帧动画状态机：
/// - 动画空闲时 `isAnimating == false`，`TimelineView` 完全暂停，零后台 CPU；
/// - 范围切换（1h ↔ 6h ↔ 24h）执行右锚点对数相机缩放；连续打断时从当前帧无缝接续；
/// - 1h 范围连续单分钟新点执行 160ms 末端柔和生长；6h/24h 及一切非连续/休眠/悬停/不可见场景严格直刷不动。
@MainActor
@Observable
final class TrendChartAnimator {
    private(set) var isAnimating = false

    @ObservationIgnored private var previousRange: TimeRange?
    @ObservationIgnored private var lastRenderedViewport: TrendViewport?
    @ObservationIgnored private var isZooming = false
    @ObservationIgnored private var startedAt: Date = .distantPast
    @ObservationIgnored private var duration: TimeInterval = 0
    @ObservationIgnored private var interpolator: (@Sendable (Double) -> TrendViewport)?
    @ObservationIgnored private var activeTarget: TrendViewport?
    @ObservationIgnored private var finishScheduled = false

    func sync(
        target: TrendViewport,
        range: TimeRange,
        isInspecting: Bool,
        isVisible: Bool,
        reduceMotion: Bool,
        now: Date = Date()
    ) {
        let decision = TrendChartEngine.decideTransition(
            previousRange: previousRange,
            targetRange: range,
            from: lastRenderedViewport,
            to: target,
            isInspecting: isInspecting,
            isVisible: isVisible,
            reduceMotion: reduceMotion,
            isCurrentlyZooming: isZooming
        )

        switch decision {
        case .keepCurrentZoom:
            // 缩放手势中途到达新分钟点：保留当前推拉手势不打断，结束后自然落到最新目标态。
            activeTarget = target
            previousRange = range

        case .snapImmediate:
            stopAnimation()
            previousRange = range
            lastRenderedViewport = target
            activeTarget = target

        case .zoom(let zoomDuration):
            let from = lastRenderedViewport ?? target
            interpolator = TrendChartEngine.makeZoomInterpolator(from: from, to: target)
            isZooming = true
            startedAt = now
            duration = zoomDuration
            activeTarget = target
            previousRange = range
            finishScheduled = false
            isAnimating = true

        case .liveAppend(let step, let appendDuration):
            let from = lastRenderedViewport ?? target
            interpolator = TrendChartEngine.makeLiveAppendInterpolator(from: from, to: target, step: step)
            isZooming = false
            startedAt = now
            duration = appendDuration
            activeTarget = target
            previousRange = range
            finishScheduled = false
            isAnimating = true
        }
    }

    /// 返回当前帧视口（使用 TimelineView 提供的 VSync 呈现时刻 `timelineDate`）：
    /// - 静止且已同步过旧视口时，**严禁**在 `.onChange` 之前把 `lastRenderedViewport` 覆写成新 `target`，
    ///   并保持返回旧视口避免新范围先闪一帧再开缩放；
    /// - 首次离屏/静态渲染（`lastRenderedViewport == nil`）直接返回 `target`。
    func viewport(at timelineDate: Date, fallback target: TrendViewport) -> TrendViewport {
        guard isAnimating, let interpolator else {
            return lastRenderedViewport ?? target
        }

        let elapsed = max(0, timelineDate.timeIntervalSince(startedAt))
        let progress = duration > 0 ? elapsed / duration : 1.0
        if progress >= 1.0 {
            let resolved = activeTarget ?? target
            lastRenderedViewport = resolved
            scheduleFinish()
            return resolved
        }

        let eased = TrendChartEngine.easeOut(progress)
        let frame = interpolator(eased)
        lastRenderedViewport = frame
        return frame
    }

    private func scheduleFinish() {
        guard !finishScheduled else { return }
        finishScheduled = true
        Task { @MainActor [weak self] in
            self?.stopAnimation()
        }
    }

    private func stopAnimation() {
        isZooming = false
        interpolator = nil
        duration = 0
        finishScheduled = false
        if isAnimating {
            isAnimating = false
        }
    }
}

/// 历史趋势曲线（原生 SwiftUI Canvas + ZTEPlus 风格对数相机缩放引擎）：
/// - 父页面刷新实时瓦数时，只要输入点与休眠区间不变，EquatableView 跳过重算；
/// - 切范围（1h ↔ 6h ↔ 24h）执行 60/120Hz 右锚点对数推拉，紫色休眠带与曲线同步伸缩；
/// - 1h 连续单点追加柔和生长；6h/24h、首帧、休眠断口、悬停查点、切离页面及减弱动效均严格直刷不动。
struct TrendChartPlot: View, @MainActor Equatable {
    let points: [TrendPoint]
    let timeRange: TimeRange
    let unit: String
    let tintColor: Color
    var isTemperature = false
    var sleepSpans: [ChartSleepSpan] = []
    /// 用于锁定静态时间戳（如同步切范围或离屏 QA 截图）；生产传入计算时刻保证两端 `end` 完全对齐。
    var referenceNow: Date? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSectionActive) private var isSectionActive
    @State private var animator = TrendChartAnimator()
    @State private var hoverDate: Date?

    private static let yAxisWidth: CGFloat = 34
    private static let yAxisGap: CGFloat = 6
    private static let topInset: CGFloat = 10
    private static let rightInset: CGFloat = 8
    private static let xAxisHeight: CGFloat = 20

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.points == rhs.points
            && lhs.timeRange == rhs.timeRange
            && lhs.unit == rhs.unit
            && lhs.tintColor == rhs.tintColor
            && lhs.isTemperature == rhs.isTemperature
            && lhs.sleepSpans == rhs.sleepSpans
            && lhs.referenceNow == rhs.referenceNow
    }

    private var targetViewport: TrendViewport {
        TrendChartEngine.makeViewport(
            points: points,
            sleepSpans: sleepSpans,
            timeRange: timeRange,
            isTemperature: isTemperature,
            referenceNow: referenceNow ?? Date()
        )
    }

    private var isInspecting: Bool {
        hoverDate != nil
    }

    /// 供 `.onChange` 轻量比对输入数据是否变化，避免依赖完整数组深拷贝。
    private struct SyncToken: Equatable {
        let range: TimeRange
        let pointCount: Int
        let firstPointTime: Date?
        let lastPointTime: Date?
        let lastPointValue: Double?
        let sleepCount: Int
        let lastSleepEnd: Date?
        let inspecting: Bool
        let visible: Bool
        let reduceMotion: Bool
    }

    var body: some View {
        let target = targetViewport
        let yTicks = TrendChartEngine.yTicks(for: target)
        let xTicks = TrendChartEngine.xTicks(for: target)
        let domain = target.end.addingTimeInterval(-target.span)...target.end
        let visibleSleeps = visibleSleepSpans(in: domain)
        let syncToken = SyncToken(
            range: timeRange,
            pointCount: points.count,
            firstPointTime: points.first?.time,
            lastPointTime: points.last?.time,
            lastPointValue: points.last?.value,
            sleepCount: sleepSpans.count,
            lastSleepEnd: sleepSpans.last?.end,
            inspecting: isInspecting,
            visible: isSectionActive,
            reduceMotion: reduceMotion
        )

        GeometryReader { geo in
            let plotX = Self.yAxisWidth + Self.yAxisGap
            let plotWidth = max(1, geo.size.width - plotX - Self.rightInset)
            let plotHeight = max(1, geo.size.height - Self.topInset - Self.xAxisHeight)
            let plotRect = CGRect(x: plotX, y: Self.topInset, width: plotWidth, height: plotHeight)

            ZStack(alignment: .topLeading) {
                // 1. 静态 Y 轴刻度标签（按目标值一次更新，绝不随帧动画跳字）
                ForEach(0..<5, id: \.self) { idx in
                    let frac = CGFloat(idx) / 4.0
                    let y = plotRect.maxY - frac * plotRect.height
                    Text(yLabel(yTicks[idx]))
                        .font(.system(size: 10, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: Self.yAxisWidth, alignment: .trailing)
                        .position(x: Self.yAxisWidth / 2, y: y)
                }

                // 2. 原生 Canvas 渲染层：仅在动画运行期间驱动 TimelineView（消费 VSync timeline.date），空闲 0% CPU
                TimelineView(.animation(paused: !animator.isAnimating)) { timeline in
                    let viewport = animator.viewport(
                        at: timeline.date,
                        fallback: target
                    )
                    Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                        drawChart(
                            in: &context,
                            size: size,
                            viewport: viewport
                        )
                    }
                }
                .frame(width: plotRect.width, height: plotRect.height)
                .offset(x: plotRect.minX, y: plotRect.minY)
                .allowsHitTesting(false)

                // 3. 静态 X 轴时间刻度（首尾齐边不裁切）
                xAxisLabels(ticks: xTicks, plotRect: plotRect)

                // 4. 悬停查点层（虚线竖标 + 焦点圆环 + 左右自动防溢出翻转 Tooltip）
                if let hoverDate {
                    inspectionOverlay(
                        hoverDate: hoverDate,
                        target: target,
                        domain: domain,
                        visibleSleeps: visibleSleeps,
                        plotRect: plotRect
                    )
                }

                // 5. 统一在 GeometryReader 坐标系中捕获悬停与拖拽，与 plotRect / 竖标 / 圆点严格 0pt 误差对齐
                Color.clear
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            if location.x >= plotRect.minX - 6 && location.x <= plotRect.maxX + 6
                                && location.y >= plotRect.minY - 6 && location.y <= plotRect.maxY + 6
                            {
                                hoverDate = date(
                                    forPlotLocalX: location.x - plotRect.minX,
                                    plotWidth: plotRect.width,
                                    viewport: target
                                )
                            } else {
                                hoverDate = nil
                            }
                        case .ended:
                            hoverDate = nil
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if value.location.x >= plotRect.minX - 6 && value.location.x <= plotRect.maxX + 6 {
                                    hoverDate = date(
                                        forPlotLocalX: value.location.x - plotRect.minX,
                                        plotWidth: plotRect.width,
                                        viewport: target
                                    )
                                }
                            }
                            .onEnded { _ in
                                hoverDate = nil
                            }
                    )
            }
        }
        .frame(height: 184)
        .chartSurface()
        .onChange(of: syncToken, initial: true) { oldToken, newToken in
            let rangeChanged = oldToken.range != newToken.range
            if rangeChanged && hoverDate != nil {
                hoverDate = nil
            }
            animator.sync(
                target: target,
                range: timeRange,
                isInspecting: rangeChanged ? false : isInspecting,
                isVisible: isSectionActive,
                reduceMotion: reduceMotion
            )
        }
    }

    // MARK: - Canvas 核心绘制

    private func drawChart(
        in context: inout GraphicsContext,
        size: CGSize,
        viewport: TrendViewport
    ) {
        let rect = CGRect(origin: .zero, size: size)
        guard rect.width > 1, rect.height > 1 else { return }

        // 1) 水平虚线网格（5 档，与左侧 Y 轴数字逐一对齐）
        let gridColor = Color.primary.opacity(scheme == .dark ? 0.08 : 0.07)
        let dashStyle = StrokeStyle(lineWidth: 0.5, dash: [3, 3])
        for idx in 0..<5 {
            let y = rect.maxY - CGFloat(idx) / 4.0 * rect.height
            var line = Path()
            line.move(to: CGPoint(x: rect.minX, y: y))
            line.addLine(to: CGPoint(x: rect.maxX, y: y))
            context.stroke(line, with: .color(gridColor), style: dashStyle)
        }

        // 2) 裁切绘制区：休眠带与对数缩放曲线平滑滑入/滑出左边界，右侧留出 8pt 给活跃圆点微光不裁切
        let clipRect = CGRect(x: rect.minX, y: rect.minY - 8, width: rect.width + 8, height: rect.height + 16)
        context.drawLayer { layer in
            layer.clip(to: Path(clipRect))

            // 2a. 紫色休眠色带（同步参与对数缩放）
            let sleepFill = Color.bbPurple.opacity(scheme == .dark ? 0.15 : 0.09)
            let span = max(1.0, viewport.span)
            for s in viewport.sleepSpans {
                let x1 = rect.minX + CGFloat(1.0 + s.startX / span) * rect.width
                let x2 = rect.minX + CGFloat(1.0 + s.endX / span) * rect.width
                let clampedX1 = max(rect.minX, x1)
                let clampedX2 = min(rect.maxX, x2)
                if clampedX2 > clampedX1 {
                    let band = CGRect(x: clampedX1, y: rect.minY, width: clampedX2 - clampedX1, height: rect.height)
                    layer.fill(Path(band), with: .color(sleepFill))
                }
            }

            // 2b. 单调三次 Hermite 曲线、垂直渐变填充与孤立单点
            let curves = TrendChartEngine.buildCurvePaths(viewport: viewport, plotRect: rect)
            let areaGradient = Gradient(colors: [
                tintColor.opacity(scheme == .dark ? 0.27 : 0.21),
                tintColor.opacity(0.015),
            ])
            layer.fill(
                Path(curves.areaPath),
                with: .linearGradient(
                    areaGradient,
                    startPoint: CGPoint(x: rect.midX, y: rect.minY),
                    endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                )
            )
            layer.stroke(
                Path(curves.strokePath),
                with: .color(tintColor),
                style: StrokeStyle(
                    lineWidth: viewport.strokeWidth,
                    lineCap: .round,
                    lineJoin: .round
                )
            )

            for dot in curves.isolatedDots {
                let halo = CGRect(x: dot.x - 5.5, y: dot.y - 5.5, width: 11, height: 11)
                let core = CGRect(x: dot.x - 3.0, y: dot.y - 3.0, width: 6, height: 6)
                layer.fill(Path(ellipseIn: halo), with: .color(tintColor.opacity(0.20)))
                layer.fill(Path(ellipseIn: core), with: .color(tintColor))
            }

            // 2c. 右端活跃微光圆点（仅最新数据活跃且未处于悬停态时显示，复刻 ZTEPlus `.dot` 质感）
            if !isInspecting, let live = viewport.liveDot {
                let pt = TrendChartEngine.pointInPlot(
                    x: live.x,
                    value: live.value,
                    viewport: viewport,
                    plotRect: rect
                )
                if pt.x >= rect.minX - 2 && pt.x <= rect.maxX + 4 {
                    let halo = CGRect(x: pt.x - 6.5, y: pt.y - 6.5, width: 13, height: 13)
                    let core = CGRect(x: pt.x - 3.25, y: pt.y - 3.25, width: 6.5, height: 6.5)
                    layer.fill(
                        Path(ellipseIn: halo),
                        with: .color(tintColor.opacity(scheme == .dark ? 0.24 : 0.16))
                    )
                    if scheme == .light {
                        let ring = CGRect(x: pt.x - 4.25, y: pt.y - 4.25, width: 8.5, height: 8.5)
                        layer.fill(Path(ellipseIn: ring), with: .color(.white.opacity(0.92)))
                    }
                    layer.fill(Path(ellipseIn: core), with: .color(tintColor))
                }
            }
        }
    }

    // MARK: - X 轴刻度标签

    private func xAxisLabels(ticks: [Date], plotRect: CGRect) -> some View {
        let y = plotRect.maxY + 11
        return ZStack(alignment: .topLeading) {
            ForEach(0..<ticks.count, id: \.self) { idx in
                let frac = CGFloat(idx) / CGFloat(max(1, ticks.count - 1))
                let rawX = plotRect.minX + frac * plotRect.width
                let labelWidth: CGFloat = 44
                let alignment: Alignment = idx == 0 ? .leading : (idx == ticks.count - 1 ? .trailing : .center)
                let centerX: CGFloat = {
                    if idx == 0 { return plotRect.minX + labelWidth / 2 }
                    if idx == ticks.count - 1 { return plotRect.maxX - labelWidth / 2 }
                    return rawX
                }()
                Text(ticks[idx], format: .dateTime.hour().minute())
                    .font(BBType.micro.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: labelWidth, alignment: alignment)
                    .position(x: centerX, y: y)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - 悬停查点与智能防溢出 Tooltip

    @ViewBuilder
    private func inspectionOverlay(
        hoverDate: Date,
        target: TrendViewport,
        domain: ClosedRange<Date>,
        visibleSleeps: [ChartSleepSpan],
        plotRect: CGRect
    ) -> some View {
        if let sleepSpan = visibleSleeps.first(where: { hoverDate >= $0.start && hoverDate <= $0.end }) {
            let relX = hoverDate.timeIntervalSince(target.end)
            let frac = min(1.0, max(0.0, 1.0 + relX / max(1.0, target.span)))
            let cursorX = plotRect.minX + CGFloat(frac) * plotRect.width
            ZStack(alignment: .topLeading) {
                dashedVerticalLine(x: cursorX, plotRect: plotRect, color: Color.bbPurple.opacity(0.6))
                floatingTooltip(
                    cursorX: cursorX,
                    flipToLeft: frac > 0.55,
                    plotRect: plotRect
                ) {
                    sleepTooltip(sleepSpan)
                }
            }
            .allowsHitTesting(false)
        } else if let closest = closestPoint(to: hoverDate, in: domain) {
            let cursorRelX = hoverDate.timeIntervalSince(target.end)
            let cursorFrac = min(1.0, max(0.0, 1.0 + cursorRelX / max(1.0, target.span)))
            let cursorX = plotRect.minX + CGFloat(cursorFrac) * plotRect.width
            let relX = closest.time.timeIntervalSince(target.end)
            let pt = TrendChartEngine.pointInPlot(
                x: relX,
                value: closest.value,
                viewport: target,
                plotRect: plotRect
            )
            // 仅在鼠标靠近实际采样段时吸附显示焦点，避免悬停在空白未记录区时指示器瞬移到远处
            if abs(pt.x - cursorX) <= 36 {
                let frac = (pt.x - plotRect.minX) / max(1.0, plotRect.width)
                ZStack(alignment: .topLeading) {
                    dashedVerticalLine(x: pt.x, plotRect: plotRect, color: tintColor.opacity(0.5))
                    Circle()
                        .fill(tintColor.opacity(0.22))
                        .frame(width: 14, height: 14)
                        .position(x: pt.x, y: pt.y)
                    Circle()
                        .fill(tintColor)
                        .frame(width: 7, height: 7)
                        .position(x: pt.x, y: pt.y)
                    floatingTooltip(
                        cursorX: pt.x,
                        flipToLeft: frac > 0.55,
                        plotRect: plotRect
                    ) {
                        tooltip(closest)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func dashedVerticalLine(x: CGFloat, plotRect: CGRect, color: Color) -> some View {
        Path { path in
            path.move(to: CGPoint(x: x, y: plotRect.minY))
            path.addLine(to: CGPoint(x: x, y: plotRect.maxY))
        }
        .stroke(color, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
    }

    /// 复刻 ZTEPlus `.tooltip.flip` 定位逻辑：光标在左侧时浮卡放右侧，过半自动翻到左侧，永不越出图表边界。
    private func floatingTooltip<Content: View>(
        cursorX: CGFloat,
        flipToLeft: Bool,
        plotRect: CGRect,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let gap: CGFloat = 10
        let boxWidth = flipToLeft
            ? max(1, cursorX - plotRect.minX - gap)
            : max(1, plotRect.maxX - cursorX - gap)
        let originX = flipToLeft ? plotRect.minX : cursorX + gap
        return content()
            .fixedSize()
            .frame(width: boxWidth, alignment: flipToLeft ? .trailing : .leading)
            .offset(x: originX, y: plotRect.minY + 6)
    }

    // MARK: - 辅助计算与 Tooltip 卡片

    private func date(forPlotLocalX localX: CGFloat, plotWidth: CGFloat, viewport: TrendViewport) -> Date {
        let frac = min(1.0, max(0.0, Double(localX / max(1, plotWidth))))
        return viewport.end.addingTimeInterval(-viewport.span * (1.0 - frac))
    }

    private func visibleSleepSpans(in domain: ClosedRange<Date>) -> [ChartSleepSpan] {
        sleepSpans.compactMap { span in
            let start = max(span.start, domain.lowerBound)
            let end = min(span.end, domain.upperBound)
            guard end > start else { return nil }
            return ChartSleepSpan(start: start, end: end)
        }
    }

    private func closestPoint(to date: Date, in domain: ClosedRange<Date>) -> TrendPoint? {
        points.lazy.filter { domain.contains($0.time) }.min {
            abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date))
        }
    }

    private func yLabel(_ number: Double) -> String {
        if isTemperature {
            return String(format: "%.0f°", number)
        }
        if abs(number.rounded() - number) < 0.05 {
            return String(format: "%.0f%@", number, unit)
        }
        return String(format: "%.1f%@", number, unit)
    }

    private func sleepTooltip(_ span: ChartSleepSpan) -> some View {
        VStack(spacing: 2.5) {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.bbPurple)
                    .frame(width: 5, height: 5)
                Text("系统休眠")
                    .font(BBType.micro)
                    .foregroundStyle(.secondary)
            }
            Text("\(span.start, format: .dateTime.hour().minute())–\(span.end, format: .dateTime.hour().minute())")
                .font(.system(size: 11.5, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.bbInk)
            Text("休眠 \(UsageTimeFormat.duration(span.duration))")
                .font(BBType.micro.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .fixedSize()
        .productSurface(.card, tint: .bbPurple, cornerRadius: 10)
    }

    private func tooltip(_ point: TrendPoint) -> some View {
        VStack(spacing: 2) {
            Text(point.time, format: .dateTime.hour().minute())
                .font(BBType.micro.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(
                isTemperature
                    ? String(format: "%.1f°C", point.value)
                    : String(format: "%.1f%@", point.value, unit)
            )
            .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
            .foregroundStyle(Color.bbInk)
            if isTemperature, let maximum = point.maximum {
                Text(String(format: "峰值 %.1f°C", maximum))
                    .font(BBType.micro.monospacedDigit())
                    .foregroundStyle(Color.bbAmber)
            }
            if let coverage = point.coverage {
                Text(String(format: "覆盖 %.0f%%", coverage * 100))
                    .font(BBType.micro)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .fixedSize()
        .productSurface(.card, tint: tintColor, cornerRadius: 10)
    }
}

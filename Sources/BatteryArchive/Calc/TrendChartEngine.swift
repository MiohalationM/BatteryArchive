import CoreGraphics
import Foundation

/// 相对右边缘（`end = 0`）的单个采样点，供对数相机缩放、连续点生长与单调样条共用。
struct TrendRelativeSample: Equatable, Sendable {
    /// 相对最新时间轴右端点的秒数（`<= 0`，右边缘为 `0`）。
    let x: TimeInterval
    let value: Double
    /// `true` 表示与前一点之间存在休眠或记录缺口，任何帧都严禁跨此边界插值或连线。
    let breakBefore: Bool
}

/// 相对右边缘（`end = 0`）的休眠紫带区间。
struct TrendRelativeSpan: Equatable, Sendable {
    let startX: TimeInterval
    let endX: TimeInterval
}

/// 某一帧（或静态目标）的完整图表视口快照。
struct TrendViewport: Equatable, Sendable {
    let samples: [TrendRelativeSample]
    let sleepSpans: [TrendRelativeSpan]
    /// 当前可见时间跨度（秒，右边缘固定为 `0`，左边缘为 `-span`）。
    let span: TimeInterval
    let yLower: Double
    let yUpper: Double
    let strokeWidth: Double
    let end: Date
    /// 活跃末端微光圆点（仅当最新点紧邻右边缘且位于当前视口内时非 nil）。
    let liveDot: TrendRelativeSample?
}

/// 决定一次视图数据更新是否允许播放动画及采用哪种动画（纯函数，可直接单测）。
enum TrendAnimationDecision: Equatable, Sendable {
    /// 立刻直出目标态（首次加载、空态切换、非连续跳变、6h/24h 刷新、悬停查点、不可见或减弱动态效果）。
    case snapImmediate
    /// 正在范围缩放中途收到同范围新样本：不打断当前手势，待缩放结束自动落到最新视图。
    case keepCurrentZoom
    /// 范围切换（1h ↔ 6h ↔ 24h）：右锚点对数相机推拉。
    case zoom(duration: TimeInterval)
    /// 1h 范围连续单分钟新点到达：旧点轻左移、最右端新段柔和长出。
    case liveAppend(step: TimeInterval, duration: TimeInterval)
}

/// 单调三次 Hermite 分段几何输出（纯 CoreGraphics 坐标计算，可直接单测）。
struct TrendCurvePaths {
    let strokePath: CGPath
    let areaPath: CGPath
    let isolatedDots: [CGPoint]
}

/// 参考 ZTEPlus 图表数学引擎设计的原生曲线视口核心：
/// - 右锚点对数缩放（`span(t) = from.span * ratio^t`），保证推拉速度均匀；
/// - 缺口感知的时间戳并集对齐（严禁跨 `breakBefore` 休眠/漏采断口插值）；
/// - 严格的「不该动坚决不动」判定守卫；
/// - 4 等分整洁 Y 轴阶梯与单调三次 Hermite 样条（零过冲、波峰圆润）。
enum TrendChartEngine {
    /// 功耗 4 等分整洁上限档位（W）：低负载 2–3W 不会顶满画面，4 条网格线永远为整洁数字。
    private static let powerCeilingSteps: [Double] = [
        4, 8, 12, 16, 20, 28, 32, 40, 60, 80, 100, 120, 160, 200, 240, 320, 400
    ]

    /// 温度 4 等分跨度档位（°C）：每格增量均为精确整数（2/3/4/5/6/7/8/10/12/15/20/25/30°C）。
    private static let temperatureSpanSteps: [Double] = [
        8, 12, 16, 20, 24, 28, 32, 40, 48, 60, 80, 100, 120
    ]

    /// 右端活跃圆点的最大距今容忍时长（4 分钟，覆盖聚合窗口起止延迟；超过视为历史断档不亮活点）。
    static let liveDotRecencyLimit: TimeInterval = 240

    /// 与 ZTEPlus 一致的柔和缓出曲线：`1 - (1 - p)^2.35`。
    static func easeOut(_ progress: Double) -> Double {
        let p = min(1.0, max(0.0, progress))
        return 1.0 - pow(1.0 - p, 2.35)
    }

    /// 4 等分整洁 Y 轴范围：
    /// - 功耗：固定 0 起，留 15% 顶部余量向上取整洁 4 倍数档位（最低 4 W）；
    /// - 温度：自动贴合当前可见温度区间（4 等分整数刻度），让 22°C→34°C 温升清晰可读，并兼容负温。
    static func yBounds(for values: [Double], isTemperature: Bool) -> (lower: Double, upper: Double) {
        let finite = values.filter(\.isFinite)
        if !isTemperature {
            let peak = finite.max() ?? 0
            let target = max(4.0, peak * 1.15)
            let upper = powerCeilingSteps.first(where: { $0 >= target }) ?? ceil(target / 40.0) * 40.0
            return (0, upper)
        }

        guard let minV = finite.min(), let maxV = finite.max() else {
            return (0, 40)
        }
        let rawDiff = max(0, maxV - minV)
        let pad = max(2.0, rawDiff * 0.16)
        var lower = floor((minV - pad) / 4.0) * 4.0
        if minV >= 0 {
            lower = max(0, lower)
        } else {
            lower = max(-20, lower)
        }
        let neededSpan = max(8.0, (maxV + pad) - lower)
        let span = temperatureSpanSteps.first(where: { $0 >= neededSpan }) ?? ceil(neededSpan / 20.0) * 20.0
        return (lower, lower + span)
    }

    /// 构造静态目标视口。
    static func makeViewport(
        points: [TrendPoint],
        sleepSpans: [ChartSleepSpan],
        timeRange: TimeRange,
        isTemperature: Bool,
        referenceNow: Date = Date()
    ) -> TrendViewport {
        let span = timeRange.hours * 3_600.0
        let latestDataTime = max(points.last?.time ?? referenceNow, sleepSpans.last?.end ?? referenceNow)
        let end = max(referenceNow, latestDataTime)

        // 保留落在可见区间内的点，额外保留左边界外紧邻的 1 个点以便单调曲线平滑衔接到左裁切边。
        let domainStart = end.addingTimeInterval(-span)
        var samples: [TrendRelativeSample] = []
        samples.reserveCapacity(points.count)
        var visibleValues: [Double] = []
        visibleValues.reserveCapacity(points.count)

        for idx in points.indices {
            let p = points[idx]
            guard p.value.isFinite else { continue }
            let x = p.time.timeIntervalSince(end)
            if p.time >= domainStart && p.time <= end {
                samples.append(TrendRelativeSample(x: x, value: p.value, breakBefore: p.breakBefore))
                visibleValues.append(p.value)
            } else if p.time < domainStart,
                      idx + 1 < points.count,
                      points[idx + 1].time >= domainStart,
                      !points[idx + 1].breakBefore
            {
                samples.append(TrendRelativeSample(x: x, value: p.value, breakBefore: true))
            }
        }

        let relSpans: [TrendRelativeSpan] = sleepSpans.compactMap { s in
            let clampedEnd = min(s.end, end)
            let startX = s.start.timeIntervalSince(end)
            let endX = clampedEnd.timeIntervalSince(end)
            guard endX > startX, endX > -span else { return nil }
            return TrendRelativeSpan(startX: startX, endX: endX)
        }

        let (yLower, yUpper) = yBounds(for: visibleValues, isTemperature: isTemperature)
        let visibleCount = visibleValues.count
        let strokeWidth = visibleCount > 160 ? 1.7 : 2.35

        let liveDot: TrendRelativeSample?
        if let last = samples.last,
           last.x >= -min(span, liveDotRecencyLimit),
           last.x <= 0.5
        {
            liveDot = last
        } else {
            liveDot = nil
        }

        return TrendViewport(
            samples: samples,
            sleepSpans: relSpans,
            span: span,
            yLower: yLower,
            yUpper: yUpper,
            strokeWidth: strokeWidth,
            end: end,
            liveDot: liveDot
        )
    }

    /// 完整复刻 ZTEPlus 的「该动才动、不该动坚决不动」决策矩阵。
    static func decideTransition(
        previousRange: TimeRange?,
        targetRange: TimeRange,
        from: TrendViewport?,
        to target: TrendViewport,
        isInspecting: Bool,
        isVisible: Bool,
        reduceMotion: Bool,
        isCurrentlyZooming: Bool
    ) -> TrendAnimationDecision {
        guard !reduceMotion, isVisible, !isInspecting else {
            return .snapImmediate
        }
        guard let previousRange, let from else {
            return .snapImmediate
        }
        guard !from.samples.isEmpty, !target.samples.isEmpty else {
            return .snapImmediate
        }

        let rangeChanged = previousRange != targetRange
        if !rangeChanged && isCurrentlyZooming {
            return .keepCurrentZoom
        }

        if rangeChanged {
            let ratio = max(0.01, target.span / max(1, from.span))
            let duration = min(0.36, 0.25 + 0.016 * abs(log2(ratio)))
            return .zoom(duration: duration)
        }

        // 仅 1 小时图在严格单点连续推进时允许 160ms 末端生长；6h/24h 及任何非连续跳变一律静默直刷。
        guard targetRange == .hour1 else {
            return .snapImmediate
        }
        let step = target.end.timeIntervalSince(from.end)
        guard step > 0,
              step <= from.span * 0.05,
              target.samples.count >= 2,
              let latest = target.samples.last,
              !latest.breakBefore,
              let prevTarget = target.samples.dropLast().last,
              let prevTail = from.samples.last,
              abs(prevTarget.x - (prevTail.x - step)) <= 2.5,
              abs(prevTarget.value - prevTail.value) <= 0.05
        else {
            return .snapImmediate
        }
        return .liveAppend(step: step, duration: 0.16)
    }

    // MARK: - 帧插值器：范围对数缩放 & 单点生长

    /// 预计算范围缩放插值闭包（`t` 为已经过 `easeOut` 的进度 `0...1`）。
    static func makeZoomInterpolator(
        from: TrendViewport,
        to: TrendViewport
    ) -> @Sendable (Double) -> TrendViewport {
        let ratio = max(0.01, to.span / max(1, from.span))
        let wider = from.span >= to.span ? from : to
        let overlapStart = -min(from.span, to.span)
        let mergedSpans = wider.sleepSpans

        // 将两端的点按重叠边界拆开：重叠区外保留宽视口真实历史，重叠区内按时间戳并集做缺口感知对齐。
        let olderSamples = wider.samples.filter { $0.x < overlapStart - 1.0 }
        let fromRecent = from.samples.filter { $0.x >= overlapStart - 1.0 }
        let toRecent = to.samples.filter { $0.x >= overlapStart - 1.0 }

        let identicalOverlap = samplesMatchClosely(fromRecent, toRecent)
        let alignedPairs: [(x: TimeInterval, fromVal: Double, toVal: Double, breakBefore: Bool)]
        if identicalOverlap {
            alignedPairs = []
        } else {
            let bridgeFromOlder = !olderSamples.isEmpty
                && (wider.samples.first(where: { $0.x >= overlapStart - 1.0 })?.breakBefore == false)
            alignedPairs = alignOverlappingSamples(
                from: fromRecent,
                to: toRecent,
                connectFirstToOlder: bridgeFromOlder
            )
        }

        return { t in
            let span = from.span * pow(ratio, t)
            let yLower = from.yLower + (to.yLower - from.yLower) * t
            let yUpper = from.yUpper + (to.yUpper - from.yUpper) * t
            let strokeWidth = from.strokeWidth + (to.strokeWidth - from.strokeWidth) * t

            let samples: [TrendRelativeSample]
            if identicalOverlap {
                samples = wider.samples
            } else {
                var combined: [TrendRelativeSample] = []
                combined.reserveCapacity(olderSamples.count + alignedPairs.count)
                combined.append(contentsOf: olderSamples)
                for pair in alignedPairs {
                    let v = pair.fromVal + (pair.toVal - pair.fromVal) * t
                    combined.append(TrendRelativeSample(x: pair.x, value: v, breakBefore: pair.breakBefore))
                }
                samples = combined
            }

            let liveDot: TrendRelativeSample?
            if let last = samples.last,
               last.x >= -min(span, liveDotRecencyLimit),
               last.x <= 0.5
            {
                liveDot = last
            } else {
                liveDot = nil
            }

            return TrendViewport(
                samples: samples,
                sleepSpans: mergedSpans,
                span: span,
                yLower: yLower,
                yUpper: yUpper,
                strokeWidth: strokeWidth,
                end: to.end,
                liveDot: liveDot
            )
        }
    }

    /// 预计算单点连续追加生长插值闭包（`t` 为已经过 `easeOut` 的进度 `0...1`）。
    static func makeLiveAppendInterpolator(
        from: TrendViewport,
        to: TrendViewport,
        step: TimeInterval
    ) -> @Sendable (Double) -> TrendViewport {
        guard let latest = to.samples.last,
              let previous = to.samples.dropLast().last
        else {
            return { _ in to }
        }
        return { t in
            var samples: [TrendRelativeSample] = []
            samples.reserveCapacity(from.samples.count + 1)
            for s in from.samples {
                samples.append(TrendRelativeSample(x: s.x - step * t, value: s.value, breakBefore: s.breakBefore))
            }
            let tipVal = previous.value + (latest.value - previous.value) * t
            let tipX = previous.x + (latest.x - previous.x) * t + step * (1.0 - t)
            let tip = TrendRelativeSample(x: min(0, tipX), value: tipVal, breakBefore: false)
            samples.append(tip)

            let spans = from.sleepSpans.map {
                TrendRelativeSpan(startX: $0.startX - step * t, endX: $0.endX - step * t)
            }
            let yLower = from.yLower + (to.yLower - from.yLower) * t
            let yUpper = from.yUpper + (to.yUpper - from.yUpper) * t

            return TrendViewport(
                samples: samples,
                sleepSpans: spans,
                span: to.span,
                yLower: yLower,
                yUpper: yUpper,
                strokeWidth: to.strokeWidth,
                end: to.end,
                liveDot: to.liveDot != nil ? tip : nil
            )
        }
    }

    // MARK: - 缺口感知的时间戳对齐

    private static func samplesMatchClosely(_ a: [TrendRelativeSample], _ b: [TrendRelativeSample]) -> Bool {
        guard a.count == b.count else { return false }
        for idx in a.indices {
            if abs(a[idx].x - b[idx].x) > 1.0
                || abs(a[idx].value - b[idx].value) > 0.01
                || a[idx].breakBefore != b[idx].breakBefore
            {
                return false
            }
        }
        return true
    }

    private struct ContinuousSegment {
        let points: [TrendRelativeSample]
        var startX: TimeInterval { points.first?.x ?? 0 }
        var endX: TimeInterval { points.last?.x ?? 0 }

        func sample(at x: TimeInterval) -> Double? {
            guard let first = points.first, let last = points.last else { return nil }
            guard x >= first.x - 1.0, x <= last.x + 1.0 else { return nil }
            if points.count == 1 || x <= first.x { return first.value }
            if x >= last.x { return last.value }
            var lo = 0
            var hi = points.count - 1
            while lo + 1 < hi {
                let mid = (lo + hi) / 2
                if points[mid].x <= x {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let left = points[lo]
            let right = points[hi]
            let dx = right.x - left.x
            guard dx > 1e-6 else { return right.value }
            let frac = (x - left.x) / dx
            return left.value + (right.value - left.value) * frac
        }
    }

    private static func splitSegments(_ samples: [TrendRelativeSample]) -> [ContinuousSegment] {
        var result: [ContinuousSegment] = []
        var current: [TrendRelativeSample] = []
        for s in samples {
            if s.breakBefore, !current.isEmpty {
                result.append(ContinuousSegment(points: current))
                current = []
            }
            current.append(s)
        }
        if !current.isEmpty {
            result.append(ContinuousSegment(points: current))
        }
        return result
    }

    private static func valueInSegments(_ segments: [ContinuousSegment], at x: TimeInterval) -> Double? {
        for seg in segments {
            if let v = seg.sample(at: x) {
                return v
            }
        }
        return nil
    }

    /// 仅在存在连续数据的时刻对齐插值；任何落入休眠/缺口之间的空白严格断开，不跨缺口插值。
    private static func alignOverlappingSamples(
        from: [TrendRelativeSample],
        to: [TrendRelativeSample],
        connectFirstToOlder: Bool
    ) -> [(x: TimeInterval, fromVal: Double, toVal: Double, breakBefore: Bool)] {
        let fromSegments = splitSegments(from)
        let toSegments = splitSegments(to)

        let rawTimes = (from.map(\.x) + to.map(\.x)).sorted()
        var uniqueTimes: [TimeInterval] = []
        uniqueTimes.reserveCapacity(rawTimes.count)
        for x in rawTimes {
            if let last = uniqueTimes.last, abs(x - last) <= 1.0 { continue }
            uniqueTimes.append(x)
        }

        // 记录两端明确发生 breakBefore 的边界时刻，防止并集采样把相邻两段粘连。
        let breakTimes = Set(
            (from.filter(\.breakBefore).map(\.x) + to.filter(\.breakBefore).map(\.x))
                .map { Int($0.rounded()) }
        )

        var result: [(x: TimeInterval, fromVal: Double, toVal: Double, breakBefore: Bool)] = []
        result.reserveCapacity(uniqueTimes.count)
        var prevX: TimeInterval?

        for x in uniqueTimes {
            let vFrom = valueInSegments(fromSegments, at: x)
            let vTo = valueInSegments(toSegments, at: x)
            guard vFrom != nil || vTo != nil else { continue }
            let a = vFrom ?? vTo!
            let b = vTo ?? vFrom!

            // 若两采样点之间跨越了任一侧的缺口（中点处两侧都无连续段），或者显式命中 breakBefore，则标记断笔。
            var isBreak: Bool
            if prevX == nil {
                isBreak = !connectFirstToOlder || breakTimes.contains(Int(x.rounded()))
            } else {
                isBreak = breakTimes.contains(Int(x.rounded()))
                if !isBreak, let px = prevX {
                    let mid = (px + x) * 0.5
                    let midHasFrom = valueInSegments(fromSegments, at: mid) != nil
                    let midHasTo = valueInSegments(toSegments, at: mid) != nil
                    if !midHasFrom && !midHasTo {
                        isBreak = true
                    }
                }
            }
            result.append((x: x, fromVal: a, toVal: b, breakBefore: isBreak))
            prevX = x
        }
        return result
    }

    // MARK: - 单调三次 Hermite 曲线构建（复刻 ZTEPlus `curve()`）

    static func pointInPlot(
        x: TimeInterval,
        value: Double,
        viewport: TrendViewport,
        plotRect: CGRect
    ) -> CGPoint {
        let span = max(1.0, viewport.span)
        let yRange = max(1e-6, viewport.yUpper - viewport.yLower)
        let nx = 1.0 + x / span
        let ny = (value - viewport.yLower) / yRange
        let px = plotRect.minX + CGFloat(nx) * plotRect.width
        let py = plotRect.maxY - CGFloat(ny) * plotRect.height
        return CGPoint(x: px, y: py)
    }

    /// 生成单调三次 Hermite 折线路径、渐变填充闭合面积路径与孤立单点列表。
    /// 保证局部极值切线水平、段内零过冲，并在 `breakBefore` 处严格断开。
    static func buildCurvePaths(
        viewport: TrendViewport,
        plotRect: CGRect
    ) -> TrendCurvePaths {
        let stroke = CGMutablePath()
        let area = CGMutablePath()
        var isolatedDots: [CGPoint] = []

        guard plotRect.width > 0, plotRect.height > 0, !viewport.samples.isEmpty else {
            return TrendCurvePaths(strokePath: stroke, areaPath: area, isolatedDots: isolatedDots)
        }

        let segments = splitSegments(viewport.samples)
        let baseY = plotRect.maxY

        for segment in segments {
            let pts = segment.points.map {
                pointInPlot(x: $0.x, value: $0.value, viewport: viewport, plotRect: plotRect)
            }
            guard !pts.isEmpty else { continue }
            if pts.count == 1 {
                if pts[0].x >= plotRect.minX - 4 && pts[0].x <= plotRect.maxX + 4 {
                    isolatedDots.append(pts[0])
                }
                continue
            }

            // 计算屏幕坐标下的单调 Hermite 切线（与 ZTEPlus 同一调和平均公式）
            let n = pts.count
            var slopes = [CGFloat](repeating: 0, count: n - 1)
            for i in 0..<(n - 1) {
                let dx = pts[i + 1].x - pts[i].x
                slopes[i] = abs(dx) > 1e-6 ? (pts[i + 1].y - pts[i].y) / dx : 0
            }
            var tangents = [CGFloat](repeating: 0, count: n)
            if n > 2 {
                for i in 1..<(n - 1) {
                    let left = slopes[i - 1]
                    let right = slopes[i]
                    if left * right > 0 {
                        tangents[i] = 2.0 * left * right / (left + right)
                    } else {
                        tangents[i] = 0
                    }
                }
            }

            stroke.move(to: pts[0])
            area.move(to: CGPoint(x: pts[0].x, y: baseY))
            area.addLine(to: pts[0])

            for i in 1..<n {
                let a = pts[i - 1]
                let b = pts[i]
                let h = (b.x - a.x) / 3.0
                let c1 = CGPoint(x: a.x + h, y: a.y + h * tangents[i - 1])
                let c2 = CGPoint(x: b.x - h, y: b.y - h * tangents[i])
                stroke.addCurve(to: b, control1: c1, control2: c2)
                area.addCurve(to: b, control1: c1, control2: c2)
            }

            area.addLine(to: CGPoint(x: pts[n - 1].x, y: baseY))
            area.closeSubpath()
        }

        return TrendCurvePaths(strokePath: stroke, areaPath: area, isolatedDots: isolatedDots)
    }

    /// 5 等分 Y 轴刻度值（底部 → 顶部，固定对应目标视口，绝不随帧动画跳动）。
    static func yTicks(for viewport: TrendViewport) -> [Double] {
        let step = (viewport.yUpper - viewport.yLower) / 4.0
        return (0...4).map { viewport.yLower + step * Double($0) }
    }

    /// 5 等分 X 轴时间刻度（左端 → 右端，固定对应目标视口）。
    static func xTicks(for viewport: TrendViewport) -> [Date] {
        (0...4).map { idx in
            let frac = Double(idx) / 4.0
            return viewport.end.addingTimeInterval(-viewport.span * (1.0 - frac))
        }
    }
}

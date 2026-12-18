import CoreGraphics
import Foundation
import Testing
@testable import BatteryArchive

@Suite struct TrendChartEngineTests {
    @Test func yAxisUsesCleanFourIntervalStepsForPowerAndAutoFitsTemperature() {
        // 功耗：低载 2.1W 维持 4W 下限，不把轻度波动顶到画面顶部
        let idlePower = TrendChartEngine.yBounds(for: [1.8, 2.1], isTemperature: false)
        #expect(idlePower.lower == 0)
        #expect(idlePower.upper == 4)

        // 功耗：13.2W + 15% 余量 = 15.18W -> 16W（4 格整洁刻度 0/4/8/12/16）
        let midPower = TrendChartEngine.yBounds(for: [4.0, 13.2], isTemperature: false)
        #expect(midPower.lower == 0)
        #expect(midPower.upper == 16)

        // 功耗：28W + 15% = 32.2W -> 40W（0/10/20/30/40）
        let highPower = TrendChartEngine.yBounds(for: [5.0, 28.0], isTemperature: false)
        #expect(highPower.lower == 0)
        #expect(highPower.upper == 40)

        // 温度：22°C~34°C 自动贴合到 4 等分整洁区间，不从 0°C 起画压扁温升曲线
        let warmTemp = TrendChartEngine.yBounds(for: [22.0, 34.0], isTemperature: true)
        #expect(warmTemp.lower >= 16)
        #expect(warmTemp.upper <= 40)
        #expect(warmTemp.lower < 22.0 && warmTemp.upper > 34.0)
        let tempStep = (warmTemp.upper - warmTemp.lower) / 4.0
        #expect(abs(tempStep.rounded() - tempStep) < 1e-6)

        // 冬季负温：向下扩展容纳负值
        let coldTemp = TrendChartEngine.yBounds(for: [-5.0, 10.0], isTemperature: true)
        #expect(coldTemp.lower < -5.0)
        #expect(coldTemp.upper > 10.0)
    }

    @Test func animationDecisionEnforcesAllEightDoNotAnimateGuards() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func series(count: Int, end: Date, breakLast: Bool = false) -> [TrendPoint] {
            (0..<count).map { idx in
                let offset = Double(idx - (count - 1)) * 60.0
                return TrendPoint(
                    time: end.addingTimeInterval(offset),
                    value: 5.0 + Double(idx % 4),
                    breakBefore: breakLast && idx == count - 1
                )
            }
        }

        let vp1h = TrendChartEngine.makeViewport(
            points: series(count: 10, end: base),
            sleepSpans: [],
            timeRange: .hour1,
            isTemperature: false,
            referenceNow: base
        )
        let vp6h = TrendChartEngine.makeViewport(
            points: series(count: 20, end: base),
            sleepSpans: [],
            timeRange: .day6,
            isTemperature: false,
            referenceNow: base
        )
        let vpEmpty = TrendChartEngine.makeViewport(
            points: [],
            sleepSpans: [],
            timeRange: .hour1,
            isTemperature: false,
            referenceNow: base
        )

        // 1. 首次挂载 -> 不动画
        #expect(TrendChartEngine.decideTransition(
            previousRange: nil, targetRange: .hour1, from: nil, to: vp1h,
            isInspecting: false, isVisible: true, reduceMotion: false, isCurrentlyZooming: false
        ) == .snapImmediate)

        // 2. 空态进入有数据 -> 不动画
        #expect(TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .hour1, from: vpEmpty, to: vp1h,
            isInspecting: false, isVisible: true, reduceMotion: false, isCurrentlyZooming: false
        ) == .snapImmediate)

        // 3. 悬停查点 / 页面不可见 / 减弱动态效果 -> 全部不动画
        #expect(TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .day6, from: vp1h, to: vp6h,
            isInspecting: true, isVisible: true, reduceMotion: false, isCurrentlyZooming: false
        ) == .snapImmediate)
        #expect(TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .day6, from: vp1h, to: vp6h,
            isInspecting: false, isVisible: false, reduceMotion: false, isCurrentlyZooming: false
        ) == .snapImmediate)
        #expect(TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .day6, from: vp1h, to: vp6h,
            isInspecting: false, isVisible: true, reduceMotion: true, isCurrentlyZooming: false
        ) == .snapImmediate)

        // 4. 合法范围切换（1h -> 6h）-> 对数缩放
        let zoomDecision = TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .day6, from: vp1h, to: vp6h,
            isInspecting: false, isVisible: true, reduceMotion: false, isCurrentlyZooming: false
        )
        if case .zoom(let duration) = zoomDecision {
            #expect(duration >= 0.25 && duration <= 0.36)
        } else {
            Issue.record("Expected .zoom decision, got \(zoomDecision)")
        }

        // 5. 缩放进行中收到同范围新点 -> 不打断当前缩放
        let nextMin = base.addingTimeInterval(60)
        var extendedPoints = series(count: 10, end: base)
        extendedPoints.append(TrendPoint(time: nextMin, value: 9.2, breakBefore: false))
        let vp1hNext = TrendChartEngine.makeViewport(
            points: extendedPoints,
            sleepSpans: [],
            timeRange: .hour1,
            isTemperature: false,
            referenceNow: nextMin
        )
        #expect(TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .hour1, from: vp1h, to: vp1hNext,
            isInspecting: false, isVisible: true, reduceMotion: false, isCurrentlyZooming: true
        ) == .keepCurrentZoom)

        // 6. 1h 单点连续推进 -> 160ms 末端生长
        #expect(TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .hour1, from: vp1h, to: vp1hNext,
            isInspecting: false, isVisible: true, reduceMotion: false, isCurrentlyZooming: false
        ) == .liveAppend(step: 60, duration: 0.16))

        // 7. 6h / 24h 历史跨度收到新分钟点 -> 静默直刷不动画
        var extended6h = series(count: 20, end: base)
        extended6h.append(TrendPoint(time: nextMin, value: 9.2, breakBefore: false))
        let vp6hNext = TrendChartEngine.makeViewport(
            points: extended6h,
            sleepSpans: [],
            timeRange: .day6,
            isTemperature: false,
            referenceNow: nextMin
        )
        #expect(TrendChartEngine.decideTransition(
            previousRange: .day6, targetRange: .day6, from: vp6h, to: vp6hNext,
            isInspecting: false, isVisible: true, reduceMotion: false, isCurrentlyZooming: false
        ) == .snapImmediate)

        // 8. 1h 休眠断口（breakBefore == true）或大跨度补录（10 分钟）-> 严禁生长动画
        var sleepWakePoints = series(count: 10, end: base)
        sleepWakePoints.append(TrendPoint(time: nextMin, value: 9.2, breakBefore: true))
        let vp1hBreak = TrendChartEngine.makeViewport(
            points: sleepWakePoints,
            sleepSpans: [],
            timeRange: .hour1,
            isTemperature: false,
            referenceNow: nextMin
        )
        #expect(TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .hour1, from: vp1h, to: vp1hBreak,
            isInspecting: false, isVisible: true, reduceMotion: false, isCurrentlyZooming: false
        ) == .snapImmediate)

        let jump10m = base.addingTimeInterval(600)
        var jumpPoints = series(count: 10, end: base)
        jumpPoints.append(TrendPoint(time: jump10m, value: 9.2, breakBefore: false))
        let vp1hJump = TrendChartEngine.makeViewport(
            points: jumpPoints,
            sleepSpans: [],
            timeRange: .hour1,
            isTemperature: false,
            referenceNow: jump10m
        )
        #expect(TrendChartEngine.decideTransition(
            previousRange: .hour1, targetRange: .hour1, from: vp1h, to: vp1hJump,
            isInspecting: false, isVisible: true, reduceMotion: false, isCurrentlyZooming: false
        ) == .snapImmediate)
    }

    @Test func logarithmicZoomAndHermitePathsPreserveSleepGaps() {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        // 构造含 20 分钟休眠断口的 6h 序列，验证缩放中间帧绝不跨断口粘连
        let older = (0..<10).map { i in
            TrendPoint(time: end.addingTimeInterval(-14_400 + Double(i) * 600), value: 7.0 + Double(i % 3))
        }
        let recentBeforeSleep = (0..<10).map { i in
            TrendPoint(time: end.addingTimeInterval(-3_000 + Double(i) * 60), value: 6.0 + Double(i) * 0.2)
        }
        let recentAfterSleep = (0..<10).map { i in
            TrendPoint(
                time: end.addingTimeInterval(-540 + Double(i) * 60),
                value: 11.0 - Double(i) * 0.3,
                breakBefore: i == 0
            )
        }
        let sleepSpan = ChartSleepSpan(
            start: end.addingTimeInterval(-2_400),
            end: end.addingTimeInterval(-600)
        )

        let vp1h = TrendChartEngine.makeViewport(
            points: recentBeforeSleep + recentAfterSleep,
            sleepSpans: [sleepSpan],
            timeRange: .hour1,
            isTemperature: false,
            referenceNow: end
        )
        // 模拟 6h 经抽稀后最近 1 小时点数略少（触发时间戳对齐分支）
        let thinnedRecent = [recentBeforeSleep[0], recentBeforeSleep[4], recentBeforeSleep[9]]
            + [recentAfterSleep[0], recentAfterSleep[5], recentAfterSleep[9]]
        let vp6h = TrendChartEngine.makeViewport(
            points: older + thinnedRecent,
            sleepSpans: [sleepSpan],
            timeRange: .day6,
            isTemperature: false,
            referenceNow: end
        )

        let zoom = TrendChartEngine.makeZoomInterpolator(from: vp1h, to: vp6h)
        let mid = zoom(0.5)
        // 对数缩放中点应等于几何均值 sqrt(3600 * 21600)
        let expectedMidSpan = sqrt(vp1h.span * vp6h.span)
        #expect(abs(mid.span - expectedMidSpan) < 1.0)
        // 休眠后首点（x = -540）在缩放中点帧依然保留 breakBefore == true
        let wakeSample = mid.samples.first(where: { abs($0.x - (-540)) <= 1.0 })
        #expect(wakeSample?.breakBefore == true)

        // 构建单调 Hermite 路径（含休眠断口与孤立单点）
        var withIsolated = vp1h.samples
        withIsolated.insert(TrendRelativeSample(x: -1_500, value: 9.0, breakBefore: true), at: 10)
        let vpWithDot = TrendViewport(
            samples: withIsolated,
            sleepSpans: vp1h.sleepSpans,
            span: vp1h.span,
            yLower: vp1h.yLower,
            yUpper: vp1h.yUpper,
            strokeWidth: vp1h.strokeWidth,
            end: end,
            liveDot: vp1h.liveDot
        )
        let paths = TrendChartEngine.buildCurvePaths(
            viewport: vpWithDot,
            plotRect: CGRect(x: 0, y: 0, width: 520, height: 150)
        )
        #expect(!paths.strokePath.isEmpty)
        #expect(!paths.areaPath.isEmpty)
        #expect(paths.isolatedDots.count == 1)
    }

    @MainActor
    @Test func animatorPreservesPreviousViewportAcrossBodyBeforeOnChangeAndZoomsSmoothly() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let pts1h = (0..<12).map { i in
            TrendPoint(time: base.addingTimeInterval(-Double(11 - i) * 300), value: 5.0 + Double(i % 4))
        }
        let pts6h = (0..<24).map { i in
            TrendPoint(time: base.addingTimeInterval(-Double(23 - i) * 900), value: 6.0 + Double(i % 5))
        }
        let vp1h = TrendChartEngine.makeViewport(points: pts1h, sleepSpans: [], timeRange: .hour1, isTemperature: false, referenceNow: base)
        let vp6h = TrendChartEngine.makeViewport(points: pts6h, sleepSpans: [], timeRange: .day6, isTemperature: false, referenceNow: base)

        let animator = TrendChartAnimator()
        // 首次挂载：直接呈现 1h，不启动动画
        #expect(animator.viewport(at: base, fallback: vp1h).span == 3_600)
        animator.sync(target: vp1h, range: .hour1, isInspecting: false, isVisible: true, reduceMotion: false, now: base)
        #expect(!animator.isAnimating)

        // 模拟 SwiftUI 切范围真实顺序：先跑 body（传入新 vp6h），再跑 onChange(sync)
        let preSyncFrame = animator.viewport(at: base, fallback: vp6h)
        #expect(preSyncFrame.span == 3_600)

        animator.sync(target: vp6h, range: .day6, isInspecting: false, isVisible: true, reduceMotion: false, now: base)
        #expect(animator.isAnimating)

        // 动画中段（120ms）必须处于 1h 与 6h 之间，而非直接跳到 6h
        let midFrame = animator.viewport(at: base.addingTimeInterval(0.12), fallback: vp6h)
        #expect(midFrame.span > 4_000 && midFrame.span < 20_500)

        // 动画结束后精确落回 6h
        let endFrame = animator.viewport(at: base.addingTimeInterval(0.50), fallback: vp6h)
        #expect(endFrame.span == 21_600)
    }
}

import SwiftUI
import Charts

private struct PowerRangeStats: Sendable {
    var average: Double = 0
    var peak: Double = 0
    var low: Double? = nil
    var sampleCount: Int = 0
    var coverage: TimeInterval = 0
}

private struct PowerRangeComputed: Sendable {
    var timeRange: TimeRange
    var referenceNow: Date
    var loadPoints: [TrendPoint]
    var temperaturePoints: [TrendPoint]
    var sleepSpans: [ChartSleepSpan]
    var rangeTemperaturePeak: Double?
    var legacyLoadSnapshots: [BatterySnapshot]
    var rangeStats: PowerRangeStats
    var rangeOverallCoverage: Double
    var rangeSleepSeconds: TimeInterval
    var rangeActiveCoverage: Double
}

/// 功耗页信息架构：整机功耗 → 分项功耗 → 高耗电应用 → 功耗趋势 / 温度与热状态 → 电源诊断（高级采样配置统一收口在「设置」页）。
///
/// 失效边界：页面根视图只持有历史状态（快照、时间范围等低频字段），
/// 每秒变化的整机功耗/电池功率/温度/组件读数/热状态与按需进程归因全部收进独立叶视图，历史 Chart 经
/// EquatableView 与输入绑定，不被实时值带着重建。
struct PowerAnalysisView: View {
    @Environment(PowerSampler.self) private var sampler
    @Environment(ProductNavigation.self) private var navigation
    @Environment(\.isSectionActive) private var isSectionActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var snapshots: [BatterySnapshot] = []
    @State private var usageBuckets: [UsageBucket] = []
    @State private var loadPoints: [TrendPoint] = []
    @State private var temperaturePoints: [TrendPoint] = []
    @State private var sleepSpans: [ChartSleepSpan] = []
    @State private var rangeTemperaturePeak: Double?
    @State private var legacyLoadSnapshots: [BatterySnapshot] = []
    @State private var rangeStats = PowerRangeStats()
    @State private var rangeOverallCoverage: Double = 0
    @State private var rangeSleepSeconds: TimeInterval = 0
    @State private var rangeActiveCoverage: Double = 0
    @State private var timeRange: TimeRange = .hour1
    /// 图表与统计卡实际展示的范围：与计算结果在同一事务内原子切换，保证零撕裂帧。
    @State private var displayedTimeRange: TimeRange = .hour1
    @State private var chartReferenceNow: Date = Date()
    @State private var needsSnapshotReload = true
    @State private var computeGeneration: UInt64 = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ProductPageHeader(
                title: L("功耗"),
                subtitle: L("整机功耗、分项估算与趋势"),
                systemImage: "bolt.fill",
                tint: .bbAmber
            )

            ScrollView {
                LazyVStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
                    PowerLoadHero(sampler: sampler)
                    ComponentBreakdownCard(sampler: sampler) {
                        navigation.openAdvancedSamplingSettings()
                    }
                    ProcessAttributionCard(monitor: sampler.processEnergyMonitor, sampler: sampler)
                    historyCard
                    temperatureCard
                    PowerDiagnosticsSection(sampler: sampler)
                    dataSourceFootnote
                }
                .padding(.horizontal, BBDesign.pagePadding)
                .padding(.bottom, 28)
                .frame(maxWidth: BBDesign.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .productScrollEdges()
            .task {
                await reloadSnapshotsAsync()
            }
            .onReceive(NotificationCenter.default.publisher(for: .batterySnapshotsDidChange)) { _ in
                if isSectionActive {
                    Task { await reloadSnapshotsAsync() }
                } else {
                    needsSnapshotReload = true
                }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                if isSectionActive {
                    Task { await reloadSnapshotsAsync() }
                } else {
                    needsSnapshotReload = true
                }
            }
            .onChange(of: isSectionActive) { _, active in
                if active && needsSnapshotReload {
                    Task { await reloadSnapshotsAsync() }
                }
            }
            .onChange(of: timeRange) {
                // 24 小时内最多约 1440 条分钟快照，主线程单趟聚合 <1ms；
                // 同步算出新视口即可在点击分段按钮的第 1 帧无缝启动 Canvas 对数相机缩放，零起步延迟。
                computeGeneration &+= 1
                let anchorNow = chartReferenceNow
                let computed = Self.computeRangeData(
                    from: snapshots,
                    usageBuckets: usageBuckets,
                    liveUsageBuckets: sampler.liveUsageBuckets(),
                    timeRange: timeRange,
                    now: max(anchorNow, Date())
                )
                applyComputed(computed)
            }
        }
    }

    @MainActor
    private func reloadSnapshotsAsync() async {
        needsSnapshotReload = false
        computeGeneration &+= 1
        let gen = computeGeneration
        let range = timeRange
        let liveUsage = sampler.liveUsageBuckets()
        let (loaded, storedUsage, computed) = await Task.detached(priority: .userInitiated) {
            let now = Date()
            let loaded = DataStore.shared.localSnapshots()
            let maxRangeHours = TimeRange.allCases.map(\.hours).max() ?? 24
            let usageInterval = DateInterval(
                start: now.addingTimeInterval(-maxRangeHours * 3_600),
                end: now
            )
            let storedUsage = DataStore.shared.usageHistory(in: usageInterval, now: now).buckets
            let computed = Self.computeRangeData(
                from: loaded,
                usageBuckets: storedUsage,
                liveUsageBuckets: liveUsage,
                timeRange: range,
                now: now
            )
            return (loaded, storedUsage, computed)
        }.value
        guard !Task.isCancelled, gen == computeGeneration else { return }
        snapshots = loaded
        usageBuckets = storedUsage
        applyComputed(computed)
    }

    @MainActor
    private func applyComputed(_ computed: PowerRangeComputed) {
        // 统计数字、坐标刻度与目标视口均在禁用隐式 SwiftUI 动画的同一事务内直切；
        // 真正的视口对数推拉与 1h 单点生长由 TrendChartPlot 内部 Canvas 引擎按严苛规则驱动。
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            displayedTimeRange = computed.timeRange
            chartReferenceNow = computed.referenceNow
            loadPoints = computed.loadPoints
            temperaturePoints = computed.temperaturePoints
            sleepSpans = computed.sleepSpans
            rangeTemperaturePeak = computed.rangeTemperaturePeak
            legacyLoadSnapshots = computed.legacyLoadSnapshots
            rangeStats = computed.rangeStats
            rangeOverallCoverage = computed.rangeOverallCoverage
            rangeSleepSeconds = computed.rangeSleepSeconds
            rangeActiveCoverage = computed.rangeActiveCoverage
        }
    }

    // MARK: - 范围数据重建（纯计算，单趟扫描，可在后台执行）

    nonisolated private static func computeRangeData(
        from source: [BatterySnapshot],
        usageBuckets: [UsageBucket],
        liveUsageBuckets: [UsageBucket],
        timeRange: TimeRange,
        now: Date = Date()
    ) -> PowerRangeComputed {
        let cutoff = now.addingTimeInterval(-timeRange.hours * 3600)
        // 单趟扫描同时完成：折线系统/温度去重、总覆盖率统计、达标聚合摘要与旧快照回退筛选，
        // 口径与 RangeStatistics.systemPowerSummary / overallSystemCoverage 保持严格一致。
        var uniqueSystemByWindow: [Date: BatterySnapshot] = [:]
        var uniqueTempByWindow: [Date: BatterySnapshot] = [:]
        var bestUsableSystemByWindow: [Date: BatterySnapshot] = [:]
        var bestCoverageByWindow: [Date: Double] = [:]
        var legacyCandidates: [BatterySnapshot] = []
        var hasAggregates = false

        for snap in source {
            if let windowStart = snap.aggregateWindowStart,
               windowStart >= cutoff, windowStart < now
            {
                hasAggregates = true

                if let existing = uniqueSystemByWindow[windowStart] {
                    let newCov = snap.systemCoverage ?? 0
                    let oldCov = existing.systemCoverage ?? 0
                    if newCov > oldCov || (newCov == oldCov && snap.timestamp > existing.timestamp) {
                        uniqueSystemByWindow[windowStart] = snap
                    }
                } else {
                    uniqueSystemByWindow[windowStart] = snap
                }

                if let existing = uniqueTempByWindow[windowStart] {
                    let newCov = snap.temperatureCoverage ?? 0
                    let oldCov = existing.temperatureCoverage ?? 0
                    if newCov > oldCov || (newCov == oldCov && snap.timestamp > existing.timestamp) {
                        uniqueTempByWindow[windowStart] = snap
                    }
                } else {
                    uniqueTempByWindow[windowStart] = snap
                }

                let rawCov = snap.systemCoverage ?? 0
                let clampedCov = rawCov.isFinite ? min(1, max(0, rawCov)) : 0
                if let existingCov = bestCoverageByWindow[windowStart] {
                    if clampedCov > existingCov {
                        bestCoverageByWindow[windowStart] = clampedCov
                    }
                } else {
                    bestCoverageByWindow[windowStart] = clampedCov
                }

                if let coverage = snap.systemCoverage, coverage.isFinite, coverage >= 0.8,
                   let avg = snap.systemPowerAverage, avg.isFinite,
                   let wh = snap.systemEnergyWh, wh.isFinite, wh >= 0
                {
                    if let existing = bestUsableSystemByWindow[windowStart] {
                        let existingCov = existing.systemCoverage ?? 0
                        if coverage > existingCov || (coverage == existingCov && snap.timestamp >= existing.timestamp) {
                            bestUsableSystemByWindow[windowStart] = snap
                        }
                    } else {
                        bestUsableSystemByWindow[windowStart] = snap
                    }
                }
            }

            if !hasAggregates,
               snap.timestamp >= cutoff, snap.timestamp <= now,
               snap.trustedSystemLoad != nil
            {
                legacyCandidates.append(snap)
            }
        }

        let inRange = uniqueSystemByWindow.values.sorted {
            ($0.aggregateWindowStart ?? $0.timestamp) < ($1.aggregateWindowStart ?? $1.timestamp)
        }
        let tempInRange = uniqueTempByWindow.values.sorted {
            ($0.aggregateWindowStart ?? $0.timestamp) < ($1.aggregateWindowStart ?? $1.timestamp)
        }

        let loadPoints = trendPoints(
            from: inRange,
            value: { $0.systemPowerAverage },
            coverageGate: { ($0.systemCoverage ?? 0) >= 0.8 },
            maximum: { _ in nil },
            coverage: { $0.systemCoverage }
        )
        let temperaturePoints = trendPoints(
            from: tempInRange,
            value: { $0.temperatureAverage },
            coverageGate: { ($0.temperatureCoverage ?? 0) >= 0.5 },
            maximum: { $0.temperatureMaximum },
            coverage: { $0.temperatureCoverage }
        )
        // 区间最高温度必须在抽稀之前基于全量有效窗口计算，防止 24h 抽稀丢弃短时高温峰值。
        let rangeTemperaturePeak = tempInRange.compactMap { snap -> Double? in
            if let maxT = snap.temperatureMaximum, maxT.isFinite { return maxT }
            if (snap.temperatureCoverage ?? 0) >= 0.5, let avgT = snap.temperatureAverage, avgT.isFinite { return avgT }
            return nil
        }.max()

        let sleepSpans = UsageHistoryAnalysis.sleepSpans(
            stored: usageBuckets,
            live: liveUsageBuckets,
            in: DateInterval(start: cutoff, end: now),
            now: now
        )
        let totalRangeSeconds = now.timeIntervalSince(cutoff)
        let rangeSleepSeconds = min(totalRangeSeconds, sleepSpans.reduce(0.0) { $0 + $1.duration })
        let coveredSeconds = bestCoverageByWindow.values.reduce(0.0) { $0 + $1 * 60 }
        let rangeOverallCoverage: Double
        let rangeActiveCoverage: Double
        if totalRangeSeconds > 0 {
            rangeOverallCoverage = min(1, max(0, coveredSeconds / totalRangeSeconds))
            let activeSeconds = max(0, totalRangeSeconds - rangeSleepSeconds)
            rangeActiveCoverage = activeSeconds > 0
                ? min(1, max(0, coveredSeconds / activeSeconds))
                : 1.0
        } else {
            rangeOverallCoverage = 0
            rangeActiveCoverage = 0
        }

        let aggregateStats: PowerRangeStats? = {
            guard !bestUsableSystemByWindow.isEmpty else { return nil }
            var totalEnergy = 0.0
            var effectiveSeconds = 0.0
            var maxPeak = 0.0
            var minAvg: Double?
            for snap in bestUsableSystemByWindow.values {
                let cov = min(1, max(0, snap.systemCoverage ?? 0))
                totalEnergy += snap.systemEnergyWh ?? 0
                effectiveSeconds += cov * 60
                if let peak = snap.systemPowerPeak, peak.isFinite {
                    maxPeak = max(maxPeak, peak)
                }
                if let avg = snap.systemPowerAverage, avg.isFinite {
                    minAvg = minAvg.map { min($0, avg) } ?? avg
                }
            }
            let effectiveHours = effectiveSeconds / 3600
            guard effectiveHours > 0 else { return nil }
            let averageWatts = totalEnergy / effectiveHours
            return PowerRangeStats(
                average: averageWatts,
                peak: max(maxPeak, averageWatts),
                low: minAvg,
                sampleCount: bestUsableSystemByWindow.count,
                coverage: effectiveSeconds
            )
        }()

        let legacySnapshots: [BatterySnapshot]
        let legacyStats: PowerRangeStats
        if hasAggregates {
            legacySnapshots = []
            legacyStats = PowerRangeStats()
        } else {
            let sortedLegacy = legacyCandidates.sorted { $0.timestamp < $1.timestamp }
            var count = 0
            var sum = 0.0
            var peak = 0.0
            var low: Double?
            for snap in sortedLegacy where snap.wattage > 0.05 {
                count += 1
                sum += snap.wattage
                peak = max(peak, snap.wattage)
                low = low.map { min($0, snap.wattage) } ?? snap.wattage
            }
            legacySnapshots = sortedLegacy
            legacyStats = PowerRangeStats(
                average: count > 0 ? sum / Double(count) : 0,
                peak: count > 0 ? peak : 0,
                low: low,
                sampleCount: sortedLegacy.count,
                coverage: max(0, (sortedLegacy.last?.timestamp.timeIntervalSince(sortedLegacy.first?.timestamp ?? now)) ?? 0)
            )
        }

        return PowerRangeComputed(
            timeRange: timeRange,
            referenceNow: now,
            loadPoints: loadPoints,
            temperaturePoints: temperaturePoints,
            sleepSpans: sleepSpans,
            rangeTemperaturePeak: rangeTemperaturePeak,
            legacyLoadSnapshots: legacySnapshots,
            rangeStats: aggregateStats ?? legacyStats,
            rangeOverallCoverage: rangeOverallCoverage,
            rangeSleepSeconds: rangeSleepSeconds,
            rangeActiveCoverage: rangeActiveCoverage
        )
    }

    nonisolated private static func trendPoints(
        from snaps: [BatterySnapshot],
        value: (BatterySnapshot) -> Double?,
        coverageGate: (BatterySnapshot) -> Bool,
        maximum: (BatterySnapshot) -> Double?,
        coverage: (BatterySnapshot) -> Double?
    ) -> [TrendPoint] {
        var points: [TrendPoint] = []
        var previousTime: Date?
        for snap in snaps {
            guard let v = value(snap), coverageGate(snap) else { continue }
            let time = snap.aggregateWindowStart ?? snap.timestamp
            let isGap = previousTime.map { time.timeIntervalSince($0) > 90 } ?? false
            points.append(TrendPoint(
                time: time,
                value: v,
                maximum: maximum(snap),
                coverage: coverage(snap),
                breakBefore: isGap
            ))
            previousTime = time
        }
        return ChartDownsampler.downsampleTrendPoints(points, maxPoints: 240)
    }

    private static func legacyPoints(_ snaps: [BatterySnapshot]) -> [TrendPoint] {
        var points: [TrendPoint] = []
        var previousTime: Date?
        for snap in snaps {
            let isGap = previousTime.map { snap.timestamp.timeIntervalSince($0) > 90 } ?? false
            points.append(TrendPoint(time: snap.timestamp, value: snap.wattage, breakBefore: isGap))
            previousTime = snap.timestamp
        }
        // 在原始连续序列上标记真实缺口后再抽稀，避免 6h/24h 抽稀后点距 >90s 把整条曲线拆碎。
        return ChartDownsampler.downsampleTrendPoints(points, maxPoints: 240)
    }

    private var hasRangeStats: Bool {
        rangeStats.sampleCount > 0
    }

    // MARK: - 历史趋势

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L("功耗趋势"), systemImage: "waveform.path.ecg", tint: .bbAmber) {
                ProductSegmentedControl(
                    title: L("时间范围"),
                    selection: $timeRange,
                    options: TimeRange.allCases.map { .init($0, L($0.rawValue)) },
                    tint: .bbBlue
                )
                .frame(width: 210)
            }

            HStack(spacing: 10) { rangeStatTiles }

            HStack(spacing: 12) {
                ChartLegendItem(
                    label: L("整机功耗"),
                    color: .bbAmber,
                    value: currentLoadText
                )
                if rangeSleepSeconds >= 60 {
                    ChartLegendItem(
                        label: L("休眠"),
                        color: .bbPurple,
                        value: UsageTimeFormat.duration(rangeSleepSeconds)
                    )
                }
                Spacer()
                StatusPillBadge(text: coverageText, tint: coverageTint)
            }

            if loadPoints.isEmpty && legacyLoadSnapshots.isEmpty {
                EmptyChartState(
                    title: rangeSleepSeconds >= 60
                        ? Lf("最近 %@ 主要处于休眠", L(displayedTimeRange.rawValue))
                        : L("正在建立功耗趋势"),
                    detail: rangeSleepSeconds >= 60
                        ? L("休眠期间不采集瞬时功耗，唤醒后将继续绘制曲线")
                        : L("有可用功耗数据后这里会持续更新"),
                    systemImage: rangeSleepSeconds >= 60 ? "moon.zzz.fill" : "bolt.slash"
                )
            } else if !loadPoints.isEmpty {
                TrendChartPlot(
                    points: loadPoints,
                    timeRange: displayedTimeRange,
                    unit: "W",
                    tintColor: .bbAmber,
                    sleepSpans: sleepSpans,
                    referenceNow: chartReferenceNow
                )
                .equatable()
            } else {
                TrendChartPlot(
                    points: Self.legacyPoints(legacyLoadSnapshots),
                    timeRange: displayedTimeRange,
                    unit: "W",
                    tintColor: .bbAmber,
                    sleepSpans: sleepSpans,
                    referenceNow: chartReferenceNow
                )
                .equatable()
            }
        }
        .productCard(accent: .bbAmber)
    }

    @ViewBuilder
    private var rangeStatTiles: some View {
        StatTile(
            icon: "chart.bar.fill",
            tint: .bbBlue,
            value: hasRangeStats ? String(format: "%.1f", rangeStats.average) : "—",
            unit: "W",
            label: L("平均功耗")
        )
        StatTile(
            icon: "arrow.up.circle.fill",
            tint: .bbAmber,
            value: hasRangeStats ? String(format: "%.1f", rangeStats.peak) : "—",
            unit: "W",
            label: L("峰值功耗")
        )
        StatTile(
            icon: "arrow.down.circle.fill",
            tint: .bbMint,
            value: hasRangeStats ? rangeStats.low.map { String(format: "%.1f", $0) } ?? "—" : "—",
            unit: "W",
            label: L("最低功耗")
        )
    }

    private var currentLoadText: String? {
        if let last = loadPoints.last {
            return String(format: "%.1f W", last.value)
        }
        return legacyLoadSnapshots.last.map { String(format: "%.1f W", $0.wattage) }
    }

    /// 温度与热状态：展示实时热压力与降频风险 + 电池温度 v5 时长加权趋势。
    private var temperatureCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L("温度与热状态"), systemImage: "thermometer.medium", tint: .orange) {
                TemperatureSummaryChips(
                    sampler: sampler,
                    peakTemperature: rangeTemperaturePeak,
                    timeRange: displayedTimeRange
                )
            }
            ThermalPressureBanner(sampler: sampler)
            if temperaturePoints.isEmpty {
                EmptyChartState(
                    title: rangeSleepSeconds >= 60
                        ? Lf("最近 %@ 主要处于休眠", L(displayedTimeRange.rawValue))
                        : L("正在建立温度趋势"),
                    detail: rangeSleepSeconds >= 60
                        ? L("休眠期间不采集电池温度，唤醒后将继续绘制曲线")
                        : L("持续运行几分钟后会自动绘制电池温度曲线"),
                    systemImage: rangeSleepSeconds >= 60 ? "moon.zzz.fill" : "thermometer"
                )
            } else {
                if rangeSleepSeconds >= 60 {
                    HStack(spacing: 12) {
                        ChartLegendItem(label: L("电池温度"), color: .orange, value: nil)
                        ChartLegendItem(
                            label: L("休眠"),
                            color: .bbPurple,
                            value: UsageTimeFormat.duration(rangeSleepSeconds)
                        )
                        Spacer()
                    }
                }
                TrendChartPlot(
                    points: temperaturePoints,
                    timeRange: displayedTimeRange,
                    unit: "°C",
                    tintColor: .orange,
                    isTemperature: true,
                    sleepSpans: sleepSpans,
                    referenceNow: chartReferenceNow
                )
                .equatable()
            }
        }
        .productCard(accent: .orange)
    }

    private var coverageText: String {
        if !hasRangeStats || rangeStats.coverage <= 0 {
            if rangeSleepSeconds >= 60 {
                return Lf("休眠 %@", UsageTimeFormat.duration(rangeSleepSeconds))
            }
            return rangeStats.sampleCount == 1 ? L("正在采集数据") : L("尚无记录")
        }
        let duration = UsageTimeFormat.duration(rangeStats.coverage)
        let effectiveCoverage = rangeSleepSeconds >= 60 ? rangeActiveCoverage : rangeOverallCoverage
        if effectiveCoverage > 0 && effectiveCoverage < 0.9 {
            return rangeSleepSeconds >= 60
                ? Lf("活跃已记录 %@ · 部分未记录", duration)
                : Lf("已记录 %@ · 部分时段未记录", duration)
        }
        return rangeSleepSeconds >= 60 ? Lf("活跃已记录 %@", duration) : Lf("已记录 %@", duration)
    }

    private var coverageTint: Color {
        if (!hasRangeStats || rangeStats.coverage <= 0), rangeSleepSeconds >= 60 {
            return .bbPurple
        }
        return .bbBlue
    }

    private var dataSourceFootnote: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle").font(.system(size: 11))
            Text(L("整机功耗优先读取系统功率数据，离电时结合电池放电计算；CPU / GPU / 内存分项为估算值。"))
                .font(BBType.caption)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }
}

// MARK: - 实时温度与热状态叶视图（独立隔离防止历史图表随读数重建）

private struct TemperatureSummaryChips: View {
    let sampler: PowerSampler
    let peakTemperature: Double?
    let timeRange: TimeRange

    var body: some View {
        HStack(spacing: 6) {
            if let current = sampler.currentTemperature {
                StatusPillBadge(text: Lf("当前 %.1f°C", current), tint: .orange)
            }
            if let peak = peakTemperature {
                StatusPillBadge(text: Lf("近%@最高 %.1f°C", L(timeRange.rawValue), peak), tint: .bbAmber)
            }
        }
    }
}

private struct ThermalPressureBanner: View {
    let sampler: PowerSampler
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let level = sampler.thermalLevel
        HStack(spacing: 11) {
            BrandSymbol(systemImage: level.symbolName, tint: level.tint, size: 28)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace.downUp.byLayer))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(Lf("系统热压力：%@", level.label))
                        .font(BBType.bodyMedium)
                        .foregroundStyle(Color.bbInk)
                    StatusPillBadge(text: level.throttlingBadge, tint: level.tint, showDot: true)
                }
                Text(level.detail)
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
        }
        .productWell(tint: level.tint, padding: 11)
        .animation(reduceMotion ? nil : ProductMotion.selection, value: level)
    }
}

// MARK: - 当前功耗英雄卡（左右平衡双栏，每秒失效仅限此视图）

private struct PowerLoadHero: View {
    let sampler: PowerSampler
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let heroTint: Color = sampler.currentPowerAvailable
            ? (sampler.currentPowerIsEstimated ? .bbAmber : .bbBlue)
            : .bbBlue
        let handshake: AdapterHandshakeDetails? = (sampler.currentSourceKnown && sampler.currentExternalConnected)
            ? sampler.currentInfo?.adapterDetails
            : nil

        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 20) {
                leftSummary
                Spacer(minLength: 12)
                rightBalanceGrid
                    .frame(maxWidth: 380)
            }

            if let handshake {
                AdapterHandshakeStrip(details: handshake)
            }
        }
        .padding(BBDesign.heroPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .productSurface(.hero, tint: heroTint, cornerRadius: BBDesign.heroRadius)
        .animation(reduceMotion ? nil : ProductMotion.reading, value: heroTint)
    }

    private var leftSummary: some View {
        let formattedLoad = String(format: "%.1f", sampler.currentWattage)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                BrandSymbol(systemImage: "waveform.path.ecg", tint: .bbBlue, size: 28)
                Text(L("整机功耗"))
                    .font(BBType.cardTitle)
                    .foregroundStyle(Color.bbInk)
                if sampler.currentPowerAvailable {
                    StatusPillBadge(text: sourceText, tint: sourceTint, showDot: true)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if sampler.currentPowerAvailable {
                    Text(formattedLoad)
                        .font(BBType.heroNumber().monospacedDigit())
                        .foregroundStyle(Color.bbInk)
                    Text("W")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                } else {
                    Text(L("当前不可用"))
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }

            Text(powerSourceLine)
                .font(BBType.bodyMedium.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private var rightBalanceGrid: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
            spacing: 8
        ) {
            MetricWellCell(
                title: L("电源输入"),
                value: inputText,
                systemImage: "bolt.fill",
                tint: .bbAmber
            )
            MetricWellCell(
                title: L("电池功率"),
                value: compactBatteryValue,
                systemImage: sampler.currentIsCharging ? "battery.100percent.bolt" : "battery.75percent",
                tint: sampler.currentIsCharging ? .bbAmber : .bbMint
            )
            MetricWellCell(
                title: L("低电量模式"),
                value: sampler.currentLowPowerModeEnabled ? L("已开启") : L("关闭"),
                systemImage: "leaf.fill",
                tint: sampler.currentLowPowerModeEnabled ? .bbAmber : .bbTeal
            )
            MetricWellCell(
                title: L("系统热压力"),
                value: sampler.thermalLevel.label,
                systemImage: sampler.thermalLevel.symbolName,
                tint: sampler.thermalLevel.tint
            )
        }
    }

    private var sourceText: String {
        sampler.currentPowerIsEstimated ? L("估算") : L("实测")
    }

    private var sourceTint: Color {
        sampler.currentPowerIsEstimated ? .bbAmber : .bbMint
    }

    private var inputText: String {
        guard sampler.currentSourceKnown else { return "—" }
        guard sampler.currentExternalConnected else { return L("未接电源") }
        return sampler.currentAdapterInputAvailable
            ? String(format: "%.1f W", sampler.currentAdapterInputPower)
            : "—"
    }

    private var compactBatteryValue: String {
        guard sampler.currentSourceKnown else { return "—" }
        if sampler.currentExternalConnected && !sampler.currentIsCharging {
            return L("未充电")
        }
        guard sampler.currentBatteryPowerAvailable else { return "—" }
        let roundedTenths = Int((sampler.currentBatteryPower * 10.0).rounded())
        guard roundedTenths > 0 else { return "0.0 W" }
        return String(format: "%@%.1f W", sampler.currentIsCharging ? "+" : "-", sampler.currentBatteryPower)
    }

    private var powerSourceLine: String {
        guard sampler.currentSourceKnown else { return L("电源状态读取中") }
        if !sampler.currentExternalConnected {
            return L("电池供电")
        }
        return sampler.currentIsCharging ? L("外接电源充电中") : L("外接电源直供")
    }
}

// MARK: - 组件构成

/// 分项读数。占比只在「整机功耗有效且组件样本新鲜（<30s）」时显示；
/// 否则只给绝对瓦数，不制造无意义的百分比。
private struct ComponentBreakdownCard: View {
    let sampler: PowerSampler
    let onOpenSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let freshnessLimit: TimeInterval = 30

    var body: some View {
        let state = sampler.helperState

        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L("分项功耗"), systemImage: "cpu.fill", tint: .bbBlue) {
                StatusPillBadge(
                    text: headerStatusText(state: state),
                    tint: headerStatusTint(state: state),
                    showDot: sampler.helperEnabled
                )
            }

            if sampler.helperEnabled {
                let now = Date()
                let age = now.timeIntervalSince(sampler.lastComponentPowerAt)
                let sampleFresh = age >= -2 && age <= Self.freshnessLimit
                let isStale = age > Self.freshnessLimit

                VStack(spacing: 11) {
                    componentBar(label: "CPU", value: sampler.cpuPower, icon: "cpu", color: .bbBlue, measured: sampler.cpuPowerAvailable, sampleFresh: sampleFresh)
                    componentBar(label: "GPU", value: sampler.gpuPower, icon: "square.stack.3d.up", color: .bbIce, measured: sampler.gpuPowerAvailable, sampleFresh: sampleFresh)
                    if sampler.dramPowerAvailable {
                        componentBar(label: L("内存"), value: sampler.dramPower, icon: "memorychip", color: .bbTeal, measured: sampler.dramPowerAvailable, sampleFresh: sampleFresh)
                    }
                }
                .productWell(tint: .bbBlue, padding: 12)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))

                stalenessNote(isStale: isStale)
                enabledHelperNotice(state: state)

                HStack(spacing: 5) {
                    Image(systemName: "info.circle").font(.system(size: 10.5))
                    Text(L("分项功耗为估算值，之和不等于整机功耗（屏幕等其他部件计入整机）；可在「设置」中管理高级采样。"))
                        .font(BBType.caption)
                }
                .foregroundStyle(.secondary)
            } else {
                disabledGuidanceWell(state: state)
                    .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .productCard(accent: .bbBlue)
        .animation(reduceMotion ? nil : ProductMotion.reveal, value: sampler.helperEnabled)
    }

    private func headerStatusText(state: HelperLifecycleState) -> String {
        if sampler.helperEnabled { return L("已开启") }
        switch state {
        case .needsUpdate: return L("需要更新")
        case .error: return L("服务异常")
        case .starting: return L("正在开启")
        case .removing: return L("正在移除")
        default: return L("未开启")
        }
    }

    private func headerStatusTint(state: HelperLifecycleState) -> Color {
        if sampler.helperEnabled { return .bbMint }
        switch state {
        case .needsUpdate: return .orange
        case .error: return .red
        case .starting, .removing: return .bbAmber
        default: return .secondary
        }
    }

    @ViewBuilder
    private func enabledHelperNotice(state: HelperLifecycleState) -> some View {
        switch state {
        case .needsUpdate:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                Text(L("后台辅助服务需要更新，请前往设置重新授权。"))
                    .font(BBType.caption)
                Spacer(minLength: 8)
                Button(L("前往设置处理"), action: onOpenSettings)
                    .adaptiveGlassButton(tint: .orange)
                    .controlSize(.small)
            }
            .foregroundStyle(.orange)
            .productWell(tint: .orange, padding: 10)
        case .error(let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                Text(message)
                    .font(BBType.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(L("前往设置处理"), action: onOpenSettings)
                    .adaptiveGlassButton(tint: .red)
                    .controlSize(.small)
            }
            .foregroundStyle(.red)
            .productWell(tint: .red, padding: 10)
        default:
            EmptyView()
        }
    }

    private func disabledGuidanceWell(state: HelperLifecycleState) -> some View {
        let wellTint: Color
        let symbol: String
        let title: String
        let detail: String
        let actionTitle: String

        switch state {
        case .needsUpdate:
            wellTint = .orange
            symbol = "arrow.triangle.2.circlepath"
            title = L("后台辅助服务需要更新")
            detail = L("前往「设置」更新并重新授权后，即可恢复 CPU、GPU 与内存分项功耗采样。")
            actionTitle = L("前往设置处理")
        case .error(let message):
            wellTint = .red
            symbol = "exclamationmark.triangle.fill"
            title = L("高级采样服务当前不可用")
            detail = message
            actionTitle = L("前往设置处理")
        default:
            wellTint = .bbBlue
            symbol = "lock.fill"
            title = L("开启高级采样后显示 CPU、GPU 与内存分项估算")
            detail = L("可在「设置」中按需开启；关闭时不影响基础功耗与电池记录。")
            actionTitle = L("前往设置")
        }

        return HStack(spacing: 12) {
            BrandSymbol(systemImage: symbol, tint: wellTint, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(BBType.bodyMedium)
                    .foregroundStyle(Color.bbInk)
                Text(detail)
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if sampler.isHelperBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button(action: onOpenSettings) {
                    HStack(spacing: 4) {
                        Text(actionTitle)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .adaptiveGlassButton(tint: wellTint)
                .controlSize(.small)
            }
        }
        .productWell(tint: wellTint, padding: 12)
    }

    @ViewBuilder
    private func stalenessNote(isStale: Bool) -> some View {
        if isStale {
            StatusPillBadge(
                text: sampler.componentPowerError ?? L("正在等待分项数据更新…"),
                systemImage: "clock.badge.exclamationmark",
                tint: .bbAmber
            )
        }
    }

    private func componentBar(
        label: String,
        value: Double,
        icon: String,
        color: Color,
        measured: Bool,
        sampleFresh: Bool
    ) -> some View {
        let total = sampler.currentWattage
        let percentVisible = measured && sampler.currentPowerAvailable && !sampler.currentPowerIsEstimated
            && sampleFresh
        let roundedPercent = percentVisible && total > 0 ? Int(min(100, value / total * 100).rounded()) : 0
        let fillFraction = percentVisible && total > 0 ? min(1.0, max(0.0, value / total)) : 0
        let isTinyActive = value >= 0.005 && value < 0.05
        let formattedWatts = isTinyActive ? "< 0.1 W" : String(format: "%.1f W", value)
        let readoutText: String = {
            if !sampleFresh { return L("等待读数") }
            if !measured { return "—" }
            if percentVisible {
                if isTinyActive && roundedPercent == 0 {
                    return formattedWatts
                }
                return "\(formattedWatts) · \(roundedPercent)%"
            }
            return formattedWatts
        }()

        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: 16)
                Text(label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.bbInk)
            }
            .frame(width: 66, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(color.opacity(scheme == .dark ? 0.16 : 0.10))
                    Capsule()
                        .fill(LinearGradient(colors: [color, .bbHaloCyan], startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * fillFraction)
                        .animation(
                            reduceMotion ? nil : .timingCurve(0.22, 0.8, 0.27, 1.0, duration: 0.20),
                            value: fillFraction
                        )
                }
            }
            .frame(height: 8)

            Text(readoutText)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(sampleFresh && measured ? Color.bbInk : .secondary)
                .frame(minWidth: 96, alignment: .trailing)
        }
    }
}

// MARK: - 高耗电应用归因（按需零权限，独立叶视图防止污染图表重绘）

private struct ProcessAttributionCard: View {
    let monitor: ProcessEnergyMonitor
    let sampler: PowerSampler
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L("高耗电应用"), systemImage: "flame.fill", tint: .bbAmber) {
                HStack(spacing: 8) {
                    statusPill
                    Button {
                        monitor.refreshNow()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 14, height: 14)
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                    .disabled(!monitor.isActive)
                    .help(L("立即刷新当前应用功耗归因"))
                    .accessibilityLabel(L("刷新高耗电应用"))
                }
            }

            contentBody

            HStack(spacing: 5) {
                Image(systemName: "info.circle").font(.system(size: 10.5))
                Text(footnoteText)
                    .font(BBType.caption)
            }
            .foregroundStyle(.secondary)
        }
        .productCard(accent: .bbAmber)
    }

    @ViewBuilder
    private var statusPill: some View {
        switch monitor.state {
        case .idle:
            StatusPillBadge(text: L("按需暂停"), tint: .secondary)
        case .sampling:
            StatusPillBadge(text: L("采集中…"), tint: .bbAmber, showDot: true)
        case .ready(_, let hasKernelEnergy, let windowSeconds, _):
            let sec = max(1, Int(windowSeconds.rounded()))
            StatusPillBadge(
                text: hasKernelEnergy ? Lf("近 %d 秒均值", sec) : Lf("CPU · 近 %d 秒", sec),
                tint: .bbMint,
                showDot: true
            )
        }
    }

    private var footnoteText: String {
        switch monitor.state {
        case .ready(_, false, _, _):
            return L("仅列出持续 CPU ≥ 35% 或高频唤醒（≥ 600 次/秒）的应用；高功耗时自动按需补扫系统级进程，离开「功耗」页即停。")
        default:
            return L("仅列出持续 CPU 估算功耗 ≥ 1.0 W、单核级高 CPU（≥ 60%）或高频唤醒（≥ 600 次/秒）的应用；高功耗时自动按需补扫系统级进程，离开即停。")
        }
    }

    private var emptyDiagnosis: HighPowerExplanation? {
        let componentFresh = sampler.helperEnabled
            && Date().timeIntervalSince(sampler.lastComponentPowerAt) <= 30
        return ProcessEnergyCalculator.unexplainedPowerDiagnosis(
            systemWattage: sampler.currentWattage,
            systemPowerAvailable: sampler.currentPowerAvailable,
            cpuPower: sampler.cpuPower,
            cpuPowerAvailable: sampler.cpuPowerAvailable,
            gpuPower: sampler.gpuPower,
            gpuPowerAvailable: sampler.gpuPowerAvailable,
            componentSampleFresh: componentFresh
        )
    }

    @ViewBuilder
    private var contentBody: some View {
        switch monitor.state {
        case .idle, .sampling:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("正在采样当前应用功耗…"))
                        .font(BBType.bodyMedium)
                        .foregroundStyle(Color.bbInk)
                    Text(L("无需管理员权限，约 1.5 秒后首次评估，9 秒内平滑稳定"))
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .productWell(tint: .bbAmber, padding: 12)
        case .ready(let consumers, let hasKernelEnergy, let windowSeconds, _):
            let sec = max(1, Int(windowSeconds.rounded()))
            if consumers.isEmpty {
                if let diagnosis = emptyDiagnosis {
                    HStack(spacing: 11) {
                        BrandSymbol(systemImage: "info.circle.fill", tint: .bbAmber, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(diagnosis.title)
                                .font(BBType.bodyMedium)
                                .foregroundStyle(Color.bbInk)
                            Text(diagnosis.detail)
                                .font(BBType.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }
                    .productWell(tint: .bbAmber, padding: 12)
                } else {
                    HStack(spacing: 11) {
                        BrandSymbol(systemImage: "checkmark.circle.fill", tint: .bbMint, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("当前无高耗电应用"))
                                .font(BBType.bodyMedium)
                                .foregroundStyle(Color.bbInk)
                            Text(
                                hasKernelEnergy
                                    ? Lf("最近 %d 秒内，所有用户应用 CPU 估算功耗均低于 1.0 W，且无异常高频唤醒", sec)
                                    : Lf("最近 %d 秒内，没有持续高 CPU 占用或异常高频唤醒的用户应用", sec)
                            )
                                .font(BBType.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .productWell(tint: .bbMint, padding: 12)
                }
            } else {
                VStack(spacing: 10) {
                    ForEach(consumers) { consumer in
                        consumerRow(consumer, hasKernelEnergy: hasKernelEnergy)
                    }
                }
                .productWell(tint: .bbAmber, padding: 12)
                .animation(reduceMotion ? nil : ProductMotion.reading, value: consumers)
            }
        }
    }

    private func consumerRow(_ consumer: ProcessEnergyConsumer, hasKernelEnergy: Bool) -> some View {
        let isHeavy = consumer.severity == .heavy
        let barColor: Color = isHeavy ? .orange : (consumer.isSystemProcess ? .bbBlue : .bbAmber)
        let displayTitle = monitor.displayName(for: consumer)
        let showsWatts = hasKernelEnergy && (consumer.energyWatts ?? 0) >= 0.1

        return HStack(spacing: 10) {
            HStack(spacing: 8) {
                if let icon = monitor.icon(for: consumer) {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                } else {
                    BrandSymbol(
                        systemImage: consumer.isSystemProcess ? "gearshape.fill" : "terminal.fill",
                        tint: barColor,
                        size: 22
                    )
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(displayTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.bbInk)
                        .lineLimit(1)
                    if let subtitle = rowSubtitle(consumer, showsWatts: showsWatts) {
                        Text(subtitle)
                            .font(BBType.micro.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(width: 178, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(barColor.opacity(scheme == .dark ? 0.16 : 0.10))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: isHeavy ? [.orange, .red] : [.bbAmber, .orange],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(6, geo.size.width * consumer.relativeShare))
                        .animation(
                            reduceMotion ? nil : .timingCurve(0.22, 0.8, 0.27, 1.0, duration: 0.20),
                            value: consumer.relativeShare
                        )
                }
            }
            .frame(height: 7)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if showsWatts, let watts = consumer.energyWatts {
                    Text(String(format: "%.1f W", watts))
                        .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(isHeavy ? Color.orange : Color.bbInk)
                    Text(String(format: "CPU %.0f%%", consumer.cpuPercent))
                        .font(BBType.micro.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if consumer.triggerReason == .highWakeups {
                    Text(Lf("%d 次/秒", Int(consumer.wakeupsPerSecond.rounded())))
                        .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(isHeavy ? Color.orange : Color.bbInk)
                    Text(String(format: "CPU %.0f%%", consumer.cpuPercent))
                        .font(BBType.micro.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text(String(format: "CPU %.0f%%", consumer.cpuPercent))
                        .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(isHeavy ? Color.orange : Color.bbInk)
                }
            }
            .frame(minWidth: 118, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func rowSubtitle(_ consumer: ProcessEnergyConsumer, showsWatts: Bool) -> String? {
        var parts: [String] = []
        if consumer.isSystemProcess {
            parts.append(L("系统进程"))
        }
        switch consumer.triggerReason {
        case .highPower:
            break
        case .highCPU:
            if !consumer.isSystemProcess {
                parts.append(L("持续高 CPU"))
            }
        case .highWakeups:
            if showsWatts {
                parts.append(Lf("高频唤醒 · %d 次/秒", Int(consumer.wakeupsPerSecond.rounded())))
            } else {
                parts.append(L("高频唤醒"))
            }
        }
        if consumer.processCount > 1 {
            parts.append(Lf("共 %d 个进程", consumer.processCount))
        }
        if consumer.triggerReason != .highWakeups, consumer.wakeupsPerSecond >= 400 {
            parts.append(Lf("%d 次唤醒/秒", Int(consumer.wakeupsPerSecond.rounded())))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - 电源诊断（默认折叠）

private struct PowerDiagnosticsSection: View {
    let sampler: PowerSampler

    var body: some View {
        ProductDisclosure {
            SectionHeader(title: L("电源诊断"), systemImage: "dial.min.fill", tint: .bbTeal)
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                    spacing: 8
                ) {
                    MetricWellCell(title: L("电池电压"), value: sampler.currentVoltage > 0 ? String(format: "%.2f V", sampler.currentVoltage / 1_000) : "—", tint: .bbBlue)
                    MetricWellCell(
                        title: L("瞬时电流"),
                        value: (sampler.currentSourceKnown && sampler.currentVoltage > 0)
                            ? String(format: "%.0f mA", sampler.currentAmperage) : "—",
                        tint: .bbBlue
                    )
                    MetricWellCell(
                        title: L("电池温度"),
                        value: sampler.temperatureMetric.value.map { String(format: "%.1f°C", $0) } ?? "—",
                        tint: .bbAmber
                    )
                    let handshake = (sampler.currentSourceKnown && sampler.currentExternalConnected)
                        ? sampler.currentInfo?.adapterDetails
                        : nil
                    MetricWellCell(title: L("适配器输入功率"), value: adapterInputText, tint: .bbAmber)
                    MetricWellCell(
                        title: handshake?.negotiatedWithWattsLabel != nil ? L("当前握手") : L("适配器额定功率"),
                        value: handshake?.negotiatedWithWattsLabel ?? adapterWattsText,
                        tint: .bbTeal
                    )
                    if let portLabel = handshake?.portLabel {
                        MetricWellCell(title: L("供电接口"), value: portLabel, tint: .bbBlue)
                    }
                    MetricWellCell(
                        title: L("握手协议"),
                        value: (handshake?.protocolName ?? sampler.currentInfo?.adapterProtocol).map { L($0) } ?? "—",
                        tint: .bbTeal
                    )
                }

                if let handshake = (sampler.currentSourceKnown && sampler.currentExternalConnected)
                    ? sampler.currentInfo?.adapterDetails
                    : nil,
                   handshake.supportedOptions.count >= 2
                {
                    AdapterPowerOptionsDisclosure(details: handshake)
                }

                Text(L("数据质量"))
                    .font(BBType.captionMedium)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)

                VStack(spacing: 8) {
                    qualityRow(L("整机功耗"), metric: sampler.loadMetric, valueText: loadQualityValue)
                    qualityRow(L("电源输入"), metric: sampler.inputPowerMetric, valueText: adapterInputText)
                    qualityRow(L("电池功率"), metric: sampler.batteryPowerMetric, valueText: batteryPowerQualityValue)
                    qualityRow(L("电池温度"), metric: sampler.temperatureMetric, valueText: temperatureQualityValue)
                }
            }
            .padding(.top, 10)
            .padding(.horizontal, 4)
        }
        .productCard(padding: 14, accent: .bbTeal)
    }

    private var loadQualityValue: String {
        guard sampler.loadMetric.availability == .available, let v = sampler.loadMetric.value else { return "—" }
        return String(format: "%.1f W", v)
    }

    private var batteryPowerQualityValue: String {
        guard sampler.batteryPowerMetric.availability == .available, let v = sampler.batteryPowerMetric.value else { return "—" }
        return String(format: "%.1f W", v)
    }

    private var temperatureQualityValue: String {
        guard sampler.temperatureMetric.availability == .available, let v = sampler.temperatureMetric.value else { return "—" }
        return String(format: "%.1f°C", v)
    }

    private func qualityRow(_ label: String, metric: TelemetrySample<Double>, valueText: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                    .font(BBType.bodyMedium)
                    .foregroundStyle(Color.bbInk)
                Spacer()
                Text(valueText)
                    .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.bbInk)
            }
            HStack(spacing: 6) {
                if metric.source != .unavailable {
                    StatusPillBadge(text: metric.source.displayName, tint: .bbTeal)
                }
                if metric.availability == .available {
                    StatusPillBadge(
                        text: metric.isEstimated ? L("估算") : L("实测"),
                        tint: metric.isEstimated ? .bbAmber : .bbMint
                    )
                } else {
                    StatusPillBadge(text: L("不可用"), tint: .secondary)
                }
                Spacer()
                Text(qualityTimingText(metric))
                    .font(BBType.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .productWell(tint: .bbTeal, padding: 10)
    }

    private func qualityTimingText(_ metric: TelemetrySample<Double>) -> String {
        guard metric.readAt != .distantPast else { return "" }
        let stableSeconds = Int(metric.stableFor(asOf: Date()))
        let stable = stableSeconds < 60 ? "\(stableSeconds)s" : "\(stableSeconds / 60)m"
        let readTime = metric.readAt.formatted(.dateTime.hour().minute().second())
        return Lf("读取于 %@ · %@ 未变", readTime, stable)
    }

    private var adapterWattsText: String {
        guard let watts = sampler.currentInfo?.adapterWatts, watts > 0 else { return "—" }
        return String(format: "%.0f W", watts)
    }

    private var adapterInputText: String {
        let watts = sampler.currentAdapterInputPower
        guard sampler.currentAdapterInputAvailable else { return "—" }
        return String(format: "%.1f W", watts)
    }
}

// MARK: - 高级采样（底部）

struct AdvancedSamplingCard: View {
    let sampler: PowerSampler
    var showRemovalControl: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmRemoveHelper = false

    init(sampler: PowerSampler, showRemovalControl: Bool = false) {
        self.sampler = sampler
        self.showRemovalControl = showRemovalControl
    }

    var body: some View {
        let state = sampler.helperState
        let enabled = sampler.helperEnabled

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                BrandSymbol(systemImage: stateIcon(state), tint: stateTint(state), size: 32)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("高级采样"))
                        .font(BBType.cardTitle)
                        .foregroundStyle(Color.bbInk)
                    Text(stateSubtitle(state))
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if sampler.isHelperBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { enabled },
                            set: { newValue in
                                Task { @MainActor in
                                    await sampler.setAdvancedSamplingEnabled(newValue)
                                }
                            }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
            }

            if case .needsUpdate = state {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                    Text(L("后台辅助服务需要更新；再次开启高级采样或合盖继续运行时会请求管理员授权。")).font(BBType.caption)
                }
                .foregroundStyle(.orange)
                .productWell(tint: .orange, padding: 10)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
            }

            if case .error(let message) = state {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                    Text(message)
                        .font(BBType.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("重试")) {
                        Task { @MainActor in
                            await sampler.setAdvancedSamplingEnabled(true)
                        }
                    }
                    .adaptiveGlassButton(tint: .red)
                    .controlSize(.small)
                }
                .foregroundStyle(.red)
                .productWell(tint: .red, padding: 10)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
            }

            Text(L("开启后，查看「功耗」页时自动采样 CPU / GPU / 内存分项功耗（首次需管理员授权）；离开功耗页或关闭窗口后自动暂停，后台服务空闲后自动退出。"))
                .font(BBType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if showRemovalControl {
                let hasLegacy = sampler.hasLegacyHelperInstalled
                let statusBadgeText: String = if hasLegacy {
                    state == .disabled ? L("存在旧版残留") : Lf("%@ · 含旧版残留", state.label)
                } else {
                    state.label
                }
                let statusBadgeTint: Color = (hasLegacy && state == .disabled) ? .orange : helperStatusTint(state)

                Divider().opacity(0.4)

                HStack(spacing: 8) {
                    Text(L("辅助服务状态"))
                        .font(BBType.captionMedium)
                        .foregroundStyle(.secondary)
                    Spacer()
                    StatusPillBadge(text: statusBadgeText, tint: statusBadgeTint, showDot: true)
                }

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasLegacy ? L("旧版后台辅助服务残留") : L("后台辅助服务"))
                            .font(BBType.captionMedium)
                            .foregroundStyle(Color.bbInk)
                        Text(
                            hasLegacy
                                ? L("检测到旧版 BatteryBar 后台服务残留，点击右侧按钮可一并移除")
                                : L("高级采样与「休眠控制 · 合盖继续运行」共用此后台服务；移除需管理员授权，移除前将自动停止合盖继续运行")
                        )
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button {
                        confirmRemoveHelper = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "trash")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(L("移除辅助服务…"))
                        }
                    }
                    .adaptiveGlassButton(tint: sampler.isHelperInstalled ? .red : nil)
                    .controlSize(.small)
                    .disabled(sampler.isHelperBusy || !sampler.isHelperInstalled)
                }
                .productWell(tint: sampler.isHelperInstalled ? .red : .secondary, padding: 10)
            }
        }
        .productCard(accent: stateTint(state))
        .animation(reduceMotion ? nil : ProductMotion.reveal, value: state)
        .alert(L("移除辅助服务"), isPresented: $confirmRemoveHelper) {
            Button(L("移除"), role: .destructive) {
                Task { @MainActor in await sampler.removeHelperService() }
            }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(
                sampler.hasLegacyHelperInstalled
                    ? L("移除辅助服务需要一次管理员授权，将同时清理旧版 BatteryBar 与当前版本的后台服务，并先停止进行中的合盖继续运行。移除后，再次开启高级采样或合盖继续运行时需要重新安装。")
                    : L("移除辅助服务需要一次管理员授权，移除前会自动停止进行中的合盖继续运行并恢复系统默认休眠。移除后，再次开启高级采样或合盖继续运行时需要重新安装。")
            )
        }
    }

    private func helperStatusTint(_ state: HelperLifecycleState) -> Color {
        switch state {
        case .enabled: .bbMint
        case .needsUpdate: .orange
        case .error: .red
        case .starting, .removing, .disabled: .secondary
        }
    }

    private func stateIcon(_ state: HelperLifecycleState) -> String {
        switch state {
        case .enabled: "shield.checkered"
        case .starting: "hourglass"
        case .removing: "trash"
        case .needsUpdate: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        case .disabled: "shield.slash"
        }
    }

    private func stateTint(_ state: HelperLifecycleState) -> Color {
        switch state {
        case .enabled: .bbMint
        case .needsUpdate: .orange
        case .error: .red
        case .starting, .removing, .disabled: .bbBlue
        }
    }

    private func stateSubtitle(_ state: HelperLifecycleState) -> String {
        switch state {
        case .disabled: L("未开启 · 基础监控照常运行")
        case .starting: L("正在准备后台服务…")
        case .removing: L("正在移除后台服务…")
        case .enabled: L("已开启 · 查看功耗页时按需采样")
        case .needsUpdate: L("后台服务需要更新，开启时将自动升级")
        case .error: L("上次启动未成功，可点击重试")
        }
    }
}

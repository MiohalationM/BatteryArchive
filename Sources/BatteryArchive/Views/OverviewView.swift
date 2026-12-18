import SwiftUI

struct OverviewView: View {
    @Environment(UsageReportModel.self) private var reports
    @Environment(ProductNavigation.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let todayLabel = ProductDateFormatting.localizedDayWithWeekday(
            from: reports.today?.date ?? Date(),
            timeZone: reports.calendar.timeZone
        )
        VStack(spacing: 0) {
            ProductPageHeader(title: L("概览"), subtitle: L("此刻的状态，今天的记录"))
            ScrollView {
                VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
                    CurrentPowerCard()

                    HStack(alignment: .firstTextBaseline) {
                        Text(L("今日记录"))
                            .font(BBType.sectionTitle)
                            .foregroundStyle(Color.bbInk)
                        Spacer()
                        StatusPillBadge(
                            text: todayLabel,
                            systemImage: "calendar",
                            tint: .bbBlue
                        )
                    }
                    .padding(.top, 4)

                    HStack(alignment: .top, spacing: BBDesign.sectionSpacing) {
                        TodayPowerCard(calendar: reports.calendar)
                        todayBatteryCard
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    OverviewHealthRow()

                    if let error = reports.error {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(error).font(BBType.body)
                        }
                        .foregroundStyle(.orange)
                        .productWell(tint: .orange)
                    }
                }
                .padding(.horizontal, BBDesign.pagePadding)
                .padding(.bottom, 28)
                .frame(maxWidth: BBDesign.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .productScrollEdges()
        }
    }

    private var todayBatteryCard: some View {
        let today = reports.today
        let hasEvidence = today?.hasEvidence == true
        let screenOn = today?.screenOnSeconds ?? 0
        let screenOff = today?.screenOffSeconds ?? 0
        let totalBattery = today?.batterySeconds ?? 0
        let durationText = hasEvidence ? UsageTimeFormat.duration(totalBattery) : "—"

        return VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L("电池使用"), systemImage: "battery.75percent", tint: .bbMint) {
                CardActionChip(title: L("详情"), tint: .bbBlue) {
                    withAnimation(reduceMotion ? nil : ProductMotion.pillGlide) {
                        navigation.go(.battery)
                    }
                }
            }

            Text(durationText)
                .font(BBType.metricLarge.monospacedDigit())
                .foregroundStyle(Color.bbInk)

            VStack(alignment: .leading, spacing: 7) {
                if hasEvidence && totalBattery > 0 {
                    let onRatio = min(1, max(0, screenOn / totalBattery))
                    GeometryReader { geo in
                        HStack(spacing: 2) {
                            if screenOn > 0 {
                                Capsule()
                                    .fill(Color.bbMint)
                                    .frame(width: max(6, geo.size.width * onRatio))
                            }
                            if screenOff > 0 {
                                Capsule()
                                    .fill(Color.bbSlateBlue.opacity(0.65))
                            }
                        }
                    }
                    .frame(height: 6)

                    HStack(spacing: 12) {
                        legendDot(color: .bbMint, text: Lf("亮屏 %@", UsageTimeFormat.duration(screenOn)))
                        legendDot(color: .bbSlateBlue, text: Lf("息屏 %@", UsageTimeFormat.duration(screenOff)))
                    }
                } else if hasEvidence {
                    StatusPillBadge(text: L("今日全程接电"), tint: .bbBlue)
                } else {
                    StatusPillBadge(text: L("等待使用记录"), tint: .secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .productCard(accent: .bbMint)
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(BBType.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private struct TodayPowerSummary: Equatable, Sendable {
    var averageWatts: Double?
    var peakWatts: Double?
    var effectiveSeconds: TimeInterval = 0
}

private struct TodayPowerCard: View {
    var calendar: Calendar = .current
    @Environment(ProductNavigation.self) private var navigation
    @Environment(\.isSectionActive) private var isSectionActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var summary = TodayPowerSummary()
    @State private var needsReload = false
    @State private var computeGeneration: UInt64 = 0

    var body: some View {
        let averageText = summary.averageWatts.map { String(format: "%.1f", $0) } ?? "—"
        let hasData = summary.averageWatts != nil

        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L("今日功耗"), systemImage: "waveform.path.ecg", tint: .bbAmber) {
                CardActionChip(title: L("详情"), tint: .bbBlue) {
                    withAnimation(reduceMotion ? nil : ProductMotion.pillGlide) {
                        navigation.go(.energy)
                    }
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(averageText)
                    .font(BBType.metricLarge.monospacedDigit())
                    .foregroundStyle(Color.bbInk)
                if hasData {
                    Text("W")
                        .font(BBType.bodyMedium)
                        .foregroundStyle(.secondary)
                    Text(L("今日平均"))
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 2)
                }
            }

            HStack(spacing: 8) {
                if hasData {
                    if let peak = summary.peakWatts {
                        StatusPillBadge(
                            text: Lf("峰值 %.1f W", peak),
                            tint: .bbAmber
                        )
                    }
                    if summary.effectiveSeconds > 0 {
                        StatusPillBadge(
                            text: Lf("已记录 %@", UsageTimeFormat.duration(summary.effectiveSeconds)),
                            tint: .bbBlue
                        )
                    }
                } else {
                    StatusPillBadge(text: L("正在记录今日功耗"), tint: .secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .productCard(accent: .bbAmber)
        .task {
            await reloadAsync()
        }
        .onReceive(NotificationCenter.default.publisher(for: .batterySnapshotsDidChange)) { _ in
            if isSectionActive {
                Task { await reloadAsync() }
            } else {
                needsReload = true
            }
        }
        .onChange(of: isSectionActive) { _, active in
            if active && needsReload {
                Task { await reloadAsync() }
            }
        }
        .onChange(of: calendar.timeZone.identifier) { _, _ in
            Task { await reloadAsync() }
        }
    }

    @MainActor
    private func reloadAsync() async {
        needsReload = false
        computeGeneration &+= 1
        let gen = computeGeneration
        let cal = calendar
        let computed = await Task.detached(priority: .utility) {
            let snapshots = DataStore.shared.localSnapshots()
            return Self.computeTodaySummary(from: snapshots, calendar: cal, now: Date())
        }.value
        guard !Task.isCancelled, gen == computeGeneration else { return }
        summary = computed
    }

    nonisolated private static func computeTodaySummary(
        from source: [BatterySnapshot],
        calendar: Calendar,
        now: Date
    ) -> TodayPowerSummary {
        let dayStart = calendar.startOfDay(for: now)
        guard now > dayStart else { return TodayPowerSummary() }

        if let summary = RangeStatistics.systemPowerSummary(
            snapshots: source,
            rangeStart: dayStart,
            rangeEnd: now
        ) {
            return TodayPowerSummary(
                averageWatts: summary.averageWatts,
                peakWatts: summary.peakWatts,
                effectiveSeconds: summary.effectiveSeconds
            )
        }

        let hasAnyAggregateToday = source.contains {
            guard let windowStart = $0.aggregateWindowStart else { return false }
            return windowStart >= dayStart && windowStart < now
        }
        guard !hasAnyAggregateToday else { return TodayPowerSummary() }

        // 无分钟聚合时的旧快照回退（仅统计可信系统负载）
        let legacy = source.filter {
            $0.timestamp >= dayStart && $0.timestamp <= now && ($0.trustedSystemLoad ?? 0) > 0.05
        }
        guard !legacy.isEmpty else { return TodayPowerSummary() }
        let sum = legacy.reduce(0.0) { $0 + $1.wattage }
        let peak = legacy.map(\.wattage).max() ?? 0
        return TodayPowerSummary(
            averageWatts: sum / Double(legacy.count),
            peakWatts: peak,
            effectiveSeconds: Double(legacy.count * 60)
        )
    }
}

struct CurrentPowerCard: View {
    @Environment(PowerSampler.self) private var sampler
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let presentation = sampler.statePresentation
        let level: Double? = sampler.currentLevelKnown ? sampler.currentLevel : nil
        let target = sampler.chargePolicySnapshot.expiring(
            at: Date(), ttl: ChargePolicyMonitor.cacheTTL
        ).targetPercent
        let handshake: AdapterHandshakeDetails? = (sampler.currentSourceKnown && sampler.currentExternalConnected)
            ? sampler.currentInfo?.adapterDetails
            : nil

        VStack(alignment: .leading, spacing: 16) {
            PowerStatusHeading(presentation: presentation, level: level)

            VStack(alignment: .leading, spacing: 8) {
                BatteryChargeGauge(
                    level: level,
                    mode: presentation.mode,
                    targetPercent: target,
                    height: 10
                )
                HStack(spacing: 8) {
                    RuntimeSummary()
                    Spacer(minLength: 8)
                    if let target {
                        Text(Lf("充电上限 %d%%", target))
                            .font(BBType.captionMedium.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            CurrentPowerReadouts()

            if let handshake {
                AdapterHandshakeStrip(details: handshake)
            }
        }
        .padding(BBDesign.heroPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .productSurface(.hero, tint: presentation.tint, cornerRadius: BBDesign.heroRadius)
        .animation(reduceMotion ? nil : ProductMotion.reading, value: presentation.mode)
    }
}

struct PowerStatusHeading: View {
    let presentation: PowerStatePresentation
    let level: Double?
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            HStack(alignment: .top, spacing: 11) {
                if reduceMotion {
                    BrandSymbol(systemImage: presentation.symbol, tint: presentation.tint, size: compact ? 30 : 38)
                } else {
                    BrandSymbol(systemImage: presentation.symbol, tint: presentation.tint, size: compact ? 30 : 38)
                        .symbolEffect(.bounce, options: .nonRepeating, value: presentation.symbol)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(presentation.title)
                        .font(.system(size: compact ? 13.5 : 16, weight: .bold))
                        .foregroundStyle(Color.bbInk)
                    Text(presentation.detail)
                        .font(BBType.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(level.map { "\(BatteryLevelPresentation.percent($0))" } ?? "—")
                    .font(BBType.heroNumber(compact: compact).monospacedDigit())
                    .foregroundStyle(Color.bbInk)
                    .contentTransition(.numericText())
                    .animation(
                        reduceMotion ? nil : ProductMotion.reading,
                        value: level.map { BatteryLevelPresentation.percent($0) }
                    )
                if level != nil {
                    Text("%")
                        .font(.system(size: compact ? 14 : 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize()
        }
    }
}

extension PowerStatePresentation {
    var tint: Color {
        switch mode {
        case .battery: .bbMint
        case .charging: .bbAmber
        case .external: .bbBlue
        case .unknown: .secondary
        }
    }
}

struct RuntimeSummary: View {
    @Environment(PowerSampler.self) private var sampler
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if sampler.statePresentation.mode == .battery {
                if let estimate = sampler.dischargeEstimate ?? sampler.systemReportedEstimate {
                    let duration = UsageTimeFormat.duration(estimate.valueHours * 3_600)
                    let label = estimate.basis == .systemReported
                        ? Lf("预计可用 %@ · 系统估算", duration)
                        : Lf("预计可用 %@", duration)
                    StatusPillBadge(
                        text: label,
                        systemImage: "clock",
                        tint: .bbMint
                    )
                } else {
                    StatusPillBadge(text: L("续航估算中"), systemImage: "clock", tint: .secondary)
                }
            } else if sampler.statePresentation.mode == .charging {
                let effectivePolicy = sampler.chargePolicySnapshot.expiring(
                    at: Date(), ttl: ChargePolicyMonitor.cacheTTL
                )
                let chargingGoal = effectivePolicy.chargingEstimateTargetPercent
                if let estimate = sampler.preferredChargeEstimate,
                   let goal = estimate.goalPercent {
                    let duration = UsageTimeFormat.duration(estimate.valueHours * 3_600)
                    let goalPercent = Int(goal)
                    let text: String = if goalPercent >= 100 {
                        estimate.basis == .systemReported
                            ? Lf("预计 %@ 后充满 · 系统估算", duration)
                            : Lf("预计 %@ 后充满", duration)
                    } else {
                        estimate.basis == .systemReported
                            ? Lf("预计 %@ 后达 %d%% · 系统估算", duration, goalPercent)
                            : Lf("预计 %@ 后达 %d%%", duration, goalPercent)
                    }
                    StatusPillBadge(
                        text: text,
                        systemImage: "bolt.badge.clock",
                        tint: .bbAmber
                    )
                } else {
                    let pendingText: String = if let chargingGoal, chargingGoal < 100 {
                        Lf("达 %d%% 时间估算中", chargingGoal)
                    } else {
                        L("充满时间估算中")
                    }
                    StatusPillBadge(
                        text: pendingText,
                        systemImage: "bolt.badge.clock",
                        tint: .secondary
                    )
                }
            }
        }
        .animation(reduceMotion ? nil : ProductMotion.reveal, value: sampler.statePresentation.mode)
    }
}

struct CurrentPowerReadouts: View {
    @Environment(PowerSampler.self) private var sampler

    var body: some View {
        HStack(alignment: .top, spacing: 10) { metrics }
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var metrics: some View {
        if sampler.currentSourceKnown && sampler.currentExternalConnected {
            StatTile(
                icon: "bolt.fill",
                tint: .bbAmber,
                value: watts(sampler.currentAdapterInputPower, sampler.currentAdapterInputAvailable),
                unit: wattsUnit(sampler.currentAdapterInputAvailable),
                label: L("电源输入")
            )
        }
        StatTile(
            icon: "waveform.path.ecg",
            tint: .bbBlue,
            value: watts(sampler.currentWattage, sampler.currentPowerAvailable),
            unit: wattsUnit(sampler.currentPowerAvailable),
            label: L("整机功耗")
        )
        if sampler.currentSourceKnown && sampler.currentExternalConnected && !sampler.currentIsCharging {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    BrandSymbol(systemImage: "pause.circle.fill", tint: .bbTeal, size: 20)
                    Text(L("电池状态"))
                        .font(BBType.captionMedium)
                        .foregroundStyle(.secondary)
                }
                StatusPillBadge(
                    text: concisePluggedNotChargingLabel,
                    tint: .bbTeal
                )
            }
            .productWell(tint: .bbTeal, padding: 11)
        } else {
            StatTile(
                icon: sampler.currentIsCharging ? "battery.100percent.bolt" : "battery.75percent",
                tint: sampler.currentIsCharging ? .bbAmber : .bbMint,
                value: watts(sampler.currentBatteryPower, sampler.currentBatteryPowerAvailable),
                unit: wattsUnit(sampler.currentBatteryPowerAvailable),
                label: sampler.currentIsCharging ? L("电池充入") : L("电池放出")
            )
        }
    }

    private var concisePluggedNotChargingLabel: String {
        if let behavior = sampler.currentChargingBehaviorObservation,
           behavior.reason == .thermalProtection || behavior.state == .otherConfirmedPause
        {
            return sampler.pluggedNotChargingLabel
        }
        let target = sampler.chargePolicySnapshot.expiring(
            at: Date(), ttl: ChargePolicyMonitor.cacheTTL
        ).targetPercent
        if let target, sampler.currentLevel.isFinite, sampler.currentLevel >= Double(target) {
            return target == 100 ? L("已充满 · 停充") : L("已达上限 · 停充")
        }
        return sampler.pluggedNotChargingLabel
    }

    private func watts(_ value: Double, _ available: Bool) -> String {
        available && sampler.currentSourceKnown ? String(format: "%.1f", value) : "—"
    }

    private func wattsUnit(_ available: Bool) -> String {
        available && sampler.currentSourceKnown ? "W" : ""
    }
}

private struct OverviewHealthRow: View {
    @Environment(PowerSampler.self) private var sampler
    @Environment(ProductNavigation.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let health = sampler.healthMetric
        let temp = sampler.currentTemperature
        let cycles = sampler.currentInfo?.cycleCount
        let policy = sampler.chargePolicySnapshot.expiring(
            at: Date(), ttl: ChargePolicyMonitor.cacheTTL
        )

        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L("电池状况"), systemImage: "battery.100percent", tint: .bbMint) {
                CardActionChip(title: L("健康详情"), tint: .bbBlue) {
                    withAnimation(reduceMotion ? nil : ProductMotion.pillGlide) {
                        navigation.go(.health)
                    }
                }
            }

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                spacing: 10
            ) {
                StatTile(
                    icon: "heart.fill",
                    tint: .bbMint,
                    value: health.percent > 0 ? "\(Int(health.percent.rounded()))" : "—",
                    unit: health.percent > 0 ? "%" : "",
                    label: health.percent > 0 ? (health.sourceIsSystem ? L("最大容量") : L("容量比估算")) : L("最大容量")
                )
                StatTile(
                    icon: "arrow.2.circlepath",
                    tint: .bbBlue,
                    value: cycles.map { "\($0)" } ?? "—",
                    unit: cycles == nil ? "" : L("次"),
                    label: L("循环次数")
                )
                StatTile(
                    icon: "thermometer.medium",
                    tint: .bbAmber,
                    value: temp.map { String(format: "%.1f", $0) } ?? "—",
                    unit: temp == nil ? "" : "°C",
                    label: L("电池温度")
                )
                if let target = policy.targetPercent {
                    StatTile(
                        icon: "shield.lefthalf.filled",
                        tint: .bbTeal,
                        value: "\(target)",
                        unit: "%",
                        label: L("充电上限")
                    )
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            BrandSymbol(systemImage: "shield.lefthalf.filled", tint: .bbTeal, size: 20)
                            Text(L("充电上限"))
                                .font(BBType.captionMedium)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        ZStack(alignment: .leading) {
                            Text("0")
                                .font(BBType.metricSmall)
                                .hidden()
                            Text(policy.statusLabel)
                                .font(.system(size: 15.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.78)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .productWell(tint: .bbTeal, padding: 11)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .productCard(accent: .bbMint)
    }
}

struct BatteryHealthPanel: View {
    @Environment(PowerSampler.self) private var sampler
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let health = sampler.healthMetric
        let info = sampler.currentInfo
        let temp = sampler.currentTemperature

        ScrollView {
            VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
                HStack(spacing: 20) {
                    healthHeroSummary(health: health)
                    Spacer(minLength: 12)
                    HStack(spacing: 10) {
                        StatTile(
                            icon: "arrow.2.circlepath",
                            tint: .bbBlue,
                            value: info.map { "\($0.cycleCount)" } ?? "—",
                            unit: info == nil ? "" : L("次"),
                            label: L("循环次数")
                        )
                        .frame(width: 148)
                        StatTile(
                            icon: "thermometer.medium",
                            tint: .bbAmber,
                            value: temp.map { String(format: "%.1f", $0) } ?? "—",
                            unit: temp == nil ? "" : "°C",
                            label: L("电池温度")
                        )
                        .frame(width: 148)
                    }
                }
                .padding(BBDesign.heroPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .productSurface(.hero, tint: .bbMint, cornerRadius: BBDesign.heroRadius)

                BatteryHealthTrendCard(records: sampler.healthHistory)

                VStack(alignment: .leading, spacing: 14) {
                    SectionHeader(title: L("容量与电源"), systemImage: "battery.100percent", tint: .bbMint) {
                        Button(L("打开系统电池设置")) { sampler.openBatterySettings() }
                            .adaptiveGlassButton()
                            .controlSize(.small)
                    }

                    CapacityComparisonBar(
                        maxCapacity: info?.maxCapacity ?? 0,
                        designCapacity: info?.designCapacity ?? 0
                    )

                    let isPluggedIn = sampler.currentSourceKnown && sampler.currentExternalConnected
                    let handshake = isPluggedIn ? info?.adapterDetails : nil

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                        spacing: 10
                    ) {
                        MetricWellCell(
                            title: L("当前满充容量"),
                            value: info.flatMap { $0.maxCapacity > 0 ? "\($0.maxCapacity) mAh" : nil } ?? L("不可用"),
                            systemImage: "battery.100percent",
                            tint: .bbMint
                        )
                        MetricWellCell(
                            title: L("设计容量"),
                            value: info.flatMap { $0.designCapacity > 0 ? "\($0.designCapacity) mAh" : nil } ?? L("不可用"),
                            systemImage: "ruler",
                            tint: .bbBlue
                        )
                        if let info, info.nominalCapacity > 0 && info.nominalCapacity != info.maxCapacity {
                            MetricWellCell(
                                title: L("电池标称容量"),
                                value: "\(info.nominalCapacity) mAh",
                                systemImage: "gauge.with.dots.needle.67percent",
                                tint: .bbTeal
                            )
                        }
                        if let info, info.designCycleCount > 0 {
                            MetricWellCell(
                                title: L("设计循环上限"),
                                value: Lf("%d 次", info.designCycleCount),
                                systemImage: "arrow.2.circlepath",
                                tint: .bbBlue
                            )
                        }
                        if let portLabel = handshake?.portLabel {
                            MetricWellCell(
                                title: L("供电接口"),
                                value: portLabel,
                                systemImage: handshake?.portKind == .magSafe3 ? "bolt.horizontal.circle.fill" : "cable.connector",
                                tint: .bbBlue
                            )
                        }
                        if isPluggedIn, let protocolText = resolvedAdapterProtocol(info: info, handshake: handshake) {
                            MetricWellCell(
                                title: L("握手协议"),
                                value: protocolText,
                                systemImage: "bolt.shield.fill",
                                tint: .bbTeal
                            )
                        }
                        if let negotiated = handshake?.negotiatedWithWattsLabel {
                            MetricWellCell(
                                title: L("当前握手"),
                                value: negotiated,
                                systemImage: "powerplug.fill",
                                tint: .bbAmber
                            )
                        } else {
                            MetricWellCell(
                                title: L("适配器额定功率"),
                                value: (sampler.currentSourceKnown && !sampler.currentExternalConnected)
                                    ? L("未接电源")
                                    : (info.flatMap {
                                        $0.adapterWatts > 0 ? String(format: "%.0f W", $0.adapterWatts) : nil
                                    } ?? L("不可用")),
                                systemImage: "powerplug.fill",
                                tint: .bbAmber
                            )
                        }
                        MetricWellCell(
                            title: L("系统充电上限"),
                            value: sampler.chargePolicySnapshot.expiring(
                                at: Date(), ttl: ChargePolicyMonitor.cacheTTL
                            ).statusLabel,
                            systemImage: "shield.lefthalf.filled",
                            tint: .bbTeal
                        )
                    }

                    if let handshake, handshake.supportedOptions.count >= 2 {
                        AdapterPowerOptionsDisclosure(details: handshake)
                    }

                    Text(L("充电上限和优化充电由 macOS 管理，BatteryArchive 读取并记录当前状态。"))
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                }
                .productCard(accent: .bbMint)

                if !health.sourceIsSystem {
                    Text(L("当前使用容量比估算；系统最大容量可用后会优先显示系统值。"))
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, BBDesign.pagePadding)
            .padding(.bottom, 28)
            .frame(maxWidth: BBDesign.contentMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .productScrollEdges()
    }

    private func healthHeroSummary(health: BatteryHealthMetric) -> some View {
        HealthRingHeroSummary(health: health)
    }

    private func resolvedAdapterProtocol(
        info: BatteryInfo?,
        handshake: AdapterHandshakeDetails?
    ) -> String? {
        if let proto = handshake?.protocolName, !proto.isEmpty, proto != "未连接", proto != L("未连接") {
            return L(proto)
        }
        if let proto = info?.adapterProtocol, !proto.isEmpty, proto != "未连接", proto != L("未连接") {
            return L(proto)
        }
        return nil
    }
}

private struct HealthRingHeroSummary: View {
    let health: BatteryHealthMetric
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isSectionActive) private var isSectionActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    var body: some View {
        let ratio = health.percent > 0 ? min(1, max(0, health.percent / 100)) : 0
        let drawnRatio = (revealed || reduceMotion) ? ratio : 0
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .stroke(Color.bbMint.opacity(scheme == .dark ? 0.18 : 0.14), lineWidth: 7)
                Circle()
                    .trim(from: 0, to: drawnRatio)
                    .stroke(
                        Color.bbMint,
                        style: StrokeStyle(lineWidth: 7, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : ProductMotion.orbit, value: drawnRatio)
                Image(systemName: "heart.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.bbMint)
            }
            .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 5) {
                StatusPillBadge(
                    text: health.percent > 0 ? (health.sourceIsSystem ? L("最大容量") : L("容量比估算")) : L("健康度暂不可用"),
                    tint: health.percent > 0 ? .bbMint : .secondary
                )
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(health.percent > 0 ? String(format: "%.0f", health.percent) : "—")
                        .font(BBType.heroNumber().monospacedDigit())
                        .foregroundStyle(Color.bbInk)
                        .contentTransition(.numericText())
                        .animation(reduceMotion ? nil : ProductMotion.reading, value: Int(health.percent.rounded()))
                    if health.percent > 0 {
                        Text("%")
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onChange(of: isSectionActive, initial: true) { _, active in
            guard active, !revealed else { return }
            withAnimation(reduceMotion ? nil : ProductMotion.orbit) {
                revealed = true
            }
        }
    }
}

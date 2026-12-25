import Observation
import SwiftUI

/// 状态栏浮窗高度与抽屉展开共用的精确时序曲线：AppKit `NSAnimationContext` 与 SwiftUI `withAnimation`
/// 使用同一时长与三次贝塞尔控制点，确保悬浮面板底边与抽屉内容严格同频伸缩。
enum PopoverMotion {
    static let drawerDuration: Double = 0.20
    static let timingPoints: (Float, Float, Float, Float) = (0.22, 1.0, 0.36, 1.0)
    static let drawer = Animation.timingCurve(0.22, 1.0, 0.36, 1.0, duration: drawerDuration)
}

/// 将 `StatusPopover` 自然内容高度回传给状态栏浮窗控制器，用于以 `NSAnimationContext` 平滑驱动面板高度。
struct PopoverContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// 菜单栏 Popover 局部展开状态：与 `NSHostingController` 暖复用解耦，
/// 关闭弹窗后静默重置为折叠态，90 秒内重开可免重建视图树直接瞬显。
@MainActor
@Observable
final class PopoverUIState {
    var expanded = false
    var customTimerExpanded = false

    func resetCollapsed() {
        if expanded { expanded = false }
        if customTimerExpanded { customTimerExpanded = false }
    }
}

/// 休眠控制自定义定时内联编辑页签。
enum CustomTimerTab: String, CaseIterable, Identifiable, Hashable {
    case duration = "按时长"
    case clockTarget = "到时间"

    var id: Self { self }
    var title: String { L(rawValue) }
}

struct StatusPopover: View {
    let sampler: PowerSampler
    let sleepControl: SleepControlController
    var uiState: PopoverUIState? = nil
    var requestOpenMainWindow: ((ProductDestination) -> Void)?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        let presentation = sampler.statePresentation
        let level: Double? = sampler.currentLevelKnown ? sampler.currentLevel : nil
        let effectivePolicy = sampler.chargePolicySnapshot.expiring(
            at: Date(), ttl: ChargePolicyMonitor.cacheTTL
        )
        let target = effectivePolicy.targetPercent
        let chargingGoal = effectivePolicy.chargingEstimateTargetPercent
        let badge = headerBadge(presentation: presentation, level: level)

        VStack(alignment: .leading, spacing: 12) {
            // 1. 顶栏（直接排版于 Popover 原生半透明表面，无大卡片嵌套）
            HStack(spacing: 7) {
                Image(nsImage: AppBrand.cachedAppIcon(pointSize: 17))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 17, height: 17)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                Text(AppBrand.displayName)
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.bbInk)
                Spacer()
                StatusPillBadge(
                    text: badge.text,
                    systemImage: badge.icon,
                    tint: badge.tint,
                    showDot: badge.icon == nil
                )
                .animation(reduceMotion ? nil : ProductMotion.selection, value: badge.text)
                .animation(reduceMotion ? nil : ProductMotion.selection, value: badge.tint)
            }

            // 2. 电量与供电状态焦点区（原生无卡片通透排版）
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .center, spacing: 10) {
                    if reduceMotion {
                        BrandSymbol(systemImage: presentation.symbol, tint: presentation.tint, size: 32)
                    } else {
                        BrandSymbol(systemImage: presentation.symbol, tint: presentation.tint, size: 32)
                            .symbolEffect(.bounce, options: .nonRepeating, value: presentation.symbol)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(presentation.title)
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(Color.bbInk)
                            .lineLimit(1)
                        Text(conciseDetail(presentation: presentation, target: target))
                            .font(BBType.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.84)
                    }
                    Spacer(minLength: 6)
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(level.map { "\(BatteryLevelPresentation.percent($0))" } ?? "—")
                            .font(.system(size: 30, weight: .light, design: .rounded).monospacedDigit())
                            .foregroundStyle(Color.bbInk)
                            .contentTransition(.numericText())
                            .animation(
                                reduceMotion ? nil : ProductMotion.reading,
                                value: level.map { BatteryLevelPresentation.percent($0) }
                            )
                        if level != nil {
                            Text("%")
                                .font(.system(size: 13, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize()
                }

                BatteryChargeGauge(
                    level: level,
                    mode: presentation.mode,
                    targetPercent: target,
                    height: 7
                )

                HStack(spacing: 6) {
                    popoverRuntimeText(mode: presentation.mode, chargingGoal: chargingGoal)
                    Spacer(minLength: 6)
                    if let target {
                        Text(Lf("上限 %d%%", target))
                            .font(BBType.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            hairlineDivider

            // 3. 独立遥测叶视图：隔离每 5 秒功耗/温度/今日离电变动，避免重绘顶栏、休眠控制与高度测量器。
            PopoverTelemetrySection(
                sampler: sampler,
                requestOpenMainWindow: requestOpenMainWindow
            )

            SleepControlPopoverSection(sleepControl: sleepControl, uiState: uiState)

            hairlineDivider

            // 4. 轻量操作栏（悬浮面板自身已是原生玻璃浮层，内部不叠加 .glass，避免 Glass-on-Glass）
            HStack(spacing: 8) {
                Button {
                    requestOpenMainWindow?(.overview)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "macwindow")
                            .font(.system(size: 11, weight: .semibold))
                        Text(L("打开概览"))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 1)
                }
                .adaptiveCapsuleGlassButton(tint: .bbBlue)
                .controlSize(.regular)

                Button {
                    requestOpenMainWindow?(.energy)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(L("功耗分析"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 1)
                }
                .adaptiveCapsuleGlassButton()
                .controlSize(.regular)

                Button {
                    requestOpenMainWindow?(.settings)
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 18, height: 18)
                }
                .adaptiveCapsuleGlassButton()
                .controlSize(.regular)
                .accessibilityLabel(L("打开设置"))
            }
            .geometryGroup()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(width: 312, alignment: .top)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: PopoverContentHeightKey.self, value: ceil(proxy.size.height))
            }
        }
        .environment(sampler)
        .environment(\.locale, AppLanguagePreferences.shared.effectiveLocale)
    }

    private func headerBadge(
        presentation: PowerStatePresentation,
        level: Double?
    ) -> (text: String, icon: String?, tint: Color) {
        if presentation.mode == .battery, let level, BatteryLevelPresentation.percent(level) <= 20 {
            return (L("低电量"), "exclamationmark.triangle.fill", .red)
        }
        if sampler.thermalLevel.mayThrottle {
            return (sampler.thermalLevel.compactPopoverBadge, sampler.thermalLevel.symbolName, sampler.thermalLevel.tint)
        }
        if let session = sleepControl.activeSession, session.isClosedLidActive {
            return (session.compactModeLabel, session.mode.symbolName, .bbAmber)
        }
        if presentation.mode == .charging {
            return (L("充电中"), nil, .bbAmber)
        }
        if presentation.mode == .unknown {
            return (L("读取中"), nil, .secondary)
        }
        if let session = sleepControl.activeSession {
            return (session.compactModeLabel, session.mode.symbolName, .bbBlue)
        }
        // 避免与下方主标题重复“电池供电 / 电源供电”，顶栏胶囊补充电池健康快览。
        let health = sampler.healthMetric
        if health.percent > 0 {
            return (Lf("健康 %d%%", Int(health.percent.rounded())), "battery.100percent", .bbMint)
        }
        return (compactStateLabel(presentation.mode), nil, presentation.tint)
    }

    @ViewBuilder
    private func popoverRuntimeText(mode: PowerStatePresentation.Mode, chargingGoal: Int?) -> some View {
        if mode == .battery {
            if let estimate = sampler.dischargeEstimate ?? sampler.systemReportedEstimate {
                let baseText = Lf("预计可用 %@", UsageTimeFormat.duration(estimate.valueHours * 3_600))
                let labelText = estimate.basis == .systemReported
                    ? Lf("%@ · 系统估算", baseText)
                    : baseText
                Label(
                    labelText,
                    systemImage: "clock"
                )
                .font(BBType.caption)
                .foregroundStyle(Color.bbMint)
                .lineLimit(1)
            } else {
                Label(L("续航估算中"), systemImage: "clock")
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
            }
        } else if mode == .charging {
            if let estimate = sampler.preferredChargeEstimate,
               let goal = estimate.goalPercent {
                let duration = UsageTimeFormat.duration(estimate.valueHours * 3_600)
                let baseText = Int(goal) >= 100
                    ? Lf("预计 %@ 后充满", duration)
                    : Lf("预计 %@ 后达 %d%%", duration, Int(goal))
                let labelText = estimate.basis == .systemReported
                    ? Lf("%@ · 系统估算", baseText)
                    : baseText
                Label(
                    labelText,
                    systemImage: "bolt.badge.clock"
                )
                .font(BBType.caption)
                .foregroundStyle(Color.bbAmber)
                .lineLimit(1)
            } else {
                let pendingText = PowerStatePresentation.pendingChargeText(goal: chargingGoal, level: sampler.currentLevel)
                Label(pendingText, systemImage: "bolt.badge.clock")
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else if mode == .external {
            let externalLabel: String = if let compact = sampler.currentInfo?.adapterDetails?.compactPopoverInlinePortPower {
                sampler.isConfirmingCharge ? Lf("外接电源 · %@", compact) : Lf("外接电源直供 · %@", compact)
            } else {
                sampler.isConfirmingCharge ? L("外接电源") : L("外接电源直供")
            }
            Label(externalLabel, systemImage: "powerplug.fill")
                .font(BBType.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.88)
        }
    }

    private func conciseDetail(presentation: PowerStatePresentation, target: Int?) -> String {
        switch presentation.mode {
        case .charging:
            if let subtitle = sampler.currentInfo?.adapterDetails?.compactPopoverSubtitle {
                return subtitle
            }
            return presentation.detail
        case .external:
            if sampler.isConfirmingCharge { return presentation.detail }
            if sampler.currentChargingBehaviorObservation?.reason == .thermalProtection {
                return L("温度保护暂停充电")
            }
            if let behavior = sampler.currentChargingBehaviorObservation, behavior.state == .otherConfirmedPause {
                return behavior.displayLabel
            }
            if let target, sampler.currentLevel.isFinite, sampler.currentLevel >= Double(target) {
                return target == 100 ? L("电池已充满 · 未充电") : Lf("已达上限 %d%% · 未充电", target)
            }
            return L("电池当前未充电")
        default:
            return presentation.detail
        }
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(scheme == .dark ? 0.12 : 0.08))
            .frame(height: 0.75)
    }

    private func compactStateLabel(_ mode: PowerStatePresentation.Mode) -> String {
        switch mode {
        case .charging: L("充电中")
        case .battery: L("电池供电")
        case .external: L("电源供电")
        case .unknown: L("读取中")
        }
    }
}

/// 实时遥测四行独立叶视图：将高频功耗/温度/今日离电观察限定于此，
/// 防止每 5 秒数值微抖带动顶栏、应用图标、休眠控制与 `PopoverContentHeightKey` 全树重建。
private struct PopoverTelemetrySection: View {
    let sampler: PowerSampler
    var requestOpenMainWindow: ((ProductDestination) -> Void)?
    @Environment(UsageReportModel.self) private var reports

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        let known = sampler.currentSourceKnown
        VStack(spacing: 3) {
            PopoverTelemetryRow(
                icon: "waveform.path.ecg",
                tint: .bbBlue,
                label: L("整机功耗"),
                value: known && sampler.currentPowerAvailable
                    ? String(format: "%.1f", sampler.currentWattage) : "—",
                unit: known && sampler.currentPowerAvailable ? "W" : "",
                action: requestOpenMainWindow.map { open in { open(.energy) } }
            )
            if known && sampler.currentExternalConnected {
                PopoverTelemetryRow(
                    icon: "bolt.fill",
                    tint: .bbAmber,
                    label: L("电源输入"),
                    value: sampler.currentAdapterInputAvailable
                        ? String(format: "%.1f", sampler.currentAdapterInputPower) : "—",
                    unit: sampler.currentAdapterInputAvailable ? "W" : "",
                    action: requestOpenMainWindow.map { open in { open(.energy) } }
                )
            } else {
                PopoverTelemetryRow(
                    icon: "battery.75percent",
                    tint: .bbMint,
                    label: known ? L("电池放出") : L("电池功率"),
                    value: known && sampler.currentBatteryPowerAvailable
                        ? String(format: "%.1f", sampler.currentBatteryPower) : "—",
                    unit: known && sampler.currentBatteryPowerAvailable ? "W" : "",
                    action: requestOpenMainWindow.map { open in { open(.energy) } }
                )
            }
            let thermal = sampler.thermalLevel
            PopoverTelemetryRow(
                icon: thermal.mayThrottle ? thermal.symbolName : "thermometer.medium",
                tint: thermal.mayThrottle ? thermal.tint : .bbAmber,
                label: L("电池温度"),
                value: sampler.currentTemperature.map { String(format: "%.1f", $0) } ?? "—",
                unit: sampler.currentTemperature == nil ? "" : "°C",
                badge: (
                    text: thermal.compactPopoverBadge,
                    tint: thermal.tint,
                    emphasized: thermal.isElevated
                ),
                action: requestOpenMainWindow.map { open in { open(.energy) } }
            )
            PopoverTelemetryRow(
                icon: "clock.fill",
                tint: .bbMint,
                label: L("今日离电"),
                segments: reports.displayTodayBatterySeconds.map { UsageTimeFormat.durationSegments($0) }
                    ?? [("—", "")],
                action: requestOpenMainWindow.map { open in { open(.battery) } }
            )
        }
    }
}

/// 弹窗内可悬停直达详情页的遥测行：悬停微亮与轻推箭头。
private struct PopoverTelemetryRow: View {
    let icon: String
    let tint: Color
    let label: String
    let segments: [(value: String, unit: String)]
    var badge: (text: String, tint: Color, emphasized: Bool)? = nil
    var action: (() -> Void)? = nil
    var expanded: Bool? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    init(
        icon: String,
        tint: Color,
        label: String,
        value: String,
        unit: String,
        badge: (text: String, tint: Color, emphasized: Bool)? = nil,
        action: (() -> Void)? = nil,
        expanded: Bool? = nil
    ) {
        self.icon = icon
        self.tint = tint
        self.label = label
        self.segments = [(value, unit)]
        self.badge = badge
        self.action = action
        self.expanded = expanded
    }

    init(
        icon: String,
        tint: Color,
        label: String,
        segments: [(value: String, unit: String)],
        badge: (text: String, tint: Color, emphasized: Bool)? = nil,
        action: (() -> Void)? = nil,
        expanded: Bool? = nil
    ) {
        self.icon = icon
        self.tint = tint
        self.label = label
        self.segments = segments
        self.badge = badge
        self.action = action
        self.expanded = expanded
    }

    var body: some View {
        Group {
            if let action {
                Button(action: action) { rowContent }
                    .buttonStyle(ProductPressStyle())
                    .onHover { hovered = $0 }
            } else {
                rowContent
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var rowContent: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 20, height: 20)
                    .background(
                        tint.opacity(hovered ? (scheme == .dark ? 0.24 : 0.18) : (scheme == .dark ? 0.16 : 0.11)),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                Text(label)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.bbInk.opacity(hovered ? 0.98 : 0.84))
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                if let badge {
                    HStack(spacing: 3.5) {
                        if badge.emphasized {
                            Circle()
                                .fill(badge.tint)
                                .frame(width: 4.5, height: 4.5)
                        }
                        Text(badge.text)
                            .font(.system(size: 10, weight: badge.emphasized ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                    }
                    .foregroundStyle(badge.tint)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(
                        badge.tint.opacity(
                            badge.emphasized
                                ? (scheme == .dark ? 0.20 : 0.12)
                                : (scheme == .dark ? 0.14 : 0.085)
                        ),
                        in: Capsule()
                    )
                    .animation(reduceMotion ? nil : ProductMotion.selection, value: badge.text)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4.5) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                        HStack(alignment: .firstTextBaseline, spacing: segments.count > 1 ? 1.5 : 2.5) {
                            Text(segment.value)
                                .font(.system(size: 13.5, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(Color.bbInk)
                            if !segment.unit.isEmpty {
                                Text(segment.unit)
                                    .font(BBType.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .fixedSize()
                if action != nil {
                    Image(systemName: expanded == true ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.secondary.opacity(hovered ? 0.85 : 0.28))
                        .offset(x: hovered && !reduceMotion ? 1.5 : 0)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hovered ? (scheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.042)) : .clear)
        )
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : ProductMotion.hover, value: hovered)
    }
}


/// 休眠控制 Popover 区块（macOS Control Center 风格 · Option B 三选一互斥意图架构）：
/// - 常驻单一紧凑卡片骨架：点击左侧主区或右侧开关 1-Click 即刻开启默认零特权模式或停止任意活动模式，0px 高度跳变；
/// - 展开抽屉采用无位移直接呈现（消除 SwiftUI `.move(edge:)` 与悬浮面板高度缩放打架）；
/// - 抽屉内“所点即生效”：3 选 1 互斥模式（桌面机型隐藏合盖）、实时环境一句话提示、按需外接屏合盖息屏开关、快捷定时芯片与实时保护摘要；
/// - 零 `TimelineView` 1 秒刷新，仅响应 `sleepControl.displayClockTick` 分钟跳变。
struct SleepControlPopoverSection: View {
    let sleepControl: SleepControlController
    private var uiState: PopoverUIState?
    @State private var localExpanded: Bool
    @State private var localCustomTimerExpanded: Bool
    @State private var customTab: CustomTimerTab
    @State private var customHours: Int
    @State private var customMinutes: Int
    @State private var customTargetTime: Date
    @State private var headerHovered = false
    @State private var chevronHovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        sleepControl: SleepControlController,
        expanded: Bool = false,
        customTimerExpanded: Bool = false,
        initialCustomTab: CustomTimerTab = .duration,
        uiState: PopoverUIState? = nil
    ) {
        self.sleepControl = sleepControl
        self.uiState = uiState
        self._localExpanded = State(initialValue: expanded)
        self._localCustomTimerExpanded = State(initialValue: customTimerExpanded)
        self._customTab = State(initialValue: initialCustomTab)
        let draft = Self.initialCustomDraft(for: sleepControl)
        self._customHours = State(initialValue: draft.hours)
        self._customMinutes = State(initialValue: draft.minutes)
        self._customTargetTime = State(initialValue: draft.targetTime)
    }

    private var isExpanded: Bool {
        uiState?.expanded ?? localExpanded
    }

    private func setExpanded(_ newValue: Bool) {
        if let uiState {
            uiState.expanded = newValue
            if !newValue {
                uiState.customTimerExpanded = false
            }
        } else {
            localExpanded = newValue
            if !newValue {
                localCustomTimerExpanded = false
            }
        }
    }

    private var isCustomTimerExpanded: Bool {
        uiState?.customTimerExpanded ?? localCustomTimerExpanded
    }

    private func setCustomTimerExpanded(_ newValue: Bool) {
        if let uiState {
            uiState.customTimerExpanded = newValue
        } else {
            localCustomTimerExpanded = newValue
        }
    }

    private func collapseCustomTimerEditor() {
        guard isCustomTimerExpanded else { return }
        if reduceMotion {
            setCustomTimerExpanded(false)
        } else {
            withAnimation(PopoverMotion.drawer) {
                setCustomTimerExpanded(false)
            }
        }
    }

    private static func initialCustomDraft(
        for sleepControl: SleepControlController
    ) -> (hours: Int, minutes: Int, targetTime: Date) {
        let now = sleepControl.currentDate
        let defaultTarget = defaultClockTargetDate(from: now)
        if let session = sleepControl.activeSession {
            switch session.schedule {
            case .until(let target):
                return (1, 30, target)
            case .duration(let seconds, _) where session.isCustomOrClockTarget:
                let clamped = SleepControlPolicy.clampedTimerSeconds(seconds)
                let roundedMinutes = min(24 * 60, max(5, Int((Double(clamped) / 300.0).rounded()) * 5))
                return (roundedMinutes / 60, roundedMinutes % 60, defaultTarget)
            default:
                break
            }
        }
        return (1, 30, defaultTarget)
    }

    private static func defaultClockTargetDate(from now: Date, calendar: Calendar = .current) -> Date {
        let base = now.addingTimeInterval(3_600)
        var comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: base)
        let minute = comps.minute ?? 0
        let roundedMinute = ((minute + 2) / 5) * 5
        comps.minute = roundedMinute % 60
        let baseDate = calendar.date(from: comps) ?? base
        if roundedMinute >= 60 {
            return calendar.date(byAdding: .hour, value: 1, to: baseDate) ?? base
        }
        return baseDate
    }

    private func syncCustomDraftFromSession() {
        let now = sleepControl.currentDate
        guard let session = sleepControl.activeSession else {
            customTargetTime = Self.defaultClockTargetDate(from: now)
            return
        }
        switch session.schedule {
        case .until(let target):
            customTab = .clockTarget
            customTargetTime = target
        case .duration(let seconds, _) where session.isCustomOrClockTarget:
            let clamped = SleepControlPolicy.clampedTimerSeconds(seconds)
            let roundedMinutes = min(24 * 60, max(5, Int((Double(clamped) / 300.0).rounded()) * 5))
            customTab = .duration
            customHours = roundedMinutes / 60
            customMinutes = roundedMinutes % 60
            customTargetTime = Self.defaultClockTargetDate(from: now)
        default:
            customTargetTime = Self.defaultClockTargetDate(from: now)
        }
    }

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        let prefs = sleepControl.preferences
        let tick = sleepControl.displayClockTick
        let running = sleepControl.activeSession
        let isBusy = sleepControl.state == .starting
            || sleepControl.state == .stopping
            || sleepControl.isClosedLidTransitionInFlight
        let isUnconfirmed = sleepControl.state == .restorationUnconfirmed
        let accent = headerAccent(running: running, isUnconfirmed: isUnconfirmed)

        VStack(alignment: .leading, spacing: 6) {
            if let notice = sleepControl.recoveryNotice {
                noticeBanner(text: notice, tint: .bbMint, dismiss: { sleepControl.dismissRecoveryNotice() })
                    .transition(.opacity)
            }

            VStack(alignment: .leading, spacing: 0) {
                headerRow(
                    prefs: prefs,
                    running: running,
                    tick: tick,
                    isBusy: isBusy,
                    isUnconfirmed: isUnconfirmed,
                    accent: accent
                )

                if let running, running.isClosedLidActive, !isExpanded {
                    VStack(alignment: .leading, spacing: 3) {
                        if let displayStatus = sleepControl.displayStatus {
                            Text(displayStatus)
                                .font(BBType.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(L("合盖期间留意散热，手动睡眠前请先关闭"))
                            .font(BBType.micro)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 7)
                    .transition(.opacity)
                }

                if let inline = sleepControl.inlineNotice {
                    noticeBanner(text: inline, tint: .orange, dismiss: { sleepControl.dismissInlineNotice() })
                        .padding(.top, 7)
                        .transition(.opacity)
                }

                if isExpanded {
                    VStack(alignment: .leading, spacing: 0) {
                        Divider()
                            .opacity(0.32)
                            .padding(.vertical, 8)
                        controlDrawer(prefs: prefs, runningSession: running, isBusy: isBusy)
                    }
                    .transition(.opacity)
                }
            }
            .productWell(tint: accent, padding: 10)
            // 严格沿卡片圆角裁剪：展开/收起过渡期间抽屉内容绝不越过卡片底边与下方操作栏重叠。
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

            if let endedMessage {
                noticeBanner(
                    text: endedMessage,
                    tint: isUnconfirmed ? .orange : .secondary,
                    dismiss: isUnconfirmed ? nil : { sleepControl.dismissEndedNotice() }
                )
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : PopoverMotion.drawer, value: sleepControl.recoveryNotice != nil)
        .animation(reduceMotion ? nil : PopoverMotion.drawer, value: sleepControl.inlineNotice != nil)
        .animation(reduceMotion ? nil : PopoverMotion.drawer, value: endedMessage != nil)
        .animation(reduceMotion ? nil : PopoverMotion.drawer, value: running?.isClosedLidActive == true)
    }

    private func headerAccent(
        running: SleepControlController.Session?,
        isUnconfirmed: Bool
    ) -> Color {
        if isUnconfirmed { return .orange }
        guard let running else { return .secondary }
        return running.isClosedLidActive ? .bbAmber : .bbBlue
    }

    private func headerSymbol(
        running: SleepControlController.Session?,
        isUnconfirmed: Bool
    ) -> String {
        if isUnconfirmed { return "exclamationmark.triangle.fill" }
        guard let running else { return "moon.zzz.fill" }
        return running.mode.symbolName
    }

    private var endedMessage: String? {
        switch sleepControl.state {
        case .ended(let reason):
            let msg = reason.uiMessage
            return msg.isEmpty ? nil : msg
        case .restorationUnconfirmed:
            return WakeTerminationReason.restoreUnconfirmed.uiMessage
        default:
            return nil
        }
    }

    private func headerRow(
        prefs: SleepControlPreferences,
        running: SleepControlController.Session?,
        tick: TimeInterval,
        isBusy: Bool,
        isUnconfirmed: Bool,
        accent: Color
    ) -> some View {
        let iconTint: Color = running == nil && !isUnconfirmed ? .bbBlue : accent
        let primaryTitle: String = {
            if isUnconfirmed { return L("休眠恢复未确认") }
            guard let running else { return L("保持唤醒") }
            return running.activeModeTitle
        }()

        let secondaryText: String = {
            if sleepControl.state == .starting || sleepControl.isClosedLidTransitionInFlight {
                return L("正在启用合盖不休眠…")
            }
            if sleepControl.state == .stopping { return L("正在恢复默认休眠…") }
            if isUnconfirmed { return L("后台服务将自动重试") }
            if sleepControl.isConfirmingSleepSetting { return L("正在确认休眠设置") }
            guard let running else {
                return L("未开启")
            }
            if running.isTimed {
                return running.remainingTimeLabel(at: tick, nowDate: sleepControl.currentDate)
            }
            if running.isClosedLidActive {
                return Lf("%@ · 持续开启", running.screenBehaviorLabel)
            }
            return running.mode == .preventIdle ? Lf("%@ · 持续开启", L("允许息屏")) : L("持续开启")
        }()

        let toggleBinding = Binding<Bool>(
            get: { running != nil },
            set: { turnOn in
                handlePrimaryToggle(turnOn: turnOn, prefs: prefs)
            }
        )

        let isHeaderHighlighted = headerHovered && !isBusy
        let headerIconShape = RoundedRectangle(cornerRadius: 6.76, style: .continuous)

        return HStack(alignment: .center, spacing: 8) {
            Button {
                guard !isBusy else { return }
                handlePrimaryToggle(turnOn: running == nil, prefs: prefs)
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: headerSymbol(running: running, isUnconfirmed: isUnconfirmed))
                        .font(.system(size: 26 * 0.48, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(iconTint)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace.downUp.byLayer))
                        .frame(width: 26, height: 26)
                        .background(
                            iconTint.opacity(
                                isHeaderHighlighted
                                    ? (scheme == .dark ? 0.25 : 0.17)
                                    : (scheme == .dark ? 0.16 : 0.10)
                            ),
                            in: headerIconShape
                        )
                        .scaleEffect(isHeaderHighlighted && !reduceMotion ? 1.045 : 1.0)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(primaryTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.bbInk)
                            .lineLimit(1)
                        Text(secondaryText)
                            .font(BBType.caption.monospacedDigit())
                            .foregroundStyle(
                                running != nil
                                    ? accent
                                    : Color.secondary.opacity(isHeaderHighlighted ? 1.0 : 0.86)
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.92)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 1)
                .padding(.trailing, 4)
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : ProductMotion.hover, value: isHeaderHighlighted)
                .animation(reduceMotion ? nil : ProductMotion.selection, value: iconTint)
                .animation(reduceMotion ? nil : ProductMotion.selection, value: running != nil)
            }
            .buttonStyle(ProductPressStyle())
            .disabled(isBusy)
            .onHover { headerHovered = $0 }
            .accessibilityLabel(running == nil ? L("开启休眠控制") : L("停止休眠控制"))
            .accessibilityHint(L("单次点击即可按默认零特权模式快速启停"))

            // 保持原生 NSSwitch 始终占位，忙态时仅覆盖居中 ProgressView，杜绝宽度差引起顶行横向跳动。
            ZStack {
                Toggle("", isOn: toggleBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .opacity(isBusy ? 0 : 1)
                    .allowsHitTesting(!isBusy)
                    .accessibilityLabel(L("休眠控制开关"))
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Button {
                let nextExpanded = !isExpanded
                if reduceMotion {
                    setExpanded(nextExpanded)
                } else {
                    withAnimation(PopoverMotion.drawer) {
                        setExpanded(nextExpanded)
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(chevronHovered || isExpanded ? Color.bbInk : Color.secondary)
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .fill(
                                chevronHovered
                                    ? (scheme == .dark ? Color.white.opacity(0.11) : Color.white.opacity(0.72))
                                    : .clear
                            )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .strokeBorder(
                                chevronHovered
                                    ? (scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07))
                                    : .clear,
                                lineWidth: 0.5
                            )
                    }
                    .contentShape(Rectangle())
                    .animation(reduceMotion ? nil : ProductMotion.hover, value: chevronHovered)
            }
            .buttonStyle(ProductPressStyle())
            .geometryGroup()
            .onHover { chevronHovered = $0 }
            .accessibilityLabel(isExpanded ? L("收起休眠控制选项") : L("展开模式与定时选项"))
        }
        .geometryGroup()
    }

    private func handlePrimaryToggle(turnOn: Bool, prefs: SleepControlPreferences) {
        if turnOn {
            let config = prefs.makeQuickSessionConfig()
            Task { await sleepControl.start(config) }
        } else {
            Task { await sleepControl.stop(reason: .manual) }
        }
    }

    private func setScreenKeepOn(
        _ keepOn: Bool,
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?
    ) {
        prefs.keepDisplayOn = keepOn
        guard let running = runningSession else { return }
        let targetMode: SleepControlMode = running.isClosedLidActive
            ? .keepAwakeClosedLid
            : (keepOn ? .keepDisplayOn : .preventIdle)
        let config = SleepControlSessionConfig(
            mode: targetMode,
            closedLidSleepExternalDisplay: !keepOn,
            schedule: running.schedule
        )
        Task { await sleepControl.updateRunningSession(to: config, preserveDeadline: true) }
    }

    private func setClosedLidEnabled(
        _ enabled: Bool,
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?
    ) {
        let keepOn = runningSession?.isDisplayKeptOn ?? prefs.keepDisplayOn
        let sleepDisplayWhenClosed = !keepOn
        prefs.closedLidSleepExternalDisplay = sleepDisplayWhenClosed

        if enabled {
            if let running = runningSession {
                guard !running.isClosedLidActive else { return }
                let config = SleepControlSessionConfig(
                    mode: .keepAwakeClosedLid,
                    closedLidSleepExternalDisplay: sleepDisplayWhenClosed,
                    schedule: running.schedule
                )
                Task { await sleepControl.updateRunningSession(to: config, preserveDeadline: true) }
            } else {
                let config = SleepControlSessionConfig(
                    mode: .keepAwakeClosedLid,
                    closedLidSleepExternalDisplay: sleepDisplayWhenClosed,
                    duration: prefs.defaultDuration
                )
                Task { await sleepControl.start(config) }
            }
        } else {
            guard let running = runningSession, running.isClosedLidActive else { return }
            let config = SleepControlSessionConfig(
                mode: keepOn ? .keepDisplayOn : .preventIdle,
                closedLidSleepExternalDisplay: sleepDisplayWhenClosed,
                schedule: running.schedule
            )
            Task { await sleepControl.updateRunningSession(to: config, preserveDeadline: true) }
        }
    }

    private func controlDrawer(
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?,
        isBusy: Bool
    ) -> some View {
        let closedLidBusy = sleepControl.isClosedLidTransitionInFlight
            || sleepControl.isHelperBusy
            || sleepControl.state == .starting
            || sleepControl.state == .stopping
        let isClosedLidRunning = runningSession?.isClosedLidActive == true
        let keepDisplayOn = runningSession?.isDisplayKeptOn ?? prefs.keepDisplayOn
        let activeTint: Color = isClosedLidRunning ? .bbAmber : .bbBlue
        // 页脚固定按当前机型能力展示统一保护策略，避免开关零特权模式时「或过热」来回闪动。
        let protectionSummary = sleepControl.protectionSummary(for: nil)

        let closedLidSubtitle: String = {
            if sleepControl.state == .stopping {
                return L("正在恢复默认休眠…")
            }
            if closedLidBusy {
                return L("正在配置后台服务…")
            }
            if keepDisplayOn {
                return sleepControl.hasExternalDisplay
                    ? L("合盖外接屏常亮，后台继续运行")
                    : L("合盖后台继续运行（无外接屏）")
            }
            return L("合盖立即息屏，后台继续运行")
        }()

        let closedLidBinding = Binding<Bool>(
            get: { isClosedLidRunning },
            set: { newValue in
                setClosedLidEnabled(newValue, prefs: prefs, runningSession: runningSession)
            }
        )

        return VStack(alignment: .leading, spacing: 8) {
            // 1. 屏幕策略：允许息屏 / 保持常亮（单滑块弹簧跟手滑移 + 悬停微反馈，与主窗口分段器动效统一）
            HStack(alignment: .center, spacing: 8) {
                Text(L("屏幕"))
                    .font(BBType.captionMedium)
                    .foregroundStyle(Color.bbInk)
                    .lineLimit(1)
                Spacer(minLength: 6)
                PopoverSegmentedControl(
                    selection: Binding(
                        get: { keepDisplayOn },
                        set: { setScreenKeepOn($0, prefs: prefs, runningSession: runningSession) }
                    ),
                    options: [
                        ProductSegment(false, L("允许息屏")),
                        ProductSegment(true, L("保持常亮")),
                    ],
                    selectedTint: activeTint,
                    height: 22,
                    horizontalPadding: 10,
                    expandsEqually: false,
                    disabled: isBusy
                )
            }

            // 2. 合盖不休眠独立开关（MacBook 常驻展示，有无外接屏均 0px 跳动，状态切换柔滑过渡）
            if sleepControl.capability.supportsClosedLid {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isClosedLidRunning ? Color.bbAmber : Color.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            (isClosedLidRunning ? Color.bbAmber : Color.primary).opacity(
                                isClosedLidRunning
                                    ? (scheme == .dark ? 0.22 : 0.14)
                                    : (scheme == .dark ? 0.08 : 0.055)
                            ),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L("合盖不休眠"))
                            .font(.system(size: 12, weight: isClosedLidRunning ? .semibold : .medium))
                            .foregroundStyle(Color.bbInk)
                            .lineLimit(1)
                        Text(closedLidSubtitle)
                            .font(BBType.micro)
                            .foregroundStyle(isClosedLidRunning ? Color.bbAmber : Color.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    ZStack {
                        Toggle("", isOn: closedLidBinding)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .opacity(closedLidBusy ? 0 : 1)
                            .allowsHitTesting(!closedLidBusy && !isBusy)
                            .accessibilityLabel(L("合盖不休眠"))
                        if closedLidBusy {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            isClosedLidRunning
                                ? Color.bbAmber.opacity(scheme == .dark ? 0.14 : 0.08)
                                : Color.primary.opacity(scheme == .dark ? 0.035 : 0.028)
                        )
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isClosedLidRunning
                                ? Color.bbAmber.opacity(scheme == .dark ? 0.34 : 0.24)
                                : Color.primary.opacity(scheme == .dark ? 0.075 : 0.055),
                            lineWidth: 0.65
                        )
                }
                .animation(reduceMotion ? nil : ProductMotion.selection, value: isClosedLidRunning)
            }

            Divider().opacity(0.32)

            // 3. 快捷定时芯片（不覆盖设置页的默认时长）
            let chipTint: Color = activeTint
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 6) {
                    Text(L("定时"))
                        .font(BBType.micro)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let running = runningSession, running.isTimed {
                        HStack(spacing: 4) {
                            quickExtendPill(label: L("+15分"), seconds: 900, tint: chipTint, isBusy: isBusy)
                            quickExtendPill(label: L("+30分"), seconds: 1800, tint: chipTint, isBusy: isBusy)
                        }
                    } else {
                        Text(runningSession == nil ? L("点击直接开启") : L("当前常开"))
                            .font(BBType.micro)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(height: 20)

                durationGrid(prefs: prefs, runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)

                if isCustomTimerExpanded {
                    customTimerSubWell(
                        prefs: prefs,
                        runningSession: runningSession,
                        isBusy: isBusy,
                        chipTint: chipTint
                    )
                    .transition(.opacity)
                }
            }

            Divider().opacity(0.28)

            // 4. 实时保护策略页脚（严格同步用户实际供电范围与低电量阈值，单行防跳高）
            HStack(alignment: .center, spacing: 5) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(protectionSummary)
                    .font(BBType.micro)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)
            }
            .padding(.horizontal, 2)
        }
    }

    private func quickExtendPill(
        label: String,
        seconds: Int,
        tint: Color,
        isBusy: Bool
    ) -> some View {
        let disabled = isBusy || !sleepControl.canExtendRunningSession
        return PopoverInteractivePill(
            title: label,
            font: .system(size: 10, weight: .semibold, design: .rounded).monospacedDigit(),
            tint: tint,
            style: .tintedAction,
            height: 18,
            cornerRadius: 6,
            horizontalPadding: 7,
            expandsHorizontally: false,
            disabled: disabled
        ) {
            Task { await sleepControl.extendRunningSession(by: seconds) }
        }
        .accessibilityLabel(Lf("延长%d分钟", seconds / 60))
    }

    private func applySchedule(
        _ schedule: WakeTimerSchedule,
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?
    ) {
        if let running = runningSession {
            let config = SleepControlSessionConfig(
                mode: running.mode,
                closedLidSleepExternalDisplay: running.closedLidSleepExternalDisplay,
                schedule: schedule
            )
            Task { await sleepControl.updateRunningSession(to: config, preserveDeadline: false) }
        } else {
            let config = prefs.makeQuickSessionConfig(schedule: schedule)
            Task { await sleepControl.start(config) }
        }
        collapseCustomTimerEditor()
    }

    private func durationGrid(
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?,
        isBusy: Bool,
        chipTint: Color
    ) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                durationChip(.indefinite, prefs: prefs, runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)
                durationChip(.halfHour, prefs: prefs, runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)
                durationChip(.oneHour, prefs: prefs, runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)
            }
            HStack(spacing: 5) {
                durationChip(.twoHours, prefs: prefs, runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)
                durationChip(.fourHours, prefs: prefs, runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)
                customDurationChip(runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)
            }
        }
    }

    private func durationChip(
        _ duration: WakeDuration,
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?,
        isBusy: Bool,
        chipTint: Color
    ) -> some View {
        let isActiveChip: Bool = if let running = runningSession {
            running.activePreset == duration
        } else {
            prefs.defaultDuration == duration
        }
        let highlightFilled = runningSession != nil && isActiveChip

        return PopoverInteractivePill(
            title: duration.label,
            font: isActiveChip ? BBType.captionMedium : BBType.caption,
            tint: chipTint,
            style: highlightFilled ? .activeFilled : (isActiveChip ? .selectedOutline : .neutral),
            height: 24,
            cornerRadius: 7,
            horizontalPadding: 4,
            expandsHorizontally: true,
            minimumScaleFactor: 0.84,
            disabled: isBusy
        ) {
            // 快捷定时直接作用于本次会话，不覆盖设置页的“默认常开”偏好。
            applySchedule(.from(duration), prefs: prefs, runningSession: runningSession)
        }
        .accessibilityAddTraits(isActiveChip ? .isSelected : [])
        .accessibilityLabel(runningSession == nil ? Lf("按%@开启", duration.label) : Lf("切换为%@", duration.label))
    }

    private func customDurationChip(
        runningSession: SleepControlController.Session?,
        isBusy: Bool,
        chipTint: Color
    ) -> some View {
        let activeCustomLabel = runningSession?.customChipLabel(nowDate: sleepControl.currentDate)
        let title = activeCustomLabel ?? L("自定义…")
        let isCustomActive = activeCustomLabel != nil
        let isHighlighted = isCustomActive || isCustomTimerExpanded

        let pillStyle: PopoverInteractivePill.Style = if isCustomActive {
            .activeFilled
        } else if isCustomTimerExpanded {
            .expandedSoft
        } else {
            .neutral
        }

        return PopoverInteractivePill(
            title: title,
            font: isHighlighted ? BBType.captionMedium.monospacedDigit() : BBType.caption,
            tint: chipTint,
            style: pillStyle,
            height: 24,
            cornerRadius: 7,
            horizontalPadding: 4,
            expandsHorizontally: true,
            minimumScaleFactor: 0.82,
            disabled: isBusy
        ) {
            let nextOpen = !isCustomTimerExpanded
            if nextOpen {
                syncCustomDraftFromSession()
            }
            if reduceMotion {
                setCustomTimerExpanded(nextOpen)
            } else {
                withAnimation(PopoverMotion.drawer) {
                    setCustomTimerExpanded(nextOpen)
                }
            }
        }
        .accessibilityAddTraits(isCustomActive ? .isSelected : [])
        .accessibilityLabel(isCustomActive ? Lf("自定义定时：%@", title) : L("展开自定义定时"))
    }

    private func customTimerSubWell(
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?,
        isBusy: Bool,
        chipTint: Color
    ) -> some View {
        let totalCustomSeconds = customHours * 3_600 + customMinutes * 60
        let canApplyDuration = totalCustomSeconds >= SleepControlPolicy.validTimerSecondsRange.lowerBound
            && totalCustomSeconds <= SleepControlPolicy.validTimerSecondsRange.upperBound

        return VStack(alignment: .leading, spacing: 8) {
            // 紧凑双段切换：按时长 | 到时间（与上方屏幕分段器共享单滑块弹簧动效）
            PopoverSegmentedControl(
                selection: Binding(
                    get: { customTab },
                    set: { tab in
                        if reduceMotion {
                            customTab = tab
                        } else {
                            withAnimation(PopoverMotion.drawer) {
                                customTab = tab
                            }
                        }
                    }
                ),
                options: CustomTimerTab.allCases.map { ProductSegment($0, $0.title) },
                selectedTint: Color.bbInk,
                height: 21,
                horizontalPadding: 6,
                expandsEqually: true,
                disabled: false
            )

            if customTab == .duration {
                VStack(alignment: .leading, spacing: 8) {
                    // 快捷补充时长胶囊：15 分钟 & 8 小时
                    HStack(spacing: 5) {
                        Text(L("快捷"))
                            .font(BBType.micro)
                            .foregroundStyle(.secondary)
                        quickCustomPresetPill(.fifteenMinutes, prefs: prefs, runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)
                        quickCustomPresetPill(.eightHours, prefs: prefs, runningSession: runningSession, isBusy: isBusy, chipTint: chipTint)
                        Spacer(minLength: 0)
                    }

                    // 小时（0–24）与分钟（0–55，步长 5）紧凑步进器 + 应用按钮
                    HStack(spacing: 5) {
                        compactStepper(
                            valueText: Lf("%d 时", customHours),
                            canDecrement: customHours > 0,
                            canIncrement: customHours < 24,
                            decrement: {
                                customHours = max(0, customHours - 1)
                                if customHours == 0 && customMinutes == 0 {
                                    customMinutes = 5
                                }
                            },
                            increment: {
                                customHours = min(24, customHours + 1)
                                if customHours == 24 {
                                    customMinutes = 0
                                }
                            },
                            decrementLabel: L("减少 1 小时"),
                            incrementLabel: L("增加 1 小时")
                        )

                        compactStepper(
                            valueText: Lf("%d 分", customMinutes),
                            canDecrement: customHours > 0 ? customMinutes > 0 : customMinutes > 5,
                            canIncrement: customHours < 24 && customMinutes < 55,
                            decrement: {
                                let floorMinute = customHours == 0 ? 5 : 0
                                customMinutes = max(floorMinute, customMinutes - 5)
                            },
                            increment: {
                                guard customHours < 24 else { return }
                                customMinutes = min(55, customMinutes + 5)
                            },
                            decrementLabel: L("减少 5 分钟"),
                            incrementLabel: L("增加 5 分钟")
                        )

                        Spacer(minLength: 2)

                        applyCustomButton(tint: chipTint, disabled: isBusy || !canApplyDuration) {
                            let clamped = SleepControlPolicy.clampedTimerSeconds(totalCustomSeconds)
                            applySchedule(
                                .duration(seconds: clamped, preset: nil),
                                prefs: prefs,
                                runningSession: runningSession
                            )
                        }
                    }
                }
                .transition(.opacity)
            } else {
                let now = sleepControl.currentDate
                let calendar = Calendar.current
                let picked = calendar.dateComponents([.hour, .minute], from: customTargetTime)
                let resolvedTarget = SleepControlPolicy.resolveNextClockTarget(
                    hour: picked.hour ?? 0,
                    minute: picked.minute ?? 0,
                    now: now,
                    calendar: calendar
                )
                let deltaSeconds = max(60, resolvedTarget.timeIntervalSince(now))
                let rawClock = SleepControlPolicy.formattedClockTime(
                    resolvedTarget,
                    relativeTo: now,
                    calendar: calendar,
                    compact: false
                )
                let dayClockPrefix = calendar.isDate(resolvedTarget, inSameDayAs: now)
                    ? Lf("今天 %@", rawClock)
                    : rawClock
                let approxDuration = SleepControlPolicy.formattedRemainingDuration(remainingSeconds: deltaSeconds)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(L("结束时间"))
                            .font(BBType.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        DatePicker(
                            "",
                            selection: $customTargetTime,
                            displayedComponents: .hourAndMinute
                        )
                        .labelsHidden()
                        .datePickerStyle(.stepperField)
                        .controlSize(.small)
                        .fixedSize()

                        applyCustomButton(tint: chipTint, disabled: isBusy) {
                            let commitNow = sleepControl.currentDate
                            let commitPicked = calendar.dateComponents([.hour, .minute], from: customTargetTime)
                            let targetDate = SleepControlPolicy.resolveNextClockTarget(
                                hour: commitPicked.hour ?? 0,
                                minute: commitPicked.minute ?? 0,
                                now: commitNow,
                                calendar: calendar
                            )
                            applySchedule(
                                .until(targetDate: targetDate),
                                prefs: prefs,
                                runningSession: runningSession
                            )
                        }
                    }

                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(chipTint)
                        Text(Lf("%@ · 约 %@", dayClockPrefix, approxDuration))
                            .font(BBType.micro.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                    }
                }
                .transition(.opacity)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(scheme == .dark ? 0.045 : 0.032))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    chipTint.opacity(scheme == .dark ? 0.24 : 0.16),
                    lineWidth: 0.6
                )
        }
    }

    private func quickCustomPresetPill(
        _ duration: WakeDuration,
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?,
        isBusy: Bool,
        chipTint: Color
    ) -> some View {
        let isActive = runningSession?.activePreset == duration
        return PopoverInteractivePill(
            title: duration.label,
            font: .system(size: 10.5, weight: isActive ? .semibold : .medium),
            tint: chipTint,
            style: isActive ? .activeFilled : .neutral,
            height: 20,
            cornerRadius: 6.5,
            horizontalPadding: 8,
            expandsHorizontally: false,
            disabled: isBusy
        ) {
            applySchedule(.from(duration), prefs: prefs, runningSession: runningSession)
        }
    }

    private func compactStepper(
        valueText: String,
        canDecrement: Bool,
        canIncrement: Bool,
        decrement: @escaping () -> Void,
        increment: @escaping () -> Void,
        decrementLabel: String,
        incrementLabel: String
    ) -> some View {
        HStack(spacing: 0) {
            PopoverIconControlButton(
                systemImage: "minus",
                enabled: canDecrement,
                accessibilityLabel: decrementLabel,
                action: decrement
            )

            Text(valueText)
                .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.bbInk)
                .contentTransition(.numericText())
                .frame(minWidth: 36)
                .lineLimit(1)

            PopoverIconControlButton(
                systemImage: "plus",
                enabled: canIncrement,
                accessibilityLabel: incrementLabel,
                action: increment
            )
        }
        .background(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.048))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.10 : 0.07), lineWidth: 0.6)
        }
    }

    private func applyCustomButton(
        tint: Color,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        PopoverInteractivePill(
            title: L("应用"),
            font: .system(size: 11, weight: .semibold),
            tint: tint,
            style: .tintedAction,
            height: 22,
            cornerRadius: 6.5,
            horizontalPadding: 10,
            expandsHorizontally: false,
            disabled: disabled,
            action: action
        )
    }

    private func noticeBanner(text: String, tint: Color, dismiss: (() -> Void)?) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: tint == .bbMint ? "checkmark.circle.fill" : "info.circle.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1.5)
            Text(text)
                .font(BBType.caption)
                .foregroundStyle(tint == .secondary ? Color.secondary : Color.bbInk)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let dismiss {
                PopoverIconControlButton(
                    systemImage: "xmark",
                    iconSize: 9,
                    frameSize: CGSize(width: 18, height: 18),
                    cornerRadius: 5,
                    enabled: true,
                    accessibilityLabel: L("关闭提示"),
                    action: dismiss
                )
            }
        }
        .productWell(tint: tint, padding: 8)
    }
}

// MARK: - 浮窗统一微交互原语（与主窗口 ProductMotion / ProductSegmentedControl 动效打通）

private struct PopoverSegmentBoundsKey<Value: Hashable>: PreferenceKey {
    static var defaultValue: [Value: Anchor<CGRect>] { [:] }
    static func reduce(
        value: inout [Value: Anchor<CGRect>],
        nextValue: () -> [Value: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// 浮窗紧凑分段控制器：单实例滑块随 `ProductMotion.pillGlide` 顺滑跟手滑移 + 悬停微光 + 按压反馈。
private struct PopoverSegmentedControl<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [ProductSegment<Value>]
    var selectedTint: Color
    var height: CGFloat
    var horizontalPadding: CGFloat
    var expandsEqually: Bool
    var disabled: Bool

    private final class LayoutGate {
        var settled = false
    }

    @State private var hoveredOption: Value?
    @State private var layoutGate = LayoutGate()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = selection == option.value
                let isHovered = hoveredOption == option.value && !isSelected && !disabled
                Button {
                    guard !disabled, selection != option.value else { return }
                    withAnimation(reduceMotion ? nil : ProductMotion.pillGlide) {
                        selection = option.value
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? selectedTint
                                : (isHovered ? Color.bbInk.opacity(0.84) : Color.secondary)
                        )
                        .padding(.horizontal, horizontalPadding)
                        .frame(
                            maxWidth: expandsEqually ? .infinity : nil,
                            minHeight: height,
                            maxHeight: height
                        )
                        .contentShape(Rectangle())
                        .animation(reduceMotion ? nil : ProductMotion.selection, value: isSelected)
                        .animation(reduceMotion ? nil : ProductMotion.selection, value: selectedTint)
                        .animation(reduceMotion ? nil : ProductMotion.hover, value: isHovered)
                }
                .buttonStyle(ProductPressStyle())
                .disabled(disabled)
                .anchorPreference(key: PopoverSegmentBoundsKey<Value>.self, value: .bounds) { [option.value: $0] }
                .onHover { hoveredOption = $0 ? option.value : (hoveredOption == option.value ? nil : hoveredOption) }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .backgroundPreferenceValue(PopoverSegmentBoundsKey<Value>.self) { anchors in
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    if let hovered = hoveredOption, hovered != selection, !disabled, let anchor = anchors[hovered] {
                        let rect = proxy[anchor]
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(scheme == .dark ? Color.white.opacity(0.065) : Color.white.opacity(0.55))
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                            .transition(.opacity)
                    }

                    if let anchor = anchors[selection] {
                        let rect = proxy[anchor]
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(scheme == .dark ? Color(red: 0.24, green: 0.25, blue: 0.28) : Color.white)
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055),
                                        lineWidth: 0.5
                                    )
                            }
                            .shadow(
                                color: Color.black.opacity(scheme == .dark ? 0.20 : 0.07),
                                radius: 1.5,
                                y: 0.5
                            )
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .animation(reduceMotion ? nil : ProductMotion.pillGlide, value: selection)
                .animation(reduceMotion ? nil : ProductMotion.hover, value: hoveredOption)
                .transaction { txn in
                    if !layoutGate.settled {
                        txn.animation = nil
                    }
                }
            }
        }
        .onAppear {
            guard !layoutGate.settled else { return }
            let gate = layoutGate
            DispatchQueue.main.async {
                gate.settled = true
            }
        }
        .padding(2)
        .background(
            scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
        )
    }
}

/// 浮窗统一芯片/胶囊按钮：悬停微提亮（浅色清透提亮而非发灰变暗）+ 选中态平滑过渡 + 清脆按压回弹。
private struct PopoverInteractivePill: View {
    enum Style: Equatable {
        case neutral
        case selectedOutline
        case expandedSoft
        case activeFilled
        case tintedAction
    }

    let title: String
    let font: Font
    let tint: Color
    let style: Style
    let height: CGFloat
    let cornerRadius: CGFloat
    let horizontalPadding: CGFloat
    let expandsHorizontally: Bool
    var minimumScaleFactor: CGFloat = 1.0
    let disabled: Bool
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hovered = isHovered && !disabled
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        Button(action: action) {
            Text(title)
                .font(font)
                .foregroundStyle(foregroundColor(hovered: hovered))
                .lineLimit(1)
                .minimumScaleFactor(minimumScaleFactor)
                .padding(.horizontal, horizontalPadding)
                .frame(
                    maxWidth: expandsHorizontally ? .infinity : nil,
                    minHeight: height,
                    maxHeight: height
                )
                .background(shape.fill(fillColor(hovered: hovered)))
                .overlay {
                    shape.strokeBorder(borderColor(hovered: hovered), lineWidth: 0.65)
                }
                .contentShape(shape)
                .animation(reduceMotion ? nil : ProductMotion.hover, value: hovered)
                .animation(reduceMotion ? nil : ProductMotion.selection, value: style)
                .animation(reduceMotion ? nil : ProductMotion.selection, value: tint)
        }
        .buttonStyle(ProductPressStyle())
        .disabled(disabled)
        .onHover { isHovered = $0 }
    }

    private func foregroundColor(hovered: Bool) -> Color {
        if disabled && style == .tintedAction {
            return Color.secondary.opacity(0.6)
        }
        switch style {
        case .neutral:
            return Color.bbInk.opacity(hovered ? 0.98 : 0.86)
        case .selectedOutline, .expandedSoft, .activeFilled, .tintedAction:
            return tint
        }
    }

    private func fillColor(hovered: Bool) -> Color {
        switch style {
        case .neutral:
            if hovered {
                return scheme == .dark ? Color.white.opacity(0.115) : Color.white.opacity(0.76)
            }
            return Color.primary.opacity(scheme == .dark ? 0.065 : 0.045)
        case .selectedOutline:
            if hovered {
                return tint.opacity(scheme == .dark ? 0.14 : 0.085)
            }
            return Color.primary.opacity(scheme == .dark ? 0.065 : 0.045)
        case .expandedSoft:
            return tint.opacity(hovered ? (scheme == .dark ? 0.19 : 0.12) : (scheme == .dark ? 0.13 : 0.08))
        case .activeFilled:
            return tint.opacity(hovered ? (scheme == .dark ? 0.30 : 0.19) : (scheme == .dark ? 0.24 : 0.14))
        case .tintedAction:
            return tint.opacity(hovered ? (scheme == .dark ? 0.28 : 0.19) : (scheme == .dark ? 0.20 : 0.12))
        }
    }

    private func borderColor(hovered: Bool) -> Color {
        switch style {
        case .neutral:
            if hovered {
                return scheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.11)
            }
            return Color.primary.opacity(scheme == .dark ? 0.08 : 0.06)
        case .selectedOutline, .expandedSoft, .activeFilled:
            return tint.opacity(hovered ? (scheme == .dark ? 0.62 : 0.48) : (scheme == .dark ? 0.50 : 0.36))
        case .tintedAction:
            return tint.opacity(hovered ? (scheme == .dark ? 0.52 : 0.38) : (scheme == .dark ? 0.40 : 0.28))
        }
    }
}

/// 步进器与轻提示关闭按钮的统一悬停/按压原语。
private struct PopoverIconControlButton: View {
    let systemImage: String
    var iconSize: CGFloat = 9
    var frameSize: CGSize = CGSize(width: 20, height: 22)
    var cornerRadius: CGFloat = 5.5
    let enabled: Bool
    let accessibilityLabel: String
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hovered = isHovered && enabled
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .bold))
                .foregroundStyle(
                    enabled
                        ? (hovered ? Color.bbInk : Color.bbInk.opacity(0.84))
                        : Color.secondary.opacity(0.35)
                )
                .frame(width: frameSize.width, height: frameSize.height)
                .background(
                    shape.fill(
                        hovered
                            ? (scheme == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.68))
                            : .clear
                    )
                )
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : ProductMotion.hover, value: hovered)
        }
        .buttonStyle(ProductPressStyle())
        .disabled(!enabled)
        .onHover { isHovered = $0 }
        .accessibilityLabel(accessibilityLabel)
    }
}

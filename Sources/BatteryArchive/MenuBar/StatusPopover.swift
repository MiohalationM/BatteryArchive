import SwiftUI

/// Popover 高度与抽屉展开共用的精确时序曲线：AppKit `NSAnimationContext` 与 SwiftUI `withAnimation`
/// 使用同一时长与三次贝塞尔控制点，确保 `NSPopover` 底边与抽屉内容严格同频伸缩。
enum PopoverMotion {
    static let drawerDuration: Double = 0.20
    static let timingPoints: (Float, Float, Float, Float) = (0.22, 1.0, 0.36, 1.0)
    static let drawer = Animation.timingCurve(0.22, 1.0, 0.36, 1.0, duration: drawerDuration)
}

/// 将 `StatusPopover` 自然内容高度回传给 AppDelegate，用于以 `NSAnimationContext` 平滑驱动 `NSPopover.contentSize`。
struct PopoverContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct StatusPopover: View {
    let sampler: PowerSampler
    let sleepControl: SleepControlController
    var requestOpenMainWindow: ((ProductDestination) -> Void)?
    @Environment(UsageReportModel.self) private var reports
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let presentation = sampler.statePresentation
        let known = sampler.currentSourceKnown
        let level: Double? = known ? sampler.currentLevel : nil
        let effectivePolicy = sampler.chargePolicySnapshot.expiring(
            at: Date(), ttl: ChargePolicyMonitor.cacheTTL
        )
        let target = effectivePolicy.targetPercent
        let chargingGoal = effectivePolicy.chargingEstimateTargetPercent
        let badge = headerBadge(presentation: presentation, level: level)

        VStack(alignment: .leading, spacing: 12) {
            // 1. 顶栏（直接排版于 Popover 原生半透明表面，无大卡片嵌套）
            HStack(spacing: 7) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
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
                            .font(BBType.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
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
                        Text("上限 \(target)%")
                            .font(BBType.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            hairlineDivider

            // 3. 原生菜单列表式遥测行（去卡片化，左标右值对齐易扫读，悬停可直达对应详情页）
            VStack(spacing: 3) {
                PopoverTelemetryRow(
                    icon: "waveform.path.ecg",
                    tint: .bbBlue,
                    label: "整机功耗",
                    value: known && sampler.currentPowerAvailable
                        ? String(format: "%.1f", sampler.currentWattage) : "—",
                    unit: known && sampler.currentPowerAvailable ? "W" : "",
                    action: requestOpenMainWindow.map { open in { open(.energy) } }
                )
                if known && sampler.currentExternalConnected {
                    PopoverTelemetryRow(
                        icon: "bolt.fill",
                        tint: .bbAmber,
                        label: "电源输入",
                        value: sampler.currentAdapterInputAvailable
                            ? String(format: "%.1f", sampler.currentAdapterInputPower) : "—",
                        unit: sampler.currentAdapterInputAvailable ? "W" : "",
                        action: requestOpenMainWindow.map { open in { open(.energy) } }
                    )
                } else {
                    PopoverTelemetryRow(
                        icon: "battery.75percent",
                        tint: .bbMint,
                        label: known ? "电池放出" : "电池功率",
                        value: known && sampler.currentBatteryPowerAvailable
                            ? String(format: "%.1f", sampler.currentBatteryPower) : "—",
                        unit: known && sampler.currentBatteryPowerAvailable ? "W" : "",
                        action: requestOpenMainWindow.map { open in { open(.energy) } }
                    )
                }
                PopoverTelemetryRow(
                    icon: "thermometer.medium",
                    tint: .bbAmber,
                    label: "电池温度",
                    value: sampler.currentTemperature.map { String(format: "%.1f", $0) } ?? "—",
                    unit: sampler.currentTemperature == nil ? "" : "°C",
                    action: requestOpenMainWindow.map { open in { open(.health) } }
                )
                PopoverTelemetryRow(
                    icon: "clock.fill",
                    tint: .bbMint,
                    label: "今日离电",
                    value: reports.displayTodayBatterySeconds.map { UsageTimeFormat.duration($0) } ?? "—",
                    unit: "",
                    action: requestOpenMainWindow.map { open in { open(.battery) } }
                )
            }

            SleepControlPopoverSection(sleepControl: sleepControl)

            hairlineDivider

            // 4. 轻量操作栏（NSPopover 自身已是原生玻璃浮层，内部不叠加 .glass，避免 Glass-on-Glass）
            HStack(spacing: 8) {
                Button {
                    requestOpenMainWindow?(.overview)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "macwindow")
                            .font(.system(size: 11, weight: .semibold))
                        Text("打开概览")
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
                        Text("功耗分析")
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
                .accessibilityLabel("打开设置")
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
    }

    private func headerBadge(
        presentation: PowerStatePresentation,
        level: Double?
    ) -> (text: String, icon: String?, tint: Color) {
        if presentation.mode == .battery, let level, BatteryLevelPresentation.percent(level) <= 20 {
            return ("低电量", "exclamationmark.triangle.fill", .red)
        }
        if let session = sleepControl.activeSession, session.isClosedLidActive {
            return (session.compactModeLabel, session.mode.symbolName, .bbAmber)
        }
        if presentation.mode == .charging {
            return ("充电中", nil, .bbAmber)
        }
        if presentation.mode == .unknown {
            return ("读取中", nil, .secondary)
        }
        if let session = sleepControl.activeSession {
            return (session.compactModeLabel, session.mode.symbolName, .bbBlue)
        }
        // 避免与下方主标题重复“电池供电 / 电源供电”，顶栏胶囊补充电池健康快览。
        let health = sampler.healthMetric
        if health.percent > 0 {
            return ("健康 \(Int(health.percent.rounded()))%", "battery.100percent", .bbMint)
        }
        return (compactStateLabel(presentation.mode), nil, presentation.tint)
    }

    @ViewBuilder
    private func popoverRuntimeText(mode: PowerStatePresentation.Mode, chargingGoal: Int?) -> some View {
        if mode == .battery {
            if let estimate = sampler.dischargeEstimate ?? sampler.systemReportedEstimate {
                let suffix = estimate.basis == .systemReported ? " · 系统估算" : ""
                Label(
                    "预计可用 \(UsageTimeFormat.duration(estimate.valueHours * 3_600))\(suffix)",
                    systemImage: "clock"
                )
                .font(BBType.caption)
                .foregroundStyle(Color.bbMint)
                .lineLimit(1)
            } else {
                Label("续航估算中", systemImage: "clock")
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
            }
        } else if mode == .charging {
            if let estimate = sampler.preferredChargeEstimate,
               let goal = estimate.goalPercent {
                let duration = UsageTimeFormat.duration(estimate.valueHours * 3_600)
                let targetText = Int(goal) >= 100 ? "充满" : "达 \(Int(goal))%"
                let suffix = estimate.basis == .systemReported ? " · 系统估算" : ""
                Label(
                    "预计 \(duration) 后\(targetText)\(suffix)",
                    systemImage: "bolt.badge.clock"
                )
                .font(BBType.caption)
                .foregroundStyle(Color.bbAmber)
                .lineLimit(1)
            } else {
                let pendingText: String = if let chargingGoal, chargingGoal < 100 {
                    "达 \(chargingGoal)% 时间估算中"
                } else {
                    "充满时间估算中"
                }
                Label(pendingText, systemImage: "bolt.badge.clock")
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else if mode == .external {
            Label("外接电源直供", systemImage: "powerplug.fill")
                .font(BBType.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func conciseDetail(presentation: PowerStatePresentation, target: Int?) -> String {
        switch presentation.mode {
        case .external:
            if sampler.currentChargingBehaviorObservation?.reason == .thermalProtection {
                return "温度保护暂停充电"
            }
            if let behavior = sampler.currentChargingBehaviorObservation, behavior.state == .otherConfirmedPause {
                return behavior.displayLabel
            }
            if let target, sampler.currentLevel.isFinite, sampler.currentLevel >= Double(target) {
                return target == 100 ? "电池已充满 · 未充电" : "已达上限 \(target)% · 未充电"
            }
            return "电池当前未充电"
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
        case .charging: "充电中"
        case .battery: "电池供电"
        case .external: "电源供电"
        case .unknown: "读取中"
        }
    }
}

/// 弹窗内可悬停直达详情页的遥测行：悬停微亮与轻推箭头。
private struct PopoverTelemetryRow: View {
    let icon: String
    let tint: Color
    let label: String
    let value: String
    let unit: String
    var action: (() -> Void)?
    var expanded: Bool? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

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
            Spacer(minLength: 8)
            HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                Text(value)
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.bbInk)
                if !unit.isEmpty {
                    Text(unit)
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if action != nil {
                Image(systemName: expanded == true ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.secondary.opacity(hovered ? 0.85 : 0.28))
                    .offset(x: hovered && !reduceMotion ? 1.5 : 0)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hovered ? Color.primary.opacity(scheme == .dark ? 0.09 : 0.055) : .clear)
        )
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : ProductMotion.hover, value: hovered)
    }
}


/// 休眠控制 Popover 区块（macOS Control Center 风格 · Option B 三选一互斥意图架构）：
/// - 常驻单一紧凑卡片骨架：点击左侧主区或右侧开关 1-Click 即刻开启默认零特权模式或停止任意活动模式，0px 高度跳变；
/// - 展开抽屉采用无位移直接呈现（消除 SwiftUI `.move(edge:)` 与 `NSPopover` 窗口高度缩放打架）；
/// - 抽屉内“所点即生效”：3 选 1 互斥模式（桌面机型隐藏合盖）、实时环境一句话提示、按需外接屏合盖息屏开关、快捷定时芯片与实时保护摘要；
/// - 零 `TimelineView` 1 秒刷新，仅响应 `sleepControl.displayClockTick` 分钟跳变。
struct SleepControlPopoverSection: View {
    let sleepControl: SleepControlController
    @State var expanded: Bool
    @State private var headerHovered = false
    @State private var chevronHovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(sleepControl: SleepControlController, expanded: Bool = false) {
        self.sleepControl = sleepControl
        self._expanded = State(initialValue: expanded)
    }

    var body: some View {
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

                if let running, running.isClosedLidActive, !expanded {
                    VStack(alignment: .leading, spacing: 3) {
                        if let displayStatus = sleepControl.displayStatus {
                            Text(displayStatus)
                                .font(BBType.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("合盖期间请留意散热；如需手动睡眠请先停止。")
                            .font(BBType.micro)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 7)
                }

                if let inline = sleepControl.inlineNotice {
                    noticeBanner(text: inline, tint: .orange, dismiss: { sleepControl.dismissInlineNotice() })
                        .padding(.top, 7)
                }

                if expanded {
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
                    dismiss: nil
                )
            }
        }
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
            if isUnconfirmed { return "休眠恢复未确认" }
            guard let running else { return "休眠控制" }
            return running.activeModeTitle
        }()

        let secondaryText: String = {
            if sleepControl.state == .starting || sleepControl.isClosedLidTransitionInFlight {
                return "正在配置合盖继续运行…"
            }
            if sleepControl.state == .stopping { return "正在恢复默认休眠…" }
            if isUnconfirmed { return "后台服务将自动重试" }
            guard let running else {
                return "\(prefs.defaultQuickMode.shortLabel) · \(prefs.defaultDuration.shortLabel)"
            }
            return running.remainingTimeLabel(at: tick)
        }()

        let toggleBinding = Binding<Bool>(
            get: { running != nil },
            set: { turnOn in
                handlePrimaryToggle(turnOn: turnOn, prefs: prefs)
            }
        )

        return HStack(alignment: .center, spacing: 8) {
            Button {
                guard !isBusy else { return }
                handlePrimaryToggle(turnOn: running == nil, prefs: prefs)
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    BrandSymbol(
                        systemImage: headerSymbol(running: running, isUnconfirmed: isUnconfirmed),
                        tint: iconTint,
                        size: 26
                    )
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(primaryTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.bbInk)
                            .lineLimit(1)
                        Text(secondaryText)
                            .font(BBType.caption.monospacedDigit())
                            .foregroundStyle(running != nil ? accent : Color.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 1)
                .padding(.trailing, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(headerHovered && !isBusy ? Color.primary.opacity(scheme == .dark ? 0.065 : 0.04) : .clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
            .onHover { headerHovered = $0 }
            .accessibilityLabel(running == nil ? "开启休眠控制" : "停止休眠控制")
            .accessibilityHint("单次点击即可按默认零特权模式快速启停")

            // 保持原生 NSSwitch 始终占位，忙态时仅覆盖居中 ProgressView，杜绝宽度差引起顶行横向跳动。
            ZStack {
                Toggle("", isOn: toggleBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .opacity(isBusy ? 0 : 1)
                    .allowsHitTesting(!isBusy)
                    .accessibilityLabel("休眠控制开关")
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Button {
                if reduceMotion {
                    expanded.toggle()
                } else {
                    withAnimation(PopoverMotion.drawer) {
                        expanded.toggle()
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(chevronHovered || expanded ? Color.bbInk : Color.secondary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(chevronHovered ? Color.primary.opacity(scheme == .dark ? 0.11 : 0.07) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .geometryGroup()
            .onHover { chevronHovered = $0 }
            .accessibilityLabel(expanded ? "收起休眠控制选项" : "展开模式与定时选项")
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

    private func selectMode(
        _ mode: SleepControlMode,
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?
    ) {
        if let quickMode = mode.quickWakeMode {
            prefs.defaultQuickMode = quickMode
        }
        if let running = runningSession {
            guard running.mode != mode else { return }
            let config = SleepControlSessionConfig(
                mode: mode,
                closedLidSleepExternalDisplay: prefs.closedLidSleepExternalDisplay,
                duration: running.presetDuration
            )
            Task { await sleepControl.updateRunningSession(to: config, preserveDeadline: true) }
        } else {
            let config = SleepControlSessionConfig(
                mode: mode,
                closedLidSleepExternalDisplay: prefs.closedLidSleepExternalDisplay,
                duration: prefs.defaultDuration
            )
            Task { await sleepControl.start(config) }
        }
    }

    private func modeSubtitle(_ mode: SleepControlMode, closedLidBusy: Bool) -> String {
        switch mode {
        case .preventIdle:
            return "开盖防休眠 · 屏幕可自动灭"
        case .keepDisplayOn:
            return "开盖防休眠 · 屏幕保持亮屏"
        case .keepAwakeClosedLid:
            if sleepControl.state == .stopping {
                return "正在恢复默认休眠…"
            }
            return closedLidBusy ? "正在授权并配置后台辅助服务…" : "插电或离电合盖均不休眠"
        }
    }

    private func controlDrawer(
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?,
        isBusy: Bool
    ) -> some View {
        let availableModes = SleepControlMode.availableModes(for: sleepControl.capability)
        let closedLidBusy = sleepControl.isClosedLidTransitionInFlight
            || sleepControl.isHelperBusy
            || sleepControl.state == .starting
            || sleepControl.state == .stopping
        let hintMode = runningSession?.mode ?? prefs.defaultQuickMode.sleepControlMode
        let scenarioHint = sleepControl.scenarioHint(
            for: hintMode,
            isRunning: runningSession != nil
        )
        // 页脚固定按当前机型能力展示统一保护策略，避免开关零特权模式时「或过热」来回闪动。
        let protectionSummary = sleepControl.protectionSummary(for: nil)
        let isClosedLidRunning = runningSession?.isClosedLidActive == true

        return VStack(alignment: .leading, spacing: 8) {
            // 1. 三选一互斥意图模式（桌面机型隐藏合盖继续运行）
            VStack(spacing: 4) {
                ForEach(availableModes) { mode in
                    let isModeActive = runningSession?.mode == mode
                    let isDefaultQuickWhenOff = runningSession == nil
                        && mode == prefs.defaultQuickMode.sleepControlMode
                    let isLoadingRow = mode.requiresClosedLidHelper && closedLidBusy

                    SleepModeOptionRow(
                        title: mode.title,
                        subtitle: modeSubtitle(mode, closedLidBusy: closedLidBusy),
                        symbolName: mode.symbolName,
                        tint: mode.requiresClosedLidHelper ? .bbAmber : .bbBlue,
                        isActive: isModeActive,
                        isDefaultBadgeVisible: isDefaultQuickWhenOff,
                        isLoading: isLoadingRow,
                        isDisabled: isBusy || isLoadingRow
                    ) {
                        selectMode(mode, prefs: prefs, runningSession: runningSession)
                    }
                }
            }

            // 2. 实时环境一句话提示（固定预留 2 行空间，消除开关或切模式时 1↔2 行换行跳高）
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isClosedLidRunning ? Color.bbAmber : .secondary)
                        .padding(.top, 1.5)
                    Text(scenarioHint)
                        .font(BBType.micro)
                        .foregroundStyle(.secondary)
                        .lineLimit(2, reservesSpace: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 2)

                // 仅在支持合盖且检测到外接显示器时常驻展示该开关（切模式/开关机 0px 跳动；无外接屏完全隐藏）。
                if sleepControl.capability.supportsClosedLid && sleepControl.hasExternalDisplay {
                    let sleepExternalBinding = Binding<Bool>(
                        get: {
                            if let running = runningSession, running.isClosedLidActive {
                                return running.closedLidSleepExternalDisplay
                            }
                            return prefs.closedLidSleepExternalDisplay
                        },
                        set: { newValue in
                            prefs.closedLidSleepExternalDisplay = newValue
                            if let running = runningSession, running.isClosedLidActive {
                                let config = SleepControlSessionConfig(
                                    mode: .keepAwakeClosedLid,
                                    closedLidSleepExternalDisplay: newValue,
                                    duration: running.presetDuration
                                )
                                Task { await sleepControl.updateRunningSession(to: config, preserveDeadline: true) }
                            }
                        }
                    )
                    HStack(alignment: .center, spacing: 8) {
                        Text("合盖时息屏外接屏")
                            .font(BBType.captionMedium)
                            .foregroundStyle(isClosedLidRunning ? Color.bbInk : Color.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Toggle("", isOn: sleepExternalBinding)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(isBusy)
                            .accessibilityLabel("合盖时息屏外接屏")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                isClosedLidRunning
                                    ? Color.bbAmber.opacity(scheme == .dark ? 0.11 : 0.065)
                                    : Color.primary.opacity(scheme == .dark ? 0.04 : 0.03)
                            )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                isClosedLidRunning
                                    ? Color.bbAmber.opacity(scheme == .dark ? 0.28 : 0.18)
                                    : Color.primary.opacity(scheme == .dark ? 0.075 : 0.055),
                                lineWidth: 0.6
                            )
                    }
                }
            }

            Divider().opacity(0.32)

            // 3. 快捷定时芯片（不覆盖设置页的默认时长）
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("定时")
                        .font(BBType.micro)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(
                        runningSession == nil
                            ? "点击直接开启"
                            : (runningSession?.isTimed == true ? "点击切换定时或常开" : "当前常开，可快捷定时")
                    )
                    .font(BBType.micro)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                durationGrid(prefs: prefs, runningSession: runningSession, isBusy: isBusy)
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

    private func durationGrid(
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?,
        isBusy: Bool
    ) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                durationChip(.indefinite, prefs: prefs, runningSession: runningSession, isBusy: isBusy)
                durationChip(.halfHour, prefs: prefs, runningSession: runningSession, isBusy: isBusy)
                durationChip(.oneHour, prefs: prefs, runningSession: runningSession, isBusy: isBusy)
            }
            HStack(spacing: 5) {
                durationChip(.twoHours, prefs: prefs, runningSession: runningSession, isBusy: isBusy)
                durationChip(.fourHours, prefs: prefs, runningSession: runningSession, isBusy: isBusy)
            }
        }
    }

    private func durationChip(
        _ duration: WakeDuration,
        prefs: SleepControlPreferences,
        runningSession: SleepControlController.Session?,
        isBusy: Bool
    ) -> some View {
        let isActiveChip: Bool = if let running = runningSession {
            running.presetDuration == duration
        } else {
            prefs.defaultDuration == duration
        }
        let chipTint: Color = (runningSession?.isClosedLidActive == true) ? .bbAmber : .bbBlue
        let highlightFilled = runningSession != nil && isActiveChip

        return Button {
            // 快捷定时直接作用于本次会话，不覆盖设置页的“默认常开”偏好。
            if let running = runningSession {
                let config = SleepControlSessionConfig(
                    mode: running.mode,
                    closedLidSleepExternalDisplay: running.closedLidSleepExternalDisplay,
                    duration: duration
                )
                Task { await sleepControl.updateRunningSession(to: config, preserveDeadline: false) }
            } else {
                let config = prefs.makeQuickSessionConfig(duration: duration)
                Task { await sleepControl.start(config) }
            }
        } label: {
            Text(duration.label)
                .font(isActiveChip ? BBType.captionMedium : BBType.caption)
                .foregroundStyle(isActiveChip ? chipTint : Color.bbInk.opacity(0.86))
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            highlightFilled
                                ? chipTint.opacity(scheme == .dark ? 0.24 : 0.14)
                                : Color.primary.opacity(scheme == .dark ? 0.065 : 0.045)
                        )
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            isActiveChip
                                ? chipTint.opacity(scheme == .dark ? 0.50 : 0.36)
                                : Color.primary.opacity(scheme == .dark ? 0.08 : 0.06),
                            lineWidth: 0.65
                        )
                }
        }
        .buttonStyle(ProductPressStyle())
        .disabled(isBusy)
        .accessibilityAddTraits(isActiveChip ? .isSelected : [])
        .accessibilityLabel(runningSession == nil ? "按\(duration.label)开启" : "切换为\(duration.label)")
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
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
        }
        .productWell(tint: tint, padding: 8)
    }
}

/// 抽屉内单条互斥意图模式选择行（原生 Control Center 列表质感，清晰区分运行中 / 悬停 / 默认快启 / 授权加载态）。
private struct SleepModeOptionRow: View {
    let title: String
    let subtitle: String
    let symbolName: String
    let tint: Color
    let isActive: Bool
    let isDefaultBadgeVisible: Bool
    let isLoading: Bool
    let isDisabled: Bool
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let fill: Color = if isActive {
            tint.opacity(scheme == .dark ? 0.18 : 0.10)
        } else if isLoading {
            tint.opacity(scheme == .dark ? 0.12 : 0.07)
        } else if hovered && !isDisabled {
            Color.primary.opacity(scheme == .dark ? 0.08 : 0.05)
        } else {
            Color.primary.opacity(scheme == .dark ? 0.03 : 0.024)
        }

        let border: Color = if isActive {
            tint.opacity(scheme == .dark ? 0.44 : 0.30)
        } else if isLoading {
            tint.opacity(scheme == .dark ? 0.30 : 0.20)
        } else if hovered && !isDisabled {
            Color.primary.opacity(scheme == .dark ? 0.14 : 0.095)
        } else {
            Color.primary.opacity(scheme == .dark ? 0.065 : 0.048)
        }

        Button {
            guard !isDisabled, !isLoading else { return }
            action()
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: symbolName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isActive || isLoading || hovered ? tint : tint.opacity(0.84))
                    .frame(width: 22, height: 22)
                    .background(
                        tint.opacity(
                            isActive
                                ? (scheme == .dark ? 0.26 : 0.16)
                                : (scheme == .dark ? 0.14 : 0.095)
                        ),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(Color.bbInk)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(BBType.micro)
                        .foregroundStyle(isActive ? Color.bbInk.opacity(0.68) : Color.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // 固定右侧标识槽宽高，避免「默认」胶囊 / 勾选图标 / 加载转圈切换时推动文案或微变行高。
                ZStack(alignment: .trailing) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 16, height: 16)
                    } else if isActive {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(tint)
                    } else if isDefaultBadgeVisible {
                        Text("默认")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(
                                Color.primary.opacity(scheme == .dark ? 0.085 : 0.055),
                                in: Capsule()
                            )
                    }
                }
                .frame(width: 34, height: 18, alignment: .trailing)
            }
            .frame(minHeight: 30)
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .background(fill, in: shape)
            .overlay {
                shape.strokeBorder(border, lineWidth: isActive ? 0.75 : 0.6)
            }
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : ProductMotion.hover, value: hovered)
        }
        .buttonStyle(ProductPressStyle())
        .disabled(isDisabled && !isLoading)
        .onHover { hovered = $0 && !isDisabled && !isLoading }
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }
}

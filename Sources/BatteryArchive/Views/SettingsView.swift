import SwiftUI

struct SettingsView: View {
    @Environment(PowerSampler.self) private var sampler
    @Environment(SleepControlController.self) private var sleepControl
    @Environment(LoginItemState.self) private var loginItem
    @Environment(ProductNavigation.self) private var navigation
    @Environment(MenuBarAppearancePreferences.self) private var menuBarAppearance
    @Environment(\.isSectionActive) private var isSectionActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var needsCountReload = false
    @State private var localSnapshotCount = 0
    @State private var healthRecordCount = 0
    @State private var highlightAdvancedSampling = false
    @State private var hoveredMenuBarStyle: MenuBarDisplayStyle?

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        VStack(spacing: 0) {
            ProductPageHeader(
                title: L("设置"),
                subtitle: L("应用行为、休眠控制、采样与本机数据"),
                systemImage: "gearshape.fill",
                tint: .bbBlue
            )
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
                        generalAndNotificationsCard
                        sleepControlCard
                        AdvancedSamplingCard(sampler: sampler, showRemovalControl: true)
                            .overlay {
                                RoundedRectangle(cornerRadius: BBDesign.cornerRadius, style: .continuous)
                                    .strokeBorder(
                                        Color.bbBlue.opacity(highlightAdvancedSampling ? 0.55 : 0),
                                        lineWidth: 1.5
                                    )
                                    .allowsHitTesting(false)
                            }
                            .id(SettingsFocusTarget.advancedSampling)
                        localDataSection
                    }
                    .padding(.horizontal, BBDesign.pagePadding)
                    .padding(.bottom, 28)
                    .frame(maxWidth: BBDesign.formMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .productScrollEdges()
                .onAppear {
                    consumePendingFocus(using: proxy)
                }
                .onChange(of: navigation.settingsFocusNonce) { _, _ in
                    consumePendingFocus(using: proxy)
                }
            }
        }
        .task {
            await reloadLocalCountsAsync()
            loginItem.refreshAsync()
        }
        .onChange(of: isSectionActive) { _, active in
            guard active else { return }
            loginItem.refreshAsync()
            if needsCountReload {
                Task { await reloadLocalCountsAsync() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .batterySnapshotsDidChange)) { _ in
            if isSectionActive {
                Task { await reloadLocalCountsAsync() }
            } else {
                needsCountReload = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .batteryHealthHistoryDidChange)) { _ in
            if isSectionActive {
                Task { await reloadLocalCountsAsync() }
            } else {
                needsCountReload = true
            }
        }
    }

    private func consumePendingFocus(using proxy: ScrollViewProxy) {
        guard navigation.settingsFocusTarget == .advancedSampling else { return }
        navigation.settingsFocusTarget = nil
        Task { @MainActor in
            await Task.yield()
            if reduceMotion {
                proxy.scrollTo(SettingsFocusTarget.advancedSampling, anchor: .center)
            } else {
                withAnimation(ProductMotion.page) {
                    proxy.scrollTo(SettingsFocusTarget.advancedSampling, anchor: .center)
                }
                withAnimation(ProductMotion.selection) {
                    highlightAdvancedSampling = true
                }
                try? await Task.sleep(for: .milliseconds(1200))
                withAnimation(ProductMotion.reveal) {
                    highlightAdvancedSampling = false
                }
            }
        }
    }

    // MARK: - 1. 常规与提醒（启动项 + 通知）

    private var generalAndNotificationsCard: some View {
        let notifier = NotificationManager.shared
        return VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L("常规与提醒"), systemImage: "bell.badge.fill", tint: .bbBlue)

            VStack(spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("开机时自动启动"))
                            .font(BBType.bodyMedium)
                            .foregroundStyle(Color.bbInk)
                        Text(loginItem.statusSubtitle)
                            .font(BBType.caption)
                            .foregroundStyle(loginItem.needsApproval ? .orange : .secondary)
                    }
                    Spacer()
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { loginItem.isOn },
                            set: { newValue in _ = loginItem.setEnabled(newValue) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }

                if loginItem.needsApproval {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                        Text(L("已在登录项中提出请求，需要在系统设置的登录项里允许后才会生效"))
                            .font(BBType.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(L("打开系统设置")) { loginItem.openApprovalSettings() }
                            .adaptiveGlassButton(tint: .orange)
                            .controlSize(.small)
                    }
                    .foregroundStyle(.orange)
                    .productWell(tint: .orange, padding: 10)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
                }

                if let message = loginItem.lastErrorMessage {
                    Text(message)
                        .font(BBType.caption)
                        .foregroundStyle(.red)
                        .transition(reduceMotion ? .identity : .opacity)
                }

                Divider().opacity(0.45)

                languagePickerRow

                Divider().opacity(0.45)

                menuBarStylePickerSection

                Divider().opacity(0.45)

                notificationToggle(
                    title: L("低电量提醒"),
                    detail: L("电量 ≤ 20% 且未接电时提醒"),
                    isOn: Binding(
                        get: { notifier.lowBatteryEnabled },
                        set: { newValue in
                            Task { @MainActor in await notifier.setLowBatteryEnabled(newValue) }
                        }
                    )
                )

                notificationToggle(
                    title: L("充电目标提醒"),
                    detail: L("充满或达到系统设定上限并停止充电时提醒"),
                    isOn: Binding(
                        get: { notifier.fullChargeEnabled },
                        set: { newValue in
                            Task { @MainActor in await notifier.setFullChargeEnabled(newValue) }
                        }
                    )
                )

                notificationToggle(
                    title: L("休眠定时到期提醒"),
                    detail: L("休眠控制定时结束并自动恢复默认休眠时提醒"),
                    isOn: Binding(
                        get: { notifier.sleepTimerExpiredEnabled },
                        set: { newValue in
                            Task { @MainActor in await notifier.setSleepTimerExpiredEnabled(newValue) }
                        }
                    )
                )

                authorizationRow

                if let message = notifier.lastErrorMessage {
                    Text(message)
                        .font(BBType.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .productCard(accent: .bbBlue)
        .animation(reduceMotion ? nil : ProductMotion.reveal, value: loginItem.needsApproval)
        .animation(reduceMotion ? nil : ProductMotion.reveal, value: loginItem.lastErrorMessage)
        .animation(reduceMotion ? nil : ProductMotion.reveal, value: notifier.lastErrorMessage)
        .onAppear {
            Task { @MainActor in await notifier.refreshAuthorization() }
        }
    }

    private var languagePickerRow: some View {
        let languagePrefs = AppLanguagePreferences.shared
        let selection = Binding<AppLanguage>(
            get: { languagePrefs.selection },
            set: { languagePrefs.selection = $0 }
        )
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("界面语言"))
                    .font(BBType.bodyMedium)
                    .foregroundStyle(Color.bbInk)
                Text(L("默认跟随 macOS 系统语言，切换后立即生效"))
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            ProductMenuPicker(
                title: L("界面语言"),
                selection: selection,
                options: AppLanguage.allCases.map { .init($0, $0.displayName) }
            )
            .frame(width: 148)
        }
    }

    private var menuBarStylePickerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("状态栏显示"))
                    .font(BBType.bodyMedium)
                    .foregroundStyle(Color.bbInk)
                Text(menuBarAppearance.style.subtitle)
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                ForEach(MenuBarDisplayStyle.allCases) { style in
                    menuBarStyleOptionTile(style)
                }
            }

            Text(L("按住 ⌘ 拖动状态栏图标，可放到系统电池图标旁边；保持唤醒显示单色微标，合盖不休眠显示橙色圆点。"))
                .font(BBType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func menuBarStyleOptionTile(_ style: MenuBarDisplayStyle) -> some View {
        let isSelected = menuBarAppearance.style == style
        let isHovered = hoveredMenuBarStyle == style && !isSelected
        let previewState = MenuBarRenderState(
            style: style,
            sourceKnown: true,
            levelPercent: 90,
            powerAvailable: true,
            wattage: 5.2,
            powerSign: style == .percentageOnly ? .unsigned : .discharging,
            indicator: .none
        )
        let previewImage = MenuBarIconRenderer.renderImage(for: previewState)

        return Button {
            withAnimation(reduceMotion ? nil : ProductMotion.selection) {
                menuBarAppearance.style = style
            }
        } label: {
            VStack(spacing: 8) {
                HStack(spacing: 0) {
                    Image(nsImage: previewImage)
                        .renderingMode(.template)
                        .foregroundStyle(Color.bbInk)
                        .frame(width: previewImage.size.width, height: previewImage.size.height)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            scheme == .dark
                                ? Color.white.opacity(isSelected ? 0.11 : 0.06)
                                : Color.black.opacity(isSelected ? 0.06 : 0.04)
                        )
                )

                Text(style.title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.bbBlue : Color.bbInk)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: BBDesign.cornerRadiusSmall, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.bbBlue.opacity(scheme == .dark ? 0.16 : 0.09)
                            : (isHovered
                                ? (scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.75))
                                : (scheme == .dark ? Color.white.opacity(0.025) : Color.black.opacity(0.018)))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: BBDesign.cornerRadiusSmall, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? Color.bbBlue.opacity(scheme == .dark ? 0.55 : 0.45)
                            : Color.primary.opacity(isHovered ? 0.14 : 0.07),
                        lineWidth: isSelected ? 1.25 : 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: BBDesign.cornerRadiusSmall, style: .continuous))
            .animation(reduceMotion ? nil : ProductMotion.hover, value: isHovered)
            .animation(reduceMotion ? nil : ProductMotion.selection, value: isSelected)
        }
        .buttonStyle(ProductPressStyle())
        .onHover { hovering in
            if hovering {
                hoveredMenuBarStyle = style
            } else if hoveredMenuBarStyle == style {
                hoveredMenuBarStyle = nil
            }
        }
        .accessibilityLabel(Lf("%@，%@", style.title, style.subtitle))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func notificationToggle(title: String, detail: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(BBType.bodyMedium).foregroundStyle(Color.bbInk)
                Text(detail)
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private var authorizationRow: some View {
        let notifier = NotificationManager.shared
        let denied = notifier.authorizationState == .denied
        return HStack(spacing: 10) {
            BrandSymbol(
                systemImage: denied ? "bell.slash.fill" : "bell.fill",
                tint: denied ? .red : .bbAmber,
                size: 26
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(L("系统通知授权"))
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                Text(authorizationText(notifier.authorizationState))
                    .font(BBType.captionMedium)
                    .foregroundStyle(denied ? .red : Color.bbInk)
            }
            Spacer()
            if denied {
                Button(L("打开系统设置")) { openSystemNotificationSettings() }
                    .adaptiveGlassButton(tint: .red)
                    .controlSize(.small)
            }
        }
        .productWell(tint: denied ? .red : .bbAmber, padding: 10)
    }

    private func authorizationText(_ state: NotificationAuthorization) -> String {
        switch state {
        case .authorized: L("已允许")
        case .provisional: L("已允许（临时）")
        case .ephemeral: L("已允许（一次性）")
        case .denied: L("已拒绝 — 需在系统设置中允许后才能收到提醒")
        case .notDetermined: L("未授权 — 开启提醒时将请求系统通知权限")
        }
    }

    private func openSystemNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 2. 休眠控制

    private var sleepControlCard: some View {
        SleepControlSettingsCard(sleepControl: sleepControl)
    }

    // MARK: - 3. 本机数据

    private var localDataSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L("本机数据"), systemImage: "internaldrive.fill", tint: .bbTeal)

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                spacing: 10
            ) {
                localDataTiles
            }

            Text(L("电池健康与每日汇总永久保留，详细使用曲线保留 30 天，近期功耗与温度曲线保留 24 小时。全部数据仅保存在本机。"))
                .font(BBType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ProductDisclosure(L("采样与存储诊断")) {
                VStack(spacing: 8) {
                    cadenceRow(L("窗口可见刷新"), value: Lf("每 %d 秒", Int(SamplingCadence.foregroundInterval)), tint: .secondary)
                    cadenceRow(L("后台刷新"), value: Lf("每 %d 秒", Int(SamplingCadence.backgroundInterval)), tint: .secondary)
                    cadenceRow(L("历史记录写入"), value: Lf("每 %d 秒", Int(SamplingCadence.historyInterval)), tint: .secondary)
                    cadenceRow(
                        L("CPU / GPU / 内存分项"),
                        value: sampler.helperEnabled
                            ? Lf("功耗页按需每 %d 秒", Int(SamplingCadence.componentPowerInterval))
                            : L("已关闭"),
                        tint: sampler.helperEnabled ? .bbAmber : .secondary
                    )
                    cadenceRow(L("电源插拔 / 低电量模式 / 热压力"), value: L("系统事件立即读取"), tint: .secondary)
                    cadenceRow(L("近期功耗采样点"), value: Lf("%d 条", localSnapshotCount), tint: .bbBlue)
                    PollingHeartbeat(sampler: sampler)
                }
                .padding(.top, 8)
                .padding(.horizontal, 6)
            }
        }
        .productCard(accent: .bbTeal)
    }

    @ViewBuilder
    private var localDataTiles: some View {
        StatTile(icon: "heart.fill", tint: .bbMint, value: "\(healthRecordCount)", unit: L("天"), label: L("健康记录"))
        StatTile(icon: "calendar", tint: .bbTeal, value: "30", unit: L("天"), label: L("使用明细"))
        StatTile(icon: "clock.arrow.circlepath", tint: .bbAmber, value: "24", unit: L("小时"), label: L("功耗趋势"))
    }

    private func cadenceRow(_ label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(label).font(BBType.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.bbInk)
        }
    }

    @MainActor
    private func reloadLocalCountsAsync() async {
        needsCountReload = false
        localSnapshotCount = DataStore.shared.snapshotCount()
        healthRecordCount = DataStore.shared.healthRecordCount()
    }
}

/// 只让这一行跟随每次成功轮询失效，避免设置页其余表单每秒重建。
private struct PollingHeartbeat: View {
    let sampler: PowerSampler

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        HStack(spacing: 8) {
            Circle().fill(Color.bbBlue).frame(width: 6, height: 6)
            Text(L("上次成功读取")).font(BBType.caption).foregroundStyle(.secondary)
            Spacer()
            Text(sampler.lastUpdateTime, format: .dateTime.hour().minute().second())
                .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.bbInk)
        }
    }
}

/// 设置页「休眠控制」独立卡片：独立承载 `@Observable` `SleepControlController` 失效边界，
/// 统一采用 `ProductSegmentedControl`、`ProductMenuPicker` 与系统开关。
struct SleepControlSettingsCard: View {
    let sleepControl: SleepControlController
    @Environment(\.isSectionActive) private var isSectionActive
    @State private var systemACSleepStatus: SystemACSleepPreventionStatus =
        SystemPowerSettingsReader.readFromPlist() ?? .unknown

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        let prefs = sleepControl.preferences
        let tick = sleepControl.displayClockTick
        let supportsClosedLid = sleepControl.capability.supportsClosedLid
        let isACOnly = prefs.powerScope == .acOnly

        let defaultModeBinding = Binding<QuickWakeMode>(
            get: { prefs.defaultQuickMode },
            set: { newValue in
                prefs.keepDisplayOn = (newValue == .keepDisplayOn)
                Task { await sleepControl.syncPreferencesToRunningSession() }
            }
        )
        let defaultDurationBinding = Binding<WakeDuration>(
            get: { prefs.defaultDuration },
            set: { prefs.defaultDuration = $0 }
        )
        let powerScopeBinding = Binding<SleepControlPowerScope>(
            get: { prefs.powerScope },
            set: { newValue in
                prefs.powerScope = newValue
                Task { await sleepControl.syncPreferencesToRunningSession() }
            }
        )
        let lowBatteryBinding = Binding<Int>(
            get: { prefs.lowBatteryThreshold },
            set: { newValue in
                prefs.lowBatteryThreshold = newValue
                Task { await sleepControl.syncPreferencesToRunningSession() }
            }
        )

        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L("休眠控制"), systemImage: "moon.zzz.fill", tint: .bbBlue)

            statusWell(tick: tick, prefs: prefs)

            if let notice = sleepControl.recoveryNotice {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.bbMint)
                    Text(notice)
                        .font(BBType.caption)
                        .foregroundStyle(Color.bbInk)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("知道了")) { sleepControl.dismissRecoveryNotice() }
                        .adaptiveGlassButton(tint: .bbMint)
                        .controlSize(.small)
                }
                .productWell(tint: .bbMint, padding: 10)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("默认屏幕"))
                            .font(BBType.bodyMedium)
                            .foregroundStyle(Color.bbInk)
                        Text(L("保持唤醒时的默认屏幕策略；接外接屏时同步决定合盖后息屏或常亮"))
                            .font(BBType.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    ProductSegmentedControl(
                        title: L("默认屏幕"),
                        selection: defaultModeBinding,
                        options: QuickWakeMode.allCases.map { .init($0, $0.screenLabel) },
                        tint: .bbBlue
                    )
                    .frame(width: 176)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("默认时长"))
                            .font(BBType.bodyMedium)
                            .foregroundStyle(Color.bbInk)
                        Text(L("一键开启保持唤醒时的默认定时时长"))
                            .font(BBType.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    ProductMenuPicker(
                        title: L("默认时长"),
                        selection: defaultDurationBinding,
                        options: WakeDuration.allCases.map {
                            .init($0, $0.label)
                        }
                    )
                    .frame(width: 120)
                }

                Divider().opacity(0.45)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("供电范围"))
                            .font(BBType.bodyMedium)
                            .foregroundStyle(Color.bbInk)
                        Text(prefs.powerScope.detail)
                            .font(BBType.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    ProductSegmentedControl(
                        title: L("供电范围"),
                        selection: powerScopeBinding,
                        options: SleepControlPowerScope.allCases.map { .init($0, $0.title) },
                        tint: .bbBlue
                    )
                    .frame(width: 196)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("离电低电量自动停止"))
                            .font(BBType.bodyMedium)
                            .foregroundStyle(Color.bbInk)
                        Text(
                            isACOnly
                                ? L("仅外接电源模式下拔电即停，不会触发离电低电量阈值")
                                : L("离电降至该电量时立即恢复系统默认休眠")
                        )
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    ProductMenuPicker(
                        title: L("离电低电量自动停止"),
                        selection: lowBatteryBinding,
                        options: SleepControlPreferences.lowBatteryOptions.map { .init($0, "\($0)%") }
                    )
                    .frame(width: 120)
                    .disabled(isACOnly)
                }
                .opacity(isACOnly ? 0.55 : 1)

                Divider().opacity(0.45)

                systemACSleepRow

                if supportsClosedLid {
                    Text(L("开启「合盖不休眠」期间系统睡眠会被暂禁，手动睡眠前请先关闭。触发低电量、持续过热、应用退出或系统重启均会自动恢复默认休眠。"))
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .productWell(tint: .bbAmber, padding: 10)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Text(sleepControl.capability.unsupportedClosedLidReason ?? L("当前机型不支持合盖不休眠。"))
                            .font(BBType.caption)
                            .foregroundStyle(.secondary)
                    }
                    .productWell(tint: .secondary, padding: 10)
                }
            }
        }
        .productCard(accent: sleepControl.isClosedLidActive ? .bbAmber : .bbBlue)
        .task {
            await refreshSystemACSleepStatusAsync()
        }
        .onChange(of: isSectionActive) { _, active in
            guard active else { return }
            Task { await refreshSystemACSleepStatusAsync() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard isSectionActive else { return }
            Task { await refreshSystemACSleepStatusAsync() }
        }
    }

    private func refreshSystemACSleepStatusAsync() async {
        let next = await Task.detached(priority: .utility) {
            SystemPowerSettingsReader.readACSleepPreventionStatus()
        }.value
        if next != systemACSleepStatus {
            systemACSleepStatus = next
        }
    }

    private var systemACSleepRow: some View {
        let hasBattery = sleepControl.capability.hasInternalBattery
        let status = systemACSleepStatus
        let title = hasBattery ? L("系统插电不休眠") : L("系统防自动休眠")
        let badgeText: String = switch status {
        case .enabled: L("已开启")
        case .disabled: L("未开启")
        case .unknown: L("未知")
        }
        let badgeTint: Color = switch status {
        case .enabled: .bbMint
        case .disabled, .unknown: .secondary
        }
        let subtitle: String = switch status {
        case .enabled:
            hasBattery
                ? L("macOS 已开启「插电且显示器关闭时防自动睡眠」（仅开盖生效）；合盖或屏幕常亮请用上方休眠控制。")
                : L("macOS 已开启「显示器关闭时防自动睡眠」；如需屏幕常亮请用上方休眠控制。")
        case .disabled:
            hasBattery
                ? L("macOS 当前未开启插电防睡眠，息屏后会自动休眠；可在系统电池选项中开启。")
                : L("macOS 当前未开启防自动睡眠，息屏后会自动休眠；可在系统节能选项中开启。")
        case .unknown:
            hasBattery
                ? L("由 macOS 系统电池选项管理，仅影响插电开盖息屏后的自动休眠。")
                : L("由 macOS 系统节能选项管理，仅影响息屏后的自动休眠。")
        }

        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(BBType.bodyMedium)
                        .foregroundStyle(Color.bbInk)
                    StatusPillBadge(
                        text: badgeText,
                        tint: badgeTint,
                        showDot: status == .enabled
                    )
                }
                Text(subtitle)
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button(L("系统设置…")) {
                SystemPowerSettingsReader.openPowerSettings(hasInternalBattery: hasBattery)
            }
            .adaptiveGlassButton()
            .controlSize(.small)
        }
    }

    private func statusWell(tick: TimeInterval, prefs: SleepControlPreferences) -> some View {
        let session = sleepControl.activeSession
        let accent: Color = if session?.isClosedLidActive == true {
            .bbAmber
        } else if session != nil {
            .bbBlue
        } else if sleepControl.state == .restorationUnconfirmed {
            .orange
        } else {
            .secondary
        }
        let symbol: String = if let session {
            session.mode.symbolName
        } else if sleepControl.state == .restorationUnconfirmed {
            "exclamationmark.triangle.fill"
        } else {
            "moon.zzz.fill"
        }
        let isBusy = sleepControl.state == .starting
            || sleepControl.state == .stopping
            || sleepControl.isClosedLidTransitionInFlight
        return HStack(spacing: 10) {
            BrandSymbol(
                systemImage: symbol,
                tint: accent,
                size: 26
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(session?.activeModeTitle ?? (sleepControl.state == .restorationUnconfirmed ? L("休眠恢复未确认") : L("保持唤醒未开启")))
                    .font(BBType.captionMedium)
                    .foregroundStyle(Color.bbInk)
                Text(
                    session.map { active in
                        if sleepControl.isConfirmingSleepSetting { return L("正在确认休眠设置") }
                        return "\(active.screenBehaviorLabel) · \(active.detailedTimeLabel(at: tick, nowDate: sleepControl.currentDate))"
                    }
                        ?? (sleepControl.state == .restorationUnconfirmed
                            ? WakeTerminationReason.restoreUnconfirmed.uiMessage
                            : L("可在菜单栏弹窗随时开启"))
                )
                .font(BBType.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if let session {
                HStack(spacing: 6) {
                    if session.isTimed {
                        Button(L("+15分")) {
                            Task { await sleepControl.extendRunningSession(by: 900) }
                        }
                        .adaptiveGlassButton(tint: accent)
                        .controlSize(.small)
                        .disabled(isBusy || !sleepControl.canExtendRunningSession)
                        .accessibilityLabel(L("延长 15 分钟"))
                    }
                    Button(L("停止")) {
                        Task { await sleepControl.stop(reason: .manual) }
                    }
                    .adaptiveGlassButton(tint: accent)
                    .controlSize(.small)
                    .disabled(sleepControl.state == .stopping)
                }
            } else {
                Button(L("立即开启")) {
                    let config = prefs.makeQuickSessionConfig()
                    Task { await sleepControl.start(config) }
                }
                .adaptiveGlassButton(tint: .bbBlue)
                .controlSize(.small)
                .disabled(isBusy)
            }
        }
        .productWell(tint: accent, padding: 10)
    }
}

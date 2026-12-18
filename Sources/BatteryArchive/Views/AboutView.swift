import AppKit
import SwiftUI

/// 主窗口「关于」页面：展示应用品牌与版本、软件更新检查（GitHub Releases）与开源项目入口。
struct AboutView: View {
    @Environment(UpdateChecker.self) private var updateChecker

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        VStack(spacing: 0) {
            ProductPageHeader(
                title: L("关于"),
                subtitle: L("版本信息、软件更新与开源项目"),
                systemImage: "info.circle.fill",
                tint: .bbBlue
            )
            ScrollView {
                AboutContentStack(updateChecker: updateChecker)
                    .padding(.horizontal, BBDesign.pagePadding)
                    .padding(.bottom, 28)
                    .frame(maxWidth: BBDesign.formMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .productScrollEdges()
        }
    }
}

/// 独立可复用的关于页内容栈（同时供 `AboutView` 与视觉 QA 快照直接渲染，不依赖外部 Environment）。
struct AboutContentStack: View {
    let updateChecker: UpdateChecker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var copiedDiagnostics = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        VStack(alignment: .leading, spacing: BBDesign.sectionSpacing) {
            brandHeroCard
            softwareUpdateCard
            projectLinksCard
            footerNotice
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    // MARK: - 1. 品牌与版本 Hero 卡片

    private var brandHeroCard: some View {
        HStack(alignment: .center, spacing: 18) {
            Image(nsImage: AppBrand.cachedAppIcon(pointSize: 72))
                .resizable()
                .interpolation(.high)
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                .shadow(color: Color.bbBlue.opacity(scheme == .dark ? 0.28 : 0.18), radius: 10, y: 4)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text(AppBrand.displayName)
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.bbInk)
                    StatusPillBadge(text: "v\(AppBrand.currentVersion)", tint: .bbBlue)
                    Text("Build \(AppBrand.currentBuild)")
                        .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(AppBrand.summary)
                    .font(BBType.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    metaChip(icon: "laptopcomputer", text: AppBrand.minimumSystemVersion)
                    metaChip(icon: "doc.text", text: AppBrand.licenseName)
                    metaChip(icon: "lock.shield", text: L("本机优先"))
                }
                .padding(.top, 2)
            }

            Spacer(minLength: 10)

            Button {
                copyDiagnosticSummary()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: copiedDiagnostics ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    Text(copiedDiagnostics ? L("已拷贝") : L("拷贝环境信息"))
                }
            }
            .adaptiveGlassButton(tint: copiedDiagnostics ? .bbMint : nil)
            .controlSize(.small)
            .help(L("拷贝应用版本、macOS 版本与芯片架构信息，便于反馈问题"))
        }
        .productCard(padding: 20, accent: .bbBlue)
    }

    private func metaChip(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            Color.primary.opacity(scheme == .dark ? 0.065 : 0.045),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }

    // MARK: - 2. 软件更新卡片

    private var updateAccent: Color {
        switch updateChecker.state {
        case .idle, .checking:
            return .bbBlue
        case .upToDate:
            return .bbMint
        case .updateAvailable:
            return .bbBlue
        case .failed:
            return .bbAmber
        }
    }

    private var softwareUpdateCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(
                title: L("软件更新"),
                systemImage: "arrow.triangle.2.circlepath.circle.fill",
                tint: updateAccent
            ) {
                Button {
                    Task { @MainActor in
                        await updateChecker.checkForUpdates(userInitiated: true)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if updateChecker.isChecking {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.75)
                                .frame(width: 12, height: 12)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(updateChecker.isChecking ? L("正在检查…") : L("检查更新"))
                    }
                }
                .adaptiveGlassButton(tint: .bbBlue)
                .controlSize(.small)
                .disabled(updateChecker.isChecking)
            }

            updateStatusWell

            Divider().opacity(0.42)

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("自动检查更新"))
                        .font(BBType.bodyMedium)
                        .foregroundStyle(Color.bbInk)
                    Text(L("默认关闭；开启后最多每 24 小时向 GitHub Releases 查询一次最新版本，绝不上传任何本机数据"))
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle(
                    "",
                    isOn: Binding(
                        get: { updateChecker.automaticCheckEnabled },
                        set: { enabled in
                            updateChecker.automaticCheckEnabled = enabled
                            if enabled {
                                Task { @MainActor in
                                    await updateChecker.checkAutomaticallyIfNeeded()
                                }
                            }
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(L("自动检查更新"))
            }
        }
        .productCard(accent: updateAccent)
        .animation(reduceMotion ? nil : ProductMotion.reveal, value: updateChecker.state)
    }

    @ViewBuilder
    private var updateStatusWell: some View {
        switch updateChecker.state {
        case .idle:
            HStack(spacing: 12) {
                BrandSymbol(systemImage: "sparkles", tint: .bbBlue, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Lf("当前版本 v%@ (Build %@)", AppBrand.currentVersion, AppBrand.currentBuild))
                        .font(BBType.bodyMedium.monospacedDigit())
                        .foregroundStyle(Color.bbInk)
                    Text(lastCheckedCaption)
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(L("Releases 页面")) {
                    NSWorkspace.shared.open(AppBrand.releasesURL)
                }
                .adaptiveGlassButton()
                .controlSize(.small)
            }
            .productWell(tint: .bbBlue, padding: 12)

        case .checking:
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("正在检查新版本…"))
                        .font(BBType.bodyMedium)
                        .foregroundStyle(Color.bbInk)
                    Text(Lf("正在连接 GitHub Releases 查询 %@", AppBrand.repositoryDisplayPath))
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .productWell(tint: .bbBlue, padding: 12)

        case let .upToDate(latestVersion, releaseURL, checkedAt):
            HStack(spacing: 12) {
                BrandSymbol(systemImage: "checkmark.circle.fill", tint: .bbMint, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("已是最新版本"))
                        .font(BBType.bodyMedium)
                        .foregroundStyle(Color.bbInk)
                    Text(
                        Lf(
                            "当前 v%@ 与最新正式版 v%@ 一致 · 检查于 %@",
                            AppBrand.currentVersion,
                            latestVersion.description,
                            formattedCheckTime(checkedAt)
                        )
                    )
                        .font(BBType.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(L("更新日志")) {
                    NSWorkspace.shared.open(releaseURL)
                }
                .adaptiveGlassButton()
                .controlSize(.small)
            }
            .productWell(tint: .bbMint, padding: 12)

        case let .updateAvailable(release, checkedAt):
            let isSkipped = updateChecker.skippedVersion == release.version.description
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    BrandSymbol(systemImage: "arrow.down.circle.fill", tint: .bbBlue, size: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 7) {
                            Text(Lf("发现新版本 %@", release.tagName))
                                .font(BBType.cardTitle.monospacedDigit())
                                .foregroundStyle(Color.bbInk)
                            if isSkipped {
                                StatusPillBadge(text: L("已跳过"), tint: .secondary)
                            } else {
                                StatusPillBadge(text: L("可更新"), tint: .bbBlue)
                            }
                        }
                        Text(releaseMetadataLine(release: release, checkedAt: checkedAt))
                            .font(BBType.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                if !release.notes.isEmpty {
                    releaseNotesWell(release.notes)
                }

                HStack(spacing: 8) {
                    Button {
                        NSWorkspace.shared.open(release.dmgDownloadURL ?? release.releasePageURL)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 11, weight: .semibold))
                            Text(release.dmgDownloadURL != nil ? L("下载安装包 (.dmg)") : L("前往下载"))
                        }
                    }
                    .adaptiveGlassButton(tint: .bbBlue)
                    .controlSize(.small)

                    Button(L("查看发布说明")) {
                        NSWorkspace.shared.open(release.releasePageURL)
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)

                    Spacer(minLength: 8)

                    if isSkipped {
                        Button(L("取消跳过")) {
                            updateChecker.clearSkippedVersion()
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                    } else {
                        Button(L("跳过此版本")) {
                            updateChecker.skipVersion(release)
                        }
                        .buttonStyle(.plain)
                        .font(BBType.captionMedium)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                    }
                }
            }
            .productWell(tint: .bbBlue, padding: 13)

        case let .failed(message, checkedAt):
            HStack(spacing: 12) {
                BrandSymbol(systemImage: "exclamationmark.triangle.fill", tint: .bbAmber, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(message)
                        .font(BBType.captionMedium)
                        .foregroundStyle(Color.bbInk)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(Lf("检查时间：%@", formattedCheckTime(checkedAt)))
                        .font(BBType.micro.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(L("前往 Releases")) {
                    NSWorkspace.shared.open(AppBrand.releasesURL)
                }
                .adaptiveGlassButton(tint: .bbAmber)
                .controlSize(.small)
            }
            .productWell(tint: .bbAmber, padding: 12)
        }
    }

    private var lastCheckedCaption: String {
        guard let last = updateChecker.lastCheckedAt else {
            return L("尚未检查更新 · 点击右上角按钮检查最新正式版")
        }
        return Lf("上次检查：%@", formattedCheckTime(last))
    }

    private func releaseNotesWell(_ notes: String) -> some View {
        let allLines = notes
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let maxPreviewLines = 10
        let visibleLines = Array(allLines.prefix(maxPreviewLines))
        let hasMoreLines = allLines.count > maxPreviewLines

        return VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(visibleLines.enumerated()), id: \.offset) { _, line in
                if line.hasPrefix("### ") || line.hasPrefix("## ") {
                    let heading = line
                        .drop(while: { $0 == "#" || $0 == " " })
                    Text(String(heading))
                        .font(BBType.captionMedium)
                        .foregroundStyle(Color.bbInk)
                        .padding(.top, 2)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    let bulletBody = String(line.dropFirst(2))
                    HStack(alignment: .top, spacing: 6) {
                        Circle()
                            .fill(Color.bbBlue.opacity(0.75))
                            .frame(width: 4.5, height: 4.5)
                            .padding(.top, 5)
                        Text(bulletBody)
                            .font(BBType.caption)
                            .foregroundStyle(Color.bbInk.opacity(0.86))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(line)
                        .font(BBType.caption)
                        .foregroundStyle(Color.bbInk.opacity(0.84))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if hasMoreLines {
                Text(L("更多变更请点击下方「查看发布说明」查看完整日志…"))
                    .font(BBType.micro)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(scheme == .dark ? Color.black.opacity(0.22) : Color.white.opacity(0.82))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(
                    scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                    lineWidth: 0.65
                )
        }
    }

    private func releaseMetadataLine(release: ReleaseInfo, checkedAt: Date) -> String {
        var parts = ["v\(AppBrand.currentVersion) → v\(release.version.description)"]
        if let published = release.publishedAt {
            let dateStr = ProductDateFormatting.localizedYearMonthDay(
                from: published,
                timeZone: .current
            )
            parts.append(Lf("发布于 %@", dateStr))
        }
        if let size = release.formattedAssetSize {
            parts.append("DMG \(size)")
        } else {
            parts.append(Lf("检查于 %@", formattedCheckTime(checkedAt)))
        }
        return parts.joined(separator: " · ")
    }

    private func formattedCheckTime(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            let timeStr = ProductDateFormatting.string(
                from: date,
                format: "HH:mm",
                timeZone: calendar.timeZone
            )
            return Lf("今天 %@", timeStr)
        }
        return ProductDateFormatting.localizedMonthDayTime(
            from: date,
            timeZone: calendar.timeZone
        )
    }

    // MARK: - 3. 开源项目与链接卡片

    private var projectLinksCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(
                title: L("开源项目与支持"),
                systemImage: "chevron.left.forwardslash.chevron.right",
                tint: .bbTeal
            )

            VStack(spacing: 0) {
                AboutLinkRow(
                    icon: "shippingbox.fill",
                    tint: .bbBlue,
                    title: L("GitHub 项目主页"),
                    subtitle: AppBrand.repositoryDisplayPath,
                    url: AppBrand.repositoryURL
                )
                Divider().opacity(0.36).padding(.leading, 44)
                AboutLinkRow(
                    icon: "tag.fill",
                    tint: .bbMint,
                    title: L("版本发布与更新日志"),
                    subtitle: L("下载历史版本 DMG 与查看 SHA-256 校验和"),
                    url: AppBrand.releasesURL
                )
                Divider().opacity(0.36).padding(.leading, 44)
                AboutLinkRow(
                    icon: "ladybug.fill",
                    tint: .bbAmber,
                    title: L("反馈问题与功能建议"),
                    subtitle: L("在 GitHub Issues 提交 Bug 报告或讨论新想法"),
                    url: AppBrand.issuesURL
                )
                Divider().opacity(0.36).padding(.leading, 44)
                AboutLinkRow(
                    icon: "doc.text.fill",
                    tint: .bbTeal,
                    title: Lf("开源协议（%@）", AppBrand.licenseName),
                    subtitle: L("纯原生 Swift 实现，零第三方依赖，可自由使用与修改"),
                    url: AppBrand.licenseURL
                )
            }
            .padding(.vertical, 2)
            .productSurface(.well, tint: .bbTeal, cornerRadius: BBDesign.cornerRadiusSmall)

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.bbTeal)
                    .padding(.top, 1.5)
                Text(L("隐私承诺：所有电量、功耗与电池健康记录均仅保存在本机。仅在你点击「检查更新」或手动开启「自动检查更新」时，才会向 GitHub 发起只读版本查询，无遥测、无账号、无统计上报。"))
                    .font(BBType.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)
        }
        .productCard(accent: .bbTeal)
    }

    // MARK: - 4. 页脚版权

    private var footerNotice: some View {
        HStack {
            Text(AppBrand.copyrightNotice)
                .font(BBType.micro)
                .foregroundStyle(.secondary)
            Spacer()
            Text("Made natively with Swift & SwiftUI")
                .font(BBType.micro)
                .foregroundStyle(.secondary.opacity(0.85))
        }
        .padding(.horizontal, 6)
    }

    private func copyDiagnosticSummary() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(AppBrand.diagnosticSummary(), forType: .string)

        withAnimation(reduceMotion ? nil : ProductMotion.selection) {
            copiedDiagnostics = true
        }
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : ProductMotion.selection) {
                copiedDiagnostics = false
            }
        }
    }
}

/// 成熟原生链接列表行：悬停柔亮底槽 + 右上外链箭头微推。
private struct AboutLinkRow: View {
    let icon: String
    let tint: Color
    let title: String
    let subtitle: String
    let url: URL

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            HStack(spacing: 12) {
                BrandSymbol(systemImage: icon, tint: tint, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(BBType.bodyMedium)
                        .foregroundStyle(Color.bbInk)
                    Text(subtitle)
                        .font(BBType.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovered ? tint : Color.secondary.opacity(0.7))
                    .offset(
                        x: hovered && !reduceMotion ? 1.5 : 0,
                        y: hovered && !reduceMotion ? -1.5 : 0
                    )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                hovered
                    ? Color.primary.opacity(scheme == .dark ? 0.055 : 0.035)
                    : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : ProductMotion.hover, value: hovered)
        }
        .buttonStyle(ProductPressStyle())
        .onHover { hovered = $0 }
        .accessibilityHint(Lf("在浏览器中打开 %@", url.absoluteString))
    }
}

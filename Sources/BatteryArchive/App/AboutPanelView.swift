import AppKit
import SwiftUI

/// 紧凑版关于卡片（独立预览/兼容面板）：产品名称、版本与开源项目入口均由 `AppBrand` 集中提供。
/// 无常驻定时器，不新增持续资源占用。
struct AboutPanelView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        let _ = AppLanguagePreferences.shared.revision
        let shown = appeared || reduceMotion
        ZStack {
            AppBackdrop()
            BrandOrbit(tint: .bbBlue)
                .offset(x: 12, y: -56)
                .opacity(0.85)

            VStack(spacing: 10) {
                Image(nsImage: AppBrand.cachedAppIcon(pointSize: 76))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: Color.bbBlue.opacity(0.22), radius: 12, y: 4)
                    .scaleEffect(shown ? 1 : 0.92)

                Text(AppBrand.displayName)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.bbInk)

                StatusPillBadge(text: AppBrand.tagline, tint: .bbBlue)

                Text(Lf("版本 v%@ (%@) · %@", AppBrand.currentVersion, AppBrand.currentBuild, AppBrand.licenseName))
                    .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)

                HStack(spacing: 8) {
                    Button {
                        NSWorkspace.shared.open(AppBrand.repositoryURL)
                    } label: {
                        HStack(spacing: 4) {
                            Text("GitHub")
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                    }
                    .adaptiveGlassButton(tint: .bbBlue)
                    .controlSize(.small)

                    Button("Releases") {
                        NSWorkspace.shared.open(AppBrand.releasesURL)
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 8)
            .padding(24)
        }
        .frame(width: 380, height: 272)
        .environment(\.locale, AppLanguagePreferences.shared.effectiveLocale)
        .onAppear {
            guard !appeared else { return }
            withAnimation(reduceMotion ? nil : ProductMotion.reveal) {
                appeared = true
            }
        }
    }
}

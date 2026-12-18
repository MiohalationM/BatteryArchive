import Foundation
import Testing
@testable import BatteryArchive

@Suite struct UpdateCheckerTests {
    private actor MockReleaseFetcher: UpdateReleaseFetching {
        var result: Result<ReleaseInfo, Error>
        var delayNanoseconds: UInt64 = 0
        let waitForResponse: AsyncStream<Void>?
        private(set) var callCount = 0

        init(result: Result<ReleaseInfo, Error>, delayNanoseconds: UInt64 = 0, waitForResponse: AsyncStream<Void>? = nil) {
            self.result = result
            self.delayNanoseconds = delayNanoseconds
            self.waitForResponse = waitForResponse
        }

        func setResult(_ newResult: Result<ReleaseInfo, Error>) {
            self.result = newResult
        }

        func fetchLatestRelease() async throws -> ReleaseInfo {
            callCount += 1
            if let waitForResponse {
                var iterator = waitForResponse.makeAsyncIterator()
                _ = await iterator.next()
            }
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            return try result.get()
        }
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "BatteryArchive.UpdateCheckerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func sampleRelease(tag: String = "v1.3.0", notes: String = "- 新增「关于」页面与更新检查") -> ReleaseInfo {
        ReleaseInfo(
            tagName: tag,
            version: SemanticVersion(parsing: tag)!,
            title: "BatteryArchive \(tag)",
            notes: notes,
            publishedAt: Date(timeIntervalSince1970: 1_796_688_000),
            releasePageURL: URL(string: "https://github.com/MiohalationM/BatteryArchive/releases/tag/\(tag)")!,
            dmgDownloadURL: URL(string: "https://github.com/MiohalationM/BatteryArchive/releases/download/\(tag)/BatteryArchive-\(tag).dmg")!,
            dmgAssetName: "BatteryArchive-\(tag).dmg",
            dmgAssetSize: 4_820_000
        )
    }

    @Test func semanticVersionParsingAndOrdering() {
        #expect(SemanticVersion(parsing: "v1.2.0") == SemanticVersion(major: 1, minor: 2, patch: 0))
        #expect(SemanticVersion(parsing: "V1.2") == SemanticVersion(major: 1, minor: 2, patch: 0))
        #expect(SemanticVersion(parsing: "1.2.3+build.9") == SemanticVersion(major: 1, minor: 2, patch: 3))
        #expect(SemanticVersion(parsing: "1.10.0")! > SemanticVersion(parsing: "1.2.0")!)
        #expect(SemanticVersion(parsing: "1.2.0")! > SemanticVersion(parsing: "1.2.0-beta.1")!)
        #expect(SemanticVersion(parsing: "1.2.0-beta.10")! > SemanticVersion(parsing: "1.2.0-beta.2")!)
        #expect(SemanticVersion(parsing: "1.2.0-rc.1")! > SemanticVersion(parsing: "1.2.0-beta.9")!)
        #expect(SemanticVersion(parsing: "invalid") == nil)
        #expect(SemanticVersion(parsing: "v1") == nil)
        #expect(SemanticVersion(parsing: "1.2.3-") == nil)
    }

    @Test func decodeGitHubReleaseValidatesHostsAndSanitizesNotes() throws {
        let json = """
        {
          "tag_name": "v1.3.0",
          "name": "BatteryArchive v1.3.0",
          "draft": false,
          "prerelease": false,
          "published_at": "2026-12-08T01:00:00Z",
          "html_url": "https://github.com/MiohalationM/BatteryArchive/releases/tag/v1.3.0",
          "body": "## BatteryArchive v1.3.0\\n\\n### 更新内容\\n- 优化点击响应速度\\n- 新增关于页面\\n\\n### 系统要求 / Requirements\\n- macOS 14.0+\\n\\n### 校验和 / SHA-256\\n```text\\nabcdef\\n```",
          "assets": [
            {
              "name": "SHA256SUMS.txt",
              "size": 92,
              "browser_download_url": "https://github.com/MiohalationM/BatteryArchive/releases/download/v1.3.0/SHA256SUMS.txt"
            },
            {
              "name": "BatteryArchive-v1.3.0.dmg",
              "size": 5242880,
              "browser_download_url": "https://github.com/MiohalationM/BatteryArchive/releases/download/v1.3.0/BatteryArchive-v1.3.0.dmg"
            }
          ]
        }
        """

        let info = try GitHubReleaseFetcher.decodeRelease(from: Data(json.utf8))
        #expect(info.tagName == "v1.3.0")
        #expect(info.version == SemanticVersion(major: 1, minor: 3, patch: 0))
        #expect(info.dmgAssetName == "BatteryArchive-v1.3.0.dmg")
        #expect(info.dmgDownloadURL?.host == "github.com")
        #expect(info.notes.contains("优化点击响应速度"))
        #expect(info.notes.contains("新增关于页面"))
        #expect(!info.notes.contains("abcdef"))
        #expect(!info.notes.contains("系统要求 / Requirements"))
    }

    @Test func decodeGitHubReleaseRejectsUntrustedDownloadHostAndPrerelease() throws {
        let untrustedJSON = """
        {
          "tag_name": "v1.3.0",
          "name": "BatteryArchive v1.3.0",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/MiohalationM/BatteryArchive/releases/tag/v1.3.0",
          "assets": [
            {
              "name": "BatteryArchive-v1.3.0.dmg",
              "size": 1024,
              "browser_download_url": "https://evil.example.com/BatteryArchive-v1.3.0.dmg"
            }
          ]
        }
        """
        #expect(throws: UpdateCheckError.untrustedDownloadURL) {
            _ = try GitHubReleaseFetcher.decodeRelease(from: Data(untrustedJSON.utf8))
        }

        let prereleaseJSON = """
        {
          "tag_name": "v1.3.0-beta.1",
          "draft": false,
          "prerelease": true,
          "html_url": "https://github.com/MiohalationM/BatteryArchive/releases/tag/v1.3.0-beta.1",
          "assets": []
        }
        """
        #expect(throws: UpdateCheckError.invalidPayload) {
            _ = try GitHubReleaseFetcher.decodeRelease(from: Data(prereleaseJSON.utf8))
        }
    }

    @Test @MainActor func defaultAutoCheckIsDisabledAndMakesZeroNetworkCalls() async {
        let defaults = makeIsolatedDefaults()
        let fetcher = MockReleaseFetcher(result: .success(sampleRelease()))
        let checker = UpdateChecker(
            currentVersionString: "1.2.0",
            fetcher: fetcher,
            defaults: defaults
        )

        #expect(!checker.automaticCheckEnabled)
        await checker.checkAutomaticallyIfNeeded()
        #expect(await fetcher.callCount == 0)
        #expect(checker.state == .idle)
    }

    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        func now() -> Date { lock.withLock { date } }
        func advance(by seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
    }

    @Test @MainActor func optInAutoCheckThrottles24HoursAndSuppressesBackgroundErrors() async {
        let defaults = makeIsolatedDefaults()
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let fetcher = MockReleaseFetcher(result: .failure(UpdateCheckError.networkUnavailable))
        let checker = UpdateChecker(
            currentVersionString: "1.2.0",
            fetcher: fetcher,
            defaults: defaults,
            nowProvider: { clock.now() }
        )
        checker.automaticCheckEnabled = true

        // 后台静默检查失败不应展示报错横幅
        await checker.checkAutomaticallyIfNeeded()
        #expect(await fetcher.callCount == 1)
        #expect(checker.state == .idle)

        // 恢复网络并发现新版本
        await fetcher.setResult(.success(sampleRelease(tag: "v1.3.0")))
        await checker.checkAutomaticallyIfNeeded()
        #expect(await fetcher.callCount == 2)
        #expect(checker.hasUnacknowledgedUpdate)

        // 24 小时内不再重复拉取
        clock.advance(by: 3_600)
        await checker.checkAutomaticallyIfNeeded()
        #expect(await fetcher.callCount == 2)

        // 超过 24 小时后再次检查
        clock.advance(by: 24 * 3_600)
        await checker.checkAutomaticallyIfNeeded()
        #expect(await fetcher.callCount == 3)

        // 时钟回拨后不能被未来的检查时间无限限流。
        clock.advance(by: -48 * 3_600)
        await checker.checkAutomaticallyIfNeeded()
        #expect(await fetcher.callCount == 4)
    }

    @Test @MainActor func manualCheckHandlesUpdateAvailableSkipUpToDateAndError() async {
        let defaults = makeIsolatedDefaults()
        let release = sampleRelease(tag: "v1.3.0")
        let fetcher = MockReleaseFetcher(result: .success(release))
        let checker = UpdateChecker(
            currentVersionString: "1.2.0",
            fetcher: fetcher,
            defaults: defaults
        )

        await checker.checkForUpdates(userInitiated: true)
        #expect(checker.availableRelease == release)
        #expect(checker.hasUnacknowledgedUpdate)

        // 跳过后角标消失
        checker.skipVersion(release)
        #expect(!checker.hasUnacknowledgedUpdate)

        // 用户主动再次检查更新会重新展示被跳过的版本
        await checker.checkForUpdates(userInitiated: true)
        #expect(checker.hasUnacknowledgedUpdate)

        // 同版本判定为已是最新
        await fetcher.setResult(.success(sampleRelease(tag: "v1.2.0")))
        await checker.checkForUpdates(userInitiated: true)
        if case .upToDate(let latest, _, _) = checker.state {
            #expect(latest == SemanticVersion(major: 1, minor: 2, patch: 0))
        } else {
            Issue.record("Expected .upToDate state")
        }
        #expect(!checker.hasUnacknowledgedUpdate)

        // 手动检查遇到限流应给出友好错误
        await fetcher.setResult(.failure(UpdateCheckError.rateLimited))
        await checker.checkForUpdates(userInitiated: true)
        if case .failed(let message, _) = checker.state {
            #expect(message.contains("频率"))
        } else {
            Issue.record("Expected .failed state")
        }
    }

    @Test @MainActor func manualCheckJoiningSilentRequestStillShowsFailure() async throws {
        let (gate, response) = AsyncStream<Void>.makeStream()
        defer { response.finish() }
        let fetcher = MockReleaseFetcher(result: .failure(UpdateCheckError.networkUnavailable), waitForResponse: gate)
        let checker = UpdateChecker(fetcher: fetcher, defaults: makeIsolatedDefaults())
        checker.automaticCheckEnabled = true
        let automatic = Task { await checker.checkAutomaticallyIfNeeded() }
        let deadline = ContinuousClock.now + .seconds(2)
        while await fetcher.callCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(await fetcher.callCount == 1)
        // 主线程让出执行权时手动检查已加入请求，此时才放行响应。
        Task { @MainActor in response.finish() }
        await checker.checkForUpdates(userInitiated: true)
        await automatic.value
        #expect(await fetcher.callCount == 1)
        guard case .failed = checker.state else {
            Issue.record("手动检查应显示错误")
            return
        }
    }

    @Test @MainActor func concurrentCheckCallsCoalesceToSingleFetch() async {
        let defaults = makeIsolatedDefaults()
        let fetcher = MockReleaseFetcher(
            result: .success(sampleRelease(tag: "v1.2.0")),
            delayNanoseconds: 60_000_000
        )
        let checker = UpdateChecker(
            currentVersionString: "1.2.0",
            fetcher: fetcher,
            defaults: defaults
        )

        async let first: Void = checker.checkForUpdates(userInitiated: true)
        async let second: Void = checker.checkForUpdates(userInitiated: true)
        _ = await (first, second)

        #expect(await fetcher.callCount == 1)
    }

    @Test func appBrandMetadataAndDiagnosticSummaryAreWellFormed() {
        #expect(AppBrand.repositoryURL.absoluteString == "https://github.com/MiohalationM/BatteryArchive")
        #expect(AppBrand.releasesURL.absoluteString == "https://github.com/MiohalationM/BatteryArchive/releases")
        #expect(AppBrand.issuesURL.absoluteString == "https://github.com/MiohalationM/BatteryArchive/issues")
        let summary = AppBrand.diagnosticSummary()
        #expect(summary.contains(AppBrand.displayName))
        #expect(summary.contains("macOS:"))
        #expect(summary.contains("Architecture:"))
    }
}

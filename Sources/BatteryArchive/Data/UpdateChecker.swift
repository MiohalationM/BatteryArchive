import Foundation
import Observation

/// 严格语义化版本（支持 `v1.2.0`、`1.2.3`、`1.3.0-beta.1` 等常见 GitHub Release Tag）。
struct SemanticVersion: Equatable, Hashable, Comparable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    init(major: Int, minor: Int, patch: Int = 0, prerelease: [String] = []) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease
    }

    init?(parsing raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        // 丢弃 +build 元数据（SemVer 比较忽略 build metadata）
        if let plusIndex = text.firstIndex(of: "+") {
            text = String(text[..<plusIndex])
        }
        guard !text.isEmpty else { return nil }

        let corePart: String
        let prereleaseParts: [String]
        if let dashIndex = text.firstIndex(of: "-") {
            corePart = String(text[..<dashIndex])
            let suffix = String(text[text.index(after: dashIndex)...])
            let tokens = suffix.split(separator: ".").map(String.init)
            guard !tokens.isEmpty, tokens.allSatisfy({ !$0.isEmpty }) else { return nil }
            prereleaseParts = tokens
        } else {
            corePart = text
            prereleaseParts = []
        }

        let numberStrings = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(numberStrings.count) else { return nil }
        var numbers: [Int] = []
        numbers.reserveCapacity(3)
        for part in numberStrings {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let value = Int(part)
            else {
                return nil
            }
            numbers.append(value)
        }
        self.major = numbers[0]
        self.minor = numbers[1]
        self.patch = numbers.count == 3 ? numbers[2] : 0
        self.prerelease = prereleaseParts
    }

    var isPrerelease: Bool { !prerelease.isEmpty }

    var description: String {
        let base = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? base : "\(base)-\(prerelease.joined(separator: "."))"
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // 正式版永远大于同号预发布版（1.2.0-beta.1 < 1.2.0）
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let count = max(lhs.prerelease.count, rhs.prerelease.count)
        for idx in 0..<count {
            if idx >= lhs.prerelease.count { return true }
            if idx >= rhs.prerelease.count { return false }
            let left = lhs.prerelease[idx]
            let right = rhs.prerelease[idx]
            if left == right { continue }
            switch (Int(left), Int(right)) {
            case let (lNum?, rNum?):
                return lNum < rNum
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return left < right
            }
        }
        return false
    }
}

/// 已解析并经过安全域名校验的 GitHub Release 信息。
struct ReleaseInfo: Equatable, Sendable {
    let tagName: String
    let version: SemanticVersion
    let title: String
    let notes: String
    let publishedAt: Date?
    let releasePageURL: URL
    let dmgDownloadURL: URL?
    let dmgAssetName: String?
    let dmgAssetSize: Int64?

    var formattedAssetSize: String? {
        guard let dmgAssetSize, dmgAssetSize > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: dmgAssetSize, countStyle: .file)
    }
}

enum UpdateCheckError: Error, Equatable, Sendable {
    case networkUnavailable
    case rateLimited
    case httpStatus(Int)
    case invalidPayload
    case untrustedDownloadURL

    var userMessage: String {
        switch self {
        case .networkUnavailable:
            return L("无法连接到 GitHub，请检查网络连接后重试。")
        case .rateLimited:
            return L("GitHub 接口请求频率暂时受限，请稍后再试或直接前往 Releases 页面查看。")
        case .httpStatus(let code):
            return Lf("检查更新失败（HTTP %d），请稍后再试或直接打开 Releases 页面。", code)
        case .invalidPayload, .untrustedDownloadURL:
            return L("解析版本信息失败，请直接前往 GitHub Releases 页面查看最新版本。")
        }
    }
}

protocol UpdateReleaseFetching: Sendable {
    func fetchLatestRelease() async throws -> ReleaseInfo
}

/// 纯标准库 `URLSession` GitHub Releases 拉取器：零第三方依赖、ephemeral 无持久化缓存、仅允许可信 GitHub HTTPS 域名。
struct GitHubReleaseFetcher: UpdateReleaseFetching {
    private static let allowedHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    let endpointURL: URL
    let userAgent: String

    init(
        endpointURL: URL = AppBrand.latestReleaseAPIURL,
        userAgent: String = "\(AppBrand.displayName)/\(AppBrand.currentVersion)"
    ) {
        self.endpointURL = endpointURL
        self.userAgent = userAgent
    }

    func fetchLatestRelease() async throws -> ReleaseInfo {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 15
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil

        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw UpdateCheckError.networkUnavailable
        }

        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckError.invalidPayload
        }
        switch http.statusCode {
        case 200:
            break
        case 403, 429:
            throw UpdateCheckError.rateLimited
        default:
            throw UpdateCheckError.httpStatus(http.statusCode)
        }

        return try Self.decodeRelease(from: data)
    }

    static func decodeRelease(from data: Data) throws -> ReleaseInfo {
        let payload: GitHubReleasePayload
        do {
            payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        } catch {
            throw UpdateCheckError.invalidPayload
        }

        guard !payload.draft, !payload.prerelease,
              let version = SemanticVersion(parsing: payload.tagName),
              let pageURL = validatedGitHubURL(payload.htmlURL)
        else {
            throw UpdateCheckError.invalidPayload
        }

        let dmgAsset = payload.assets.first { asset in
            asset.name.lowercased().hasSuffix(".dmg")
        }
        var dmgURL: URL?
        if let rawDownload = dmgAsset?.browserDownloadURL {
            guard let verified = validatedGitHubURL(rawDownload) else {
                throw UpdateCheckError.untrustedDownloadURL
            }
            dmgURL = verified
        }

        let publishedAt = payload.publishedAt.flatMap(parseISO8601Date)
        let title = (payload.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "\(AppBrand.displayName) \(payload.tagName)"
        let cleanNotes = sanitizeReleaseNotes(payload.body ?? "")

        return ReleaseInfo(
            tagName: payload.tagName,
            version: version,
            title: title,
            notes: cleanNotes,
            publishedAt: publishedAt,
            releasePageURL: pageURL,
            dmgDownloadURL: dmgURL,
            dmgAssetName: dmgAsset?.name,
            dmgAssetSize: dmgAsset?.size
        )
    }

    static func validatedGitHubURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedHosts.contains(host)
        else {
            return nil
        }
        return url
    }

    /// 提炼可读更新摘要：裁剪 Release 模板中重复的安装说明/校验和块，保留用户真正关心的新增与修复内容。
    static func sanitizeReleaseNotes(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var keptLines: [String] = []
        var skippingBoilerplateSection = false

        for line in normalized.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") {
                let lower = trimmed.lowercased()
                if lower.contains("sha-256")
                    || lower.contains("校验和")
                    || lower.contains("安装 / installation")
                    || lower.contains("系统要求 / requirements")
                {
                    skippingBoilerplateSection = true
                    continue
                } else {
                    skippingBoilerplateSection = false
                }
            }
            if skippingBoilerplateSection {
                continue
            }
            // 跳过顶部与版本标题重复的 `## BatteryArchive vX.Y.Z` 标题行
            if trimmed.hasPrefix("## BatteryArchive v") {
                continue
            }
            keptLines.append(line)
        }

        // 压缩连续空行并清理首尾空白
        var collapsed: [String] = []
        var previousBlank = true
        for line in keptLines {
            let isBlank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if isBlank && previousBlank { continue }
            collapsed.append(line)
            previousBlank = isBlank
        }
        while collapsed.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            collapsed.removeLast()
        }
        return collapsed.joined(separator: "\n")
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    private struct GitHubReleasePayload: Decodable {
        let tagName: String
        let name: String?
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let publishedAt: String?
        let htmlURL: String
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let size: Int64
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case size
                case browserDownloadURL = "browser_download_url"
            }
        }

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case draft
            case prerelease
            case publishedAt = "published_at"
            case htmlURL = "html_url"
            case assets
        }
    }
}

/// 轻量只读软件更新检查控制器。
///
/// 严格遵循隐私优先原则：
/// - 默认不主动联网（`automaticCheckEnabled == false`），仅用户手动点击「检查更新」时访问 GitHub Releases API；
/// - 若用户手动开启「自动检查更新」，则每次启动后最多每 24 小时检查一次，无常驻后台定时器。
@MainActor
@Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(latestVersion: SemanticVersion, releaseURL: URL, checkedAt: Date)
        case updateAvailable(ReleaseInfo, checkedAt: Date)
        case failed(String, checkedAt: Date)
    }

    private enum Keys {
        static let automaticCheckEnabled = "BatteryArchiveUpdateAutoCheckEnabled"
        static let lastCheckedAt = "BatteryArchiveUpdateLastCheckedAt"
        static let skippedVersion = "BatteryArchiveUpdateSkippedVersion"
    }

    static let automaticCheckInterval: TimeInterval = 24 * 3_600

    private(set) var state: State = .idle
    private(set) var lastCheckedAt: Date?
    private(set) var skippedVersion: String?
    var automaticCheckEnabled: Bool {
        didSet {
            defaults.set(automaticCheckEnabled, forKey: Keys.automaticCheckEnabled)
        }
    }

    private let currentVersion: SemanticVersion
    private let fetcher: any UpdateReleaseFetching
    private let defaults: UserDefaults
    private let nowProvider: @Sendable () -> Date
    @ObservationIgnored private var inFlightTask: Task<Void, Never>?
    @ObservationIgnored private var manualCheckRequested = false

    init(
        currentVersionString: String = AppBrand.currentVersion,
        fetcher: any UpdateReleaseFetching = GitHubReleaseFetcher(),
        defaults: UserDefaults = .standard,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.currentVersion = SemanticVersion(parsing: currentVersionString)
            ?? SemanticVersion(major: 1, minor: 0, patch: 0)
        self.fetcher = fetcher
        self.defaults = defaults
        self.nowProvider = nowProvider
        self.automaticCheckEnabled = defaults.bool(forKey: Keys.automaticCheckEnabled)
        self.lastCheckedAt = defaults.object(forKey: Keys.lastCheckedAt) as? Date
        self.skippedVersion = defaults.string(forKey: Keys.skippedVersion)
    }

    var isChecking: Bool {
        if case .checking = state { return true }
        return false
    }

    var availableRelease: ReleaseInfo? {
        if case .updateAvailable(let release, _) = state {
            return release
        }
        return nil
    }

    /// 是否存在未被用户跳过的可用更新（用于侧栏与右键菜单轻量角标提示）。
    var hasUnacknowledgedUpdate: Bool {
        guard let release = availableRelease else { return false }
        return skippedVersion != release.version.description
    }

    /// 供预览/视觉 QA 注入静态状态，不发起任何网络请求。
    func setPreviewState(_ previewState: State, lastCheckedAt: Date? = nil) {
        self.state = previewState
        if let lastCheckedAt {
            self.lastCheckedAt = lastCheckedAt
        }
    }

    func checkForUpdates(userInitiated: Bool = true) async {
        if let existing = inFlightTask {
            // 手动点击可以复用静默检查的网络请求，但需要显示结果（包括失败和已跳过的版本）。
            if userInitiated, !manualCheckRequested {
                manualCheckRequested = true
                state = .checking
            }
            await existing.value
            return
        }

        let previousState = state
        manualCheckRequested = userInitiated
        if userInitiated { state = .checking }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.inFlightTask = nil
                self.manualCheckRequested = false
            }
            do {
                let release = try await self.fetcher.fetchLatestRelease()
                let checkedAt = self.nowProvider()
                self.lastCheckedAt = checkedAt
                self.defaults.set(checkedAt, forKey: Keys.lastCheckedAt)

                if release.version > self.currentVersion {
                    if self.manualCheckRequested, self.skippedVersion == release.version.description {
                        // 用户主动点击检查时，重新展示先前跳过的新版本，允许重新选择下载或跳过
                        self.clearSkippedVersion()
                    }
                    self.state = .updateAvailable(release, checkedAt: checkedAt)
                } else {
                    self.state = .upToDate(
                        latestVersion: release.version,
                        releaseURL: release.releasePageURL,
                        checkedAt: checkedAt
                    )
                }
            } catch let error as UpdateCheckError {
                if self.manualCheckRequested {
                    self.state = .failed(error.userMessage, checkedAt: self.nowProvider())
                } else {
                    self.state = previousState
                }
            } catch {
                if self.manualCheckRequested {
                    self.state = .failed(UpdateCheckError.networkUnavailable.userMessage, checkedAt: self.nowProvider())
                } else {
                    self.state = previousState
                }
            }
        }

        inFlightTask = task
        await task.value
    }

    /// 仅在用户主动开启「自动检查更新」且距上次检查已超过 24 小时时执行一次静默检查。
    func checkAutomaticallyIfNeeded() async {
        guard automaticCheckEnabled else { return }
        let now = nowProvider()
        if let last = lastCheckedAt, (0..<Self.automaticCheckInterval).contains(now.timeIntervalSince(last)) {
            return
        }
        await checkForUpdates(userInitiated: false)
    }

    func skipVersion(_ release: ReleaseInfo) {
        skippedVersion = release.version.description
        defaults.set(release.version.description, forKey: Keys.skippedVersion)
    }

    func clearSkippedVersion() {
        skippedVersion = nil
        defaults.removeObject(forKey: Keys.skippedVersion)
    }
}

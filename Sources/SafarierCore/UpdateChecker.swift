import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 更新通道：正式版只跟踪稳定发布；测试版同时接收预发布（beta / rc）并在正式版发布后自动升级转正。
public enum UpdateChannel: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case stable
    case beta

    public static let defaultsKey = "manager.update.channel"

    public static func resolve(_ rawValue: String?) -> UpdateChannel {
        guard let rawValue, let channel = UpdateChannel(rawValue: rawValue) else {
            return .stable
        }
        return channel
    }

    public static func load(from defaults: UserDefaults = .standard) -> UpdateChannel {
        resolve(defaults.string(forKey: defaultsKey))
    }

    public static func save(_ channel: UpdateChannel, to defaults: UserDefaults = .standard) {
        defaults.set(channel.rawValue, forKey: defaultsKey)
    }
}

/// SemVer 2.0.0 预发布标识符：纯数字段按数值比较（`beta.10 > beta.2`），且数字段小于字母段。
/// 字母段在 `Equatable`、`Hashable`、`Comparable` 三处统一大小写不敏感，确保严格弱序成立（`Beta.1 < beta.2`）。
public enum PrereleaseIdentifier: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case numeric(Int)
    case alphanumeric(String)

    public var description: String {
        switch self {
        case .numeric(let value): return String(value)
        case .alphanumeric(let text): return text
        }
    }

    public static func == (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
        switch (lhs, rhs) {
        case (.numeric(let a), .numeric(let b)):
            return a == b
        case (.alphanumeric(let a), .alphanumeric(let b)):
            return a.lowercased() == b.lowercased()
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .numeric(let value):
            hasher.combine(0)
            hasher.combine(value)
        case .alphanumeric(let text):
            hasher.combine(1)
            hasher.combine(text.lowercased())
        }
    }

    public static func < (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
        switch (lhs, rhs) {
        case (.numeric(let a), .numeric(let b)):
            return a < b
        case (.numeric, .alphanumeric):
            return true
        case (.alphanumeric, .numeric):
            return false
        case (.alphanumeric(let a), .alphanumeric(let b)):
            return a.lowercased() < b.lowercased()
        }
    }
}

/// `major.minor.patch[-prerelease][+build]` 语义化版本号。
/// 接受 `v` / `V` 前缀；缺的段按 0 补；`+build` 元数据忽略；预发布段严格按 SemVer 2.0.0 排序（`1.6.0-beta.2 < 1.6.0-beta.10 < 1.6.0-rc.1 < 1.6.0`）。
public struct SemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [PrereleaseIdentifier]

    public var isPrerelease: Bool { !prerelease.isEmpty }

    public init(major: Int, minor: Int = 0, patch: Int = 0, prerelease: [PrereleaseIdentifier] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    public init?(_ string: String) {
        var text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = text.first, first == "v" || first == "V" { text.removeFirst() }
        guard !text.isEmpty else { return nil }

        // `+build` 构建元数据不参与比较，但出现 `+` 时后面必须非空。
        if let plus = text.firstIndex(of: "+") {
            let build = text[text.index(after: plus)...]
            guard !build.isEmpty else { return nil }
            text = String(text[..<plus])
        }

        let coreText: String
        let prereleaseParts: [PrereleaseIdentifier]
        if let dash = text.firstIndex(of: "-") {
            coreText = String(text[..<dash])
            let rawPrerelease = String(text[text.index(after: dash)...])
            guard !rawPrerelease.isEmpty else { return nil }
            let rawTokens = rawPrerelease.split(separator: ".", omittingEmptySubsequences: false)
            var parsed: [PrereleaseIdentifier] = []
            parsed.reserveCapacity(rawTokens.count)
            for token in rawTokens {
                guard !token.isEmpty else { return nil }
                guard token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
                if token.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    // SemVer 2.0.0 §9：纯数字预发布段不允许前导零（如 01），且超 Int 溢出直接拒绝而非静默降级为字母段。
                    if token.count > 1 && token.first == "0" { return nil }
                    guard let number = Int(token) else { return nil }
                    parsed.append(.numeric(number))
                } else {
                    parsed.append(.alphanumeric(String(token)))
                }
            }
            prereleaseParts = parsed
        } else {
            coreText = text
            prereleaseParts = []
        }

        let parts = coreText.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(part) else { return nil }
            numbers.append(value)
        }
        while numbers.count < 3 { numbers.append(0) }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2], prerelease: prereleaseParts)
    }

    public var description: String {
        let core = "\(major).\(minor).\(patch)"
        guard !prerelease.isEmpty else { return core }
        return "\(core)-\(prerelease.map(\.description).joined(separator: "."))"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let lhsCore = (lhs.major, lhs.minor, lhs.patch)
        let rhsCore = (rhs.major, rhs.minor, rhs.patch)
        if lhsCore != rhsCore { return lhsCore < rhsCore }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        // 同主版本下，预发布永远小于正式版。
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) {
            if a != b { return a < b }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// Release 里的一个附件（zip、.sha256 等）。
public struct ReleaseAsset: Equatable, Sendable {
    public let name: String
    public let downloadURL: URL

    public init(name: String, downloadURL: URL) {
        self.name = name
        self.downloadURL = downloadURL
    }
}

/// GitHub Releases API 里用得到的几个字段。
public struct ReleaseInfo: Equatable, Sendable, Identifiable {
    public var id: String { tagName }
    public let tagName: String
    public let name: String
    public let body: String
    public let htmlURL: URL
    public let assets: [ReleaseAsset]
    public let isPrerelease: Bool
    public let isDraft: Bool

    public init(
        tagName: String,
        name: String,
        body: String,
        htmlURL: URL,
        assets: [ReleaseAsset] = [],
        isPrerelease: Bool = false,
        isDraft: Bool = false
    ) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.htmlURL = htmlURL
        self.assets = assets
        self.isPrerelease = isPrerelease
        self.isDraft = isDraft
    }

    /// 按 `tagName` 解析得到的语义化版本号。
    public var semanticVersion: SemanticVersion? {
        SemanticVersion(tagName)
    }

    /// 是否属于预发布（GitHub 标记为 prerelease 或版本号带预发布后缀）。
    public var isPreviewRelease: Bool {
        isPrerelease || (semanticVersion?.isPrerelease == true)
    }

    /// 当前架构（`arm64` / `x86_64`）的 zip；没有就退回 universal。
    public func preferredZipAsset(arch: String) -> ReleaseAsset? {
        let lowered = arch.lowercased()
        return assets.first { $0.name.lowercased().hasSuffix("-\(lowered).zip") }
            ?? assets.first { $0.name.lowercased().hasSuffix("-universal.zip") }
    }

    /// `<zip 名>.sha256` 校验文件。
    public func sha256Asset(for zipAsset: ReleaseAsset) -> ReleaseAsset? {
        assets.first { $0.name == zipAsset.name + ".sha256" }
    }
}

public enum UpdateStatus: Equatable, Sendable {
    case upToDate(current: String, latest: ReleaseInfo)
    case updateAvailable(current: String, latest: ReleaseInfo)
}

public enum UpdateCheckError: Error, Equatable, LocalizedError {
    case invalidResponse
    case httpStatus(Int)
    case invalidVersion(String)
    case noReleaseAvailable

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return L10n.text("GitHub 返回的数据无法识别")
        case .httpStatus(let code): return L10n.text("GitHub 返回 HTTP %lld", code)
        case .invalidVersion(let text): return L10n.text("无法识别版本号：%@", text)
        case .noReleaseAvailable: return L10n.text("当前更新通道暂无可用发布版本")
        }
    }
}

/// 检查 GitHub 上的最新 Release。管理器启动时静默查一次、用户点「检查更新…」时再查一次，不轮询、不带任何环境数据。
/// 浏览器（Runner）进程不要调用 `checkLatest`：它的直连请求不走环境的代理，会泄露真实 IP。
public enum UpdateChecker {
    public static let repositorySlug = "panda-z519/safarier"
    public static let repositoryURL = URL(string: "https://github.com/\(repositorySlug)")!
    public static let releasesURL = URL(string: "https://github.com/\(repositorySlug)/releases/latest")!
    public static let allReleasesURL = URL(string: "https://github.com/\(repositorySlug)/releases")!
    public static let issuesURL = URL(string: "https://github.com/\(repositorySlug)/issues")!
    public static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(repositorySlug)/releases/latest")!
    public static let releasesListPageSize = 30
    public static let releasesListAPIURL = URL(string: "https://api.github.com/repos/\(repositorySlug)/releases?per_page=\(releasesListPageSize)")!

    /// 客户端预览通道接受的预发布阶段（CI 发布 `beta` / `rc`，同时兼容手动发布的 `alpha`）。
    private static let allowedPreviewStages: Set<String> = ["alpha", "beta", "rc"]

    private struct Payload: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let html_url: String?
        let assets: [AssetPayload]?
        let prerelease: Bool?
        let draft: Bool?
    }

    private struct AssetPayload: Decodable {
        let name: String
        let browser_download_url: String
    }

    private static func makeRelease(from payload: Payload) -> ReleaseInfo? {
        guard !payload.tag_name.isEmpty else { return nil }
        let isPrerelease = payload.prerelease ?? false
        let isPreview = isPrerelease || (SemanticVersion(payload.tag_name)?.isPrerelease == true)
        let fallbackURL = isPreview ? allReleasesURL : releasesURL
        // 响应里的链接只在确实指向本仓库时才用，其余一律退回对应 Releases 页面，避免被带去别的地方。
        let pageURL = payload.html_url.flatMap(URL.init(string:)).flatMap { isRepositoryURL($0) ? $0 : nil } ?? fallbackURL
        let title = payload.name.flatMap { $0.isEmpty ? nil : $0 } ?? payload.tag_name
        // 下载链接同样只认本仓库 Release 下的附件。
        let assets = (payload.assets ?? []).compactMap { asset -> ReleaseAsset? in
            guard let url = URL(string: asset.browser_download_url), isReleaseDownloadURL(url), !asset.name.isEmpty else { return nil }
            return ReleaseAsset(name: asset.name, downloadURL: url)
        }
        return ReleaseInfo(
            tagName: payload.tag_name,
            name: title,
            body: payload.body ?? "",
            htmlURL: pageURL,
            assets: assets,
            isPrerelease: isPrerelease,
            isDraft: payload.draft ?? false
        )
    }

    public static func parseRelease(from data: Data) throws -> ReleaseInfo {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let release = makeRelease(from: payload) else {
            throw UpdateCheckError.invalidResponse
        }
        return release
    }

    public static func parseReleaseList(from data: Data) throws -> [ReleaseInfo] {
        try parseReleasePage(from: data).releases
    }

    private static func parseReleasePage(from data: Data) throws -> (releases: [ReleaseInfo], rawCount: Int) {
        guard let payloads = try? JSONDecoder().decode([Payload].self, from: data) else {
            throw UpdateCheckError.invalidResponse
        }
        return (payloads.compactMap(makeRelease(from:)), payloads.count)
    }

    /// 判断某个解析后的版本号是否属于指定更新通道接收的标签：
    /// 正式通道仅接受无预发布后缀版本；测试通道接受正式版及 `alpha` / `beta` / `rc` 预发布，跳过其它非标准实验标签。
    public static func isEligibleVersion(_ version: SemanticVersion, for channel: UpdateChannel) -> Bool {
        switch channel {
        case .stable:
            return !version.isPrerelease
        case .beta:
            guard let first = version.prerelease.first else { return true }
            if case .alphanumeric(let stage) = first {
                return allowedPreviewStages.contains(stage.lowercased())
            }
            return false
        }
    }

    /// 从一组 Release 中选出指定通道下语义化版本号最高的一条；自动忽略草稿与非标准标签。
    public static func selectLatestRelease(from releases: [ReleaseInfo], channel: UpdateChannel) -> ReleaseInfo? {
        var best: (release: ReleaseInfo, version: SemanticVersion)?
        for release in releases {
            guard !release.isDraft else { continue }
            guard let version = release.semanticVersion else { continue }
            guard isEligibleVersion(version, for: channel) else { continue }
            if channel == .stable && release.isPreviewRelease { continue }
            if let currentBest = best {
                if version > currentBest.version
                    || (version == currentBest.version && currentBest.release.isPreviewRelease && !release.isPreviewRelease) {
                    best = (release, version)
                }
            } else {
                best = (release, version)
            }
        }
        return best?.release
    }

    /// `.sha256` 文件第一个空白字符前的十六进制摘要（忽略大小写）与 `data` 的 SHA-256 比对。
    public static func verifySHA256(data: Data, expectedFileText: String) -> Bool {
        guard let expected = expectedFileText.split(whereSeparator: \.isWhitespace).first else { return false }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return actual == expected.lowercased()
    }

    public static func compare(currentVersion: String, latest: ReleaseInfo) throws -> UpdateStatus {
        guard let current = SemanticVersion(currentVersion) else { throw UpdateCheckError.invalidVersion(currentVersion) }
        guard let newest = SemanticVersion(latest.tagName) else { throw UpdateCheckError.invalidVersion(latest.tagName) }
        return newest > current
            ? .updateAvailable(current: currentVersion, latest: latest)
            : .upToDate(current: currentVersion, latest: latest)
    }

    public static func checkLatest(
        currentVersion: String,
        channel: UpdateChannel = .stable,
        load: (URLRequest) async throws -> (Data, URLResponse) = defaultLoad
    ) async throws -> UpdateStatus {
        switch channel {
        case .stable:
            let data: Data
            do {
                data = try await fetchJSON(from: latestReleaseAPIURL, currentVersion: currentVersion, load: load)
            } catch UpdateCheckError.httpStatus(404) {
                throw UpdateCheckError.noReleaseAvailable
            }
            let release = try parseRelease(from: data)
            guard let chosen = selectLatestRelease(from: [release], channel: .stable) else {
                throw UpdateCheckError.noReleaseAvailable
            }
            return try compare(currentVersion: currentVersion, latest: chosen)

        case .beta:
            let data = try await fetchJSON(from: releasesListAPIURL, currentVersion: currentVersion, load: load)
            let page = try parseReleasePage(from: data)
            var candidates = page.releases
            // 原始分页满载（含无效条目计数）时兜底合并 /releases/latest，防止更高正式版被挤出首页。
            if page.rawCount >= releasesListPageSize {
                if let latestData = try? await fetchJSON(from: latestReleaseAPIURL, currentVersion: currentVersion, load: load),
                   let latestStable = try? parseRelease(from: latestData) {
                    candidates.append(latestStable)
                }
            }
            guard let chosen = selectLatestRelease(from: candidates, channel: .beta) else {
                throw UpdateCheckError.noReleaseAvailable
            }
            return try compare(currentVersion: currentVersion, latest: chosen)
        }
    }

    private static func fetchJSON(
        from url: URL,
        currentVersion: String,
        load: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Safarier/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await load(request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw UpdateCheckError.httpStatus(http.statusCode)
        }
        return data
    }

    /// 判断本次更新是否属于「首次从正式版切入测试版」：用于触发配置快照备份。
    public static func requiresPreBetaConfigBackup(currentVersion: String, targetRelease: ReleaseInfo) -> Bool {
        guard targetRelease.isPreviewRelease else { return false }
        guard let current = SemanticVersion(currentVersion) else { return false }
        return !current.isPrerelease
    }

    /// 临时会话：不读写 Cookie 和缓存。
    @Sendable
    public static func defaultLoad(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    /// 临时会话，重定向只跟到 GitHub 自己的 https 地址（附件会转到 `*.githubusercontent.com`）。
    public static func makeSession(configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        URLSession(configuration: configuration, delegate: UpdateRedirectPolicy(), delegateQueue: nil)
    }

    static func isGitHubURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return host == "github.com" || host == "api.github.com" || host.hasSuffix(".githubusercontent.com")
    }

    private static let repositoryPathPrefix = "/\(repositorySlug.lowercased())/"

    private static func isReleaseDownloadURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "github.com" && url.path.lowercased().hasPrefix("\(repositoryPathPrefix)releases/download/") && !url.path.contains("..")
    }

    private static func isRepositoryURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "github.com" && url.path.lowercased().hasPrefix(repositoryPathPrefix)
    }
}

/// 拒绝的重定向不跟随：调用方会拿到 3xx 响应，按 HTTP 错误处理。
private final class UpdateRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(UpdateChecker.isGitHubURL(request.url) ? request : nil)
    }
}

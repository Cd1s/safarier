import Foundation
import SafarierCore

/// A downloaded script the user has not agreed to yet.
public struct UserScriptCandidate {
    public let code: String
    public let metadata: UserScriptMetadata
    /// Where the source came from, after redirects.
    public let url: URL
    /// The installed script it would replace. That script's stored values and website permissions go over to it.
    public let replaces: SafarierUserScriptRecord?

    /// The hosts its `@require` and `@resource` files are downloaded from. They need no `@connect`.
    public var fileHosts: [String] { metadata.fileHosts(sourceURL: replaces?.sourceURL ?? url.absoluteString) }

    public var changes: UserScriptChanges? { replaces.map { UserScriptChanges(from: $0.metadata, to: metadata) } }
}

public extension UserScriptRuntime {
    /// `origin`: may be local because the user opened this very address.
    func fetchUserScript(from url: URL, allowingLocal origin: UserScriptOrigin? = nil) async throws -> UserScriptCandidate {
        let file = try await download(url, allowingLocal: origin)
        let (code, metadata) = try Self.parse(file.data, url: file.url)
        return UserScriptCandidate(code: code, metadata: metadata, url: file.url, replaces: try workspace.installedUserScript(matching: metadata))
    }

    /// The newer version of an installed script, or `nil` when there is none or its author offers no updates.
    func availableUpdate(for record: SafarierUserScriptRecord) async throws -> UserScriptCandidate? {
        guard let checkURL = record.updateCheckURL, let downloadURL = record.updateDownloadURL else { return nil }
        let origin = record.sourceURL.flatMap { URL(string: $0) }.flatMap { UserScriptOrigin($0) }
        var file = try await download(checkURL, allowingLocal: origin)
        var (code, metadata) = try Self.parse(file.data, url: file.url)
        guard UserScriptVersion.isNewer(metadata.version, than: record.version) else { return nil }
        if downloadURL != checkURL {
            file = try await download(downloadURL, allowingLocal: origin)
            (code, metadata) = try Self.parse(file.data, url: file.url)
            // The two files are published one after the other: the script itself decides.
            guard UserScriptVersion.isNewer(metadata.version, than: record.version) else { return nil }
        }
        return UserScriptCandidate(code: code, metadata: metadata, url: file.url, replaces: record)
    }

    private static func parse(_ data: Data, url: URL) throws -> (String, UserScriptMetadata) {
        guard let code = String(data: data, encoding: .utf8) else { throw UserScriptError.unreadableSource(sanitizedURLForLog(url)) }
        let name = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: ".user", with: "")
        return (code, try UserScriptParser.parse(code, fallbackName: name))
    }

    /// The answer to a top-level navigation is a userscript, not a page about one (GitHub shows `….user.js` as HTML).
    nonisolated static func isUserScript(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, let url = http.url, UserScriptRequestPolicy.isWebAddress(url),
              url.path.lowercased().hasSuffix(".user.js") else { return false }
        return !["text/html", "application/xhtml+xml"].contains(http.mimeType?.lowercased() ?? "")
    }
}

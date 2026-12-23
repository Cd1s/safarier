import Foundation
import SafarierCore

/// Prepares records for a backup without encryption.
///
/// It keeps what is known to be harmless instead of removing what is known to be secret: a field that a later version adds
/// stays out until somebody has decided about it (`CredentialFilterTests` fails until then).
///
/// An environment never loses its exit here. It keeps pointing at a proxy, node or outbound that cannot connect yet, because
/// an environment without one would use the real address of the Mac.
struct CredentialFilter {
    static let profileFields: Set<String> = [
        "id", "name", "mode", "createdAt", "languages", "timeZoneIdentifier", "followProxyLanguages", "followProxyTimeZone",
        "startupTabs", "startURL", "spi", "hideApplePayCardStatus", "proxyID", "subscriptionID", "nodeName", "customOutboundJSON",
        "bypassSystemProxy", "localNetworkInterface", "deviceModel", "allowsLocalNetworkAccess", "groupID", "isPinned",
    ]
    static let proxyFields: Set<String> = ["id", "name", "kind", "host", "port", "upstream"]
    static let subscriptionFields: Set<String> = ["id", "name", "url", "createdAt", "nodes"]
    static let groupFields: Set<String> = ["id", "name", "colorName"]
    static let bookmarkFields: Set<String> = ["id", "title", "url", "children", "addedAt"]
    static let outboundFields: Set<String> = ["type", "server", "server_port", "version", "method"]
    static let favoriteFields: Set<String> = ["title", "url", "symbol", "glyph", "glyphDesign", "background", "foreground"]
    /// Takes the place of a subscription address. The name can never be resolved.
    static let missingSubscriptionURL = "https://subscription.invalid/"

    /// Names of what lost its login, address or nodes.
    private(set) var incomplete: [String] = []
    /// Addresses that lost a part, by the name of their environment, bookmark collection or favorite.
    private(set) var shortened: [String] = []

    mutating func profile(_ profile: Profile) throws -> JSONTree {
        var didShorten = false
        func shorten(_ value: JSONTree) -> JSONTree {
            guard let text = value.text, let url = URL(string: text) else { return .null }
            let short = Self.withoutCredentials(url)
            if short != url { didShorten = true }
            return .string(short.absoluteString)
        }
        let result = try JSONTree(encoding: profile).keeping(Self.profileFields)
            .mapping("startupTabs") { tabs in
                .array((tabs.items ?? []).map { $0.keeping(["id", "url", "isEnabled"]).mapping("url", shorten) })
            }
            .mapping("startURL", shorten)
            .mapping("customOutboundJSON") { .string(Self.outbound($0.text ?? "")) }
        if didShorten { shortened.append(profile.name) }
        if profile.customOutboundJSON != nil { incomplete.append(profile.name) }
        return result
    }

    mutating func proxy(_ proxy: ProxySettings) throws -> JSONTree {
        let host = Self.host(proxy.host)
        var name = proxy.name
        // A name that was taken from a pasted proxy string.
        if name.contains("://") || name.contains("@") || proxy.username.map({ !$0.isEmpty && name.contains($0) }) == true {
            name = "\(host):\(proxy.port)"
        }
        var isIncomplete = proxy.username?.isEmpty == false
        var filtered = proxy
        filtered.name = name
        filtered.host = host
        if case .custom(let json)? = proxy.upstream {
            filtered.upstream = .custom(Self.outbound(json))
            isIncomplete = true
        }
        if isIncomplete { incomplete.append(name) }
        return try JSONTree(encoding: filtered).keeping(Self.proxyFields)
    }

    /// The address and every node of a subscription are credentials, so only the name is left. The environments still name
    /// their node, and find it when the subscription has been added again.
    mutating func subscription(_ subscription: Subscription) throws -> JSONTree {
        var filtered = subscription
        if filtered.name.contains("://") { filtered.name = String(subscription.id.uuidString.prefix(8)) }
        filtered.url = URL(string: Self.missingSubscriptionURL)!
        filtered.nodes = []
        incomplete.append(filtered.name)
        return try JSONTree(encoding: filtered).keeping(Self.subscriptionFields)
    }

    /// `owner` is what the note about shortened addresses calls the collection. Titles stay, so the page can be found again.
    mutating func bookmark(_ node: BookmarkNode, owner: String) throws -> JSONTree {
        var didShorten = false
        func filtered(_ node: BookmarkNode) -> BookmarkNode {
            var node = node
            if let url = node.url {
                let short = Self.withoutCredentials(url)
                if short != url { didShorten = true }
                node.url = short
            }
            // A page without a title of its own often has its address as one.
            if node.title.contains("://") { node.title = "" }
            node.children = node.children.map(filtered)
            return node
        }
        func known(_ tree: JSONTree) -> JSONTree {
            tree.keeping(Self.bookmarkFields).mapping("children") { .array(($0.items ?? []).map(known)) }
        }
        let result = known(try JSONTree(encoding: filtered(node)))
        if didShorten, !shortened.contains(owner) { shortened.append(owner) }
        return result
    }

    mutating func startPage(_ settings: StartPageSettings) -> StartPageSettings {
        var filtered = settings
        for index in filtered.favorites.indices {
            let short = Self.withoutCredentials(settings.favorites[index].url)
            guard short != settings.favorites[index].url else { continue }
            filtered.favorites[index].url = short
            shortened.append(settings.favorites[index].title)
        }
        return filtered
    }

    /// Where the outbound leads and which protocol it uses. What remains is still an outbound, so nothing connects directly.
    static func outbound(_ json: String) -> String {
        guard let tree = try? JSONDecoder().decode(JSONTree.self, from: Data(json.utf8)),
              case .object(let fields) = tree.keeping(outboundFields) else { return "{}" }
        let safe = fields.compactMapValues { value -> JSONTree? in
            switch value {
            case .integer: return value
            case .string(let text):
                return text.range(of: "^[A-Za-z0-9._:-]{1,253}$", options: .regularExpression) == nil ? nil : value
            default: return nil
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(JSONTree.object(safe))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// Older versions accepted `user:password@host` as a host.
    static func host(_ text: String) -> String {
        let host = text.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        return host.range(of: #"^[A-Za-z0-9._:\[\]-]{1,253}$"#, options: .regularExpression) == nil ? "proxy.invalid" : host
    }

    /// Without user name, query and fragment, and without the part of the path from the first piece that looks like a key:
    /// sign-in links, webhooks and shared documents carry their secret there.
    static func withoutCredentials(_ url: URL) -> URL {
        guard let host = url.host(percentEncoded: true), let scheme = url.scheme else { return url }
        let wrapped = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        var text = "\(scheme)://\(wrapped)" + (url.port.map { ":\($0)" } ?? "")
        for part in url.path(percentEncoded: true).split(separator: "/", omittingEmptySubsequences: false).dropFirst() {
            if looksLikeKey(part.removingPercentEncoding ?? String(part)) { text += "/"; break }
            text += "/" + part
        }
        return URL(string: text) ?? URL(string: "https://address.invalid/")!
    }

    /// Long and without the separators of words, or letters mixed with several digits.
    static func looksLikeKey(_ part: String) -> Bool {
        if part.contains("=") || part.contains(";") || part.contains("@") { return true }
        return part.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { word in
            let digits = word.filter(\.isNumber).count
            return word.count >= 32 || (word.count >= 12 && digits >= 2 && digits < word.count)
        }
    }
}

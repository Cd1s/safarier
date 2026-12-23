import Darwin
import Foundation

/// Host names as userscript rules compare them: one spelling per host, so that a rule cannot be avoided by writing the
/// same address differently (`127.1`, `0x7f.0.0.1`, `[0:0:0:0:0:0:0:1]`, upper case, a trailing dot).
public enum UserScriptHost {
    public static func canonical(_ raw: String) -> String? {
        var host = raw.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        // Percent escapes and non-ASCII letters are gone in a valid host; what is left of them is not a name we can judge.
        guard !host.isEmpty, host.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && !"%/?#@\\[]".unicodeScalars.contains($0) }) else {
            return nil
        }
        if host.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buffer)
        }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        // The same short, octal and hexadecimal forms the system resolver accepts.
        var address = in_addr()
        if inet_aton(host, &address) != 0 {
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buffer)
        }
        return host
    }

    public static func canonical(of url: URL) -> String? {
        url.host(percentEncoded: false).flatMap { canonical($0) }
    }

    /// `host` is canonical and an IP address: it has no subdomains.
    public static func isAddress(_ host: String) -> Bool {
        if host.contains(":") { return true }
        var address = in_addr()
        return inet_aton(host, &address) != 0
    }
}

/// Scheme, host and port of an address, each in one spelling.
public struct UserScriptOrigin: Equatable, Sendable {
    public let scheme: String
    public let host: String
    public let port: Int

    /// `port` 0 stands for the scheme's own port, as WebKit reports it.
    public init?(scheme: String, host: String, port: Int) {
        let scheme = scheme.lowercased()
        guard let standard = ["http": 80, "https": 443][scheme], let host = UserScriptHost.canonical(host) else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port == 0 ? standard : port
    }

    public init?(_ url: URL) {
        self.init(scheme: url.scheme ?? "", host: url.host(percentEncoded: false) ?? "", port: url.port ?? 0)
    }

    /// Always with the port, so that every origin has one spelling: `http://127.0.0.1:80`.
    public var text: String { "\(scheme)://\(host.contains(":") ? "[\(host)]" : host):\(port)" }
}

/// The hosts a userscript names in `@connect`, with Tampermonkey's meaning: a domain includes its subdomains, `self` is
/// the page's own host, and `*` only means that the user may be offered to allow every host at once.
public struct UserScriptConnectList: Equatable, Sendable {
    public let hosts: [String]
    public let declaresAll: Bool

    public init(_ values: [String]) {
        var hosts: [String] = []
        var declaresAll = false
        for value in values {
            var text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if text == "*" { declaresAll = true; continue }
            // The page's own host is always allowed.
            if text.isEmpty || text == "self" { continue }
            if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
            text = String(text.prefix { !"/?#".contains($0) })
            if text.hasPrefix("*.") { text.removeFirst(2) }
            // A port in the value is accepted and ignored; an IPv6 address has more than one colon.
            if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
                text = String(text[...end])
            } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
                text = String(text[..<colon])
            }
            // URL writes international names in their ASCII form, as request addresses have them.
            let ascii = text.contains(":") ? text : (URL(string: "http://\(text)/")?.host(percentEncoded: false) ?? text)
            if let host = UserScriptHost.canonical(ascii), !hosts.contains(host) { hosts.append(host) }
        }
        self.hosts = hosts
        self.declaresAll = declaresAll
    }

    /// `host` is canonical. Neither `self` nor `*` names a host.
    public func names(_ host: String) -> Bool {
        hosts.contains { listed in
            if listed == host { return true }
            // `@connect com` must not cover every .com name; Tampermonkey refuses top-level domains too.
            guard !UserScriptHost.isAddress(listed), listed.contains(".") || listed == "localhost" else { return false }
            return host.hasSuffix("." + listed)
        }
    }
}

/// What the user decided about one host for one script in one environment.
public enum UserScriptConnectDecision: String, Codable, Equatable, Sendable {
    case allow
    case deny
}

/// Remembered decisions, one file per environment and script next to the script's values. A decision that cannot be
/// read counts as not made: the user is asked again. The key is a host, or for a local address the origin
/// (`UserScriptOrigin.text`): there, every port is another program.
public final class UserScriptConnectStore: @unchecked Sendable {
    /// Key for "allow every host". Never covers local addresses.
    public static let allHosts = "*"

    /// `nil` keeps the decisions in memory: they name websites, and a temporary environment leaves no trace of those.
    private let baseDirectory: URL?
    private var memory: [URL: [String: UserScriptConnectDecision]] = [:]
    private let lock = NSLock()

    public init(baseDirectory: URL?) {
        self.baseDirectory = baseDirectory
    }

    private func fileURL(profileID: UUID, scriptID: UUID) -> URL {
        (baseDirectory ?? URL(fileURLWithPath: "/", isDirectory: true))
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent("\(scriptID.uuidString).connect.json")
    }

    public func decisions(profileID: UUID, scriptID: UUID) -> [String: UserScriptConnectDecision] {
        lock.lock(); defer { lock.unlock() }
        return read(profileID: profileID, scriptID: scriptID)
    }

    /// `nil` forgets the decision, so the user is asked again.
    public func set(_ decision: UserScriptConnectDecision?, host: String, profileID: UUID, scriptID: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        var all = read(profileID: profileID, scriptID: scriptID)
        all[host] = decision
        let url = fileURL(profileID: profileID, scriptID: scriptID)
        guard baseDirectory != nil else { memory[url] = all; return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(all).write(to: url, options: .atomic)
    }

    private func read(profileID: UUID, scriptID: UUID) -> [String: UserScriptConnectDecision] {
        let url = fileURL(profileID: profileID, scriptID: scriptID)
        guard baseDirectory != nil else { return memory[url] ?? [:] }
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: UserScriptConnectDecision].self, from: data)) ?? [:]
    }
}

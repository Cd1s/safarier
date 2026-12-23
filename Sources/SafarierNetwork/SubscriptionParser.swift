import Foundation
import struct Network.IPv4Address
import struct Network.IPv6Address
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SafarierCore

public enum SubscriptionParseError: Error, Equatable {
    case invalidLine(String)
    case invalidBase64
    case invalidJSON
    case invalidClash
    case unsupportedScheme(String)
    /// The subscription has no usable node, and this is why the first one is not usable.
    case rejectedNode(RejectedNode)
    /// More text than any real subscription has. The value is the limit in megabytes.
    case tooLarge(Int)
    /// The value is the limit.
    case tooManyNodes(Int)

    static let oversized = SubscriptionParseError.tooLarge(SubscriptionLimits.bytes / 1_024 / 1_024)
}

/// A node of a supported protocol that cannot be imported. It carries no credentials.
public struct RejectedNode: Equatable, Sendable {
    /// Counted from 1 among the nodes of the subscription.
    public var position: Int
    /// `nil` when the text around the name could not be told apart from credentials.
    public var name: String?
    public var type: String
    public var reason: SubscriptionNodeValidationError

    public init(position: Int, name: String?, type: String, reason: SubscriptionNodeValidationError) {
        self.position = position
        self.name = name
        self.type = type
        self.reason = reason
    }
}

/// A node that was imported without some of its settings, because the bundled sing-box cannot express them.
public struct NodeWithIgnoredSettings: Equatable, Sendable {
    /// Counted from 1 among the nodes of the subscription.
    public var position: Int
    public var name: String
    public var type: String
    /// Names of the settings, never their values.
    public var settings: [String]

    public init(position: Int, name: String, type: String, settings: [String]) {
        self.position = position
        self.name = name
        self.type = type
        self.settings = settings
    }
}

/// 解析结果：支持的节点，和因协议不支持而跳过的行（按协议名计数，如 `["hysteria2": 3]`）。
public struct SubscriptionParseResult: Equatable, Sendable {
    public var nodes: [SubscriptionNode]
    public var skippedSchemes: [String: Int]
    /// Nodes of supported protocols that are wrong or ask for something the bundled sing-box cannot do.
    public var rejected: [RejectedNode]
    /// Imported nodes that are less strict than the subscription asks for.
    public var ignored: [NodeWithIgnoredSettings]

    public init(nodes: [SubscriptionNode], skippedSchemes: [String: Int] = [:], rejected: [RejectedNode] = [],
                ignored: [NodeWithIgnoredSettings] = []) {
        self.nodes = nodes
        self.skippedSchemes = skippedSchemes
        self.rejected = rejected
        self.ignored = ignored
    }

    /// Whether the user has to be told that nodes are missing or differ from the subscription.
    public var isIncomplete: Bool { skippedCount > 0 || !rejected.isEmpty || !ignored.isEmpty }

    public var skippedCount: Int { skippedSchemes.values.reduce(0, +) }
}

/// Sorts the entries of a subscription into usable nodes, unknown protocols and rejected nodes. One bad entry never
/// affects the others.
struct SubscriptionCollector {
    private(set) var result = SubscriptionParseResult(nodes: [])
    private var position = 0
    private var firstMalformed: SubscriptionParseError?
    private var firstUnsupported: String?

    /// `node` returns `nil` for an entry that is no node, such as a selector group.
    mutating func add(name: String?, type: String, ignored: (SubscriptionNode) -> [String] = { _ in [] },
                      _ node: () throws -> SubscriptionNode?) {
        position += 1
        let type = SubscriptionLimits.displayName(type, length: 32)
        do {
            guard var node = try node() else {
                position -= 1
                return
            }
            node.name = SubscriptionLimits.displayName(node.name)
            if node.name.allSatisfy(\.isWhitespace) { node.name = node.server }
            try node.validate()
            result.nodes.append(node)
            let settings = ignored(node)
            if !settings.isEmpty {
                result.ignored.append(NodeWithIgnoredSettings(position: position, name: node.name, type: type, settings: settings))
            }
        } catch SubscriptionParseError.unsupportedScheme(let scheme) {
            let scheme = SubscriptionLimits.displayName(scheme, length: 32)
            result.skippedSchemes[scheme, default: 0] += 1
            firstUnsupported = firstUnsupported ?? scheme
        } catch let reason as SubscriptionNodeValidationError {
            reject(name: name, type: type, reason: reason, error: nil)
        } catch {
            // The name of a line that does not parse may be the second half of a password.
            reject(name: nil, type: type, reason: .malformed, error: error as? SubscriptionParseError)
        }
    }

    private mutating func reject(name: String?, type: String, reason: SubscriptionNodeValidationError, error: SubscriptionParseError?) {
        let name = name.map { SubscriptionLimits.displayName($0, length: 64) }.flatMap { $0.isEmpty ? nil : $0 }
        let node = RejectedNode(position: position, name: name, type: type, reason: reason)
        result.rejected.append(node)
        firstMalformed = firstMalformed ?? error
    }

    /// Fails only when entries were found and none of them is usable.
    func finish() throws -> SubscriptionParseResult {
        if result.nodes.isEmpty {
            if let firstMalformed { throw firstMalformed }
            if let node = result.rejected.first { throw SubscriptionParseError.rejectedNode(node) }
            if let firstUnsupported { throw SubscriptionParseError.unsupportedScheme(firstUnsupported) }
        }
        return result
    }
}

/// Parses common sing-box/Xray subscription formats into the shared node model.
public enum SubscriptionParser {
    public static func parse(_ data: Data) throws -> [SubscriptionNode] {
        guard let text = String(data: data, encoding: .utf8) else { throw SubscriptionParseError.invalidBase64 }
        return try parse(text)
    }

    public static func parse(_ content: String) throws -> [SubscriptionNode] {
        try parseResult(content).nodes
    }

    /// 机场订阅里常混着 ssr、wireguard 等还不支持的协议：这些行跳过（计数），其它节点照常导入。
    /// A line of a supported protocol that is wrong is reported in `rejected`, and the other nodes are imported. Only a
    /// subscription without any usable node fails, and so does text that is no link: then the content is something else.
    public static func parseResult(_ content: String) throws -> SubscriptionParseResult {
        try collect(content).finish()
    }

    /// Like `parseResult`, but it also returns when there is no usable node.
    static func collect(_ content: String) throws -> SubscriptionCollector {
        guard content.utf8.count <= SubscriptionLimits.bytes else { throw SubscriptionParseError.oversized }
        // 有些订阅（和 Windows 记事本存的文件）开头带 UTF-8 BOM，它不算空白，要单独去掉。
        let raw = stripBOM(content).trimmingCharacters(in: .whitespacesAndNewlines)
        if let result = try parseDocument(raw) { return result }
        let decoded = decodeBase64IfNeeded(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if decoded != raw, let result = try parseDocument(decoded) { return result }
        var lines: [String] = []
        for physicalLine in decoded.components(separatedBy: .newlines) {
            let line = physicalLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            // Shadowrocket 订阅可能带 STATUS= 流量说明，它既不是节点，也不是上一条链接的续行。
            if line.hasPrefix("STATUS=") { continue }
            if !line.contains("://"), let previous = lines.last, previous.contains("://") {
                // 粘贴时折断的链接：续行里的缩进、空格不属于 Base64 内容。
                lines[lines.count - 1] += line.filter { !$0.isWhitespace }
            } else {
                lines.append(line)
            }
        }
        guard !lines.isEmpty else { return SubscriptionCollector() }
        try SubscriptionLimits.check(entries: lines.count)

        var collector = SubscriptionCollector()
        for line in lines {
            let link = line.range(of: "://").map { line[..<$0.lowerBound] } ?? ""
            guard !link.isEmpty else { throw SubscriptionParseError.invalidLine(line) }
            let scheme = displayableScheme(link.lowercased())
            let name = line.firstIndex(of: "#").flatMap { decodedName(String(line[line.index(after: $0)...])) }
            // With an unescaped `#` in the password, its rest and the server look like the name.
            collector.add(name: name?.contains("@") == true ? nil : name, type: scheme, ignored: ignoredLinkSettings) { try parseLine(line) }
        }
        return collector
    }

    /// The format is recognized by its content. sing-box and SIP008 come first, because the Clash parser takes any JSON.
    private static func parseDocument(_ text: String) throws -> SubscriptionCollector? {
        try JSONSubscriptionParser.parseIfPresent(text) ?? ClashSubscriptionParser.parseIfPresent(text)
    }

    /// Shadowsocks 链接的前缀（小写比较）。
    static let shadowsocksPrefixes = ["ss://", "ss2022://", "shadowsocks://"]
    static let socksPrefixes = ["socks://", "socks5://", "socks5h://"]

    public static func parseLine(_ line: String) throws -> SubscriptionNode {
        // 节点名在 `#` 后面，常带空格等 URL 里不允许的字符：先切掉，主体单独解析。
        let parts = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let body = String(parts[0])
        let name = parts.count > 1 ? decodedName(String(parts[1])) : nil
        // Shadowsocks 的密码（SS2022 是 Base64 密钥）常带 `/`、`+`、`=`，多用户 EIH 还带第二个 `:`，
        // 交给 URLComponents 会把 `/` 当成路径开头、把 `:` 后面当成 password，所以单独按字符串解析。
        let lowered = body.lowercased()
        if shadowsocksPrefixes.contains(where: lowered.hasPrefix) {
            return try parseShadowsocksURI(body, name: name)
        }
        if socksPrefixes.contains(where: lowered.hasPrefix) {
            guard !hasSecondServer(line) else { throw SubscriptionParseError.invalidLine(line) }
            return try parseSocksURI(body, name: name)
        }
        if let parse = linkParsers.first(where: { lowered.hasPrefix($0.key) })?.value {
            guard !hasSecondServer(line) else { throw SubscriptionParseError.invalidLine(line) }
            return try parse(body, name)
        }
        if let schemeRange = lowered.range(of: "://") {
            let rawScheme = String(lowered[..<schemeRange.lowerBound])
            let supported = ["vless", "vmess", "trojan", "anytls"]
            if !rawScheme.isEmpty, !supported.contains(rawScheme) {
                throw SubscriptionParseError.unsupportedScheme(displayableScheme(rawScheme))
            }
        }
        // `://host` 这种没写协议的行：URL 会给出空的协议名，按写错了处理，不当成「不支持的协议」跳过。
        guard let url = URL(string: body), let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            throw SubscriptionParseError.invalidLine(line)
        }
        switch scheme {
        case "vless": return try parseVLESS(url, name: name)
        case "vmess": return try parseVMess(url, name: name)
        case "trojan": return try parseTrojan(url, name: name)
        case "anytls": return try parseAnyTLS(url, name: name)
        default: throw SubscriptionParseError.unsupportedScheme(scheme)
        }
    }

    /// The scheme is shown to the user, but the text in front of `://` can be anything, for example `alice:secret@host https`.
    private static func displayableScheme(_ text: String) -> String {
        let words = text.split(omittingEmptySubsequences: false) { !($0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0))) }
        let name = words.last.map(String.init) ?? ""
        // Words in front of a supported link: naming its scheme as unsupported would be wrong.
        let supported: [String] = ["vless://", "vmess://", "trojan://", "anytls://"] + Array(linkParsers.keys) + shadowsocksPrefixes + socksPrefixes
        return name.isEmpty || words.count > 1 && supported.contains(name + "://") ? "?" : name
    }

    /// `socks5://alice:1080#secret@proxy.example:1080` with an unescaped `#`, `/` or `?` in the password. Read by the book, the server
    /// is `alice` and the node name shows the password. An IP address cannot be a user name, so there the rest is a remark.
    private static func hasSecondServer(_ line: String) -> Bool {
        guard let scheme = line.range(of: "://") else { return false }
        let rest = line[scheme.upperBound...]
        func isDelimiter(_ character: Character) -> Bool { "/?#".contains(character) }
        guard let end = rest.firstIndex(where: isDelimiter), !rest[..<end].contains("@"),
              let (host, _) = hostAndPort(String(rest[..<end])), !isIPAddress(host), host.lowercased() != "localhost" else { return false }
        return rest[end...].split(separator: "@", omittingEmptySubsequences: false).dropFirst().contains { part in
            guard let (second, _) = hostAndPort(String(part.prefix { !isDelimiter($0) })) else { return false }
            return second.contains(".") || isIPAddress(second)
        }
    }

    /// Without this a path such as `/x@other.example:2` replaces the server, because the last `@` counts.
    /// A Base64 password with `/` stays whole: the text in front of its `/` does not end with a server.
    static func droppingPath(_ authority: String) -> String {
        guard let slash = authority.firstIndex(of: "/") else { return authority }
        let head = authority[..<slash]
        guard let at = head.lastIndex(of: "@"), hostAndPort(String(head[head.index(after: at)...])) != nil else { return authority }
        return String(head)
    }

    private static func parseVLESS(_ url: URL, name: String?) throws -> SubscriptionNode {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = serverHost(components), let port = components.port,
              let uuid = components.user, !uuid.isEmpty else {
            throw SubscriptionParseError.invalidLine(url.absoluteString)
        }
        let query = queryValues(components)
        return SubscriptionNode(
            name: name ?? host,
            type: .vless,
            server: host,
            serverPort: port,
            // URLComponents.user 已经做过一次百分号解码，不要再解第二次（否则字面的 %41 会变成 A）。
            uuid: uuid,
            tls: tlsEnabled(query),
            serverName: nonEmpty(query["sni"]) ?? nonEmpty(query["serverName"]),
            transport: nonEmpty(query["type"]) ?? nonEmpty(query["network"]),
            transportPath: nonEmpty(query["path"]),
            transportHost: nonEmpty(query["host"]),
            flow: nonEmpty(query["flow"]),
            parameters: query
        )
    }

    private static func parseTrojan(_ url: URL, name: String?) throws -> SubscriptionNode {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = serverHost(components), let port = components.port,
              let user = components.user, !user.isEmpty else {
            throw SubscriptionParseError.invalidLine(url.absoluteString)
        }
        // 密码里有 `:` 时 URLComponents 会拆成 user 和 password，拼回去；两者都已解码过，不再解第二次。
        let password = components.password.map { "\(user):\($0)" } ?? user
        let query = queryValues(components)
        return SubscriptionNode(
            name: name ?? host,
            type: .trojan,
            server: host,
            serverPort: port,
            password: password,
            tls: true,
            serverName: nonEmpty(query["sni"]) ?? nonEmpty(query["peer"]),
            transport: nonEmpty(query["type"]) ?? nonEmpty(query["network"]),
            transportPath: nonEmpty(query["path"]),
            transportHost: nonEmpty(query["host"]),
            parameters: query
        )
    }

    /// Shadowsocks / Shadowsocks 2022 的各种链接写法（前缀 `ss://`、`ss2022://`、`shadowsocks://` 都认）：
    /// - SIP002 明文：`ss://method:password@host:port`（SS2022 密钥原样或百分号编码，多用户 EIH 是 `serverKey:userKey`）；
    /// - SIP002 Base64：`ss://BASE64(method:password)@host:port`；
    /// - 旧式整串 Base64：`ss://BASE64(method:password@host:port)`；
    /// - 可带 `/?plugin=...&uot=1` 查询参数，存进 `parameters`。
    static func parseShadowsocksURI(_ body: String, name: String?) throws -> SubscriptionNode {
        let invalid = SubscriptionParseError.invalidLine(body)
        guard let prefix = shadowsocksPrefixes.first(where: body.lowercased().hasPrefix) else { throw invalid }
        var authority = String(body.dropFirst(prefix.count))
        var parameters: [String: String] = [:]
        if let question = authority.firstIndex(of: "?") {
            parameters = queryValues(String(authority[authority.index(after: question)...]))
            authority = String(authority[..<question])
        }
        while authority.hasSuffix("/") { authority.removeLast() }
        authority = droppingPath(authority)
        if !authority.contains("@") {
            let token = authority.removingPercentEncoding ?? authority
            guard let data = decodeBase64(token), let text = String(data: data, encoding: .utf8) else { throw invalid }
            authority = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // 密码里可能有 `@`：按最后一个 `@` 切。
        guard let at = authority.lastIndex(of: "@") else { throw invalid }
        let rawUserInfo = String(authority[..<at])
        guard let endpoint = hostAndPort(String(authority[authority.index(after: at)...])) else { throw invalid }
        let (host, port) = endpoint

        var userInfo = rawUserInfo.removingPercentEncoding ?? rawUserInfo
        if !userInfo.contains(":") {
            guard let data = decodeBase64(userInfo), let text = String(data: data, encoding: .utf8) else { throw invalid }
            userInfo = text
        }
        // 方法名里没有 `:`：按第一个 `:` 切，密码（含 EIH 的 `:` 和 Base64 的 `/`、`+`、`=`）原样保留。
        let split = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard split.count == 2, !split[0].isEmpty, !split[1].isEmpty else { throw invalid }
        let method = SubscriptionNode.normalizedShadowsocksMethod(split[0])
        guard SubscriptionNode.supportedShadowsocksMethods.contains(method) else { throw invalid }
        let server = try readShadowTLS(from: &parameters, server: (host, port))
        return SubscriptionNode(
            name: name ?? host,
            type: .shadowsocks,
            server: server.0,
            serverPort: server.1,
            password: normalizedShadowsocksPassword(split[1], method: method),
            method: method,
            parameters: parameters
        )
    }

    /// SS2022（`2022-blake3-*`）的密钥是 Base64，sing-box 只认标准写法（`+`、`/`、带 `=` 补齐），
    /// 链接里常见的 URL-safe（`-`、`_`）或省略 `=` 的写法会报 `decode key: illegal base64 data`。
    /// 把每一段密钥（EIH 是 `serverKey:userKey`）解码再按标准 Base64 编回去；解不开的段原样保留（交给 sing-box 报错）。
    /// 其它加密方式的密码是普通字符串，不动。
    public static func normalizedShadowsocksPassword(_ password: String, method: String) -> String {
        guard method.lowercased().hasPrefix("2022-blake3-") else { return password }
        return password.split(separator: ":", omittingEmptySubsequences: false).map { part -> String in
            guard let data = decodeBase64(String(part)), !data.isEmpty else { return String(part) }
            return data.base64EncodedString()
        }.joined(separator: ":")
    }

    /// `host:port` 或 `[IPv6]:port`；IPv6 去掉方括号。
    static func hostAndPort(_ value: String) -> (String, Int)? {
        let host: String, portText: Substring
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]"), value[value.index(after: close)...].hasPrefix(":") else { return nil }
            host = String(value[value.index(after: value.startIndex)..<close])
            portText = value[value.index(close, offsetBy: 2)...]
        } else {
            guard let colon = value.lastIndex(of: ":") else { return nil }
            host = String(value[..<colon])
            portText = value[value.index(after: colon)...]
        }
        // `Int` also accepts `+443`.
        guard !host.isEmpty, value.hasPrefix("[") ? isIPAddress(host) : !host.contains(where: { $0.isWhitespace || ":/@?#[]".contains($0) }),
              portText.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let port = Int(portText), (1...65535).contains(port) else { return nil }
        return (host, port)
    }

    /// Accepts a zone such as `fe80::1%en0`.
    private static func isIPAddress(_ text: String) -> Bool {
        let address = text.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
        return IPv4Address(text) != nil && text.split(separator: ".").count == 4 || IPv6Address(address) != nil
    }

    /// `a=1&b=%3B`：值做百分号解码（不把 `+` 当空格，SIP002 的 plugin 参数用百分号编码）。
    /// 同一个 key 出现多次时取第一个，和其它协议（URLComponents）一致。
    static func queryValues(_ query: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard let key = kv[0].removingPercentEncoding, !key.isEmpty, kv.count == 2, out[key] == nil else { continue }
            out[key] = kv[1].removingPercentEncoding ?? kv[1]
        }
        return out
    }

    /// 支持明文、仅认证 Base64，以及 Shadowrocket 的整段 Base64。
    /// 不经 URLComponents，避免把 Base64 的 `/` 当路径、漏掉编码在内部的端口。
    static func parseSocksURI(_ body: String, name: String?) throws -> SubscriptionNode {
        let invalid = SubscriptionParseError.invalidLine(body)
        guard let prefix = socksPrefixes.first(where: body.lowercased().hasPrefix) else { throw invalid }
        var authority = String(body.dropFirst(prefix.count))
        var parameters: [String: String] = [:]
        if let question = authority.firstIndex(of: "?") {
            parameters = queryValues(String(authority[authority.index(after: question)...]))
            authority = String(authority[..<question])
        }
        authority = droppingPath(authority)
        var decodedAuthority = false
        if !authority.contains("@"), socksEndpoint(authority) == nil {
            let token = authority.removingPercentEncoding ?? authority
            guard let data = decodeBase64(token), let text = String(data: data, encoding: .utf8) else { throw invalid }
            authority = text.trimmingCharacters(in: .whitespacesAndNewlines)
            decodedAuthority = true
        }
        var username: String?
        var password: String?
        var endpointText = authority
        if let at = authority.lastIndex(of: "@") {
            endpointText = String(authority[authority.index(after: at)...])
            var userInfo = String(authority[..<at])
            var percentDecode = !decodedAuthority
            if !userInfo.contains(":"), !decodedAuthority {
                let token = userInfo.removingPercentEncoding ?? userInfo
                if let data = decodeBase64(token), let text = String(data: data, encoding: .utf8), text.contains(":") {
                    userInfo = text
                    percentDecode = false
                }
            }
            // 明文先按第一个冒号拆分，再分别解码；密码中的冒号和 @ 原样保留。
            // Base64 内的认证已经是原始文本，不能再把字面的 %41 等二次解释。
            let parts = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let credentials = parts.map { percentDecode ? ($0.removingPercentEncoding ?? $0) : $0 }
            username = credentials[0].isEmpty ? nil : credentials[0]
            password = credentials.count > 1 && !credentials[1].isEmpty ? credentials[1] : nil
        }
        guard let (host, port) = socksEndpoint(endpointText) else { throw invalid }
        return SubscriptionNode(
            name: name ?? nonEmpty(parameters["remarks"]) ?? nonEmpty(parameters["remark"]) ?? host,
            type: .socks,
            server: host,
            serverPort: port,
            username: username,
            password: password,
            parameters: parameters
        )
    }

    private static func socksEndpoint(_ value: String) -> (String, Int)? {
        let endpoint = value.hasSuffix("/") ? String(value.dropLast()) : value
        return hostAndPort(endpoint)
    }

    /// `anytls://password@host:port?sni=example.com&insecure=1`。AnyTLS 总是走 TLS。
    private static func parseAnyTLS(_ url: URL, name: String?) throws -> SubscriptionNode {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = serverHost(components), let port = components.port,
              let user = components.user, !user.isEmpty else {
            throw SubscriptionParseError.invalidLine(url.absoluteString)
        }
        // 密码里有 `:` 时 URLComponents 会把它拆成 user 和 password，这里拼回去。
        let password = components.password.map { "\(user):\($0)" } ?? user
        let query = queryValues(components)
        return SubscriptionNode(
            name: name ?? host,
            type: .anytls,
            server: host,
            serverPort: port,
            password: password,
            tls: true,
            serverName: nonEmpty(query["sni"]) ?? nonEmpty(query["peer"]) ?? nonEmpty(query["serverName"]),
            parameters: query
        )
    }

    private static func parseVMess(_ url: URL, name fragmentName: String?) throws -> SubscriptionNode {
        let token = String(url.absoluteString.dropFirst("vmess://".count))
        guard let data = decodeBase64(token),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let host = (nonEmpty(object["add"] as? String) ?? nonEmpty(object["host"] as? String)).map(\.withoutIPv6Brackets),
              let port = intValue(object["port"]),
              let uuid = (object["id"] as? String) ?? (object["uuid"] as? String) else {
            throw SubscriptionParseError.invalidJSON
        }
        let network = nonEmpty(object["net"] as? String) ?? nonEmpty(object["network"] as? String)
        let tls = ((object["tls"] as? String)?.lowercased() == "tls") || (object["tls"] as? Bool == true)
        let name = nonEmpty(object["ps"] as? String) ?? fragmentName ?? host
        return SubscriptionNode(
            name: name,
            type: .vmess,
            server: host,
            serverPort: port,
            uuid: uuid,
            method: object["scy"] as? String,
            tls: tls,
            serverName: nonEmpty(object["sni"] as? String) ?? nonEmpty(object["host"] as? String),
            transport: network,
            transportPath: nonEmpty(object["path"] as? String),
            transportHost: nonEmpty(object["host"] as? String),
            alterID: intValue(object["aid"]),
            parameters: object.reduce(into: [:]) { result, item in
                if let value = item.value as? String { result[item.key] = value }
            }
        )
    }

    /// 同一个 key 出现多次（`sni=a&sni=b`）时取第一个；`uniqueKeysWithValues` 遇到重复 key 会直接崩溃。
    private static func queryValues(_ components: URLComponents) -> [String: String] {
        Dictionary((components.queryItems ?? []).compactMap { item in
            guard let value = item.value else { return nil }
            return (item.name, value)
        }, uniquingKeysWith: { first, _ in first })
    }

    /// IPv6 主机在 URL 里带方括号（`[2001:db8::1]`），sing-box 要的是不带括号的地址。
    private static func serverHost(_ components: URLComponents) -> String? {
        guard let host = components.host, !host.isEmpty else { return nil }
        return host.withoutIPv6Brackets
    }

    private static func tlsEnabled(_ query: [String: String]) -> Bool {
        let security = (query["security"] ?? query["tls"] ?? "").lowercased()
        return security == "tls" || security == "reality" || security == "1" || security == "true"
    }

    private static func decodedName(_ fragment: String) -> String? {
        let name = (fragment.removingPercentEncoding ?? fragment).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func decodeBase64IfNeeded(_ value: String) -> String {
        guard let data = decodeBase64(stripBOM(value)), let text = String(data: data, encoding: .utf8),
              case let content = stripBOM(text).trimmingCharacters(in: .whitespacesAndNewlines),
              text.contains("://") || ClashSubscriptionParser.looksLikeClash(content) || JSONSubscriptionParser.looksLikeJSON(content) else {
            return value
        }
        return stripBOM(text)
    }

    /// 去掉开头的 UTF-8 BOM（U+FEFF）。
    static func stripBOM(_ text: String) -> String {
        text.unicodeScalars.first == "\u{FEFF}" ? String(text.unicodeScalars.dropFirst()) : text
    }

    /// 去掉首尾空白后非空才返回：`sni=&serverName=a.example` 这种空参数不挡住后面的备用字段。
    static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    static func decodeBase64(_ value: String) -> Data? {
        // 按 76 列折行的 Base64 订阅很常见：先去掉所有空白和换行。
        var normalized = value.components(separatedBy: .whitespacesAndNewlines).joined()
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        normalized += String(repeating: "=", count: (4 - normalized.count % 4) % 4)
        return Data(base64Encoded: normalized)
    }
}

public enum SubscriptionFetchError: Error, Equatable {
    case invalidHTTPStatus(Int)
}

public struct SubscriptionFetcher: Sendable {
    public var timeout: TimeInterval
    private let maximumBytes: Int
    private let session: URLSession
    private let directSession: URLSession

    public init(timeout: TimeInterval = 30) {
        self.init(timeout: timeout, session: .shared, directSession: Self.directFallbackSession)
    }

    init(timeout: TimeInterval = 30, maximumBytes: Int = SubscriptionLimits.bytes, session: URLSession, directSession: URLSession) {
        self.timeout = timeout
        self.maximumBytes = maximumBytes
        self.session = session
        self.directSession = directSession
    }

    private static let directFallbackSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    public func fetch(from url: URL) async throws -> [SubscriptionNode] {
        try await fetchResult(from: url).nodes
    }

    /// 和 `fetch` 一样，另外带回跳过了哪些不支持的协议。
    public func fetchResult(from url: URL) async throws -> SubscriptionParseResult {
        if url.scheme?.lowercased() == "file" {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
            guard data.count <= maximumBytes else { throw SubscriptionParseError.oversized }
            return try Self.parse(data)
        }
        let download = try await download(from: url, userAgent: "Shadowrocket")
        let collector = try Self.collect(download.data)
        let result = collector.result
        // Links that cannot be used, for example because of a pinned certificate, may still work in the Clash format.
        guard result.rejected.contains(where: { Self.hasClashAlternative($0.type) }) else { return try collector.finish() }
        do {
            let complete = try await fetchClash(from: url, directly: download.directly)
            // 格式切换必须补齐节点，并保留原来可用节点的名称和连接身份，避免已有环境失去绑定。
            guard complete.nodes.count > result.nodes.count,
                  complete.skippedCount + complete.rejected.count < result.skippedCount + result.rejected.count,
                  result.nodes.allSatisfy({ original in
                      complete.nodes.contains {
                          $0.name == original.name && $0.type == original.type && $0.server == original.server &&
                          $0.serverPort == original.serverPort && $0.uuid == original.uuid &&
                          $0.username == original.username && $0.password == original.password
                      }
                  }) else { return try collector.finish() }
            return complete
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
            try Task.checkCancellation()
            // 服务商不支持格式协商时，仍保留第一次已经取得的可用节点和跳过说明。
            return try collector.finish()
        }
    }

    private static func hasClashAlternative(_ scheme: String) -> Bool {
        ["hysteria2", "hy2"].contains(scheme)
    }

    private func fetchClash(from url: URL, directly: Bool) async throws -> SubscriptionParseResult {
        let download = try await download(from: url, userAgent: "ClashMeta", directly: directly)
        return try Self.parse(download.data)
    }

    private func download(from url: URL, userAgent: String, directly: Bool = false) async throws -> (data: Data, directly: Bool) {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        try Task.checkCancellation()
        var usedDirectly = directly
        var (body, response) = try await self.body(of: request, in: directly ? directSession : session)
        if !directly, (response as? HTTPURLResponse)?.statusCode == 403 {
            // 系统代理出口可能被订阅站拦截；只对订阅下载直连重试一次，不用于环境浏览。
            try Task.checkCancellation()
            (body, response) = try await self.body(of: request, in: directSession)
            usedDirectly = true
        }
        if let response = response as? HTTPURLResponse, !(200...299).contains(response.statusCode) {
            throw SubscriptionFetchError.invalidHTTPStatus(response.statusCode)
        }
        return (body, usedDirectly)
    }

    /// Stops as soon as the server sends too much, instead of keeping all of it in memory first.
    private func body(of request: URLRequest, in session: URLSession) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        // The text of an error page is not needed.
        if let response = response as? HTTPURLResponse, !(200...299).contains(response.statusCode) {
            bytes.task.cancel()
            return (Data(), response)
        }
        var body: [UInt8] = []
        body.reserveCapacity(min(maximumBytes, max(0, Int(clamping: response.expectedContentLength))))
        for try await byte in bytes {
            guard body.count < maximumBytes else {
                bytes.task.cancel()
                throw SubscriptionParseError.oversized
            }
            body.append(byte)
        }
        return (Data(body), response)
    }

    private static func parse(_ data: Data) throws -> SubscriptionParseResult {
        try collect(data).finish()
    }

    private static func collect(_ data: Data) throws -> SubscriptionCollector {
        try Task.checkCancellation()
        guard let text = String(data: data, encoding: .utf8) else { throw SubscriptionParseError.invalidBase64 }
        return try SubscriptionParser.collect(text)
    }
}

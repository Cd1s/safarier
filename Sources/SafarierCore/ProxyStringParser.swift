import Darwin
import Foundation

/// 解析粘贴到服务器栏的完整代理字符串（如 `ip:端口:用户名:密码`、`socks5://user:pass@host:port#备注` 等）。
public struct ParsedProxyString: Equatable, Sendable {
    public var kind: ProxyKind?
    public var host: String
    public var port: Int
    public var username: String?
    public var password: String?
    public var suggestedName: String?

    public init(
        kind: ProxyKind? = nil,
        host: String,
        port: Int,
        username: String? = nil,
        password: String? = nil,
        suggestedName: String? = nil
    ) {
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.suggestedName = suggestedName
    }

    /// 自动命名：优先采用 URL 锚点备注，其次生成 `协议 · 主机`。
    public func defaultDisplayName(fallbackKind: ProxyKind) -> String {
        if let suggested = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines), !suggested.isEmpty {
            return suggested
        }
        let effectiveKind = kind ?? fallbackKind
        let prefix = effectiveKind == .socks5 ? "SOCKS5" : "HTTP"
        return "\(prefix) · \(host)"
    }
}

/// 多行批量粘贴时的单行解析结果。
public struct BatchProxyParseLine: Equatable, Identifiable, Sendable {
    public let id: Int
    public let rawLine: String
    public let parsed: ParsedProxyString?

    public init(lineNumber: Int, rawLine: String, parsed: ParsedProxyString?) {
        self.id = lineNumber
        self.rawLine = rawLine
        self.parsed = parsed
    }

    public var lineNumber: Int { id }
}

public enum ProxyStringParser {
    /// 解析常见代理格式；普通域名或裸 IPv6 地址返回 `nil`。
    public static func parse(_ raw: String) -> ParsedProxyString? {
        let trimmed = stripLeadingBOM(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("#"),
              !trimmed.contains(where: \.isNewline) else {
            return nil
        }

        if trimmed.contains("://") {
            return parseURL(trimmed)
        }
        if let atIndex = trimmed.lastIndex(of: "@") {
            let userInfo = String(trimmed[..<atIndex])
            let endpoint = String(trimmed[trimmed.index(after: atIndex)...])
            // 若 `@` 右侧是合法 `host:port`，则优先按 `user[:pass]@host:port` 解析（在 `@` 左侧按第一个冒号拆
            // 用户名与密码，兼容密码含多个冒号如 `alice:p:a:s:s@198.51.100.10:1080`）。
            // 若左侧首段明显像主机地址，且满足以下任一条件，则改走 `host:port:user:pass` 四段式：
            // 1. `@` 右侧解析出的主机并不像真实主机（如 `192.0.2.10:8080:alice:p@ss:1234` 中 `ss` 并非主机）；
            // 2. 四段式拆分把 `@` 归入用户名而非密码（如 `192.0.2.10:8080:alice@example.com:1234`）。
            if let atParsed = parseUserInfoAndEndpoint(userInfo: userInfo, endpoint: endpoint, kind: nil) {
                let firstSegment = leadingHostCandidate(in: userInfo)
                if looksLikeHost(firstSegment),
                   let colonParsed = parseColonDelimited(trimmed),
                   colonParsed.username != nil,
                   looksLikeHost(colonParsed.host),
                   (!looksLikeHost(atParsed.host) || colonParsed.password?.contains("@") != true) {
                    return colonParsed
                }
                return atParsed
            }
            if let colonParsed = parseColonDelimited(trimmed), colonParsed.username != nil {
                return colonParsed
            }
            return nil
        }
        return parseColonDelimited(trimmed)
    }

    /// 供文本框 `onChange` 使用：逐字追加 `host:port` 时不打断输入，粘贴或含认证/协议头时立即填充。
    public static func parseForAutoFill(oldValue: String, newValue: String) -> ParsedProxyString? {
        guard let parsed = parse(newValue) else { return nil }
        let isSingleCharAppend = newValue.count == oldValue.count + 1 && newValue.hasPrefix(oldValue)
        if isSingleCharAppend && parsed.username == nil && parsed.kind == nil {
            return nil
        }
        return parsed
    }

    /// 逐行解析批量粘贴的代理列表，剥离首部 UTF-8 BOM、规范 CRLF/CR 换行、忽略空白行与 `#` 注释行并保留真实物理行号。
    public static func parseBatch(_ raw: String) -> [BatchProxyParseLine] {
        var results: [BatchProxyParseLine] = []
        let lines = splitPhysicalLines(stripLeadingBOM(raw))
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            results.append(BatchProxyParseLine(lineNumber: index + 1, rawLine: trimmed, parsed: parse(trimmed)))
        }
        return results
    }

    private static func stripLeadingBOM(_ text: String) -> String {
        var result = text
        while result.hasPrefix("\u{FEFF}") {
            result.removeFirst()
        }
        return result
    }

    private static func splitPhysicalLines(_ text: String) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{0085}", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func parseURL(_ text: String) -> ParsedProxyString? {
        guard let schemeEnd = text.range(of: "://") else { return nil }
        let scheme = text[..<schemeEnd.lowerBound].lowercased()
        let kind: ProxyKind?
        switch scheme {
        case "socks5", "socks5h", "socks":
            kind = .socks5
        case "http", "https":
            kind = .httpConnect
        default:
            return nil
        }

        let rest = String(text[schemeEnd.upperBound...])

        // 1. 先定位第一个 `/`, `?`, `#` 之前的严格 RFC 权限段 `authoritySegment`。
        let firstDelimiter = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
        let authorityEnd = firstDelimiter ?? rest.endIndex
        let authoritySegment = String(rest[..<authorityEnd])

        // 2. 先在严格权限段内倒序匹配 `@`，确保 fragment/query 中的 `@word:digits`（如 `#HK@v1:2`）无法劫持主机。
        if let parsed = parseURLWithUserInfo(
            in: rest,
            searchRange: rest.startIndex..<authorityEnd,
            kind: kind,
            requireHostLike: false
        ) {
            return parsed
        }

        // 3. 若权限段无合法 `@`，检查权限段本身是否为明确的无认证 `host:port`（IPv4/IPv6/localhost/含点域名），
        //    命中后直接返回，确保 `socks5://198.51.100.2:1080#HK@node:1` 不被 fragment 中的 `@` 劫持。
        let rawFragment = extractRawFragment(from: rest)
        let plainHostPort: (host: String, port: Int)?
        if let parsedHostPort = parseHostPort(authoritySegment), parsedHostPort.trailing.isEmpty {
            plainHostPort = (parsedHostPort.host, parsedHostPort.port)
        } else {
            plainHostPort = nil
        }
        if let plainHostPort, looksLikeHost(plainHostPort.host) {
            var parsed = ParsedProxyString(kind: kind, host: plainHostPort.host, port: plainHostPort.port)
            parsed.suggestedName = sanitizeSuggestedName(rawFragment: rawFragment, for: parsed)
            return parsed
        }

        // 4. 兜底扫描：兼容密码中含未转义 `?`/`#`/`/` 的认证 URL，并强制要求 `@` 后的 host 满足 `looksLikeHost`，
        //    避免 fragment 中的 `#HK@v1:2` 劫持真实代理主机。优先扫描首个 `/` 之前，再放宽到全串。
        if firstDelimiter != nil {
            let firstSlash = rest.firstIndex(of: "/")
            let beforeSlashEnd = firstSlash ?? rest.endIndex
            if beforeSlashEnd > authorityEnd,
               let parsed = parseURLWithUserInfo(
                   in: rest,
                   searchRange: rest.startIndex..<beforeSlashEnd,
                   kind: kind,
                   requireHostLike: true
               ) {
                return parsed
            }
            if firstSlash != nil,
               let parsed = parseURLWithUserInfo(
                   in: rest,
                   searchRange: rest.startIndex..<rest.endIndex,
                   kind: kind,
                   requireHostLike: true
               ) {
                return parsed
            }
        }

        // 5. 若全串不含 `@`：
        //    - 权限段为单标签无认证 `host:port`（如 `http://intranet:8080`）直接返回；
        //    - 或权限段为带协议头的四段式 `scheme://host:port:user:pass`（如 `socks5://192.0.2.10:1080:alice:secret`），
        //      保留与旧版一致的兼容支持；
        //    - 若全串含 `@`（例如密码含 `#` 且主机缺少端口的损坏 URI），拒绝解析以防误拆密码。
        if !rest.contains("@") {
            if let plainHostPort {
                var parsed = ParsedProxyString(kind: kind, host: plainHostPort.host, port: plainHostPort.port)
                parsed.suggestedName = sanitizeSuggestedName(rawFragment: rawFragment, for: parsed)
                return parsed
            }
            if var colonParsed = parseColonDelimited(authoritySegment), colonParsed.username != nil {
                colonParsed.kind = kind
                colonParsed.suggestedName = sanitizeSuggestedName(rawFragment: rawFragment, for: colonParsed)
                return colonParsed
            }
        }
        return nil
    }

    private static func parseURLWithUserInfo(
        in rest: String,
        searchRange: Range<String.Index>,
        kind: ProxyKind?,
        requireHostLike: Bool
    ) -> ParsedProxyString? {
        for index in rest[searchRange].indices.reversed() where rest[index] == "@" {
            let candidateUserInfo = String(rest[..<index])
            let afterAt = String(rest[rest.index(after: index)...])
            let endpoint = authorityPrefix(of: afterAt)
            guard var parsed = parseUserInfoAndEndpoint(
                userInfo: candidateUserInfo,
                endpoint: endpoint,
                kind: kind,
                percentDecodeUserInfo: true
            ) else {
                continue
            }
            if requireHostLike && !looksLikeHost(parsed.host) {
                continue
            }
            let rawFragment = extractRawFragment(from: afterAt)
            parsed.suggestedName = sanitizeSuggestedName(rawFragment: rawFragment, for: parsed)
            return parsed
        }
        return nil
    }

    /// 截断路径、查询参数或备注锚点，仅保留 `host:port`（或四段式）前缀。
    private static func authorityPrefix(of text: String) -> String {
        if let boundary = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            return String(text[..<boundary])
        }
        return text
    }

    private static func extractRawFragment(from text: String) -> String? {
        guard let hashIndex = text.firstIndex(of: "#") else { return nil }
        return String(text[text.index(after: hashIndex)...])
    }

    /// 兜底净化 `suggestedName`：若备注解码失败，或结果与密码相同/包含密码原文（非空密码长度 >= 3 时），回退为 `host:port`。
    private static func sanitizeSuggestedName(rawFragment: String?, for parsed: ParsedProxyString) -> String? {
        guard let rawFragment else { return nil }
        let trimmedRaw = rawFragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else { return nil }
        guard let decodedRaw = rawFragment.removingPercentEncoding else {
            return "\(parsed.host):\(parsed.port)"
        }
        let candidate = decodedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }
        if let password = parsed.password, !password.isEmpty {
            let leaksPassword = candidate == password || (password.count >= 3 && candidate.contains(password))
            if leaksPassword {
                return "\(parsed.host):\(parsed.port)"
            }
        }
        return candidate
    }

    private static func parseUserInfoAndEndpoint(
        userInfo: String,
        endpoint: String,
        kind: ProxyKind?,
        percentDecodeUserInfo: Bool = false
    ) -> ParsedProxyString? {
        guard let (host, port, trailing) = parseHostPort(endpoint), trailing.isEmpty else { return nil }
        let (rawUser, rawPass) = splitFirstColon(userInfo)
        let user = percentDecodeUserInfo ? (rawUser.removingPercentEncoding ?? rawUser) : rawUser
        let pass = rawPass.map { percentDecodeUserInfo ? ($0.removingPercentEncoding ?? $0) : $0 }
        guard !user.isEmpty else { return nil }
        return ParsedProxyString(
            kind: kind,
            host: host,
            port: port,
            username: user,
            password: pass
        )
    }

    private static func parseColonDelimited(_ text: String) -> ParsedProxyString? {
        if isBareIPv6(text) { return nil }
        guard let (host, port, trailing) = parseHostPort(text) else { return nil }
        if trailing.isEmpty {
            return ParsedProxyString(host: host, port: port)
        }
        // trailing 形如 "username" 或 "username:password"（支持全角冒号分隔）
        let (user, pass) = splitFirstColon(trailing)
        guard !user.isEmpty else { return nil }
        return ParsedProxyString(
            host: host,
            port: port,
            username: user,
            password: pass
        )
    }

    /// 解析 `[ipv6]:port[:rest]` 或 `host:port[:rest]`（支持半角 `:` 与全角 `：`）。
    private static func parseHostPort(_ text: String) -> (host: String, port: Int, trailing: String)? {
        if text.hasPrefix("[") {
            guard let closeBracket = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex)..<closeBracket])
            let afterBracket = text[text.index(after: closeBracket)...]
            guard let first = afterBracket.first, first == ":" || first == "：" else { return nil }
            let afterColon = String(afterBracket.dropFirst())
            let (portString, trailing) = splitFirstColon(afterColon)
            guard isBareIPv6(host), let port = parsePort(portString) else { return nil }
            return (host, port, trailing ?? "")
        }

        let (host, afterHost) = splitFirstColon(text)
        guard let afterHost, isValidHost(host) else { return nil }
        let (portString, trailing) = splitFirstColon(afterHost)
        guard let port = parsePort(portString) else { return nil }
        return (host, port, trailing ?? "")
    }

    /// 校验普通主机名或 IPv4：只允许 ASCII 主机名字符（字母、数字、`.`、`-`、`_`），拒绝空格、中文与 URL 分隔符。
    private static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        if isIPv4(host) { return true }
        return host.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (
                (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "." || scalar == "-" || scalar == "_"
            )
        }
    }

    /// 提取无 scheme 字符串 `@` 左侧的首段主机候选：对 `[ipv6]` 保留完整方括号段，避免被 IPv6 内部冒号截断。
    private static func leadingHostCandidate(in text: String) -> String {
        if text.hasPrefix("["), let closeBracket = text.firstIndex(of: "]") {
            return String(text[...closeBracket])
        }
        return splitFirstColon(text).0
    }

    /// 判断一段文本是否明显像主机地址（IPv4、带括号或裸 IPv6、`localhost` 或含点域名），用于消歧含 `@` 的凭据与 URL 边界。
    private static func looksLikeHost(_ segment: String) -> Bool {
        if segment.hasPrefix("["), segment.hasSuffix("]") {
            let inner = String(segment.dropFirst().dropLast())
            return isBareIPv6(inner)
        }
        if isBareIPv6(segment) {
            return true
        }
        guard isValidHost(segment) else { return false }
        let lower = segment.lowercased()
        return lower == "localhost" || isIPv4(lower) || lower.contains(".")
    }

    private static func isIPv4(_ text: String) -> Bool {
        var addr = in_addr()
        return text.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
    }

    private static func splitFirstColon(_ text: String) -> (String, String?) {
        guard let index = text.firstIndex(where: { $0 == ":" || $0 == "：" }) else {
            return (text, nil)
        }
        return (String(text[..<index]), String(text[text.index(after: index)...]))
    }

    private static func parsePort(_ text: String) -> Int? {
        guard !text.isEmpty, text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber),
              let port = Int(text), (1...65535).contains(port) else {
            return nil
        }
        return port
    }

    private static func isBareIPv6(_ text: String) -> Bool {
        var addr = in6_addr()
        return text.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }
}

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

    /// `host:port`, with the brackets an IPv6 address needs to be readable.
    public var endpoint: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

/// Why a line is not a usable proxy. The cases carry no text from the line, so a message built from them cannot show a password.
public enum ProxyParseFailure: Error, Equatable, Sendable {
    case unrecognized
    case tooLong
    /// The scheme matched `[A-Za-z][A-Za-z0-9+.-]*`.
    case unsupportedScheme(String)
    case invalidHost
    case unbracketedIPv6
    case missingPort
    case invalidPort
    case emptyUsername
    case missingPassword
    case ambiguousHost
    case ambiguousComma
    case multipleProxies
    case tooManyColumns
}

/// 多行批量粘贴时的单行解析结果。
///
/// The original text is deliberately not kept: it holds the password, and a preview must never show it.
public struct BatchProxyParseLine: Equatable, Identifiable, Sendable {
    public let id: Int
    public let parsed: ParsedProxyString?
    /// Set when the line cannot be imported. `parsed` may still be there, for example when only the password is missing.
    public let failure: ProxyParseFailure?

    public init(lineNumber: Int, parsed: ParsedProxyString?, failure: ProxyParseFailure?) {
        self.id = lineNumber
        self.parsed = parsed
        self.failure = failure
    }

    public var lineNumber: Int { id }
}

/// Reads the proxy notations people paste.
///
/// One proxy, `parse`:
/// - `host:port`, `host:port:user:pass`, `user:pass@host:port`, each with an optional `scheme://` in front.
///   IPv6 addresses need brackets.
/// - `scheme://user:pass@host:port` is a URL: user and password are percent-decoded. All other notations are taken literally,
///   so `%23` there is three characters.
/// - `#name` behind the port is a remark. Without a scheme, a `#` in `host:port:user:pass` belongs to the password.
///
/// When a line can be read in two ways, the reading with the more specific host wins: IP address or `localhost`, then a name with
/// a dot, then a single label. Equal hosts are an error. Guessing would send the credentials to the wrong server.
///
/// A list, `parseBatch`, also takes columns separated by tabs, commas or spaces:
/// `[scheme] host port [user pass] [label]`, `proxy [label]` and `label proxy`. A space ends the credentials there; a password with
/// a space needs the `user:pass@host:port` notation.
public enum ProxyStringParser {
    /// Longer than any real proxy. Keeps a pasted blob from being scanned again on every keystroke.
    static let maxLineBytes = 4096

    private typealias Outcome = Result<ParsedProxyString, ProxyParseFailure>

    /// 解析常见代理格式；普通域名或裸 IPv6 地址返回 `nil`。
    public static func parse(_ raw: String) -> ParsedProxyString? {
        let trimmed = trim(raw)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.contains(where: \.isNewline) else { return nil }
        return try? resolve(trimmed).get().parsed
    }

    /// For a text field's `onChange`: fills in on paste only. A keystroke never counts, because the text parses as soon as the
    /// first port digit is typed and the remaining digits would then land in the host field.
    public static func parseForAutoFill(oldValue: String, newValue: String) -> ParsedProxyString? {
        let old = Array(oldValue), new = Array(newValue)
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        guard new.count - prefix - suffix > 1 else { return nil }
        return parse(newValue)
    }

    /// 逐行解析批量粘贴的代理列表，剥离首部 UTF-8 BOM、规范 CRLF/CR 换行、忽略空白行与 `#` 注释行并保留真实物理行号。
    public static func parseBatch(_ raw: String) -> [BatchProxyParseLine] {
        var results: [BatchProxyParseLine] = []
        for (index, physicalLine) in physicalLines(raw).enumerated() {
            let line = trim(physicalLine)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            switch parseBatchLine(line) {
            case .success(let parsed):
                results.append(BatchProxyParseLine(lineNumber: index + 1, parsed: parsed, failure: credentialFailure(parsed)))
            case .failure(let failure):
                results.append(BatchProxyParseLine(lineNumber: index + 1, parsed: nil, failure: failure))
            }
        }
        return results
    }

    /// The lines `parseBatch` numbers from 1.
    public static func physicalLines(_ text: String) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{0085}", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// Byte order marks and zero-width characters are invisible in the text field but would make the host invalid.
    private static let ignorable = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{FEFF}\u{200B}\u{200E}\u{200F}\u{2060}"))

    private static func trim(_ text: String) -> String { text.trimmingCharacters(in: ignorable) }

    private static func credentialFailure(_ parsed: ParsedProxyString) -> ProxyParseFailure? {
        guard let username = parsed.username else { return nil }
        if trim(username).isEmpty { return .emptyUsername }
        return parsed.password?.isEmpty == false ? nil : .missingPassword
    }

    // MARK: - One proxy

    private enum Form { case plain, fourPart, userInfo }

    private struct Reading {
        var parsed: ParsedProxyString
        var form: Form
    }

    /// How sure we can be that a text is a server address rather than a user name or a piece of a password.
    private static func rank(_ host: String) -> Int {
        if isIPv4(host) || isIPv6(host) || host.lowercased() == "localhost" { return 2 }
        return host.contains(".") ? 1 : 0
    }

    private static func resolve(_ text: String) -> Result<Reading, ProxyParseFailure> {
        guard text.utf8.count <= maxLineBytes else { return .failure(.tooLong) }
        guard let (scheme, rest) = splitScheme(text) else { return resolve(text, kind: nil, isURL: false) }
        guard let kind = schemeKind(scheme) else { return .failure(.unsupportedScheme(scheme)) }
        return resolve(rest, kind: kind, isURL: true)
    }

    private static func resolve(_ text: String, kind: ProxyKind?, isURL: Bool) -> Result<Reading, ProxyParseFailure> {
        func isDelimiter(_ character: Character) -> Bool {
            character == "#" || (isURL && (character == "/" || character == "?"))
        }
        let end = text.firstIndex(where: isDelimiter) ?? text.endIndex
        let tail = text[end...]

        func finish(_ reading: Reading, remarkIn tail: Substring) -> Result<Reading, ProxyParseFailure> {
            var reading = reading
            reading.parsed.kind = kind
            if let hash = tail.firstIndex(of: "#") {
                reading.parsed.suggestedName = suggestedName(String(tail[tail.index(after: hash)...]), for: reading.parsed)
            }
            return .success(reading)
        }

        let head = authority(String(text[..<end]), percentDecode: isURL)
        guard end < text.endIndex else { return head.flatMap { finish($0, remarkIn: tail) } }
        // Behind `#`, `/` or `?` there may be a remark or a path, or the rest of a password that should have been escaped.
        let later = laterReading(in: text, isURL: isURL, isDelimiter: isDelimiter)

        guard case .success(var reading) = head else {
            switch later {
            case .none: return head
            case .ambiguous: return .failure(.ambiguousHost)
            case .one(let found, let tail): return finish(found, remarkIn: tail)
            }
        }
        if reading.form == .fourPart, !isURL { return authority(text, percentDecode: false).flatMap { finish($0, remarkIn: "") } }
        if reading.form == .userInfo, reading.parsed.password != nil { return finish(reading, remarkIn: tail) }

        let headRank = rank(reading.parsed.host)
        switch later {
        case .none:
            // `user:1080#pass@host` without a port: `user` is not the server.
            if headRank == 0, reading.form != .userInfo, tail.contains("@") { return .failure(.ambiguousHost) }
        case .ambiguous:
            if headRank < 2 || reading.form == .userInfo { return .failure(.ambiguousHost) }
        case .one(let found, let foundTail):
            let foundRank = rank(found.parsed.host)
            if reading.form == .userInfo {
                if foundRank > 0 { return .failure(.ambiguousHost) }
            } else if headRank == 0, foundRank > 0 {
                return finish(found, remarkIn: foundTail)
            } else if headRank < 2, foundRank >= headRank {
                return .failure(.ambiguousHost)
            }
        }
        if reading.form == .fourPart {
            // `scheme://host:port:user:pass` has no path, so `/` and `?` belong to the password. One closing slash is a habit.
            let credentialsEnd = text.firstIndex(of: "#") ?? text.endIndex
            var whole = String(text[..<credentialsEnd])
            if whole.hasSuffix("/") { whole.removeLast() }
            guard case .success(let full) = authority(whole, percentDecode: isURL) else { return .failure(.ambiguousHost) }
            reading = full
            return finish(reading, remarkIn: text[credentialsEnd...])
        }
        return finish(reading, remarkIn: tail)
    }

    private enum LaterReading {
        case none
        case ambiguous
        case one(Reading, tail: Substring)
    }

    /// Finds `user:pass@host:port` readings whose password contains an unescaped delimiter.
    private static func laterReading(in text: String, isURL: Bool, isDelimiter: (Character) -> Bool) -> LaterReading {
        var best: (reading: Reading, tail: Substring, rank: Int)?
        var tied = false
        for at in text.indices where text[at] == "@" {
            let afterAt = text[text.index(after: at)...]
            // No host name and port are longer than this.
            let window = afterAt.prefix(300)
            let end = window.firstIndex(where: isDelimiter) ?? window.endIndex
            guard text[..<at].contains(where: isDelimiter),
                  case .success(let found) = userInfoReading(String(text[..<at]), String(window[..<end]), percentDecode: isURL)
            else { continue }
            let foundRank = rank(found.parsed.host)
            if let current = best, foundRank <= current.rank {
                tied = tied || foundRank == current.rank
            } else {
                best = (found, text[end...], foundRank)
                tied = false
            }
        }
        guard let best else { return .none }
        return tied ? .ambiguous : .one(best.reading, tail: best.tail)
    }

    /// `host:port`, `host:port:user:pass` or `user:pass@host:port`, without remark.
    private static func authority(_ text: String, percentDecode: Bool) -> Result<Reading, ProxyParseFailure> {
        let fourPart = colonReading(text)
        guard let at = text.lastIndex(of: "@") else { return fourPart }
        let left = String(text[..<at])
        let userInfo = userInfoReading(left, String(text[text.index(after: at)...]), percentDecode: percentDecode)
        switch (fourPart, userInfo) {
        case (.success(let four), .success(let info)):
            if text.hasPrefix("[") { return .success(four) }
            let fourRank = rank(four.parsed.host), infoRank = rank(info.parsed.host)
            if fourRank == infoRank { return .failure(.ambiguousHost) }
            return .success(fourRank > infoRank ? four : info)
        case (.success, .failure):
            return fourPart
        case (.failure, .success):
            // `192.0.2.1:8080@alice:1234`: some lists put the server first. The part behind `@` is then no server.
            if case .success(let (host, _, rest)) = endpoint(left), rest == nil, rank(host) == 2 { return .failure(.ambiguousHost) }
            return userInfo
        case (.failure, .failure):
            return userInfo
        }
    }

    private static func userInfoReading(_ userInfo: String, _ server: String, percentDecode: Bool) -> Result<Reading, ProxyParseFailure> {
        endpoint(server).flatMap { host, port, rest in
            guard rest == nil else { return .failure(unbracketedIPv6Failure(server) ?? .unrecognized) }
            let (rawUser, rawPassword) = splitFirstColon(userInfo)
            guard !rawUser.isEmpty else { return .failure(.emptyUsername) }
            func decode(_ value: String) -> String { percentDecode ? value.removingPercentEncoding ?? value : value }
            return .success(Reading(
                parsed: ParsedProxyString(host: host, port: port, username: decode(rawUser), password: rawPassword.map(decode)),
                form: .userInfo
            ))
        }
    }

    private static func colonReading(_ text: String) -> Result<Reading, ProxyParseFailure> {
        endpoint(text).flatMap { host, port, rest in
            guard let rest, !rest.isEmpty else {
                return .success(Reading(parsed: ParsedProxyString(host: host, port: port), form: .plain))
            }
            // rest 形如 "username" 或 "username:password"（支持全角冒号分隔）
            let (user, password) = splitFirstColon(rest)
            guard !user.isEmpty else { return .failure(.emptyUsername) }
            return .success(Reading(parsed: ParsedProxyString(host: host, port: port, username: user, password: password), form: .fourPart))
        }
    }

    /// 解析 `[ipv6]:port[:rest]` 或 `host:port[:rest]`（支持半角 `:` 与全角 `：`）。
    private static func endpoint(_ text: String) -> Result<(host: String, port: Int, rest: String?), ProxyParseFailure> {
        let host: String, afterHost: String?
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return .failure(.invalidHost) }
            host = String(text[text.index(after: text.startIndex)..<close])
            let (gap, rest) = splitFirstColon(String(text[text.index(after: close)...]))
            guard isIPv6(host), gap.isEmpty else { return .failure(.invalidHost) }
            afterHost = rest
        } else {
            if let failure = unbracketedIPv6Failure(text) { return .failure(failure) }
            (host, afterHost) = splitFirstColon(text)
            guard isValidHost(host) else { return .failure(.invalidHost) }
        }
        guard let afterHost else { return .failure(.missingPort) }
        let (portText, rest) = splitFirstColon(afterHost)
        guard !portText.isEmpty else { return .failure(.missingPort) }
        guard let port = parsePort(portText) else { return .failure(.invalidPort) }
        return .success((host, port, rest))
    }

    /// `2001:db8::1:1080`: the last group and a port look the same.
    private static func unbracketedIPv6Failure(_ text: String) -> ProxyParseFailure? {
        let parts = text.split(separator: ":", maxSplits: 9, omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return nil }
        return (3...parts.count).contains { isIPv6(parts.prefix($0).joined(separator: ":")) } ? .unbracketedIPv6 : nil
    }

    /// 校验普通主机名或 IPv4：只允许 ASCII 主机名字符（字母、数字、`.`、`-`、`_`），拒绝空格、中文与 URL 分隔符。
    private static func isValidHost(_ host: String) -> Bool {
        guard host.utf8.count <= 253, host.unicodeScalars.allSatisfy({ scalar in
            switch scalar {
            case "0"..."9", "A"..."Z", "a"..."z", ".", "-", "_": return true
            default: return false
            }
        }) else { return false }
        var labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count > 1, labels.last?.isEmpty == true { labels.removeLast() }
        guard let last = labels.last, labels.allSatisfy({ (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" }) else {
            return false
        }
        // The resolver reads shortened and hexadecimal numbers as addresses: `192.0.2` is 192.0.0.2.
        let isNumeric = last.allSatisfy(\.isNumber) || (last.lowercased().hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit))
        return !isNumeric || isIPv4(host)
    }

    private static func isIPv4(_ text: String) -> Bool {
        var address = in_addr()
        return !text.utf8.contains(0) && text.withCString { inet_pton(AF_INET, $0, &address) == 1 }
    }

    private static func isIPv6(_ text: String) -> Bool {
        var address = in6_addr()
        return !text.utf8.contains(0) && text.withCString { inet_pton(AF_INET6, $0, &address) == 1 }
    }

    private static func splitFirstColon(_ text: String) -> (String, String?) {
        guard let index = text.firstIndex(where: { $0 == ":" || $0 == "：" }) else {
            return (text, nil)
        }
        return (String(text[..<index]), String(text[text.index(after: index)...]))
    }

    private static func parsePort(_ text: String) -> Int? {
        guard isDigits(text), let port = Int(text), (1...65535).contains(port) else { return nil }
        return port
    }

    private static func isDigits(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// `nil` when the text in front of `://` is no scheme: `alice:a://b@host:1080` is a password with odd characters.
    private static func splitScheme(_ text: String) -> (scheme: String, rest: String)? {
        guard let separator = text.range(of: "://") else { return nil }
        let scheme = text[..<separator.lowerBound].lowercased()
        guard let first = scheme.utf8.first, (0x61...0x7A).contains(first), scheme.unicodeScalars.allSatisfy({
            switch $0 {
            case "a"..."z", "0"..."9", "+", ".", "-": return true
            default: return false
            }
        }) else { return nil }
        return (scheme, String(text[separator.upperBound...]))
    }

    private static func schemeKind(_ scheme: String) -> ProxyKind? {
        switch scheme.lowercased() {
        case "socks5", "socks5h", "socks": return .socks5
        case "http", "https": return .httpConnect
        default: return nil
        }
    }

    // MARK: - Names

    /// The name ends up in `proxies.json` and on screen, so it may not share text with the password. That also covers a password
    /// whose unescaped `#` made its second half look like a remark.
    private static func suggestedName(_ raw: String, for parsed: ParsedProxyString) -> String? {
        guard !trim(raw).isEmpty else { return nil }
        guard let decoded = raw.removingPercentEncoding else { return parsed.endpoint }
        let visible = String(decoded.unicodeScalars.map { scalar -> Character in
            scalar.properties.generalCategory == .control || CharacterSet.newlines.contains(scalar) ? " " : Character(scalar)
        })
        let name = trim(String(trim(visible).prefix(80)))
        guard !name.isEmpty else { return nil }
        if let password = parsed.password, !password.isEmpty,
           [name, trim(raw)].contains(where: { sharesText($0, password) }) {
            return parsed.endpoint
        }
        return name
    }

    private static func sharesText(_ name: String, _ password: String) -> Bool {
        let name = name.lowercased()
        let escaped = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? password
        for secret in [password.lowercased(), escaped.lowercased()] {
            if name.contains(secret) || secret.contains(name) { return true }
            let runs = Set(windows(secret))
            if windows(name).contains(where: runs.contains) { return true }
        }
        return false
    }

    /// Every run of four characters. Shorter matches are chance, such as `US-`.
    private static func windows(_ text: String) -> [String] {
        let characters = Array(text)
        guard characters.count >= 4 else { return [] }
        return (0...(characters.count - 4)).map { String(characters[$0..<($0 + 4)]) }
    }

    // MARK: - Lists

    private enum Separator { case tab, comma, space }

    private static func parseBatchLine(_ line: String) -> Outcome {
        guard line.utf8.count <= maxLineBytes else { return .failure(.tooLong) }
        let whole = resolve(line).map(\.parsed)
        guard let firstSeparator = line.firstIndex(where: { $0 == "," || $0.isWhitespace }) else { return whole }
        // `…:1080#US, West`: the remark may contain separators.
        if line[..<firstSeparator].contains("#"), case .success(let parsed) = whole, parsed.suggestedName != nil { return whole }

        var layouts: [(columns: [String], separator: Separator)] = []
        if line.contains("\t") { layouts.append((line.components(separatedBy: "\t"), .tab)) }
        if line.contains(",") { layouts.append((line.components(separatedBy: ","), .comma)) }
        let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count > 1 { layouts.append((words, .space)) }
        for layout in layouts {
            var columns = layout.columns.map(trim)
            while columns.last?.isEmpty == true { columns.removeLast() }
            // Tabs are also used to align columns.
            if layout.separator == .tab, columns.count > 1, columns[1].isEmpty { columns.removeAll(where: \.isEmpty) }
            if let outcome = parseColumns(columns, separator: layout.separator) { return outcome }
        }
        return whole
    }

    /// `nil` when the columns do not look like a proxy at all, so the caller can try another separator.
    private static func parseColumns(_ columns: [String], separator: Separator) -> Outcome? {
        guard columns.count > 1 else { return columns.first.map { resolve($0).map(\.parsed) } }
        if let kind = schemeKind(columns[0]), parsePort(columns[1]) == nil {
            return parseProxyColumns(Array(columns.dropFirst()), separator: separator).map { $0.map { with($0, kind: kind) } }
        }
        if let outcome = parseProxyColumns(columns, separator: separator) { return outcome }
        guard !columns[0].isEmpty, !columns[0].contains(where: { ":：@/".contains($0) }),
              let outcome = parseProxyColumns(Array(columns.dropFirst()), separator: separator) else { return nil }
        return outcome.flatMap { parsed in
            parsed.suggestedName == nil ? .success(with(parsed, label: columns[0])) : .failure(.tooManyColumns)
        }
    }

    private static func parseProxyColumns(_ columns: [String], separator: Separator) -> Outcome? {
        guard let first = columns.first else { return nil }
        guard columns.count > 1 else {
            guard case .success(let reading) = resolve(first) else { return nil }
            return .success(reading.parsed)
        }

        // host | port | user | password | label
        var kind: ProxyKind?
        var host = first
        if let (scheme, rest) = splitScheme(first), !rest.contains(where: { "/?#@".contains($0) }) {
            guard let known = schemeKind(scheme) else { return .failure(.unsupportedScheme(scheme)) }
            (kind, host) = (known, rest)
        }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if isDigits(columns[1]), !host.contains(":") || isIPv6(host) {
            guard isValidHost(host) || isIPv6(host) else { return .failure(.invalidHost) }
            guard let port = parsePort(columns[1]) else { return .failure(.invalidPort) }
            // `US 1 192.0.2.1 1080`: the server is further right.
            if rank(host) == 0, columns.count > 3, isDigits(columns[3]), isValidHost(columns[2]), rank(columns[2]) > 0 {
                return .failure(.ambiguousHost)
            }
            return addColumns(columns.dropFirst(2), to: ParsedProxyString(kind: kind, host: host, port: port), isSplit: true)
        }

        guard case .success(let reading) = resolve(first) else { return nil }
        guard reading.parsed.username != nil else {
            return addColumns(columns.dropFirst(), to: reading.parsed, isSplit: false)
        }
        if separator == .comma, reading.form == .fourPart { return .failure(.ambiguousComma) }
        if separator != .space, columns.count > 2 { return .failure(.tooManyColumns) }
        return labelled(reading.parsed, columns.dropFirst().joined(separator: " "))
    }

    /// The columns behind host and port: `label`, `user password` or `user password label`.
    private static func addColumns(_ columns: ArraySlice<String>, to plain: ParsedProxyString, isSplit: Bool) -> Outcome {
        guard let first = columns.first else { return .success(plain) }
        if first.hasPrefix("#") { return labelled(plain, columns.joined(separator: " ")) }
        guard columns.count > 1 else { return labelled(plain, first) }
        guard columns.count <= 3 else { return .failure(.tooManyColumns) }
        let password = columns[columns.startIndex + 1]
        // `alice:1234 x y@proxy.example.com:1080`: `alice` may be the user, not the server.
        if !isSplit, rank(plain.host) < 2, columns.contains(where: containsProxy) { return .failure(.ambiguousHost) }
        var parsed = plain
        if !first.isEmpty || !password.isEmpty {
            (parsed.username, parsed.password) = (first, password)
        }
        return columns.count == 3 ? labelled(parsed, columns[columns.startIndex + 2]) : .success(parsed)
    }

    private static func labelled(_ parsed: ParsedProxyString, _ label: String) -> Outcome {
        containsProxy(label) ? .failure(.multipleProxies) : .success(with(parsed, label: label))
    }

    private static func containsProxy(_ text: String) -> Bool {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).contains { word in
            guard case .success(let reading) = resolve(String(word)) else { return false }
            return rank(reading.parsed.host) > 0
        }
    }

    private static func with(_ parsed: ParsedProxyString, kind: ProxyKind) -> ParsedProxyString {
        var parsed = parsed
        parsed.kind = parsed.kind ?? kind
        return parsed
    }

    private static func with(_ parsed: ParsedProxyString, label: String) -> ParsedProxyString {
        var parsed = parsed
        // A label column is plain text; escaping `%` keeps `suggestedName` from decoding it.
        let text = (label.hasPrefix("#") ? String(label.dropFirst()) : label).replacingOccurrences(of: "%", with: "%25")
        parsed.suggestedName = suggestedName(text, for: parsed) ?? parsed.suggestedName
        return parsed
    }
}

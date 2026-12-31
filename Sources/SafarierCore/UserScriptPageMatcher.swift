import Foundation

/// Which pages a userscript runs on. `@match` follows the WebExtensions match pattern rules, `@include` and `@exclude`
/// Tampermonkey's: in a rule with `://`, a `*` before it stays inside the scheme and a `*` in the host stays inside the
/// host, so `*://example.com/*` does not match `https://evil.test/?http://example.com/`.
///
/// The decision is made twice, by the script's wrapper in the page and here when a script uses the native bridge.
/// `javaScript` is the same algorithm; `UserScriptMatcherTests` runs one table through both.
public struct UserScriptPageRules: @unchecked Sendable {
    fileprivate let allowed: [Rule]
    fileprivate let excluded: [Rule]

    public init(_ metadata: UserScriptMetadata) {
        allowed = metadata.matches.map(Rule.match) + metadata.includes.map(Rule.include)
        excluded = metadata.excludeMatches.map(Rule.match) + metadata.excludes.map(Rule.include)
    }

    public func matches(_ url: URL) -> Bool {
        guard let page = Page(url) else { return false }
        // A rule that cannot be decided in time keeps the script away.
        if excluded.contains(where: { $0.matches(page, excluding: true) ?? true }) { return false }
        return allowed.contains { $0.matches(page, excluding: false) ?? false }
    }

    /// The rules as a JavaScript literal for `UserScriptPageMatcher.javaScript`.
    public var javaScriptLiteral: String {
        let object = ["a": allowed.map(\.json), "x": excluded.map(\.json)]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return #"{"a":[],"x":[]}"#
        }
        return UserScriptPageMatcher.escapingLineSeparators(String(decoding: data, as: UTF8.self))
    }
}

public enum UserScriptPageMatcher {
    public static func matches(url: URL, metadata: UserScriptMetadata) -> Bool {
        UserScriptPageRules(metadata).matches(url)
    }

    /// `*` stands for any run of characters. Linear in both lengths up to a constant factor, never exponential: the
    /// target is an address the page chooses. With `firstStaysInHost`, a leading `*` does not run past a `/`.
    static func glob(_ pattern: String, _ target: String, firstStaysInHost: Bool = false) -> Bool {
        let p = Array(pattern.utf8), t = Array(target.utf8)
        let star = UInt8(ascii: "*"), slash = UInt8(ascii: "/")
        var i = 0, j = 0, lastStar = -1, mark = 0
        while j < t.count {
            if i < p.count, p[i] == star {
                lastStar = i; i += 1; mark = j
            } else if i < p.count, p[i] == t[j] {
                i += 1; j += 1
            } else if lastStar >= 0, !(firstStaysInHost && lastStar == 0 && t[mark] == slash) {
                mark += 1; j = mark; i = lastStar + 1
            } else {
                return false
            }
        }
        while i < p.count, p[i] == star { i += 1 }
        return i == p.count
    }

    /// Second-level labels that registries use below a country code. Decides what `.tld` may stand for: `.com` and
    /// `.co.uk`, but not `.evil.com`.
    static let secondLevelLabels = ["ac", "co", "com", "edu", "go", "gob", "gov", "ne", "net", "nom", "or", "org"]

    public static func isPublicSuffix(_ text: String) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 1 { return labels[0].count > 1 }
        return labels.count == 2 && labels[1].count == 2 && secondLevelLabels.contains(String(labels[0]))
    }

    public static func escapingLineSeparators(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// `__sfrMatches(rules, location)`. For `@grant none` it runs in the page's own world, on every page: it only uses
    /// operators, own array elements and `location`, which a page cannot replace, so a page the script does not match
    /// can neither change the result nor notice the script.
    public static let javaScript: String = {
        let labels = secondLevelLabels.map { "'\($0)'" }.joined(separator: ",")
        return #"""
        function __sfrMatches(rules, l) {
          'use strict';
          const protocol = l.protocol;
          const isFile = protocol === 'file:';
          if (!isFile && protocol !== 'http:' && protocol !== 'https:') return false;
          const scheme = isFile ? 'file' : (protocol === 'https:' ? 'https' : 'http');
          const host = l.hostname;
          const hostPort = l.port === '' ? host : host + ':' + l.port;
          const port = l.port !== '' ? l.port : (scheme === 'https' ? '443' : '80');
          const path = l.pathname + l.search;
          const address = scheme + '://' + hostPort + path;
          const labels = [LABELS];
          function glob(p, t, stop) {
            let i = 0, j = 0, star = -1, mark = 0;
            while (j < t.length) {
              if (i < p.length && p[i] === '*') { star = i++; mark = j; }
              else if (i < p.length && p[i] === t[j]) { i++; j++; }
              else if (star >= 0 && !(stop && star === 0 && t[mark] === '/')) { j = ++mark; i = star + 1; }
              else return false;
            }
            while (i < p.length && p[i] === '*') i++;
            return i === p.length;
          }
          function suffix(t) {
            let dot = -1;
            for (let i = 0; i < t.length; i++) {
              if (t[i] !== '.') continue;
              if (dot >= 0) return false;
              dot = i;
            }
            if (dot < 0) return t.length > 1;
            if (t.length - dot !== 3) return false;
            let label = '';
            for (let i = 0; i < dot; i++) label += t[i];
            for (let i = 0; i < labels.length; i++) if (labels[i] === label) return true;
            return false;
          }
          function named(r, t) { return glob(r.h, t, false) || (r.b && glob('*.' + r.h, t, false)); }
          function hosted(r, t) {
            if (!r.t) return named(r, t);
            for (let d = 0, before = ''; d < t.length; before += t[d++]) {
              if (t[d] !== '.') continue;
              let after = '';
              for (let i = d + 1; i < t.length; i++) after += t[i];
              if (suffix(after) && named(r, before)) return true;
            }
            return false;
          }
          function applies(r, excluding) {
            if (r.k === 'u') {
              if (r.s !== scheme && !((!isFile || excluding) && glob(r.s, scheme, false))) return false;
              if (r.o !== '' && r.o !== '*' && r.o !== port) return false;
              return hosted(r, r.x ? hostPort : host) && glob(r.p, path, false);
            }
            if (isFile && !excluding && !r.f) return false;
            if (r.k === 'g') return glob(r.g, address, false);
            if (r.k === 's') return glob(r.s, scheme, false) && glob(r.g, hostPort + path, r.l);
            if (r.k === 'r') { try { return new RegExp(r.g, r.i).test(address); } catch (_) { return false; } }
            return false;
          }
          for (let i = 0; i < rules.x.length; i++) if (applies(rules.x[i], true)) return false;
          for (let i = 0; i < rules.a.length; i++) if (applies(rules.a[i], false)) return true;
          return false;
        }
        """#.replacingOccurrences(of: "LABELS", with: labels)
    }()
}

/// The parts of a page's address that rules look at. The fragment and credentials never count.
private struct Page {
    let scheme: String
    let host: String
    let hostPort: String
    let port: String
    let path: String
    var address: String { "\(scheme)://\(hostPort)\(path)" }
    var isFile: Bool { scheme == "file" }

    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["http", "https", "file"].contains(scheme) else { return nil }
        var host = (url.host(percentEncoded: false) ?? "").lowercased()
        if host.contains(":") { host = "[\(host)]" }
        // `file://localhost/x` is the same page as `file:///x`.
        if scheme == "file" { host = "" } else if host.isEmpty { return nil }
        self.scheme = scheme
        self.host = host
        let standard = scheme == "https" ? 443 : 80
        port = String(url.port ?? standard)
        hostPort = url.port.map { $0 == standard ? host : "\(host):\($0)" } ?? host
        let path = url.path(percentEncoded: true)
        self.path = (path.isEmpty ? "/" : path) + (url.query(percentEncoded: true).map { "?\($0)" } ?? "")
    }
}

private enum Rule {
    struct Parts {
        var scheme: String
        var host: String
        /// Subdomains of `host` count too (`*.example.com`, which also means `example.com`).
        var subdomains = false
        /// `host` is followed by any public suffix (`.tld`).
        var anySuffix = false
        /// Empty: any port.
        var port = ""
        /// `@include` compares the host with its port, as it is written in the address.
        var comparesPort = false
        var path: String
    }

    case parts(Parts)
    /// The whole address.
    case glob(String)
    /// `scheme://rest` without a path in the rule. A leading `*` that is followed by more text stays in the host;
    /// `https://*` alone means every address.
    case schemeGlob(String, String, leadingStaysInHost: Bool)
    case regex(NSRegularExpression?, body: String, flags: String)
    case never

    // MARK: Parsing

    static func match(_ raw: String) -> Rule {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "<all_urls>" || text == "*" { return .parts(Parts(scheme: "*", host: "*", path: "/*")) }
        if let expression = expression(text) { return expression }
        // A fragment is never part of the compared address, so such a pattern matches nothing.
        if text.contains("#") { return .never }
        let separator = text.range(of: "://")
        let scheme = separator.map { String(text[..<$0.lowerBound]).lowercased() } ?? "*"
        guard ["*", "http", "https", "http*", "file"].contains(scheme) else { return .never }
        let rest = separator.map { text[$0.upperBound...] } ?? text[...]
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let path = slash < rest.endIndex ? encodingNonASCII(String(rest[slash...])) : "/*"
        var host = String(rest[..<slash]).lowercased()
        if scheme == "file" { return .parts(Parts(scheme: scheme, host: "", path: path)) }
        var parts = Parts(scheme: scheme, host: "", path: path)
        if let colon = host.lastIndex(of: ":"), !host[colon...].contains("]") {
            parts.port = String(host[host.index(after: colon)...])
            host = String(host[..<colon])
        }
        guard !host.isEmpty else { return .never }
        if host.hasPrefix("*.") { parts.subdomains = true; host.removeFirst(2) }
        for ending in [".tld", ".*"] where host.hasSuffix(ending) {
            parts.anySuffix = true
            host.removeLast(ending.count)
            break
        }
        parts.host = asciiHost(host)
        return .parts(parts)
    }

    static func include(_ raw: String) -> Rule {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .never }
        if let expression = expression(text) { return expression }
        guard let separator = text.range(of: "://") else { return .glob(encodingNonASCII(text)) }
        let scheme = String(text[..<separator.lowerBound]).lowercased()
        let rest = text[separator.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else {
            return .schemeGlob(scheme, encodingNonASCII(String(rest)), leadingStaysInHost: rest.contains { $0 != "*" })
        }
        var parts = Parts(scheme: scheme, host: String(rest[..<slash]).lowercased(), comparesPort: true, path: encodingNonASCII(String(rest[slash...])))
        if parts.host.hasSuffix(".tld") {
            parts.anySuffix = true
            parts.host.removeLast(4)
        }
        parts.host = asciiHost(parts.host)
        return .parts(parts)
    }

    /// `/body/flags`. Anything else that starts with a slash is an ordinary pattern.
    private static func expression(_ text: String) -> Rule? {
        guard text.hasPrefix("/"), let end = text.lastIndex(of: "/"), end > text.startIndex else { return nil }
        let flags = String(text[text.index(after: end)...])
        guard flags.allSatisfy({ "dgimsuy".contains($0) }) else { return nil }
        let body = String(text[text.index(after: text.startIndex)..<end])
        var options: NSRegularExpression.Options = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }
        if flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
        return .regex(try? NSRegularExpression(pattern: body, options: options), body: body, flags: flags)
    }

    /// Addresses only contain ASCII; people write rules the way the address bar shows them.
    private static func encodingNonASCII(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            scalar.isASCII && scalar != " " ? String(scalar) : String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }

    private static func asciiHost(_ host: String) -> String {
        guard !host.unicodeScalars.allSatisfy(\.isASCII) else { return host }
        return URL(string: "http://\(host)/")?.host(percentEncoded: false) ?? host
    }

    // MARK: Matching

    /// `nil` when the rule could not be decided.
    func matches(_ page: Page, excluding: Bool) -> Bool? {
        func schemeMatches(_ pattern: String) -> Bool {
            // Pages from this Mac's files only count when the rule names them.
            pattern == page.scheme || ((!page.isFile || excluding) && UserScriptPageMatcher.glob(pattern, page.scheme))
        }
        switch self {
        case .never:
            return false
        case .parts(let parts):
            guard schemeMatches(parts.scheme), ["", "*", page.port].contains(parts.port) else { return false }
            return Self.hostMatches(parts, parts.comparesPort ? page.hostPort : page.host) && UserScriptPageMatcher.glob(parts.path, page.path)
        case .glob(let pattern):
            guard !page.isFile || excluding || pattern.lowercased().hasPrefix("file:") else { return false }
            return UserScriptPageMatcher.glob(pattern, page.address)
        case .schemeGlob(let scheme, let rest, let stays):
            return schemeMatches(scheme) && UserScriptPageMatcher.glob(rest, page.hostPort + page.path, firstStaysInHost: stays)
        case .regex(let regex, let body, _):
            guard !page.isFile || excluding || body.contains("file:") else { return false }
            return regex.map { Self.search($0, in: page.address) } ?? false
        }
    }

    private static func hostMatches(_ parts: Parts, _ host: String) -> Bool {
        func named(_ text: String) -> Bool {
            UserScriptPageMatcher.glob(parts.host, text) || (parts.subdomains && UserScriptPageMatcher.glob("*." + parts.host, text))
        }
        guard parts.anySuffix else { return named(host) }
        return host.indices.contains { index in
            host[index] == "." && UserScriptPageMatcher.isPublicSuffix(String(host[host.index(after: index)...])) && named(String(host[..<index]))
        }
    }

    /// The expression comes from the script and the address from the page. Together they can take exponential time, and
    /// this runs on the browser's main thread, so it gives up after a moment.
    private static func search(_ regex: NSRegularExpression, in text: String) -> Bool? {
        let deadline = Date().addingTimeInterval(0.1)
        var result: Bool? = false
        regex.enumerateMatches(in: text, options: [.reportProgress, .reportCompletion], range: NSRange(text.startIndex..., in: text)) { match, flags, stop in
            if match != nil {
                result = true
                stop.pointee = true
            } else if flags.contains(.internalError) || (flags.contains(.progress) && Date() > deadline) {
                result = nil
                stop.pointee = true
            }
        }
        return result
    }

    // MARK: JavaScript

    /// Short names: this goes into every page of the environment.
    var json: [String: Any] {
        switch self {
        case .never: return ["k": "n"]
        case .parts(let p):
            return ["k": "u", "s": p.scheme, "h": p.host, "b": p.subdomains, "t": p.anySuffix, "o": p.port, "x": p.comparesPort, "p": p.path]
        case .glob(let pattern): return ["k": "g", "g": pattern, "f": pattern.lowercased().hasPrefix("file:")]
        case .schemeGlob(let scheme, let rest, let stays): return ["k": "s", "s": scheme, "g": rest, "l": stays, "f": scheme == "file"]
        case .regex(let regex, let body, let flags):
            return regex == nil ? ["k": "n"] : ["k": "r", "g": body, "i": flags, "f": body.contains("file:")]
        }
    }
}

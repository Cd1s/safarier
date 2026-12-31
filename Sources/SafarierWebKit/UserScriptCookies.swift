import Foundation
import SafarierCore
import WebKit

/// Gives a userscript's requests the cookies the environment's own pages have, and puts back what sites answer.
@MainActor
struct UserScriptCookies {
    let store: WKHTTPCookieStore

    /// The `Cookie` header for `url`. A cookie the script names itself (`extra`) replaces the stored one.
    func header(for url: URL, extra: String?) async -> String? {
        let extra = extra?.trimmingCharacters(in: .whitespaces) ?? ""
        let named = Set(extra.split(separator: ";").map { $0.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces) })
        let stored = Self.matching(await store.allCookies(), url: url).filter { !named.contains($0.name) }.map { "\($0.name)=\($0.value)" }
        let header = (stored + (extra.isEmpty ? [] : [extra])).joined(separator: "; ")
        return header.isEmpty ? nil : header
    }

    func save(from response: HTTPURLResponse) async {
        guard let url = response.url, let text = response.value(forHTTPHeaderField: "Set-Cookie") else { return }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": text], for: url) where Self.accepts(cookie, from: url) {
            await store.setCookie(cookie)
        }
    }

    /// RFC 6265, section 5.4. The longest path comes first.
    nonisolated static func matching(_ cookies: [HTTPCookie], url: URL, now: Date = Date()) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true)
        return cookies.filter { cookie in
            guard covers(cookie.domain, host), cookie.expiresDate.map({ $0 > now }) ?? true else { return false }
            if cookie.isSecure, url.scheme?.lowercased() != "https" { return false }
            return path == cookie.path || (path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).first == "/"))
        }.sorted { $0.path.count > $1.path.count }
    }

    /// WebKit's network stack checks a `Set-Cookie` header before it stores anything; `setCookie` does not know where a
    /// cookie came from, so the same checks are needed here.
    nonisolated static func accepts(_ cookie: HTTPCookie, from url: URL) -> Bool {
        guard let host = url.host?.lowercased(), covers(cookie.domain, host) else { return false }
        let domain = cookie.domain.lowercased().drop { $0 == "." }
        // A cookie for `com` or `co.uk` would be sent to every site below it.
        if cookie.domain.hasPrefix("."), domain != host, UserScriptPageMatcher.isPublicSuffix(String(domain)) { return false }
        let isSecureOrigin = url.scheme?.lowercased() == "https"
        if cookie.isSecure, !isSecureOrigin { return false }
        if cookie.name.hasPrefix("__Secure-"), !cookie.isSecure { return false }
        if cookie.name.hasPrefix("__Host-"), !cookie.isSecure || cookie.path != "/" || cookie.domain.hasPrefix(".") { return false }
        return true
    }

    /// A leading dot marks a cookie that subdomains get as well.
    private nonisolated static func covers(_ domain: String, _ host: String) -> Bool {
        let domain = domain.lowercased()
        guard domain.hasPrefix(".") else { return domain == host }
        return host == domain.dropFirst() || (host.hasSuffix(domain) && !UserScriptHost.isAddress(host))
    }
}

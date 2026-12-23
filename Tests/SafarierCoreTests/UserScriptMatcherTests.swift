import JavaScriptCore
import XCTest
@testable import SafarierCore

/// One table for both implementations: the native one, and the one that runs in the page.
final class UserScriptMatcherTests: XCTestCase {
    private enum Kind { case match, include }

    /// Rule, addresses it matches, addresses it does not match.
    private let cases: [(Kind, String, [String], [String])] = [
        // WebExtensions: https://developer.mozilla.org/docs/Mozilla/Add-ons/WebExtensions/Match_patterns
        (.match, "<all_urls>", ["http://example.org/", "https://a.org/some/path/"], ["resource://a/b/c/", "about:blank", "data:text/html,x", "file:///a/"]),
        (.match, "*://*/*", ["http://example.org/", "https://a.org/some/path/", "http://a.org:8080/x?y=1"], ["ftp://ftp.example.org/", "file:///a/", "about:srcdoc"]),
        (.match, "*://*.mozilla.org/*",
         ["http://mozilla.org/", "https://mozilla.org/", "http://a.mozilla.org/", "http://a.b.mozilla.org/", "https://b.mozilla.org/path/"],
         ["ftp://mozilla.org/", "http://mozilla.com/", "http://firefox.org/", "https://notmozilla.org/", "https://mozilla.org.evil.test/", "https://evil.test/?http://a.mozilla.org/"]),
        (.match, "*://mozilla.org/", ["http://mozilla.org/", "https://mozilla.org/", "https://mozilla.org/#top"], ["http://a.mozilla.org/", "http://mozilla.org/a", "https://mozilla.org/?a"]),
        (.match, "https://mozilla.org:8080/", ["https://mozilla.org:8080/"], ["https://a.mozilla.org:8080/", "https://mozilla.org:8081/", "https://mozilla.org/"]),
        (.match, "https://*/path", ["https://mozilla.org/path", "https://a.mozilla.org/path"], ["http://mozilla.org/path", "https://mozilla.org/path/", "https://mozilla.org/", "https://mozilla.org/path?foo=1"]),
        (.match, "https://*/path/", ["https://mozilla.org/path/"], ["https://mozilla.org/path", "https://mozilla.org/path/?foo=1"]),
        (.match, "https://mozilla.org/*", ["https://mozilla.org/", "https://mozilla.org/path/to/doc?foo=1"], ["http://mozilla.org/path", "https://mozilla.com/path"]),
        (.match, "https://mozilla.org/a/b/c/", ["https://mozilla.org/a/b/c/", "https://mozilla.org/a/b/c/#section1"], ["https://mozilla.org/a/b/c"]),
        (.match, "https://mozilla.org/*/b/*/", ["https://mozilla.org/a/b/c/", "https://mozilla.org/d/b/f/", "https://mozilla.org/a/b/c/d/"], ["https://mozilla.org/b/*/", "https://mozilla.org/a/b/", "https://mozilla.org/a/b/c/d/?foo"]),
        (.match, "file:///blah/*", ["file:///blah/", "file:///blah/bleh"], ["file:///bleh/", "https://blah/blah/"]),
        (.match, "https://mozilla.org/#a", [], ["https://mozilla.org/", "https://mozilla.org/#a"]),
        (.match, "resource://path/", [], ["resource://path/", "https://path/"]),
        // Ports, letter case, credentials, addresses.
        (.match, "http://localhost/*", ["http://localhost/", "http://localhost:3000/x"], ["https://localhost/"]),
        (.match, "https://example.com:443/*", ["https://example.com/"], ["https://example.com:8443/"]),
        (.match, "http://example.com:*/*", ["http://example.com/", "http://example.com:81/"], []),
        (.match, "*://*.example.com:8080/*", ["http://a.example.com:8080/", "http://example.com:8080/"], ["http://a.example.com/"]),
        (.match, "HTTPS://Example.COM/Path", ["https://example.com/Path"], ["https://example.com/path"]),
        (.match, "https://example.com/*", ["https://user:pw@example.com/x"], ["https://example.com@evil.test/", "https://example.com:pw@evil.test/x"]),
        (.match, "http://[::1]:8080/*", ["http://[::1]:8080/x"], ["http://[::1]/x"]),
        (.match, "https://example.com/a?b=*", ["https://example.com/a?b=1"], ["https://example.com/axb=1"]),
        (.match, "https://example.com/日本*", ["https://example.com/%E6%97%A5%E6%9C%AC/x"], ["https://example.com/x"]),
        (.match, "https://bücher.example/*", ["https://xn--bcher-kva.example/x"], ["https://bucher.example/x"]),
        // Tampermonkey: https://www.tampermonkey.net/documentation.php#meta:match
        (.match, "http*://example.com/*", ["http://example.com/", "https://example.com/"], ["file:///example.com/"]),
        (.match, "http://*/foo*", ["http://example.com/foo/bar.html", "http://www.google.com/foo"], ["http://example.com/bar", "https://example.com/foo"]),
        (.match, "https://*.tampermonkey.net/foo*bar", ["https://tampermonkey.net/foo/baz/bar", "https://docs.tampermonkey.net/foobar"], ["https://tampermonkey.net/foo", "https://evil.test/foo?tampermonkey.net/foobar"]),
        // `.tld` stands for a public suffix, never for a name somebody can register below another one.
        (.match, "*://www.google.tld/*", ["https://www.google.com/", "https://www.google.co.uk/search", "https://www.google.de/"], ["https://www.google.evil.com/", "https://www.google.com.evil.test/", "https://google.com/"]),
        (.match, "*://*.google.*/*", ["https://google.com/", "https://www.google.com.hk/"], ["https://www.google.evil.com/", "https://evilgoogle.com/"]),
        (.include, "*://www.google.tld/*", ["https://www.google.com/", "http://www.google.co.jp/x"], ["https://www.google.evil.com/", "https://evil.test/?http://www.google.com/"]),
        // Tampermonkey: https://www.tampermonkey.net/documentation.php#meta:include
        (.include, "http://www.tampermonkey.net/*", ["http://www.tampermonkey.net/", "http://www.tampermonkey.net/a?b#c"], ["https://www.tampermonkey.net/", "http://www.tampermonkey.net:8080/"]),
        (.include, "*://tmnk.net/*", ["http://tmnk.net/", "https://tmnk.net/x"], ["https://example.com/?http://tmnk.net/", "https://a.tmnk.net/", "file:///tmnk.net/"]),
        (.include, "http://*", ["http://example.com/", "http://a.example/b/c?d"], ["https://example.com/"]),
        (.include, "https://*example.com*", ["https://www.example.com/x", "https://example.com/"], ["https://evil.test/?example.com", "https://evil.test/example.com"]),
        (.include, "/^https:\\/\\/www\\.tampermonkey\\.net\\/.*$/", ["https://www.tampermonkey.net/x"], ["http://www.tampermonkey.net/x", "https://evil.test/?https://www.tampermonkey.net/x"]),
        (.include, "/EXAMPLE\\.com\\/(a|b)$/i", ["https://example.com/a", "https://example.com/b#c"], ["https://example.com/c"]),
        (.include, "/[/", [], ["https://example.com/x"]),
        (.include, "*", ["http://example.com/", "https://example.com/x"], ["file:///etc/hosts", "about:blank"]),
        (.include, "*.example.com/*", ["https://www.example.com/x"], ["https://example.com/x"]),
        (.include, "http://localhost:8080/*", ["http://localhost:8080/test"], ["http://localhost/test", "http://localhost:8081/test"]),
        (.include, "file:///Users/*", ["file:///Users/me/a.html"], ["https://example.com/Users/a.html"]),
        (.include, "https://example.com/$a+(b).c", ["https://example.com/$a+(b).c"], ["https://example.com/$a+(b)xc"]),
    ]

    func testTableInBothImplementations() throws {
        for (kind, rule, matching, other) in cases {
            let metadata = kind == .match ? UserScriptMetadata(name: "t", matches: [rule]) : UserScriptMetadata(name: "t", includes: [rule])
            for (addresses, expected) in [(matching, true), (other, false)] {
                for address in addresses {
                    XCTAssertEqual(try nativeAnswer(metadata, address), expected, "native: \(rule) on \(address)")
                    XCTAssertEqual(try pageAnswer(metadata, address), expected, "page: \(rule) on \(address)")
                }
            }
        }
    }

    func testExcludesWin() throws {
        let metadata = UserScriptMetadata(
            name: "t", matches: ["*://*/*", "file:///*"], excludes: ["*://*/admin*", "/secret/", "*private*"], excludeMatches: ["*://*.bank.example/*"]
        )
        let answers = [
            "https://example.com/": true, "https://example.com/admin/x": false, "https://example.com/secret": false, "https://bank.example/": false,
            "https://www.bank.example/x": false, "file:///Users/me/a.html": true, "file:///Users/me/private.html": false,
        ]
        for (address, expected) in answers {
            XCTAssertEqual(try nativeAnswer(metadata, address), expected, "native: \(address)")
            XCTAssertEqual(try pageAnswer(metadata, address), expected, "page: \(address)")
        }
    }

    /// The page chooses its address, so it must not be able to make a rule run for ages.
    func testHostileAddressesDoNotHang() throws {
        let address = "https://example.com/" + String(repeating: "a", count: 20_000)
        let stars = UserScriptMetadata(name: "t", matches: ["https://example.com/" + String(repeating: "*a", count: 30) + "*b"])
        let nested = UserScriptMetadata(name: "t", includes: ["/^https:\\/\\/example\\.com\\/(a+)+$/"])
        let excluding = UserScriptMetadata(name: "t", matches: ["*://*/*"], excludes: ["/^https:\\/\\/example\\.com\\/(a+)+$/"])
        let started = Date()
        XCTAssertFalse(try nativeAnswer(stars, address))
        XCTAssertFalse(try pageAnswer(stars, address))
        XCTAssertFalse(try nativeAnswer(nested, address + "!"))
        XCTAssertFalse(try nativeAnswer(excluding, address + "!"), "an exclusion that cannot be decided counts")
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
    }

    func testRulesAreSafeInsideAScript() throws {
        let hostile = "https://example.com/\u{2028}\"+alert(1)+\"</script>\\"
        let literal = UserScriptRules(UserScriptMetadata(name: "t", matches: [hostile], includes: [hostile])).javaScriptLiteral
        XCTAssertFalse(literal.contains("\u{2028}"))
        let context = try XCTUnwrap(JSContext())
        XCTAssertEqual(context.evaluateScript("(\(literal)).a.length")?.toInt32(), 2)
        XCTAssertNil(context.exception)
    }

    private func nativeAnswer(_ metadata: UserScriptMetadata, _ address: String) throws -> Bool {
        UserScriptMatcher.matches(url: try XCTUnwrap(URL(string: address), address), metadata: metadata)
    }

    private func pageAnswer(_ metadata: UserScriptMetadata, _ address: String) throws -> Bool {
        let url = try XCTUnwrap(URLComponents(string: address), address)
        let scheme = url.scheme ?? ""
        let standard = ["http": 80, "https": 443][scheme]
        let context = try XCTUnwrap(JSContext())
        context.setObject([
            "protocol": scheme + ":", "hostname": url.encodedHost ?? "", "port": url.port == standard ? "" : url.port.map(String.init) ?? "",
            "pathname": url.percentEncodedPath, "search": url.percentEncodedQuery.map { "?" + $0 } ?? "",
        ], forKeyedSubscript: "page" as NSString)
        let answer = context.evaluateScript("\(UserScriptMatcher.javaScript)\n__sfrMatches(\(UserScriptRules(metadata).javaScriptLiteral), page)")
        XCTAssertNil(context.exception, "\(String(describing: context.exception)) for \(address)")
        return answer?.toBool() ?? false
    }
}

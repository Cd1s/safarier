import XCTest
import SafarierCore
@testable import SafarierNetwork
@testable import Safarier

final class DiagnosticRedactionTests: XCTestCase {
    private func check(_ rows: [(input: String, expected: String)], line: UInt = #line) {
        for row in rows {
            XCTAssertEqual(DisplayText.sanitizeDiagnosticText(row.input), row.expected, row.input, line: line)
        }
    }

    func testURLUserInfoIsAlwaysHidden() {
        check([
            ("http://alice:hunter2@intranet/path", "http://***@intranet/path"),
            ("http://alice:hunter2@proxy.example.com:99999", "http://***@proxy.example.com:99999"),
            ("http://alice:hunter2@b\u{FC}cher.example:80", "http://***@b\u{FC}cher.example:80"),
            ("http://alice:hun(ter2@proxy.example.com:80", "http://***@proxy.example.com:80"),
            ("http://alice:hun\"ter2@proxy.example.com:80", "http://***@proxy.example.com:80"),
            ("a http://u:hunter2@h1.example:1,socks5://v:hunter3@h2.example:2 b", "a http://***@h1.example:1,socks5://***@h2.example:2 b"),
            ("https://sub.example/?url=socks5://u:hunter2@h1.example:1", "https://sub.example/?url=socks5://***@h1.example:1"),
            ("https://sub.example/?url=socks5%3A%2F%2Fu%3Ahunter2%40h1.example%3A1", "https://sub.example/?url=socks5%3A%2F%2F***%40h1.example%3A1"),
            ("socks5://192.0.2.1:1080:alice:hunter2", "socks5://192.0.2.1:1080:***"),
            ("http://u:hunter2@[2001:db8::1]:8080 refused", "http://***@[2001:db8::1]:8080 refused"),
        ])
    }

    func testCredentialsWithoutSchemeAreHidden() {
        check([
            ("bad line alice:hunter2@192.0.2.1:1080", "bad line ***@192.0.2.1:1080"),
            ("alice:hunter2@proxy.example.com refused", "***@proxy.example.com refused"),
            ("alice:hunter2@[2001:db8::1]:1080", "***@[2001:db8::1]:1080"),
            ("bad line 192.0.2.1:1080:alice:hunter2", "bad line 192.0.2.1:1080:***"),
            ("[2001:db8::1]:1080:alice:hunter2", "[2001:db8::1]:1080:***"),
            ("proxy.example.com:1080:alice:hunter2", "proxy.example.com:1080:***"),
        ])
    }

    func testHeadersAndParametersAreHidden() {
        check([
            ("Proxy-Authorization: Basic YWxpY2U6aHVudGVyMg==", "Proxy-Authorization: Basic ***"),
            ("authorization=Bearer abc.DEF-123", "authorization=Bearer ***"),
            ("Authorization: Digest username=\"a\", response=\"0f1e\"\nnext", "Authorization: Digest ***\nnext"),
            ("Authorization: abc123def", "Authorization: ***"),
            ("Authorization: OAuth hunter2 x", "Authorization: OAuth *** x"),
            ("{\"Authorization\": \"hunter\"}", "{\"Authorization\": \"***\"}"),
            ("sent bearer eyJhbGciOi.J9 to host", "sent bearer *** to host"),
            ("https://h.example/s?PASSWORD=hunter2&a=1", "https://h.example/s?PASSWORD=***&a=1"),
            ("https://h.example/s?p%61ss%77ord=hunter2&a=1", "https://h.example/s?p%61ss%77ord=***&a=1"),
            ("https://h.example/s?Access%5FToken=hunter2", "https://h.example/s?Access%5FToken=***"),
            ("https://h.example/s?access-token=hunter2#x", "https://h.example/s?access-token=***#x"),
            ("https://h.example/s?token=hun(ter2", "https://h.example/s?token=***"),
            ("{\"password\": \"hunter2\", \"port\": 80}", "{\"password\": \"***\", \"port\": 80}"),
            ("password=hunter2 port=80", "password=*** port=80"),
        ])
    }

    func testCurlCredentialsAreHidden() {
        for password in ["hunter2", "hun ter2", "hun\"ter2 x", "hunter2\\", "a:hunter2", "p@hunter2.example", "x://hunter2"] {
            let proxy = ProxySettings(name: "P", kind: .socks5, host: "192.0.2.1", port: 1080, username: "alice")
            let text = DisplayText.sanitizeDiagnosticText(ProxyGeoResolver.curlConfig(url: "https://ip.example/", proxy: proxy, password: password))
            XCTAssertFalse(text.contains("ter2"), text)
            XCTAssertTrue(text.contains("proxy = \"socks5h://192.0.2.1:1080\""), text)
            XCTAssertTrue(text.contains("url = \"https://ip.example/\""), text)
        }
        check([
            ("curl --proxy-user alice:hunter2 -x h", "curl --proxy-user *** -x h"),
            ("curl -U 'alice:hun ter2' -u bob:hunter3 x", "curl -U *** -u *** x"),
            ("u = \"alice:hunter2\"", "u = ***"),
            ("cert = \"/a.pem:hunter2\"", "cert = ***"),
            ("oauth2-bearer = \"hunter\"", "oauth2-bearer = ***"),
            ("proxy-pass = \"hun ter2\"", "proxy-pass = ***"),
            ("proxy-tlspassword = hunter2", "proxy-tlspassword = ***"),
            ("cookie = \"sid=hunter2; a=b\"", "cookie = ***"),
            ("header = \"X-Api-Key: hunter2\"", "header = \"X-Api-Key: ***\""),
            ("header = \"Cookie: sid=hunter2; a=b\"", "header = \"Cookie: ***\""),
            ("password = \"hun ter2\"", "password = ***"),
            ("user:hunter2@192.0.2.1:1080", "***@192.0.2.1:1080"),
        ])
    }

    func testShareLinksAreHidden() {
        check([
            ("ss://YWVzLTEyOC1nY206aHVudGVyMkAxOTIuMC4yLjE6ODA=#HK", "ss://***#HK"),
            ("vmess://eyJhZGQiOiJoLmV4YW1wbGUifQ==", "vmess://***"),
            ("ss://YWVzOmh1bnRlcjI=@192.0.2.1:8388", "ss://***@192.0.2.1:8388"),
            ("socks://YWxpY2U6aHVudGVyMkAxOTIuMC4yLjE6ODA=", "socks://***"),
            ("vless://00000000-0000-0000-0000-000000000001@h.example:443", "vless://***@h.example:443"),
        ])
    }

    func testOrdinaryTextIsKept() {
        for text in [
            "Contact: ops@example.com or call 12:30", "mailto:ops@example.com", "email:ops@example.com",
            "Authorization: Basic authentication failed", "Proxy-Authorization: Digest authentication failed", "Authorization: required",
            "user: alice", "user = \"alice\"", "Invalid cookie: missing name",
            "HTTP 407: Proxy Authentication Required", "Basic authentication failed", "The bearer token expired",
            "dial tcp 192.0.2.1:1080: connect: connection refused", "[2001:db8::1]:1080 is down",
            "socks5://192.0.2.1:1080: timeout", "https://example.com/@user/repo", "http://example.com:99999",
            "http://localhost:3000/a?b=c", "\u{4EE3}\u{7406} proxy.example.com:8080 \u{65E0}\u{6CD5}\u{8FDE}\u{63A5}",
            "error at Parser.swift:12:34: expected value", "Missing key: name",
        ] {
            XCTAssertEqual(DisplayText.sanitizeDiagnosticText(text), text)
        }
    }

    func testLongHostileLinesFinish() {
        // Reading the rest of the line again for every `@` would take minutes with the first two.
        for (unit, count) in [("@", 50_000), ("a@", 50_000), ("a:", 10_000), ("%3A%2F%2F", 10_000), ("http://", 10_000),
                              ("?token", 10_000), ("a.", 10_000), ("authorization ", 10_000)] {
            _ = DisplayText.sanitizeDiagnosticText("http://" + String(repeating: unit, count: count))
            _ = DisplayText.sanitizeDiagnosticText(String(repeating: unit, count: count))
        }
    }

    func testSubscriptionErrorsNeverEchoTheLine() {
        let encoded = "YWxpY2U6aHVudGVyMg"
        XCTAssertFalse(DisplayText.describe(SubscriptionParseError.invalidLine(encoded)).contains(encoded))
        XCTAssertFalse(DisplayText.describe(SubscriptionParseError.invalidLine("hunter2 vless://x")).contains("hunter2"))
        XCTAssertTrue(DisplayText.describe(SubscriptionParseError.invalidLine("vless://x@h")).contains("vless://"))
    }
}

import XCTest
@testable import SafarierCore

/// One table per rule documented on `ProxyStringParser`. Every row was worked out by hand, not copied from the parser's output.
final class ProxyStringParserRuleTests: XCTestCase {
    private struct Row {
        let input: String
        let expected: ParsedProxyString?
        let line: UInt

        init(_ input: String, _ kind: ProxyKind?, _ host: String, _ port: Int, _ user: String? = nil, _ password: String? = nil,
             name: String? = nil, line: UInt = #line) {
            self.input = input
            expected = ParsedProxyString(kind: kind, host: host, port: port, username: user, password: password, suggestedName: name)
            self.line = line
        }

        init(rejected input: String, line: UInt = #line) {
            self.input = input
            expected = nil
            self.line = line
        }
    }

    private func check(_ rows: [Row]) {
        for row in rows {
            XCTAssertEqual(ProxyStringParser.parse(row.input), row.expected, row.input, line: row.line)
        }
    }

    func testEveryDocumentedFormat() {
        check([
            Row("192.0.2.1:1080", nil, "192.0.2.1", 1080),
            Row("192.0.2.1:1080:alice:secret", nil, "192.0.2.1", 1080, "alice", "secret"),
            Row("alice:secret@192.0.2.1:1080", nil, "192.0.2.1", 1080, "alice", "secret"),
            Row("SOCKS5H://alice:secret@proxy.example.com:1080#Name", .socks5, "proxy.example.com", 1080, "alice", "secret", name: "Name"),
            Row("https://proxy.example.com:8443", .httpConnect, "proxy.example.com", 8443),
            Row("socks5://192.0.2.1:1080:alice:secret", .socks5, "192.0.2.1", 1080, "alice", "secret"),
            Row("[2001:db8::1]:1080", nil, "2001:db8::1", 1080),
            Row("alice:secret@[2001:db8::1]:1080", nil, "2001:db8::1", 1080, "alice", "secret"),
            Row("http://alice:secret@[2001:db8::1]:8080/", .httpConnect, "2001:db8::1", 8080, "alice", "secret"),
            Row("\u{FEFF}192.0.2.1:1080\r\n", nil, "192.0.2.1", 1080),
            Row(rejected: "# 192.0.2.1:1080"),
            Row(rejected: "ftp://192.0.2.1:21"),
        ])
    }

    func testPasswordsKeepSpecialCharacters() {
        check([
            Row("alice:a:b@192.0.2.1:1080", nil, "192.0.2.1", 1080, "alice", "a:b"),
            Row("alice:a@b@192.0.2.1:1080", nil, "192.0.2.1", 1080, "alice", "a@b"),
            Row("alice:a#b/c?d%e@192.0.2.1:1080", nil, "192.0.2.1", 1080, "alice", "a#b/c?d%e"),
            Row("alice:a b@192.0.2.1:1080", nil, "192.0.2.1", 1080, "alice", "a b"),
            Row("socks5://alice:a:b@192.0.2.1:1080", .socks5, "192.0.2.1", 1080, "alice", "a:b"),
            Row("socks5://alice:a@b@192.0.2.1:1080", .socks5, "192.0.2.1", 1080, "alice", "a@b"),
            Row("socks5://alice:a/b@192.0.2.1:1080", .socks5, "192.0.2.1", 1080, "alice", "a/b"),
            Row("socks5://alice:a?b@192.0.2.1:1080", .socks5, "192.0.2.1", 1080, "alice", "a?b"),
            Row("socks5://al%40ice:%23%25%20@192.0.2.1:1080", .socks5, "192.0.2.1", 1080, "al@ice", "#% "),
            // A stray `%` is not an escape, so the text is taken literally.
            Row("socks5://alice:100%@192.0.2.1:1080", .socks5, "192.0.2.1", 1080, "alice", "100%"),
            // `host:port:user:pass` has no path, so nothing at its end may be dropped.
            Row("socks5://192.0.2.1:1080:alice:pa/", .socks5, "192.0.2.1", 1080, "alice", "pa/"),
            Row("socks5://192.0.2.1:1080:alice:p/a?/#HK", .socks5, "192.0.2.1", 1080, "alice", "p/a?/", name: "HK"),
            // Only the URL form is percent-encoded; everywhere else `%23` is three ordinary characters.
            Row("192.0.2.1:1080:alice:a%23b", nil, "192.0.2.1", 1080, "alice", "a%23b"),
            Row("alice:a%23b@192.0.2.1:1080", nil, "192.0.2.1", 1080, "alice", "a%23b"),
        ])
    }

    func testInvalidPortsAndHostsAreRejected() {
        check([
            Row(rejected: "192.0.2.1:0"), Row(rejected: "192.0.2.1:65536"), Row(rejected: "192.0.2.1:+80"),
            Row("192.0.2.1:65535", nil, "192.0.2.1", 65535),
            Row(rejected: "b\u{FC}cher.example:1080"),
            Row("xn--bcher-kva.example:1080", nil, "xn--bcher-kva.example", 1080),
            // The system resolver reads these as 192.0.0.2, 0.0.4.56 and 127.0.0.1.
            Row(rejected: "192.0.2:1080"), Row(rejected: "1080:8080"), Row(rejected: "0x7f000001:1080"),
            Row(rejected: "192.0.2.256:1080"), Row(rejected: "192.0.2.1\u{0}:1080"),
            Row(rejected: "proxy..example.com:1080"), Row(rejected: "-:1080"),
            Row(rejected: "[2001:db8::zz]:1080"), Row(rejected: "[]:1080"),
        ])
    }

    /// Without brackets the port of an IPv6 address cannot be told from its last group.
    func testUnbracketedIPv6IsRejected() {
        check([
            Row(rejected: "2001:db8::1:1080"),
            Row(rejected: "2001:db8::1:1080:alice:secret"),
            Row(rejected: "abcd:443:0:0:0:0:0:1:1080:alice:secret"),
            Row(rejected: "alice:secret@2001:db8::1:1080"),
            Row(rejected: "socks5://abcd:443:0:0:0:0:0:1:1080:alice:secret"),
        ])
    }

    /// `host:port:user:pass` and `user:pass@host:port` can both fit a line. The more specific host wins:
    /// IP address or localhost, then dotted name, then single label. A tie is rejected.
    func testAmbiguousHostIsResolvedByTheDocumentedRuleOrRejected() {
        check([
            Row("192.0.2.10:8080:alice:p@evil.example:1234", nil, "192.0.2.10", 8080, "alice", "p@evil.example:1234"),
            Row("proxy.example.com:8080:alice:p@ss:1234", nil, "proxy.example.com", 8080, "alice", "p@ss:1234"),
            Row(rejected: "alice.bob:1234:x@proxy.example.com:1080"),
            Row(rejected: "proxy.example.com:8080:alice:p@evil.example:1234"),
            Row(rejected: "intranet:8080:alice:p@ss:1234"),
            Row(rejected: "192.0.2.10:8080:alice:p@192.0.2.11:1234"),
            Row("[2001:db8::1]:8080:alice:p@192.0.2.11:1234", nil, "2001:db8::1", 8080, "alice", "p@192.0.2.11:1234"),
            // The same line behind a scheme must not switch hosts.
            Row("socks5://192.0.2.10:1080:alice:p@ss:1234", .socks5, "192.0.2.10", 1080, "alice", "p@ss:1234"),
            Row("socks5://192.0.2.10:1080:alice:p@ss", .socks5, "192.0.2.10", 1080, "alice", "p@ss"),
            // `host:port@user:pass` is not a supported format, and `alice` is not the proxy.
            Row(rejected: "192.0.2.10:8080@alice:1234"),
            Row(rejected: "socks5://192.0.2.10:8080@alice:1234"),
        ])
    }

    func testRemarkThatLooksLikeAnEndpointNeverReplacesTheHost() {
        check([
            Row("alice:secret@192.0.2.1:1080#HK@v1:2", nil, "192.0.2.1", 1080, "alice", "secret", name: "HK@v1:2"),
            Row("alice:secret@192.0.2.1:1080#HK", nil, "192.0.2.1", 1080, "alice", "secret", name: "HK"),
            Row("192.0.2.1:1080#HK", nil, "192.0.2.1", 1080, name: "HK"),
            Row("socks5://192.0.2.1:1080#bob@proxy.example.com:1080", .socks5, "192.0.2.1", 1080, name: "bob@proxy.example.com:1080"),
            // Either a remark, or user `alice.bob` with password `1080#s3cret`: reject instead of guessing.
            Row(rejected: "socks5://alice.bob:1080#s3cret@proxy.example.com:1080"),
            Row(rejected: "http://alice.bob:8080/s3cret@proxy.example.com:3128"),
            Row(rejected: "socks5://bob@corp.example:1234#x@proxy.example.com:1080"),
        ])
    }

    func testMissingUserOrPassword() {
        check([
            Row(rejected: ":secret@192.0.2.1:1080"),
            Row(rejected: "socks5://:secret@192.0.2.1:1080"),
            Row(rejected: "192.0.2.1:1080::secret"),
        ])
        XCTAssertEqual(ProxyStringParser.parse("alice:@192.0.2.1:1080")?.password ?? "", "")
        XCTAssertNil(ProxyStringParser.parse("alice@192.0.2.1:1080")?.password)
    }

    func testSuggestedNameNeverSharesTextWithThePassword() {
        let endpoint = "192.0.2.1:1080"
        for (input, name) in [
            ("socks5://alice:Secret9@192.0.2.1:1080#my SECRET9", endpoint),
            ("socks5://alice:x7@192.0.2.1:1080#x7-node", endpoint),
            ("socks5://alice:longsecret@192.0.2.1:1080#secret", endpoint),
            ("socks5://alice:a%23bcd@192.0.2.1:1080#a%2523bcd", endpoint),
            // The part of an unescaped password behind `#`.
            ("socks5://192.0.2.1:1080:alice:tail#tail", endpoint),
            ("socks5://alice:secret@192.0.2.1:1080#US-1", "US-1"),
        ] {
            XCTAssertEqual(ProxyStringParser.parse(input)?.suggestedName, name, input)
        }
    }

    func testBatchKeepsPhysicalLineNumbersForEveryLineEnding() {
        let lines = ProxyStringParser.parseBatch("\u{FEFF}192.0.2.1:1\r\n\r192.0.2.2:2\u{2028}# x\u{2029}\u{200B}192.0.2.3:3\u{FEFF}\n")
        XCTAssertEqual(lines.map(\.lineNumber), [1, 3, 5])
        XCTAssertEqual(lines.map { $0.parsed?.port }, [1, 2, 3])
    }

    // MARK: - Lists

    private func batch(_ line: String) -> BatchProxyParseLine? { ProxyStringParser.parseBatch(line).first }

    func testBatchAcceptsColumnsWithOptionalLabelAndScheme() {
        let login = ParsedProxyString(host: "192.0.2.1", port: 1080, username: "alice", password: "secret")
        func expect(_ line: String, _ expected: ParsedProxyString, kind: ProxyKind? = nil, name: String? = nil, _ at: UInt = #line) {
            var expected = expected
            (expected.kind, expected.suggestedName) = (kind, name)
            XCTAssertEqual(batch(line)?.parsed, expected, line, line: at)
            XCTAssertNil(batch(line)?.failure, line, line: at)
        }
        for line in ["192.0.2.1,1080,alice,secret", "192.0.2.1, 1080, alice, secret", "192.0.2.1\t1080\talice\tsecret",
                     "192.0.2.1\t\t1080\t\talice\tsecret", "192.0.2.1   1080 alice    secret", "192.0.2.1:1080 alice secret",
                     "192.0.2.1:1080,alice,secret", "192.0.2.1:1080:alice:secret,"] {
            expect(line, login)
        }
        for line in ["192.0.2.1,1080,alice,secret,US-1", "192.0.2.1 1080 alice secret US-1", "192.0.2.1:1080:alice:secret US-1",
                     "192.0.2.1:1080:alice:secret\tUS-1", "192.0.2.1:1080:alice:secret # US-1", "US-1\t192.0.2.1:1080:alice:secret",
                     "US-1,192.0.2.1,1080,alice,secret", "alice:secret@192.0.2.1:1080 US-1", "alice:secret@192.0.2.1:1080,US-1"] {
            expect(line, login, name: "US-1")
        }
        expect("192.0.2.1:1080:alice:secret\tUS, West 1", login, name: "US, West 1")
        expect("socks5h://alice:secret@192.0.2.1:1080 US West", login, kind: .socks5, name: "US West")
        expect("https://alice:secret@192.0.2.1:1080#US, West", login, kind: .httpConnect, name: "US, West")
        expect("socks5://192.0.2.1 1080 alice secret", login, kind: .socks5)
        expect("http,192.0.2.1,1080,alice,secret", login, kind: .httpConnect)

        let open = ParsedProxyString(host: "192.0.2.1", port: 1080)
        expect("192.0.2.1:1080 US-1", open, name: "US-1")
        expect("192.0.2.1,1080,,,100% US", open, name: "100% US")
        expect("2001:db8::1 1080", ParsedProxyString(host: "2001:db8::1", port: 1080))
        // Separators inside a password are fine where the server follows it.
        expect("alice:a b,c@192.0.2.1:1080", ParsedProxyString(host: "192.0.2.1", port: 1080, username: "alice", password: "a b,c"))
        expect("192.0.2.1 1080 alice p@ss:1234", ParsedProxyString(host: "192.0.2.1", port: 1080, username: "alice", password: "p@ss:1234"))
    }

    func testBatchSaysWhatIsWrongWithALine() {
        for (line, failure) in [
            ("hello", .missingPort), ("192.0.2.1", .missingPort), ("192.0.2.1:99999:alice:secret", .invalidPort),
            ("192.0.2.1 0 alice secret", .invalidPort), ("b\u{FC}cher.example:1080", .invalidHost), ("b\u{FC}cher.example 1080", .invalidHost),
            ("2001:db8::1:1080:alice:secret", .unbracketedIPv6), ("vmess://c2VjcmV0", .unsupportedScheme("vmess")),
            ("alice@192.0.2.1:1080", .missingPassword), ("192.0.2.1:1080:alice", .missingPassword), ("192.0.2.1,1080,alice,,US", .missingPassword),
            (":secret@192.0.2.1:1080", .emptyUsername), ("192.0.2.1,1080,,secret", .emptyUsername),
            ("192.0.2.1:1080:alice:se,cret", .ambiguousComma), ("alice.bob:1234:x@proxy.example.com:1080", .ambiguousHost),
            ("alice:1234 x y@proxy.example.com:1080", .ambiguousHost), ("US 1 192.0.2.1 1080", .ambiguousHost),
            ("192.0.2.1:1080, 192.0.2.2:1080", .multipleProxies),
            ("alice:secret@192.0.2.1:1080 bob:secret@192.0.2.2:1080", .multipleProxies),
            ("192.0.2.1,1080,alice,secret,US,1", .tooManyColumns), (String(repeating: "a", count: 5000), .tooLong),
        ] as [(String, ProxyParseFailure)] {
            XCTAssertEqual(batch(line)?.failure, failure, line)
            XCTAssertFalse(String(describing: batch(line)?.failure).contains("secret"), line)
        }
    }

    func testBatchLabelNeverSharesTextWithThePassword() {
        XCTAssertEqual(batch("192.0.2.1 1080 alice secret secret-1")?.parsed?.suggestedName, "192.0.2.1:1080")
    }

    /// Typing is not pasting: filling in at the first port digit sent every later keystroke into the host field.
    func testAutoFillNeverFiresWhileTyping() {
        for text in ["http://proxy.example.com:8080", "alice:secret@proxy.example.com:8080", "192.0.2.4:8080:u:pass"] {
            for end in text.indices.dropFirst() {
                XCTAssertNil(ProxyStringParser.parseForAutoFill(oldValue: String(text[..<end]).dropLastCharacter,
                                                                newValue: String(text[..<end])), String(text[..<end]))
            }
        }
    }

    func testVeryLongLineIsRejectedQuickly() {
        XCTAssertNil(ProxyStringParser.parse("socks5://" + String(repeating: "@", count: 200_000)))
    }
}

private extension String {
    var dropLastCharacter: String { String(dropLast()) }
}

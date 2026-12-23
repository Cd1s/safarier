import XCTest
@testable import SafarierCore

final class ProxyStringParserTests: XCTestCase {
    func testParsesHostPortUserPassWithHalfAndFullWidthColons() throws {
        let half = try XCTUnwrap(ProxyStringParser.parse("192.0.2.10:8080:alice:s3cr3t"))
        XCTAssertNil(half.kind)
        XCTAssertEqual(half.host, "192.0.2.10")
        XCTAssertEqual(half.port, 8080)
        XCTAssertEqual(half.username, "alice")
        XCTAssertEqual(half.password, "s3cr3t")

        let full = try XCTUnwrap(ProxyStringParser.parse("proxy.example.com:1080：bob：pa:ss"))
        XCTAssertEqual(full.host, "proxy.example.com")
        XCTAssertEqual(full.port, 1080)
        XCTAssertEqual(full.username, "bob")
        XCTAssertEqual(full.password, "pa:ss")
    }

    func testParsesURLAndAtSeparatedFormats() throws {
        let socks = try XCTUnwrap(ProxyStringParser.parse("socks5://user%401:p%3Ass@127.0.0.1:1080/"))
        XCTAssertEqual(socks.kind, .socks5)
        XCTAssertEqual(socks.host, "127.0.0.1")
        XCTAssertEqual(socks.port, 1080)
        XCTAssertEqual(socks.username, "user@1")
        XCTAssertEqual(socks.password, "p:ss")

        let http = try XCTUnwrap(ProxyStringParser.parse("http://u1:p1@198.51.100.2:3128"))
        XCTAssertEqual(http.kind, .httpConnect)
        XCTAssertEqual(http.host, "198.51.100.2")
        XCTAssertEqual(http.port, 3128)
        XCTAssertEqual(http.username, "u1")
        XCTAssertEqual(http.password, "p1")

        let atOnly = try XCTUnwrap(ProxyStringParser.parse("u2:p2@example.org:8888"))
        XCTAssertNil(atOnly.kind)
        XCTAssertEqual(atOnly.host, "example.org")
        XCTAssertEqual(atOnly.port, 8888)
        XCTAssertEqual(atOnly.username, "u2")
        XCTAssertEqual(atOnly.password, "p2")
    }

    func testHandlesIPv6AndInvalidInputs() throws {
        let bracketed = try XCTUnwrap(ProxyStringParser.parse("[::1]:1080:user:pass"))
        XCTAssertEqual(bracketed.host, "::1")
        XCTAssertEqual(bracketed.port, 1080)
        XCTAssertEqual(bracketed.username, "user")
        XCTAssertEqual(bracketed.password, "pass")

        XCTAssertNil(ProxyStringParser.parse("2001:db8::1"))
        XCTAssertNil(ProxyStringParser.parse("example.com"))
        XCTAssertNil(ProxyStringParser.parse("192.0.2.4:70000:u:p"))
        XCTAssertNil(ProxyStringParser.parse(""))
    }

    func testAutoFillSkipsSingleCharHostPortTypingButTriggersOnPaste() {
        XCTAssertNil(ProxyStringParser.parseForAutoFill(oldValue: "192.0.2.4:80", newValue: "192.0.2.4:808"))
        XCTAssertNotNil(ProxyStringParser.parseForAutoFill(oldValue: "", newValue: "192.0.2.4:8080"))
        // One more character is a keystroke: filling in here would send the rest of the password into the host field.
        XCTAssertNil(ProxyStringParser.parseForAutoFill(oldValue: "192.0.2.4:8080:u:", newValue: "192.0.2.4:8080:u:p"))
        XCTAssertNotNil(ProxyStringParser.parseForAutoFill(oldValue: "127.0.0.1", newValue: "192.0.2.4:8080:u:p"))
    }

    func testParsesFourPartColonProxyContainingAtSignInCredentials() throws {
        let atInPass = try XCTUnwrap(ProxyStringParser.parse("192.0.2.10:8080:alice:p@ss123"))
        XCTAssertEqual(atInPass.host, "192.0.2.10")
        XCTAssertEqual(atInPass.port, 8080)
        XCTAssertEqual(atInPass.username, "alice")
        XCTAssertEqual(atInPass.password, "p@ss123")

        let emailUserNumericPass = try XCTUnwrap(ProxyStringParser.parse("192.0.2.10:8080:alice@example.com:1234"))
        XCTAssertEqual(emailUserNumericPass.host, "192.0.2.10")
        XCTAssertEqual(emailUserNumericPass.port, 8080)
        XCTAssertEqual(emailUserNumericPass.username, "alice@example.com")
        XCTAssertEqual(emailUserNumericPass.password, "1234")
    }

    func testParsesURLQueryFragmentColonPasswordAndRejectsInvalidHosts() throws {
        let withFragment = try XCTUnwrap(ProxyStringParser.parse("socks5://user:pass@198.51.100.4:1080#US-1"))
        XCTAssertEqual(withFragment.kind, .socks5)
        XCTAssertEqual(withFragment.host, "198.51.100.4")
        XCTAssertEqual(withFragment.port, 1080)
        XCTAssertEqual(withFragment.username, "user")
        XCTAssertEqual(withFragment.password, "pass")

        let withQuery = try XCTUnwrap(ProxyStringParser.parse("http://198.51.100.4:8080?tag=1"))
        XCTAssertEqual(withQuery.kind, .httpConnect)
        XCTAssertEqual(withQuery.host, "198.51.100.4")
        XCTAssertEqual(withQuery.port, 8080)

        let colonInPass = try XCTUnwrap(ProxyStringParser.parse("alice:1234:abc@proxy.example.com:8080"))
        XCTAssertEqual(colonInPass.host, "proxy.example.com")
        XCTAssertEqual(colonInPass.port, 8080)
        XCTAssertEqual(colonInPass.username, "alice")
        XCTAssertEqual(colonInPass.password, "1234:abc")

        let ipv6FourPartWithAt = try XCTUnwrap(ProxyStringParser.parse("[2001:db8::1]:1080:alice@example.com:1234"))
        XCTAssertEqual(ipv6FourPartWithAt.host, "2001:db8::1")
        XCTAssertEqual(ipv6FourPartWithAt.port, 1080)
        XCTAssertEqual(ipv6FourPartWithAt.username, "alice@example.com")
        XCTAssertEqual(ipv6FourPartWithAt.password, "1234")

        // 非法主机名（空格、中文、伪 IPv6）不得误触发自动填充
        XCTAssertNil(ProxyStringParser.parse("hello world:8080"))
        XCTAssertNil(ProxyStringParser.parse("[not-ipv6]:8080"))
        XCTAssertNil(ProxyStringParser.parse("错误代码:404:详情"))
    }

    func testExtractsSuggestedNameAndParsesBatchLines() throws {
        let withEncodedTag = try XCTUnwrap(ProxyStringParser.parse("socks5://user:pass@198.51.100.4:1080#%E7%BE%8E%E5%9B%BD-%E4%BD%8F%E5%AE%85"))
        XCTAssertEqual(withEncodedTag.suggestedName, "美国-住宅")
        XCTAssertEqual(withEncodedTag.defaultDisplayName(fallbackKind: .httpConnect), "美国-住宅")

        let noTag = try XCTUnwrap(ProxyStringParser.parse("192.0.2.9:8080:u:p"))
        XCTAssertNil(noTag.suggestedName)
        XCTAssertEqual(noTag.defaultDisplayName(fallbackKind: .httpConnect), "HTTP · 192.0.2.9")

        let rawBatch = """
        socks5://u1:p1@192.0.2.1:1080#US-1

        invalid-line-without-port
        http://203.0.113.2:8080
        """
        let lines = ProxyStringParser.parseBatch(rawBatch)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].lineNumber, 1)
        XCTAssertEqual(lines[0].parsed?.suggestedName, "US-1")
        XCTAssertEqual(lines[1].lineNumber, 3)
        XCTAssertNil(lines[1].parsed)
        XCTAssertEqual(lines[2].lineNumber, 4)
        XCTAssertEqual(lines[2].parsed?.kind, .httpConnect)
    }

    func testPasswordWithUnescapedHashNeverLeaksIntoSuggestedName() throws {
        let withRemark = try XCTUnwrap(
            ProxyStringParser.parse("socks5://user:p#ss@proxy.example.com:1080#HK-01")
        )
        XCTAssertEqual(withRemark.kind, .socks5)
        XCTAssertEqual(withRemark.host, "proxy.example.com")
        XCTAssertEqual(withRemark.port, 1080)
        XCTAssertEqual(withRemark.username, "user")
        XCTAssertEqual(withRemark.password, "p#ss")
        XCTAssertEqual(withRemark.suggestedName, "HK-01")
        XCTAssertFalse(withRemark.suggestedName?.contains("ss") ?? false)

        let withoutRemark = try XCTUnwrap(
            ProxyStringParser.parse("socks5://user:p#ss@proxy.example.com:1080")
        )
        XCTAssertEqual(withoutRemark.kind, .socks5)
        XCTAssertEqual(withoutRemark.host, "proxy.example.com")
        XCTAssertEqual(withoutRemark.port, 1080)
        XCTAssertEqual(withoutRemark.username, "user")
        XCTAssertEqual(withoutRemark.password, "p#ss")
        XCTAssertNil(withoutRemark.suggestedName)

        let numericPrefixHashPass = try XCTUnwrap(
            ProxyStringParser.parse("socks5://user:1080#secret@pass@198.51.100.20:1080#JP-02")
        )
        XCTAssertEqual(numericPrefixHashPass.host, "198.51.100.20")
        XCTAssertEqual(numericPrefixHashPass.port, 1080)
        XCTAssertEqual(numericPrefixHashPass.username, "user")
        XCTAssertEqual(numericPrefixHashPass.password, "1080#secret@pass")
        XCTAssertEqual(numericPrefixHashPass.suggestedName, "JP-02")

        XCTAssertNil(ProxyStringParser.parse("socks5://user:1080#secretpass@broken.invalid"))
    }

    func testSuggestedNameFallsBackToHostPortOnPasswordLeakOrDecodeFailure() throws {
        let sameAsPassword = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:s3cr3t@proxy.example.com:1080#s3cr3t")
        )
        XCTAssertEqual(sameAsPassword.password, "s3cr3t")
        XCTAssertEqual(sameAsPassword.suggestedName, "proxy.example.com:1080")

        let containsPassword = try XCTUnwrap(
            ProxyStringParser.parse("http://alice:p#ss99@203.0.113.10:8080#Node-p%23ss99")
        )
        XCTAssertEqual(containsPassword.password, "p#ss99")
        XCTAssertEqual(containsPassword.suggestedName, "203.0.113.10:8080")

        let badPercentRemark = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:pass123@198.51.100.30:1080#%E7%BE")
        )
        XCTAssertEqual(badPercentRemark.password, "pass123")
        XCTAssertEqual(badPercentRemark.suggestedName, "198.51.100.30:1080")
    }

    func testParsesAtSeparatedPasswordWithMultipleColonsAndPreservesFourPartDisambiguation() throws {
        let multiColon = try XCTUnwrap(
            ProxyStringParser.parse("alice:p:a:s:s@198.51.100.10:1080")
        )
        XCTAssertNil(multiColon.kind)
        XCTAssertEqual(multiColon.host, "198.51.100.10")
        XCTAssertEqual(multiColon.port, 1080)
        XCTAssertEqual(multiColon.username, "alice")
        XCTAssertEqual(multiColon.password, "p:a:s:s")

        let dottedUserNumericColonPass = try XCTUnwrap(
            ProxyStringParser.parse("alice.bob:1234:s:s@198.51.100.10:1080")
        )
        XCTAssertEqual(dottedUserNumericColonPass.host, "198.51.100.10")
        XCTAssertEqual(dottedUserNumericColonPass.port, 1080)
        XCTAssertEqual(dottedUserNumericColonPass.username, "alice.bob")
        XCTAssertEqual(dottedUserNumericColonPass.password, "1234:s:s")

        let fourPartEmailUser = try XCTUnwrap(
            ProxyStringParser.parse("203.0.113.15:8080:alice@example.com:9999")
        )
        XCTAssertEqual(fourPartEmailUser.host, "203.0.113.15")
        XCTAssertEqual(fourPartEmailUser.port, 8080)
        XCTAssertEqual(fourPartEmailUser.username, "alice@example.com")
        XCTAssertEqual(fourPartEmailUser.password, "9999")
    }

    func testBatchParsingHandlesUTF8BOMCRLFLineNumbersAndHashComments() throws {
        let singleWithBOM = try XCTUnwrap(
            ProxyStringParser.parse("\u{FEFF}socks5://alice:p#ss@192.0.2.50:1080#Node-1")
        )
        XCTAssertEqual(singleWithBOM.host, "192.0.2.50")
        XCTAssertEqual(singleWithBOM.port, 1080)
        XCTAssertEqual(singleWithBOM.password, "p#ss")
        XCTAssertEqual(singleWithBOM.suggestedName, "Node-1")

        let crlfBatch = [
            "\u{FEFF}# 批量代理清单",
            "socks5://u1:p#1@198.51.100.1:1080#HK-01",
            "not-a-valid-proxy.invalid",
            "   \t  ",
            "   # 备用节点",
            "alice:p:a:s:s@203.0.113.2:8080"
        ].joined(separator: "\r\n")

        let lines = ProxyStringParser.parseBatch(crlfBatch)
        XCTAssertEqual(lines.count, 3)

        XCTAssertEqual(lines[0].lineNumber, 2)
        XCTAssertEqual(lines[0].parsed?.host, "198.51.100.1")
        XCTAssertEqual(lines[0].parsed?.password, "p#1")
        XCTAssertEqual(lines[0].parsed?.suggestedName, "HK-01")

        XCTAssertEqual(lines[1].lineNumber, 3)
        XCTAssertNil(lines[1].parsed)

        XCTAssertEqual(lines[2].lineNumber, 6)
        XCTAssertEqual(lines[2].parsed?.host, "203.0.113.2")
        XCTAssertEqual(lines[2].parsed?.port, 8080)
        XCTAssertEqual(lines[2].parsed?.username, "alice")
        XCTAssertEqual(lines[2].parsed?.password, "p:a:s:s")

        let crBatch = "http://192.0.2.1:8080\r# comment\rbad.invalid"
        let crLines = ProxyStringParser.parseBatch(crBatch)
        XCTAssertEqual(crLines.count, 2)
        XCTAssertEqual(crLines[0].lineNumber, 1)
        XCTAssertEqual(crLines[0].parsed?.host, "192.0.2.1")
        XCTAssertEqual(crLines[1].lineNumber, 3)
        XCTAssertNil(crLines[1].parsed)
    }

    func testURLFragmentAtHostPortNeverHijacksAuthorityWhilePreservingSpecialPasswordChars() throws {
        let authWithAtFragment = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:secret@198.51.100.2:1080#HK@v1:2")
        )
        XCTAssertEqual(authWithAtFragment.kind, .socks5)
        XCTAssertEqual(authWithAtFragment.host, "198.51.100.2")
        XCTAssertEqual(authWithAtFragment.port, 1080)
        XCTAssertEqual(authWithAtFragment.username, "alice")
        XCTAssertEqual(authWithAtFragment.password, "secret")
        XCTAssertEqual(authWithAtFragment.suggestedName, "HK@v1:2")

        let plainWithAtFragment = try XCTUnwrap(
            ProxyStringParser.parse("socks5://198.51.100.2:1080#HK@node:1")
        )
        XCTAssertEqual(plainWithAtFragment.kind, .socks5)
        XCTAssertEqual(plainWithAtFragment.host, "198.51.100.2")
        XCTAssertEqual(plainWithAtFragment.port, 1080)
        XCTAssertNil(plainWithAtFragment.username)
        XCTAssertNil(plainWithAtFragment.password)
        XCTAssertEqual(plainWithAtFragment.suggestedName, "HK@node:1")

        let hashPassword = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:p#ss@198.51.100.2:1080")
        )
        XCTAssertEqual(hashPassword.kind, .socks5)
        XCTAssertEqual(hashPassword.host, "198.51.100.2")
        XCTAssertEqual(hashPassword.port, 1080)
        XCTAssertEqual(hashPassword.username, "alice")
        XCTAssertEqual(hashPassword.password, "p#ss")
        XCTAssertNil(hashPassword.suggestedName)

        let hashPasswordWithAtFragment = try XCTUnwrap(
            ProxyStringParser.parse("socks5://alice:p#ss@198.51.100.2:1080#HK@v1:2")
        )
        XCTAssertEqual(hashPasswordWithAtFragment.host, "198.51.100.2")
        XCTAssertEqual(hashPasswordWithAtFragment.port, 1080)
        XCTAssertEqual(hashPasswordWithAtFragment.username, "alice")
        XCTAssertEqual(hashPasswordWithAtFragment.password, "p#ss")
        XCTAssertEqual(hashPasswordWithAtFragment.suggestedName, "HK@v1:2")

        let querySlashPassword = try XCTUnwrap(
            ProxyStringParser.parse("http://alice:p?ss/1@proxy.example.com:8080")
        )
        XCTAssertEqual(querySlashPassword.kind, .httpConnect)
        XCTAssertEqual(querySlashPassword.host, "proxy.example.com")
        XCTAssertEqual(querySlashPassword.port, 8080)
        XCTAssertEqual(querySlashPassword.username, "alice")
        XCTAssertEqual(querySlashPassword.password, "p?ss/1")
        XCTAssertNil(querySlashPassword.suggestedName)
    }

    func testFourPartColonPasswordWithAtAndDigitsDoesNotFallbackToBogusHost() throws {
        let fourPartAtDigits = try XCTUnwrap(
            ProxyStringParser.parse("192.0.2.10:8080:alice:p@ss:1234")
        )
        XCTAssertNil(fourPartAtDigits.kind)
        XCTAssertEqual(fourPartAtDigits.host, "192.0.2.10")
        XCTAssertEqual(fourPartAtDigits.port, 8080)
        XCTAssertEqual(fourPartAtDigits.username, "alice")
        XCTAssertEqual(fourPartAtDigits.password, "p@ss:1234")

        let dottedUserAtHost = try XCTUnwrap(
            ProxyStringParser.parse("alice.corp:secret@proxy.example.com:8080")
        )
        XCTAssertNil(dottedUserAtHost.kind)
        XCTAssertEqual(dottedUserAtHost.host, "proxy.example.com")
        XCTAssertEqual(dottedUserAtHost.port, 8080)
        XCTAssertEqual(dottedUserAtHost.username, "alice.corp")
        XCTAssertEqual(dottedUserAtHost.password, "secret")
    }

    func testSchemePrefixedFourPartColonFormatRemainsSupported() throws {
        let ipv4 = try XCTUnwrap(ProxyStringParser.parse("socks5://192.0.2.10:1080:alice:secret"))
        XCTAssertEqual(ipv4.kind, .socks5)
        XCTAssertEqual(ipv4.host, "192.0.2.10")
        XCTAssertEqual(ipv4.port, 1080)
        XCTAssertEqual(ipv4.username, "alice")
        XCTAssertEqual(ipv4.password, "secret")

        let ipv6WithFragment = try XCTUnwrap(ProxyStringParser.parse("http://[2001:db8::1]:8080:alice:secret#HK"))
        XCTAssertEqual(ipv6WithFragment.kind, .httpConnect)
        XCTAssertEqual(ipv6WithFragment.host, "2001:db8::1")
        XCTAssertEqual(ipv6WithFragment.port, 8080)
        XCTAssertEqual(ipv6WithFragment.username, "alice")
        XCTAssertEqual(ipv6WithFragment.password, "secret")
        XCTAssertEqual(ipv6WithFragment.suggestedName, "HK")

        XCTAssertNil(ProxyStringParser.parse("socks5://user:1080#secretpass@broken.invalid"))
    }
}

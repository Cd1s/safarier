import XCTest
import SafarierCore
@testable import SafarierNetwork

final class CustomOutboundTests: XCTestCase {
    func testCustomProxyPreservesCredentialsAndUsesManagedRouting() throws {
        for kind in ProxyKind.allCases {
            let password = "quote\"\\\nsecret"
            let json = try CustomOutbound.encoded([
                "type": .string(kind == .socks5 ? "socks" : "http"), "server": .string("127.0.0.1"),
                "server_port": .number(8080), "username": .string("user"), "password": .string(password),
            ])
            let config = try CustomOutbound.configuration(json: json, inboundPort: 23456)
            XCTAssertEqual(config.outbounds[0]["type"], .string(kind == .socks5 ? "socks" : "http"))
            XCTAssertEqual(config.outbounds[0]["password"], .string(password))
            XCTAssertEqual(config.outbounds[0]["tag"], .string("proxy"))
            XCTAssertEqual(config.inbounds[0]["listen"], .string("127.0.0.1"))
            XCTAssertEqual(config.inbounds[0]["listen_port"], .number(23456))
            XCTAssertEqual(config.route, ["final": .string("proxy")])
        }
    }

    func testAdvancedFieldsRoundTripWithoutLosingPrecision() throws {
        let json = #"{"type":"http","tag":"user-tag","server":"proxy.example","server_port":443,"tls":{"enabled":true,"server_name":"proxy.example"},"custom_numeric_option":1.25}"#
        let object = try CustomOutbound.parse(json)
        XCTAssertEqual(object["tag"], .string("proxy"))
        XCTAssertEqual(object["custom_numeric_option"], .decimal(1.25))
        XCTAssertEqual(try CustomOutbound.parse(CustomOutbound.encoded(object)), object)
    }

    func testRejectsFullConfigurationDirectGroupsAndDetours() {
        for json in ["", "[]", #"{"outbounds":[]}"#,
                     #"{"type":"direct","server":"x","server_port":1}"#,
                     #"{"type":"selector","server":"x","server_port":1}"#,
                     #"{"type":"socks","server":"x","server_port":1,"detour":"direct"}"#,
                     #"{"type":"socks","server":"x","server_port":0}"#,
                     #"{"type":"socks","server":"","server_port":1080}"#] {
            XCTAssertThrowsError(try CustomOutbound.parse(json), json)
        }
    }

    func testRejectsLocalFilesProgramsAndHiddenOptions() {
        func forbidden(_ fields: String, type: String = "trojan") -> String? {
            do {
                _ = try CustomOutbound.parse(#"{"type":"\#(type)","server":"proxy.example","server_port":443,\#(fields)}"#)
                return nil
            } catch CustomOutboundError.forbiddenOption(let name) {
                return name
            } catch {
                return "\(error)"
            }
        }
        XCTAssertEqual(forbidden(#""tls":{"enabled":true,"certificate_path":"/etc/passwd"}"#), "certificate_path")
        XCTAssertEqual(forbidden(#""tls":{"client_key_path":"/k"}"#), "client_key_path")
        XCTAssertEqual(forbidden(#""tls":{"ech":{"enabled":true,"config_path":"/k"}}"#), "config_path")
        XCTAssertEqual(forbidden(#""private_key_path":"~/.ssh/id_ed25519""#, type: "ssh"), "private_key_path")
        XCTAssertEqual(forbidden(#""protect_path":"/tmp/x""#), "protect_path")
        XCTAssertEqual(forbidden(#""list":[{"detour":"direct"}]"#), "detour")
        XCTAssertEqual(forbidden(#""plugin":"v2ray-plugin","plugin_opts":"tls;c\\ert=/etc/passwd""#, type: "shadowsocks"), "cert")
        // sing-box ignores case in option names, so these would work there.
        XCTAssertEqual(forbidden(#""Detour":"direct""#), "Detour")
        XCTAssertEqual(forbidden(#""tls":{"CERTIFICATE_PATH":"/k"}"#), "CERTIFICATE_PATH")
        XCTAssertEqual(forbidden(#""inbound\u017f":[]"#), "inbound\u{017F}")

        XCTAssertNil(forbidden(#""transport":{"type":"ws","path":"/ws","headers":{"Host":"cdn.example","X-File_Path":"1"}}"#))
        XCTAssertNil(forbidden(#""tls":{"enabled":true,"certificate":["-----BEGIN CERTIFICATE-----"]}"#))
        XCTAssertNil(forbidden(#""private_key":"inline","user":"u""#, type: "ssh"))
        XCTAssertNil(forbidden(#""plugin":"v2ray-plugin","plugin_opts":"tls;host=cert.example""#, type: "shadowsocks"))
    }

    func testAcceptsOnlyProtocolsThatConnectToOneServer() {
        for type in ["tor", "wireguard", "bridge", "direct", "selector", "urltest", "Socks", ""] {
            XCTAssertThrowsError(try CustomOutbound.parse(#"{"type":"\#(type)","server":"proxy.example","server_port":443}"#), type)
        }
        for type in ["socks", "http", "shadowsocks", "vless", "vmess", "trojan", "anytls", "hysteria2", "tuic", "ssh"] {
            XCTAssertNoThrow(try CustomOutbound.parse(#"{"type":"\#(type)","server":"proxy.example","server_port":443}"#), type)
        }
    }

    func testRealSingboxChecksAndStartsBothCustomProtocols() throws {
        guard let executable = SingboxProcessManager.locateExecutable() else { throw XCTSkip("本机没有 sing-box") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = SingboxProcessManager(executableURL: executable, stateDirectory: root)
        defer { manager.stopAll() }
        for kind in ProxyKind.allCases {
            let json = try CustomOutbound.encoded([
                "type": .string(kind == .socks5 ? "socks" : "http"),
                "server": .string("192.0.2.1"), "server_port": .number(8080),
            ])
            let normalized = try CustomOutbound.checked(json, executableURL: executable)
            let id = UUID()
            try manager.start(profileID: id, outboundJSON: normalized)
            XCTAssertGreaterThan(try manager.waitUntilReady(profileID: id), 0)
            try manager.stop(profileID: id)
            XCTAssertFalse(manager.isRunning(profileID: id))
        }
        let bad = #"{"type":"http","server":"192.0.2.1","server_port":8080,"invalid_option":true}"#
        XCTAssertThrowsError(try CustomOutbound.checked(bad, executableURL: executable))
    }
}

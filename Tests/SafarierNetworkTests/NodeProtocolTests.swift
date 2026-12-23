import XCTest
import SafarierCore
@testable import SafarierNetwork

/// TUIC v5, Hysteria v1, SSH and ShadowTLS from links, Clash YAML, sing-box JSON and SIP008.
///
/// Field names: https://sing-box.sagernet.org/configuration/outbound/ (tuic, hysteria, shadowtls, ssh) and
/// https://wiki.metacubex.one/config/proxies/ (tuic, hysteria, ss, ssh).
final class NodeProtocolTests: XCTestCase {
    private static let uuid = "00000000-0000-0000-0000-000000000001"
    private static let hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFltf3hXyskh9yXe9nsjVMcjfB3fOR9qCWmeMGadyHLH"
    static let shadowTLSLink = "ss://aes-128-gcm:secret@192.0.2.7:443/?plugin=shadow-tls%3Bhost%3Dtls.example.com%3Bpassword%3Da%5C%3Bb%3D%3D%3Bversion%3D3#ShadowTLS"

    static let clash = """
    proxies:
      - name: TUIC
        type: tuic
        server: tuic.example.com
        port: 10443
        uuid: \(uuid)
        password: 001234
        ip: 192.0.2.10
        heartbeat-interval: 5000
        alpn: [h3]
        reduce-rtt: true
        disable-sni: true
        request-timeout: 8000
        udp-relay-mode: quic
        congestion-controller: bbr
        skip-cert-verify: true
        client-fingerprint: chrome
        fingerprint: ''
        ip-version: ipv4
      - {name: Hysteria, type: hysteria, server: hy.example.com, port: 443, ports: '1000,2000-3000', auth-str: sample, obfs: hidden, protocol: udp, up: 30, down: '200 mbps', sni: tls.example.com, hop-interval: 20, fast-open: true}
      - {name: ShadowTLS, type: ss, server: 192.0.2.7, port: 443, cipher: aes-128-gcm, password: secret, plugin: shadow-tls, client-fingerprint: chrome, ip-version: ipv6, plugin-opts: {host: tls.example.com, password: outer, version: 3, alpn: [h2, http/1.1]}}
      - {name: SSH, type: ssh, server: ssh.example.com, port: 22, username: root, password: sample, host-key: ['\(hostKey)'], host-key-algorithms: [ssh-ed25519]}
      - {name: Trojan Reality, type: trojan, server: t.example.com, port: 443, password: sample, sni: tls.example.com, reality-opts: {public-key: \(SingboxConfigBuilderTests.realityKey), short-id: '01'}}
    """

    static let singbox = """
    // sing-box allows comments.
    {
      "log": {"level": "info"},
      "dns": {"servers": [{"type": "local", "tag": "dns"}]},
      "inbounds": [{"type": "tun"}],
      "outbounds": [
        {"type": "selector", "tag": "select", "outbounds": ["TUIC", "SS"]},
        {"type": "tuic", "tag": "TUIC", "server": "tuic.example.com", "server_port": 443, "uuid": "\(uuid)", "password": "p",
         "congestion_control": "cubic", "udp_relay_mode": "native", "udp_over_stream": false, "zero_rtt_handshake": true, "heartbeat": "10s", "network": "tcp",
         "tls": {"enabled": true, "server_name": "tls.example.com", "alpn": "h3", "insecure": true, "ech": {"enabled": false}},
         "domain_resolver": {"server": "dns", "strategy": "prefer_ipv4"}, "tcp_fast_open": true},
        {"type": "hysteria", "tag": "HY1", "server": "hy.example.com", "server_ports": ["2000:3000"], "hop_interval": "30s", "up_mbps": 10, "down": "50 Mbps",
         "auth": "c2FtcGxl", "obfs": "hidden", "tls": {"enabled": true}},
        {"type": "hysteria2", "tag": "HY2", "server": "hy.example.com", "server_port": 443, "password": "p", "up_mbps": 10, "down_mbps": 50,
         "obfs": {"type": "salamander", "password": "o"}, "tls": {"enabled": true, "server_name": "tls.example.com"}},
        {"type": "shadowsocks", "tag": "SS", "method": "aes-128-gcm", "password": "secret", "detour": "carrier", "multiplex": {"enabled": true}},
        {"type": "shadowtls", "tag": "carrier", "server": "192.0.2.7", "server_port": 443, "version": 3, "password": "outer",
         "tls": {"enabled": true, "server_name": "tls.example.com", "utls": {"enabled": true, "fingerprint": "chrome"}}},
        {"type": "ssh", "tag": "SSH", "server": "ssh.example.com", "user": "admin", "password": "p", "host_key": "\(hostKey)", "client_version": "SSH-2.0-OpenSSH_9.7"},
        {"type": "vless", "tag": "Reality", "server": "v.example.com", "server_port": 443, "uuid": "\(uuid)", "flow": "xtls-rprx-vision", "packet_encoding": "xudp",
         "tls": {"enabled": true, "server_name": "tls.example.com", "utls": {"enabled": true, "fingerprint": "firefox"},
                 "reality": {"enabled": true, "public_key": "\(SingboxConfigBuilderTests.realityKey)", "short_id": "01"}}},
        {"type": "vmess", "tag": "VMess", "server": "m.example.com", "server_port": 443, "uuid": "\(uuid)", "security": "auto", "alter_id": 0,
         "transport": {"type": "ws", "path": "/ws", "headers": {"Host": "cdn.example.com"}, "max_early_data": 2048, "early_data_header_name": "Sec-WebSocket-Protocol"}},
        {"type": "trojan", "tag": "Trojan", "server": "t.example.com", "server_port": 443, "password": "p", "tls": {"enabled": true},
         "transport": {"type": "grpc", "service_name": "svc"}},
        {"type": "socks", "tag": "SOCKS", "server": "192.0.2.8", "server_port": 1080, "version": "5", "username": "u", "password": "p"},
        {"type": "direct", "tag": "direct"},
      ],
      "route": {"final": "select"}
    }
    """

    /// Options of sing-box 1.14 that tune a connection.
    static let tuned = """
    {"outbounds": [
      {"type": "hysteria2", "tag": "Gecko", "server": "hy.example.com", "server_ports": "2000:3000", "hop_interval": "10s", "hop_interval_max": "30s", "password": "p",
       "obfs": {"type": "gecko", "password": "o", "min_packet_size": 600, "max_packet_size": 1300},
       "bbr_profile": "aggressive", "disable_chrome_parrot": true, "realm": null, "tls": {"enabled": true}},
      {"type": "ssh", "tag": "SSH", "server": "ssh.example.com", "password": "p", "cipher": ["aes128-gcm@openssh.com", "aes256-ctr"], "mac": "hmac-sha2-256",
       "kex_algorithm": ["curve25519-sha256"]}
    ]}
    """

    private func outbounds(_ node: SubscriptionNode) throws -> [[String: SingboxJSONValue]] {
        try SingboxConfigBuilder.makeConfiguration(inboundPort: 20_001, node: node).outbounds
    }

    private func outbound(_ node: SubscriptionNode) throws -> [String: SingboxJSONValue] {
        try XCTUnwrap(outbounds(node).first)
    }

    /// The declared types keep these long literals cheap for the compiler.
    private func assertOutbound(_ actual: [String: SingboxJSONValue], _ expected: [String: SingboxJSONValue],
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    private func reason(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> SubscriptionNodeValidationError? {
        do {
            _ = try SubscriptionParser.parseResult(text)
            XCTFail("Must be refused", file: file, line: line)
        } catch SubscriptionParseError.rejectedNode(let node) {
            return node.reason
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
        return nil
    }

    // MARK: - Links

    func testTUICLink() throws {
        let link = "tuic://\(Self.uuid):p%40ss%3Aword@tuic.example.com:443?congestion_control=bbr&alpn=h3,spdy%2F3.1&sni=tls.example.com&udp-relay-mode=quic&allow_insecure=1&fp=chrome#%F0%9F%87%AF%F0%9F%87%B5%20Tokyo"
        let node = try SubscriptionParser.parseLine(link)
        XCTAssertEqual(node.name, "🇯🇵 Tokyo")
        XCTAssertEqual(node.uuid, Self.uuid)
        XCTAssertEqual(node.password, "p@ss:word")
        assertOutbound(try outbound(node), [
            "type": .string("tuic"), "tag": .string("proxy"), "server": .string("tuic.example.com"), "server_port": .number(443),
            "uuid": .string(Self.uuid), "password": .string("p@ss:word"), "congestion_control": .string("bbr"), "udp_relay_mode": .string("quic"),
            "tls": .object(["enabled": .bool(true), "server_name": .string("tls.example.com"), "insecure": .bool(true),
                            "alpn": .array([.string("h3"), .string("spdy/3.1")])]),
        ])
        // The colon between UUID and password can be escaped as well.
        XCTAssertEqual(try SubscriptionParser.parseLine("tuic://\(Self.uuid)%3A50%25@[2001:db8::1]:443").password, "50%")
        XCTAssertEqual(try SubscriptionParser.parseLine("tuic://\(Self.uuid)%3A50%25@[2001:db8::1]:443").server, "2001:db8::1")
    }

    func testTUICWithoutALPNUsesTheOneServersExpect() throws {
        let node = try SubscriptionParser.parseLine("tuic://\(Self.uuid):p@tuic.example.com:443")
        XCTAssertEqual(try outbound(node)["tls"], .object(["enabled": .bool(true), "alpn": .array([.string("h3")])]))
    }

    func testTUICLinksThatCannotRun() {
        XCTAssertEqual(reason("tuic://token@tuic.example.com:443"), .unsupportedOption("TUIC v4"))
        XCTAssertEqual(reason("tuic://not-a-uuid:p@tuic.example.com:443"), .invalidField("uuid"))
        XCTAssertEqual(reason("tuic://\(Self.uuid):p@tuic.example.com:443?congestion_control=brutal"), .unsupportedOption("congestion_control: brutal"))
        XCTAssertEqual(reason("tuic://\(Self.uuid):p@tuic.example.com:443?security=reality&pbk=k"), .unsupportedOption("Reality over QUIC"))
        XCTAssertEqual(reason("tuic://\(Self.uuid):p@tuic.example.com:443?pinSHA256=ab"), .unsupportedOption("certificate pinning"))
    }

    /// The example of https://v1.hysteria.network/docs/uri-scheme/ .
    func testHysteriaLink() throws {
        let node = try SubscriptionParser.parseLine(
            "hysteria://hy.example.com:443?protocol=udp&auth=123456&peer=sni.example.com&insecure=1&upmbps=100&downmbps=200&alpn=hysteria&obfs=xplus&obfsParam=654321#remarks")
        assertOutbound(try outbound(node), [
            "type": .string("hysteria"), "tag": .string("proxy"), "server": .string("hy.example.com"), "server_port": .number(443),
            "auth_str": .string("123456"), "up": .string("100 Mbps"), "down": .string("200 Mbps"), "obfs": .string("654321"),
            "tls": .object(["enabled": .bool(true), "server_name": .string("sni.example.com"), "insecure": .bool(true), "alpn": .array([.string("hysteria")])]),
        ])
    }

    func testHysteriaPortHopping() throws {
        for link in ["hysteria://hy.example.com:443,2000-3000?upmbps=10&downmbps=50", "hysteria://hy.example.com:9?upmbps=10&downmbps=50&mport=443,2000-3000"] {
            let node = try SubscriptionParser.parseLine(link)
            XCTAssertEqual(node.serverPort, 443)
            let result = try outbound(node)
            XCTAssertEqual(result["server_ports"], .array([.string("443:443"), .string("2000:3000")]))
            XCTAssertNil(result["server_port"])
        }
    }

    func testHysteriaLinksThatCannotRun() {
        let base = "hysteria://hy.example.com:443?upmbps=10&downmbps=50"
        XCTAssertEqual(reason(base + "&protocol=faketcp"), .unsupportedOption("protocol: faketcp"))
        XCTAssertEqual(reason(base + "&obfs=xplus"), .missingField("obfsParam"))
        XCTAssertEqual(reason("hysteria://hy.example.com:443?upmbps=10"), .missingField("down"))
        XCTAssertEqual(reason("hysteria://hy.example.com:443?upmbps=fast&downmbps=1"), .invalidField("up"))
        XCTAssertEqual(reason("hysteria://hy.example.com:3000-2000?upmbps=10&downmbps=50"), .invalidField("ports"))
    }

    /// The same node as a link and as a Clash entry must run with the same outbound.
    func testHysteria2LinksMatchTheirClashEntries() throws {
        let pairs = [
            ("hysteria2://letmein@example.com#n", "port: 443, password: letmein"),
            // The example of https://v2.hysteria.network/docs/developers/URI-Scheme/ without its certificate pin.
            ("hysteria2://letmein@example.com:123,5000-6000/?insecure=1&obfs=salamander&obfs-password=gawrgura&sni=real.example.com#n",
             "ports: '123,5000-6000', password: letmein, skip-cert-verify: true, obfs: salamander, obfs-password: gawrgura, sni: real.example.com"),
            ("hy2://user:p%40ss%3A%25@example.com:8443/?insecure=0&alpn=h3#n", "port: 8443, password: 'user:p@ss:%', skip-cert-verify: false, alpn: [h3]"),
            ("HY2://user%3Apass@example.com:443?obfs=gecko&obfs-password=a%26b#n", "port: 443, password: 'user:pass', obfs: gecko, obfs-password: 'a&b'"),
            ("hysteria2://a/b+c==@example.com:443?mport=2000-3000#n", "ports: 2000-3000, password: a/b+c=="),
        ]
        for (link, fields) in pairs {
            let fromLink = try SubscriptionParser.parseLine(link)
            let fromClash = try XCTUnwrap(SubscriptionParser.parse("proxies: [{name: n, type: hysteria2, server: example.com, \(fields)}]").first)
            assertOutbound(try outbound(fromLink), try outbound(fromClash))
            XCTAssertEqual(fromLink.name, "n")
            XCTAssertEqual(fromLink.serverPort, fromClash.serverPort, link)
            XCTAssertEqual(fromLink.password, fromClash.password, link)
        }
        assertOutbound(try outbound(try SubscriptionParser.parseLine(pairs[1].0)), [
            "type": .string("hysteria2"), "tag": .string("proxy"), "server": .string("example.com"), "password": .string("letmein"),
            "server_ports": .array([.string("123:123"), .string("5000:6000")]),
            "obfs": .object(["type": .string("salamander"), "password": .string("gawrgura")]),
            "tls": .object(["enabled": .bool(true), "insecure": .bool(true), "server_name": .string("real.example.com")]),
        ])
        XCTAssertEqual(try SubscriptionParser.parseLine("hy2://p@[2001:db8::1]").server, "2001:db8::1")
    }

    func testHysteria2LinksThatCannotRun() {
        XCTAssertEqual(reason("hysteria2://p@example.com:443?pinSHA256=deadbeef"), .unsupportedOption("certificate pinning"))
        XCTAssertEqual(reason("hysteria2://p@example.com:443?ech=AAAA"), .unsupportedOption("ech"))
        XCTAssertEqual(reason("hysteria2://p@example.com:443?obfs=other&obfs-password=x"), .unsupportedOption("obfs: other"))
        XCTAssertEqual(reason("hysteria2://p@example.com:443?obfs=salamander"), .missingField("obfs-password"))
        XCTAssertEqual(reason("hysteria2://p@example.com:443,70000"), .invalidField("ports"))
        XCTAssertEqual(reason("hysteria2://example.com:443"), .missingCredential)
        XCTAssertThrowsError(try SubscriptionParser.parse("hysteria2+realm://token@example.com/name")) {
            XCTAssertEqual($0 as? SubscriptionParseError, .unsupportedScheme("hysteria2+realm"))
        }
    }

    func testSSHLink() throws {
        let node = try SubscriptionParser.parseLine("ssh://admin:p%40ss@ssh.example.com#SSH")
        assertOutbound(try outbound(node), [
            "type": .string("ssh"), "tag": .string("proxy"), "server": .string("ssh.example.com"), "server_port": .number(22),
            "user": .string("admin"), "password": .string("p@ss"),
        ])
        XCTAssertEqual(try SubscriptionParser.parseLine("ssh://admin:p@[2001:db8::1]:2222").serverPort, 2222)
        XCTAssertEqual(reason("ssh://admin@ssh.example.com:22"), .missingCredential)
        XCTAssertEqual(reason("ssh://admin:p@ssh.example.com:22?key=x"), .unsupportedOption("ssh:// parameters"))
    }

    func testShadowTLSLinks() throws {
        let node = try SubscriptionParser.parseLine(Self.shadowTLSLink)
        let generated = try outbounds(node)
        XCTAssertEqual(generated.count, 3)
        assertOutbound(generated[0], [
             "type": .string("shadowsocks"), "tag": .string("proxy"), "method": .string("aes-128-gcm"), "password": .string("secret"),
             "network": .string("tcp"), "detour": .string("proxy-carrier"),
        ])
        assertOutbound(generated[1], [
             "type": .string("shadowtls"), "tag": .string("proxy-carrier"), "server": .string("192.0.2.7"), "server_port": .number(443),
             "version": .number(3), "password": .string("a;b=="), "tls": .object(["enabled": .bool(true), "server_name": .string("tls.example.com")]),
        ])
        // Shadowrocket names the server of the outer connection in the same object.
        let options = Data(#"{"version":"2","host":"tls.example.com","password":"outer","address":"192.0.2.9","port":"8443"}"#.utf8).base64EncodedString()
        let rocket = try SubscriptionParser.parseLine("ss://aes-128-gcm:secret@192.0.2.7:443?shadow-tls=\(options)#Rocket")
        let carrier = try outbounds(rocket)[1]
        XCTAssertEqual(carrier["server"], .string("192.0.2.9"))
        XCTAssertEqual(carrier["server_port"], .number(8443))
        XCTAssertEqual(carrier["version"], .number(2))
        XCTAssertEqual(reason("ss://aes-128-gcm:secret@192.0.2.7:443?plugin=shadow-tls%3Bversion%3D3"), .missingField("shadow-tls host"))
        XCTAssertEqual(reason("ss://aes-128-gcm:secret@192.0.2.7:443?plugin=shadow-tls%3Bhost%3Da.example%3Bpassword%3Dp%3Bversion%3D4"), .invalidField("shadow-tls version"))
    }

    // MARK: - Clash

    func testClashFields() throws {
        let result = try SubscriptionParser.parseResult(Self.clash)
        XCTAssertFalse(result.isIncomplete, "\(result.rejected)")
        XCTAssertEqual(result.nodes.map(\.type), [.tuic, .hysteria, .shadowsocks, .ssh, .trojan])
        // `ip` replaces the address, and the name stays for TLS. uTLS cannot be used with QUIC.
        assertOutbound(try outbound(result.nodes[0]), [
            "type": .string("tuic"), "tag": .string("proxy"), "server": .string("192.0.2.10"), "server_port": .number(10443),
            "uuid": .string(Self.uuid), "password": .string("001234"), "congestion_control": .string("bbr"), "udp_relay_mode": .string("quic"),
            "heartbeat": .string("5000ms"), "zero_rtt_handshake": .bool(true),
            "tls": .object(["enabled": .bool(true), "server_name": .string("tuic.example.com"), "disable_sni": .bool(true), "insecure": .bool(true),
                            "alpn": .array([.string("h3")])]),
            "domain_resolver": .object(["server": .string("node-dns"), "strategy": .string("ipv4_only")]),
        ])
        assertOutbound(try outbound(result.nodes[1]), [
            "type": .string("hysteria"), "tag": .string("proxy"), "server": .string("hy.example.com"),
            "server_ports": .array([.string("1000:1000"), .string("2000:3000")]), "hop_interval": .string("20s"),
            "auth_str": .string("sample"), "obfs": .string("hidden"), "up": .string("30 Mbps"), "down": .string("200 Mbps"),
            "tls": .object(["enabled": .bool(true), "server_name": .string("tls.example.com")]),
        ])
        let shadowTLS = try outbounds(result.nodes[2])
        XCTAssertNil(shadowTLS[0]["domain_resolver"], "Only the carrier looks up the server")
        assertOutbound(shadowTLS[1], [
            "type": .string("shadowtls"), "tag": .string("proxy-carrier"), "server": .string("192.0.2.7"), "server_port": .number(443),
            "version": .number(3), "password": .string("outer"),
            "tls": .object(["enabled": .bool(true), "server_name": .string("tls.example.com"), "alpn": .array([.string("h2"), .string("http/1.1")]),
                            "utls": .object(["enabled": .bool(true), "fingerprint": .string("chrome")])]),
            "domain_resolver": .object(["server": .string("node-dns"), "strategy": .string("ipv6_only")]),
        ])
        assertOutbound(try outbound(result.nodes[3]), [
            "type": .string("ssh"), "tag": .string("proxy"), "server": .string("ssh.example.com"), "server_port": .number(22), "user": .string("root"),
            "password": .string("sample"), "host_key": .array([.string(Self.hostKey)]), "host_key_algorithms": .array([.string("ssh-ed25519")]),
        ])
        guard case .object(let tls)? = try outbound(result.nodes[4])["tls"] else { return XCTFail("TLS missing") }
        XCTAssertEqual(tls["reality"], .object(["enabled": .bool(true), "public_key": .string(SingboxConfigBuilderTests.realityKey), "short_id": .string("01")]))
    }

    func testClashOptionsThatCannotRunAreRejectedOneByOne() throws {
        let cases: [(String, SubscriptionNodeValidationError)] = [
            ("type: tuic, token: secret", .unsupportedOption("TUIC v4")),
            ("type: tuic, uuid: \(Self.uuid), password: secret, fingerprint: 'aa:bb'", .unsupportedOption("certificate pinning")),
            ("type: tuic, uuid: \(Self.uuid), password: secret, dialer-proxy: other", .unsupportedOption("dialer-proxy")),
            ("type: tuic, uuid: \(Self.uuid), password: secret, ech-opts: {enable: true}", .unsupportedOption("ech-opts")),
            ("type: hysteria, up: 10, down: 10, protocol: wechat-video", .unsupportedOption("protocol: wechat-video")),
            ("type: hysteria, up: 10", .missingField("down")),
            ("type: ssh, username: root, private-key: ~/.ssh/id_ed25519", .unsupportedOption("private key file")),
            ("type: ss, cipher: aes-128-gcm, password: secret, plugin: restls", .unsupportedOption("plugin: restls")),
            ("type: tuic, uuid: {shape: wrong}", .malformed),
        ]
        let lines = cases.enumerated().map { "  - {name: bad \($0.offset), server: 192.0.2.1, port: 443, \($0.element.0)}" }
        let result = try SubscriptionParser.parseResult("proxies:\n" + lines.joined(separator: "\n") + "\n  - {name: good, type: socks5, server: 192.0.2.2, port: 1080}")
        XCTAssertEqual(result.nodes.map(\.name), ["good"])
        XCTAssertEqual(result.rejected.map(\.reason), cases.map(\.1))
        XCTAssertEqual(result.rejected.map(\.position), Array(1...cases.count))
        XCTAssertEqual(result.rejected.first?.name, "bad 0")
        XCTAssertFalse("\(result.rejected)".contains("secret"))
    }

    /// These nodes worked before without the settings, so they stay, but the user has to know.
    func testIgnoredClashSettingsAreNamed() throws {
        let base = "server: 192.0.2.1, port: 443, password: secret"
        let result = try SubscriptionParser.parseResult("""
        proxies:
          - {name: pin, type: trojan, \(base), skip-cert-verify: true, fingerprint: 'aa:bb:cc'}
          - {name: chained, type: ss, cipher: aes-128-gcm, \(base), dialer-proxy: other, fingerprint: 'dd:ee'}
          - {name: unset, type: trojan, \(base), fingerprint: '', dialer-proxy: ~, client-fingerprint: chrome, ech-opts: {enable: false}}
          - {name: more, type: anytls, \(base), name-cert-verify: tls.example.com, ech-opts: {enable: true}}
          - {name: plugin, type: ss, cipher: aes-128-gcm, \(base), plugin: v2ray-plugin, plugin-opts: {mode: websocket, tls: true, fingerprint: 'ff:00'}}
          - {name: broken, type: trojan, server: 192.0.2.1, port: 443, fingerprint: 'aa:bb'}
          - {name: refused, type: tuic, uuid: \(Self.uuid), \(base), fingerprint: 'aa:bb'}
        """)
        XCTAssertEqual(result.nodes.map(\.name), ["pin", "chained", "unset", "more", "plugin"])
        XCTAssertEqual(result.rejected.map(\.name), ["broken", "refused"])
        XCTAssertEqual(result.ignored, [
            NodeWithIgnoredSettings(position: 1, name: "pin", type: "trojan", settings: ["fingerprint"]),
            NodeWithIgnoredSettings(position: 2, name: "chained", type: "ss", settings: ["fingerprint", "dialer-proxy"]),
            NodeWithIgnoredSettings(position: 4, name: "more", type: "anytls", settings: ["name-cert-verify", "ech-opts"]),
            NodeWithIgnoredSettings(position: 5, name: "plugin", type: "ss", settings: ["plugin-opts.fingerprint"]),
        ])
        XCTAssertTrue(result.isIncomplete)
        XCTAssertTrue(try SubscriptionParser.parseResult(Self.clash).ignored.isEmpty)
    }

    func testIgnoredPinsAndECHInLinksAreNamed() throws {
        let vmess = #"{"ps":"VMess","add":"192.0.2.1","port":"443","id":"\#(Self.uuid)","net":"ws","tls":"tls","pcs":"ab"}"#
        let result = try SubscriptionParser.parseResult([
            "vless://\(Self.uuid)@192.0.2.1:443?security=tls&pcs=ab&ech=AAAA&vcn=a.example.com#VLESS",
            "trojan://p@192.0.2.1:443?pinSHA256=ab#Trojan",
            "anytls://p@192.0.2.1:443?ech=AAAA#AnyTLS",
            "vmess://" + Data(vmess.utf8).base64EncodedString(),
            "vless://\(Self.uuid)@192.0.2.1:443?security=reality&pbk=\(SingboxConfigBuilderTests.realityKey)&pqv=ab#Reality",
            "trojan://p@192.0.2.1:443?ech=&fp=chrome&sni=a.example.com#unset",
            "vless://\(Self.uuid)@192.0.2.1:80?security=none&pcs=ab#plain",
        ].joined(separator: "\n"))
        XCTAssertEqual(result.nodes.count, 7)
        XCTAssertEqual(result.ignored, [
            NodeWithIgnoredSettings(position: 1, name: "VLESS", type: "vless", settings: ["ech", "pcs", "vcn"]),
            NodeWithIgnoredSettings(position: 2, name: "Trojan", type: "trojan", settings: ["pinSHA256"]),
            NodeWithIgnoredSettings(position: 3, name: "AnyTLS", type: "anytls", settings: ["ech"]),
            NodeWithIgnoredSettings(position: 4, name: "VMess", type: "vmess", settings: ["pcs"]),
            NodeWithIgnoredSettings(position: 5, name: "Reality", type: "vless", settings: ["pqv"]),
        ])
    }

    /// The update that reads hysteria2 links directly must not lose environments bound to the Clash name.
    func testNodeKeepsItsIdentityBetweenClashAndLink() throws {
        let clash = try SubscriptionParser.parse(
            "proxies: [{name: HK 01, type: hysteria2, server: Example.com, ports: '5000-6000,123', password: 'user:pw', sni: a.example.com}]")
        let link = try SubscriptionParser.parse("hysteria2://user:pw@example.com:123,5000-6000?sni=b.example.com#%F0%9F%87%AD%F0%9F%87%B0%20Hong%20Kong")
        XCTAssertEqual(SubscriptionNodeMatcher(old: clash, new: link).outcome(for: "HK 01"), .moved(to: "🇭🇰 Hong Kong"))
    }

    // MARK: - sing-box JSON

    func testSingboxFileImportsNodesOnly() throws {
        for text in [Self.singbox, Data(Self.singbox.utf8).base64EncodedString()] {
            let result = try SubscriptionParser.parseResult(text)
            XCTAssertFalse(result.isIncomplete, "\(result.rejected) \(result.skippedSchemes)")
            XCTAssertEqual(result.nodes.map(\.name), ["TUIC", "HY1", "HY2", "SS", "SSH", "Reality", "VMess", "Trojan", "SOCKS"])
        }
        let nodes = try SubscriptionParser.parse(Self.singbox)
        assertOutbound(try outbound(nodes[0]), [
            "type": .string("tuic"), "tag": .string("proxy"), "server": .string("tuic.example.com"), "server_port": .number(443),
            "uuid": .string(Self.uuid), "password": .string("p"), "congestion_control": .string("cubic"), "udp_relay_mode": .string("native"),
            "heartbeat": .string("10s"), "zero_rtt_handshake": .bool(true),
            "tls": .object(["enabled": .bool(true), "server_name": .string("tls.example.com"), "insecure": .bool(true), "alpn": .array([.string("h3")])]),
            "domain_resolver": .object(["server": .string("node-dns"), "strategy": .string("prefer_ipv4")]),
        ])
        assertOutbound(try outbound(nodes[1]), [
            "type": .string("hysteria"), "tag": .string("proxy"), "server": .string("hy.example.com"), "server_ports": .array([.string("2000:3000")]),
            "hop_interval": .string("30s"), "up": .string("10 Mbps"), "down": .string("50 Mbps"), "auth": .string("c2FtcGxl"), "obfs": .string("hidden"),
            "tls": .object(["enabled": .bool(true)]),
        ])
        XCTAssertEqual(try outbound(nodes[2])["up_mbps"], .number(10))
        XCTAssertEqual(try outbounds(nodes[3])[1]["password"], .string("outer"))
        XCTAssertEqual(try outbound(nodes[4])["server_port"], .number(22))
        XCTAssertEqual(try outbound(nodes[4])["client_version"], .string("SSH-2.0-OpenSSH_9.7"))
        XCTAssertEqual(try outbound(nodes[5])["tls"], .object([
            "enabled": .bool(true), "server_name": .string("tls.example.com"), "utls": .object(["enabled": .bool(true), "fingerprint": .string("firefox")]),
            "reality": .object(["enabled": .bool(true), "public_key": .string(SingboxConfigBuilderTests.realityKey), "short_id": .string("01")]),
        ]))
        XCTAssertEqual(try outbound(nodes[6])["transport"], .object([
            "type": .string("ws"), "path": .string("/ws"), "headers": .object(["Host": .string("cdn.example.com")]),
            "max_early_data": .number(2048), "early_data_header_name": .string("Sec-WebSocket-Protocol"),
        ]))
        XCTAssertEqual(try outbound(nodes[7])["transport"], .object(["type": .string("grpc"), "service_name": .string("svc")]))
    }

    func testSingboxOptionsThatCannotBeExpressedAreNamed() throws {
        let tls = #""tls": {"enabled": true"#
        let cases: [(String, SubscriptionNodeValidationError)] = [
            (#""type": "ssh", "password": "p", "private_key_path": "/Users/Shared/key""#, .unsupportedOption("private_key_path")),
            (#""type": "trojan", "password": "p", "detour": "other""#, .unsupportedOption("detour")),
            (#""type": "trojan", "password": "p", "bind_interface": "en0""#, .unsupportedOption("bind_interface")),
            (#""type": "trojan", "password": "p", \#(tls), "certificate_path": "/etc/hosts"}"#, .unsupportedOption("certificate_path")),
            (#""type": "trojan", "password": "p", \#(tls), "min_version": "1.3"}"#, .unsupportedOption("min_version")),
            (#""type": "trojan", "password": "p", "transport": {"type": "ws", "headers": {"X-Key": "v"}}"#, .unsupportedOption("X-Key")),
            (#""type": "trojan", "password": "p", "network": "udp""#, .unsupportedOption("network: udp")),
            (#""type": "trojan", "password": 5.5"#, .invalidField("password")),
            (#""type": "socks", "version": "4a""#, .unsupportedOption("version: 4a")),
            (#""type": "tuic", "uuid": "\#(Self.uuid)", "password": "p""#, .missingField("tls")),
            (#""type": "shadowsocks", "password": "p""#, .missingField("method")),
            (#""type": "shadowtls", "version": 3"#, .unsupportedOption("ShadowTLS without Shadowsocks")),
        ]
        let bad = cases.map { #"{"tag": "bad", "server": "192.0.2.1", "server_port": 443, \#($0.0)}"# }
        let good = #"{"type": "http", "tag": "good", "server": "192.0.2.2", "server_port": 8080}"#
        let result = try SubscriptionParser.parseResult(#"{"outbounds": ["# + (bad + [#"{"type": "wireguard", "tag": "wg"}"#, good]).joined(separator: ",") + "]}")
        XCTAssertEqual(result.nodes.map(\.name), ["good"])
        XCTAssertEqual(result.rejected.map(\.reason), cases.map(\.1))
        XCTAssertEqual(result.skippedSchemes, ["wireguard": 1])
    }

    func testTuningOptionsArePassedOn() throws {
        let result = try SubscriptionParser.parseResult(Self.tuned)
        XCTAssertFalse(result.isIncomplete, "\(result)")
        assertOutbound(try outbound(result.nodes[0]), [
            "type": .string("hysteria2"), "tag": .string("proxy"), "server": .string("hy.example.com"), "password": .string("p"),
            "server_ports": .array([.string("2000:3000")]), "hop_interval": .string("10s"), "hop_interval_max": .string("30s"),
            "obfs": .object(["type": .string("gecko"), "password": .string("o"), "min_packet_size": .number(600), "max_packet_size": .number(1300)]),
            "bbr_profile": .string("aggressive"), "disable_chrome_parrot": .bool(true), "tls": .object(["enabled": .bool(true)]),
        ])
        assertOutbound(try outbound(result.nodes[1]), [
            "type": .string("ssh"), "tag": .string("proxy"), "server": .string("ssh.example.com"), "server_port": .number(22),
            "user": .string("root"), "password": .string("p"), "cipher": .array([.string("aes128-gcm@openssh.com"), .string("aes256-ctr")]),
            "mac": .array([.string("hmac-sha2-256")]), "kex_algorithm": .array([.string("curve25519-sha256")]),
        ])
    }

    /// Each of these values would keep sing-box from starting.
    func testTuningValuesThatSingboxRefusesAreIgnoredAndNamed() throws {
        let base = #""server": "192.0.2.1", "server_port": 443, "password": "p", "tls": {"enabled": true}"#
        let result = try SubscriptionParser.parseResult(#"""
        {"outbounds": [
          {"type": "hysteria2", "tag": "a", \#(base), "bbr_profile": "fast", "hop_interval_max": 30, "brutal_debug": true,
           "obfs": {"type": "gecko", "password": "o", "min_packet_size": 1300}},
          {"type": "hysteria2", "tag": "b", \#(base), "obfs": {"type": "gecko", "password": "o", "max_packet_size": "big"}},
          {"type": "hysteria2", "tag": "off", \#(base), "bbr_profile": "", "disable_chrome_parrot": false, "obfs": {"type": "salamander", "password": "o", "min_packet_size": 9999}},
          {"type": "ssh", "tag": "c", "server": "192.0.2.1", "user": "u", "password": "p", "cipher": [{"no": "text"}], "mac": "a b"},
          {"type": "hysteria2", "tag": "realm", "password": "p", "tls": {"enabled": true}, "realm": {"server_url": "https://realm.example.com", "realm_id": "r"}}
        ]}
        """#)
        XCTAssertEqual(result.nodes.map(\.name), ["a", "b", "off", "c"])
        XCTAssertEqual(result.ignored.map(\.settings), [["obfs.min_packet_size", "hop_interval_max", "bbr_profile", "brutal_debug"], ["obfs.max_packet_size"], ["cipher", "mac"]])
        XCTAssertEqual(result.ignored.map(\.name), ["a", "b", "c"])
        XCTAssertEqual(result.rejected, [RejectedNode(position: 5, name: "realm", type: "hysteria2", reason: .unsupportedOption("realm"))])
        XCTAssertEqual(try outbound(result.nodes[0])["obfs"], .object(["type": .string("gecko"), "password": .string("o")]))
    }

    func testClashGeckoWithPacketSizes() throws {
        let base = "type: hysteria2, server: hy.example.com, port: 443, password: p, obfs: gecko, obfs-password: o"
        let result = try SubscriptionParser.parseResult("""
        proxies:
          - {name: plain, \(base)}
          - {name: sizes, \(base), obfs-min-packet-size: 600, obfs-max-packet-size: 1300}
          - {name: wrong, \(base), obfs-min-packet-size: many}
        """)
        XCTAssertTrue(result.rejected.isEmpty)
        XCTAssertEqual(result.nodes.count, 3)
        let defaults: [String: SingboxJSONValue] = ["type": .string("gecko"), "password": .string("o")]
        var sizes = defaults
        sizes["min_packet_size"] = .number(600)
        sizes["max_packet_size"] = .number(1300)
        for (node, expected) in zip(result.nodes, [defaults, sizes, defaults]) {
            XCTAssertEqual(try outbound(node)["obfs"], .object(expected), node.name)
        }
        XCTAssertEqual(result.ignored, [NodeWithIgnoredSettings(position: 3, name: "wrong", type: "hysteria2", settings: ["obfs-min-packet-size"])])
    }

    // MARK: - Limits

    func testOversizedSubscriptionsAreRefused() {
        XCTAssertThrowsError(try SubscriptionParser.parseResult(String(repeating: "#", count: SubscriptionLimits.bytes + 1))) {
            XCTAssertEqual($0 as? SubscriptionParseError, .tooLarge(8))
        }
        let count = SubscriptionLimits.entries + 1
        let link = "socks5://192.0.2.1:1080"
        func list(_ item: String, _ separator: String) -> String { Array(repeating: item, count: count).joined(separator: separator) }
        let texts: [String] = [
            list(link, "\n"),
            "{\"outbounds\": [\(list(#"{"type":"direct"}"#, ","))]}",
            "{\"version\": 1, \"servers\": [\(list("{}", ","))]}",
            "proxies:\n  - &a {name: a, type: socks5, server: 192.0.2.1, port: 1080}\n\(list("  - *a", "\n"))",
        ]
        for text in texts {
            XCTAssertThrowsError(try SubscriptionParser.parseResult(text), String(text.prefix(40))) {
                XCTAssertEqual($0 as? SubscriptionParseError, .tooManyNodes(10_000), String(text.prefix(40)))
            }
        }
    }

    func testNamesAreCutAndCleaned() throws {
        let long = String(repeating: "长", count: 300)
        let hidden = "A%E2%80%AEB%E2%80%8B%0AC%1B%5B31m"
        let result = try SubscriptionParser.parseResult([
            "socks5://192.0.2.1:1080#\(hidden)", "socks5://192.0.2.2:1080#\(long)", "socks5://192.0.2.3:1080#%E2%80%8F%E2%80%8B",
            "socks5://192.0.2.4:1080#%F0%9F%87%AF%F0%9F%87%B5%20%F0%9F%91%A8%E2%80%8D%F0%9F%91%A9",
            "tuic://token@192.0.2.5:443#\(hidden)",
        ].joined(separator: "\n"))
        XCTAssertEqual(result.nodes.map(\.name), ["AB C [31m", String(repeating: "长", count: 128) + "…", "192.0.2.3", "🇯🇵 👨\u{200D}👩"])
        XCTAssertEqual(result.rejected.map(\.name), ["AB C [31m"])
        XCTAssertLessThan(SubscriptionLimits.displayName("e" + String(repeating: "\u{301}", count: 100_000)).unicodeScalars.count, 600)
        let types = try SubscriptionParser.parseResult("proxies: [{type: \(String(repeating: "x", count: 5000))}, {name: a, type: socks5, server: 192.0.2.1, port: 1080}]")
        XCTAssertEqual(types.skippedSchemes.keys.first?.count, 33)
    }

    func testOtherJSONIsNotMistakenForSingbox() throws {
        XCTAssertThrowsError(try SubscriptionParser.parseResult(#"{"outbounds": [{"protocol": "vless", "settings": {}}]}"#)) {
            XCTAssertEqual($0 as? SubscriptionParseError, .unsupportedScheme("Xray JSON"))
        }
        XCTAssertThrowsError(try SubscriptionParser.parseResult(#"{"error": "expired"}"#)) {
            XCTAssertEqual($0 as? SubscriptionParseError, .invalidClash)
        }
        let clash = #"{"proxies": [{"name": "a", "type": "socks5", "server": "192.0.2.1", "port": 1080}]}"#
        XCTAssertEqual(try SubscriptionParser.parse(clash).map(\.type), [.socks])
        XCTAssertTrue(try SubscriptionParser.parse(#"{"outbounds": [{"type": "direct", "tag": "direct"}]}"#).isEmpty)
    }

    // MARK: - SIP008

    /// https://shadowsocks.org/doc/sip008.html
    func testSIP008() throws {
        let text = """
        {
          "version": 1,
          "servers": [
            {"id": "27b8a625-4f4b-4428-9f0f-8a2317db7c79", "remarks": "Plain", "server": "ss.example.com", "server_port": 8388, "password": "p",
             "method": "chacha20-ietf-poly1305", "plugin": "", "plugin_opts": ""},
            {"id": "7842c068-c667-41f2-8f7d-04feece3cb67", "remarks": "Obfs", "server": "2001:db8::1", "server_port": "8389", "password": "p",
             "method": "aes-256-gcm", "plugin": "obfs-local", "plugin_opts": "obfs=http;obfs-host=cdn.example.com", "group": "custom"},
            {"remarks": "Kcptun", "server": "ss.example.com", "server_port": 8390, "password": "p", "method": "aes-256-gcm", "plugin": "kcptun"},
            {"remarks": "", "server": "ss.example.com", "server_port": 8391, "password": "p", "method": "rot13"}
          ],
          "bytes_used": 274877906944
        }
        """
        let result = try SubscriptionParser.parseResult(text)
        XCTAssertEqual(result.nodes.map(\.name), ["Plain", "Obfs"])
        XCTAssertEqual(result.nodes.map(\.serverPort), [8388, 8389])
        XCTAssertNil(try outbound(result.nodes[0])["plugin"])
        XCTAssertEqual(try outbound(result.nodes[1])["plugin_opts"], .string("obfs=http;obfs-host=cdn.example.com"))
        XCTAssertEqual(result.rejected.map(\.reason), [.unsupportedOption("plugin: kcptun"), .unsupportedCipher("rot13")])
        XCTAssertEqual(result.rejected.map(\.position), [3, 4])
    }

    func testFormatIsRecognizedInsideAStoredSubscription() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(try InlineSubscription.store(Self.singbox, id: UUID(), in: root).result.nodes.count, 9)
        XCTAssertThrowsError(try InlineSubscription.store(#"{"servers": [{"server": "192.0.2.1"}]}"#, id: UUID(), in: root)) {
            guard case .rejectedNode = $0 as? SubscriptionParseError else { return XCTFail("\($0)") }
        }
    }

    // MARK: - Storage and the real sing-box

    private var allNodes: [SubscriptionNode] {
        get throws {
            try SubscriptionParser.parse(Self.clash) + SubscriptionParser.parse(Self.singbox) + SubscriptionParser.parse(Self.tuned) + [
                SubscriptionParser.parseLine(Self.shadowTLSLink),
                SubscriptionParser.parseLine("hysteria://hy.example.com:443,2000-3000?upmbps=10&downmbps=50&auth=a"),
                SubscriptionParser.parseLine("hy2://user:pass@192.0.2.1:443,5000-6000?obfs=salamander&obfs-password=x&sni=tls.example.com"),
                SubscriptionParser.parseLine("hy2://p@192.0.2.1?obfs=gecko&obfs-password=x"),
                SubscriptionParser.parseLine("tuic://\(Self.uuid):p@192.0.2.1:443"),
            ]
        }
    }

    func testParsedNodesGenerateTheSameOutboundsAfterStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let nodes = try allNodes
        let record = Subscription(name: "s", url: URL(string: "https://example.com/sub")!, nodes: nodes)
        try SubscriptionRepository.subscriptions(in: root).insert(record)
        let loaded = try XCTUnwrap(SubscriptionRepository.subscriptions(in: root).all().first)
        XCTAssertEqual(loaded, record)
        for (before, after) in zip(nodes, loaded.nodes) { XCTAssertEqual(try outbounds(before), try outbounds(after), before.name) }
    }

    /// The bundled build has the tags `with_utls,with_quic`. This fails when it stops supporting one of the protocols.
    func testBundledSingboxAcceptsEveryProtocol() async throws {
        guard let executable = SingboxProcessManager.locateExecutable() else { throw XCTSkip("No sing-box on this machine") }
        var nodes = try allNodes
        nodes.append(SubscriptionNode(name: "key", type: .ssh, server: "ssh.example.com", serverPort: 22, username: "root",
                                      parameters: ["private_key": try Self.makePrivateKey(), "host_key": Self.hostKey]))
        nodes.append(SubscriptionNode(name: "v1", type: .shadowsocks, server: "192.0.2.1", serverPort: 443, password: "p", method: "aes-128-gcm",
                                      parameters: ["plugin": "shadow-tls", "shadow-tls-host": "tls.example.com", "shadow-tls-version": "1"]))
        for node in nodes { XCTAssertNoThrow(try node.validateForRuntime(), node.name) }
        var refused: [String] = []
        let accepted = try await NodeOutboundCheck.runnable(nodes, executableURL: executable) { id, error in
            refused.append("\(nodes.first { $0.id == id }?.name ?? "?"): \(error.localizedDescription)")
        }
        XCTAssertEqual(refused, [])
        XCTAssertEqual(accepted, nodes)
    }

    /// `OutboundPolicy` protects the custom editor. What the parsers produce has to pass it as well, and it must not refuse a
    /// protocol that they support.
    func testEveryNodeKeepsTheOutboundPolicy() throws {
        for node in try allNodes {
            for var outbound in try outbounds(node) where outbound["type"] != .string("direct") {
                guard case .string(let type)? = outbound["type"] else { return XCTFail(node.name) }
                XCTAssertTrue(OutboundPolicy.proxyTypes.contains(type), "\(node.name): \(type)")
                // The only other outbound a node may use is its own ShadowTLS connection.
                if let detour = outbound.removeValue(forKey: "detour") { XCTAssertEqual(detour, .string("proxy-carrier"), node.name) }
                XCTAssertNil(OutboundPolicy.forbiddenKey(in: outbound), node.name)
                if outbound["server"] != nil, outbound["server_port"] != nil {
                    XCTAssertNoThrow(try CustomOutbound.parse(CustomOutbound.encoded(outbound)), node.name)
                }
            }
        }
    }

    /// `cert` in the options of a Shadowsocks plugin names a file on this Mac, whichever format brings it.
    func testNoFormatBringsAPluginThatOpensFiles() throws {
        let options = "tls;cert=/etc/passwd;host=a.example"
        let fields = #""server": "192.0.2.1", "server_port": 443, "method": "aes-128-gcm", "password": "p", "plugin": "v2ray-plugin", "plugin_opts": "\#(options)""#
        for text in [
            "ss://aes-128-gcm:p@192.0.2.1:443/?plugin=v2ray-plugin%3Btls%3Bcert%3D%2Fetc%2Fpasswd%3Bhost%3Da.example#n",
            #"{"version": 1, "servers": [{"remarks": "n", \#(fields)}]}"#,
            #"{"outbounds": [{"type": "shadowsocks", "tag": "n", \#(fields)}]}"#,
        ] {
            let node = try XCTUnwrap(SubscriptionParser.parseResult(text).nodes.first, text)
            XCTAssertEqual(try outbound(node)["plugin_opts"], .string("tls;host=a.example"), text)
        }
    }

    /// Generated here, so that no key is in the repository.
    private static func makePrivateKey() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("key-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("pub"))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "test", "-f", url.path]
        try process.run()
        process.waitUntilExit()
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testCheckMessagesAreAttributedAndRedacted() throws {
        let start = try XCTUnwrap(NodeOutboundCheck.parse("\u{1B}[31mFATAL\u{1B}[0m[0000] initialize outbound[12]: unsupported flow: x\n"))
        XCTAssertEqual(start.index, 12)
        XCTAssertEqual(start.detail, "unsupported flow: x")
        let decode = try XCTUnwrap(NodeOutboundCheck.parse("FATAL[0000] decode config at stdin: outbounds[1].up: invalid format: 10"))
        XCTAssertEqual(decode.index, 1)
        XCTAssertEqual(decode.detail, "up: invalid format: 10")
        XCTAssertNil(NodeOutboundCheck.parse("FATAL[0000] decode config at stdin: duplicate outbound/endpoint tag: proxy"))
        let node = SubscriptionNode(name: "n", type: .ssh, server: "192.0.2.1", serverPort: 22, username: "alice", password: "alice-secret")
        XCTAssertEqual(NodeOutboundCheck.redacted("bad alice-secret of alice", node: node), "bad *** of ***")
    }
}

import Foundation
import SafarierCore

/// Share links of TUIC, Hysteria v1 and v2, and SSH, and the two ways a Shadowsocks link asks for ShadowTLS.
extension SubscriptionParser {
    typealias LinkParser = @Sendable (_ body: String, _ name: String?) throws -> SubscriptionNode

    static let linkParsers: [String: LinkParser] = [
        "tuic://": { try parseTUIC($0, name: $1) },
        "hysteria://": { try parseHysteria($0, name: $1) },
        "hysteria2://": { try parseHysteria2($0, name: $1) },
        "hy2://": { try parseHysteria2($0, name: $1) },
        "ssh://": { try parseSSH($0, name: $1) },
    ]

    /// `tuic://uuid:password@host:port?congestion_control=bbr&alpn=h3&sni=…&udp_relay_mode=native`.
    /// There is no official format. This is the one of https://github.com/daeuniverse/dae/discussions/182, which mihomo reads too.
    private static func parseTUIC(_ body: String, name: String?) throws -> SubscriptionNode {
        let link = try Link(body)
        guard let user = link.user else { throw SubscriptionNodeValidationError.missingField("uuid") }
        // TUIC v4 has a single token instead. sing-box implements v5 only.
        guard let password = link.password else { throw SubscriptionNodeValidationError.unsupportedOption("TUIC v4") }
        var parameters = try link.tlsParameters()
        parameters["congestion_control"] = link.value("congestion_control", "congestion_controller").map(normalizedCongestionControl)
        parameters["udp_relay_mode"] = link.value("udp_relay_mode")?.lowercased()
        parameters["disable_sni"] = link.flag("disable_sni") ? "1" : nil
        parameters["zero_rtt_handshake"] = link.flag("reduce_rtt", "zero_rtt_handshake") ? "1" : nil
        return SubscriptionNode(name: name ?? link.host, type: .tuic, server: link.host, serverPort: link.port, uuid: user,
                                password: password, tls: true, serverName: link.value("sni", "peer"), parameters: parameters)
    }

    static func normalizedCongestionControl(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "-", with: "_")
    }

    /// `hysteria://host:port?auth=…&peer=…&insecure=1&upmbps=100&downmbps=100&alpn=…&obfs=xplus&obfsParam=…`.
    /// https://v1.hysteria.network/docs/uri-scheme/ . `mport`, or a port list behind the host, asks for port hopping.
    private static func parseHysteria(_ body: String, name: String?) throws -> SubscriptionNode {
        let link = try Link(body)
        guard link.user == nil else { throw SubscriptionParseError.invalidLine(body) }
        try requireHysteriaUDP(link.value("protocol"))
        var parameters = try link.tlsParameters()
        parameters["up"] = try bandwidth(link.value("upmbps", "up"), field: "up")
        parameters["down"] = try bandwidth(link.value("downmbps", "down"), field: "down")
        // `obfs` is the mode and `obfsParam` the password. mihomo writes the password into `obfs`.
        let mode = link.value("obfs")
        parameters["obfs"] = link.value("obfsparam", "obfs_password") ?? mode
        if parameters["obfs"] == "xplus", mode == "xplus" { throw SubscriptionNodeValidationError.missingField("obfsParam") }
        var port = link.port
        if let ranges = try link.value("mport").map(portRanges) ?? link.portRanges {
            parameters["server_ports"] = ranges.joined(separator: ",")
            port = firstPort(of: ranges)
        }
        return SubscriptionNode(name: name ?? link.host, type: .hysteria, server: link.host, serverPort: port,
                                password: link.value("auth"), tls: true, serverName: link.value("peer", "sni"), parameters: parameters)
    }

    /// `hysteria2://auth@host:123,5000-6000/?insecure=1&obfs=salamander&obfs-password=…&sni=…&pinSHA256=…#name`.
    /// https://v2.hysteria.network/docs/developers/URI-Scheme/ . The port defaults to 443, and `user:password` is one credential.
    private static func parseHysteria2(_ body: String, name: String?) throws -> SubscriptionNode {
        let link = try Link(body, defaultPort: 443)
        var parameters = try link.tlsParameters()
        try setHysteria2Obfuscation(link.value("obfs"), password: link.value("obfs_password"), in: &parameters)
        var port = link.port
        if let ranges = try link.value("mport").map(portRanges) ?? link.portRanges {
            parameters["server_ports"] = ranges.joined(separator: ",")
            port = firstPort(of: ranges)
        }
        return SubscriptionNode(name: name ?? link.host, type: .hysteria2, server: link.host, serverPort: port,
                                password: link.credentials, tls: true, serverName: link.value("sni", "peer"), parameters: parameters)
    }

    static func setHysteria2Obfuscation(_ kind: String?, password: String?, in parameters: inout [String: String]) throws {
        guard let kind = nonEmpty(kind), kind != "none" else { return }
        guard ["salamander", "gecko"].contains(kind) else { throw SubscriptionNodeValidationError.unsupported("obfs", kind) }
        guard let password = nonEmpty(password) else { throw SubscriptionNodeValidationError.missingField("obfs-password") }
        parameters["obfs"] = kind
        parameters["obfs-password"] = password
    }

    static let geckoPacketSizes = ["obfs-min-packet-size", "obfs-max-packet-size"]

    /// sing-box refuses to start with sizes outside of this range, so then the defaults (512 and 1200) stay. `false` tells that.
    @discardableResult
    static func setGeckoPacketSizes(minimum: Int?, maximum: Int?, in parameters: inout [String: String]) -> Bool {
        guard parameters["obfs"] == "gecko", minimum != nil || maximum != nil else { return true }
        guard 1 <= minimum ?? 512, minimum ?? 512 <= maximum ?? 1200, maximum ?? 1200 <= 2048 else { return false }
        parameters["obfs-min-packet-size"] = minimum.map(String.init)
        parameters["obfs-max-packet-size"] = maximum.map(String.init)
        return true
    }

    /// Parameters of `vless://`, `trojan://`, `vmess://` and `anytls://` links that pin the certificate or key of the server
    /// (`pinSHA256`, `pcs`, `pqv`), check another name in it (`vcn`), or encrypt the server name (`ech`). sing-box cannot apply them
    /// as written. These nodes were always imported, so they stay, and the import result names the parameters.
    /// https://github.com/XTLS/Xray-core/discussions/716
    static func ignoredLinkSettings(of node: SubscriptionNode) -> [String] {
        guard [.vless, .vmess, .trojan, .anytls].contains(node.type), node.tls else { return [] }
        let names: Set<String> = ["pinsha256", "pcs", "pinnedpeercertsha256", "pqv", "vcn", "verifypeercertbyname", "ech", "echconfiglist"]
        return node.parameters.filter { names.contains($0.key.lowercased()) && nonEmpty($0.value) != nil }.keys.sorted()
    }

    /// Hysteria v1 could disguise its packets as WeChat calls or TCP. sing-box speaks plain UDP only.
    static func requireHysteriaUDP(_ transport: String?) throws {
        guard let transport, !transport.isEmpty, transport.lowercased() != "udp" else { return }
        throw SubscriptionNodeValidationError.unsupported("protocol", transport)
    }

    static func bandwidth(_ text: String?, field: String) throws -> String {
        guard let text = nonEmpty(text) else { throw SubscriptionNodeValidationError.missingField(field) }
        guard let value = NodeBandwidth.canonical(text) else { throw SubscriptionNodeValidationError.invalidField(field) }
        return value
    }

    /// `ssh://user:password@host:22`. No client defines parameters for a key, so a link that has some is refused.
    private static func parseSSH(_ body: String, name: String?) throws -> SubscriptionNode {
        let link = try Link(body, defaultPort: 22)
        guard link.query.isEmpty else { throw SubscriptionNodeValidationError.unsupportedOption("ssh:// parameters") }
        return SubscriptionNode(name: name ?? link.host, type: .ssh, server: link.host, serverPort: link.port,
                                username: link.user, password: link.password)
    }

    // MARK: - Port lists

    /// `443,2000-3000` as sing-box ranges: `443:443`, `2000:3000`.
    static func portRanges(_ text: String) throws -> [String] {
        try text.split(separator: ",", omittingEmptySubsequences: false).map { item in
            let bounds = item.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
            let numbers = bounds.compactMap { bound in bound.utf8.allSatisfy { (0x30...0x39).contains($0) } ? Int(bound) : nil }
            guard (1...2).contains(bounds.count), numbers.count == bounds.count, let first = numbers.first, let last = numbers.last,
                  first >= 1, first <= last, last <= 65535 else {
                throw SubscriptionNodeValidationError.invalidField("ports")
            }
            return "\(first):\(last)"
        }
    }

    static func firstPort(of ranges: [String]) -> Int {
        ranges.first.flatMap { Int($0.prefix { $0 != ":" }) } ?? 0
    }

    // MARK: - ShadowTLS

    /// Replaces the ShadowTLS options of a Shadowsocks link by the `shadow-tls-*` parameters and returns the server to connect to.
    /// - `plugin=shadow-tls;host=…;password=…;version=3` (SIP002).
    /// - `shadow-tls=BASE64({"version":"3","host":"…","password":"…"})` (Shadowrocket). It may name its own address and port.
    /// Sub-Store reads both: https://github.com/sub-store-org/Sub-Store/blob/master/backend/src/core/proxy-utils/parsers/index.js
    static func readShadowTLS(from parameters: inout [String: String], server: (String, Int)) throws -> (String, Int) {
        if let encoded = parameters.removeValue(forKey: "shadow-tls") {
            guard let data = decodeBase64(encoded), let object = try? JSONDecoder().decode([String: SingboxJSONValue].self, from: data) else {
                throw SubscriptionNodeValidationError.invalidField("shadow-tls")
            }
            let options = object.compactMapValues(\.scalarText)
            setShadowTLS(host: options["host"], password: options["password"], version: options["version"], alpn: nil, in: &parameters)
            let port = nonEmpty(options["port"]).map { Int($0) ?? 0 } ?? server.1
            return (nonEmpty(options["address"])?.withoutIPv6Brackets ?? server.0, port)
        }
        guard let plugin = parameters["plugin"] else { return server }
        let options = pluginOptions(plugin)
        guard options.name == "shadow-tls" else { return server }
        setShadowTLS(host: options.values["host"], password: options.values["password"], version: options.values["version"],
                     alpn: options.values["alpn"], in: &parameters)
        return server
    }

    /// The version defaults to 2, as in mihomo.
    static func setShadowTLS(host: String?, password: String?, version: String?, alpn: String?, in parameters: inout [String: String]) {
        parameters["plugin"] = "shadow-tls"
        parameters["shadow-tls-host"] = nonEmpty(host)
        parameters["shadow-tls-password"] = nonEmpty(password)
        parameters["shadow-tls-version"] = nonEmpty(version) ?? "2"
        parameters["shadow-tls-alpn"] = nonEmpty(alpn)
    }

    /// SIP003 options: `name;key=value;flag`, where `\` escapes the next character.
    private static func pluginOptions(_ text: String) -> (name: String, values: [String: String]) {
        var items = [(key: "", value: String?.none)]
        var escaped = false
        for character in text {
            if !escaped, character == "\\" { escaped = true; continue }
            if !escaped, character == ";" { items.append((key: "", value: nil)); continue }
            let last = items.count - 1
            if !escaped, character == "=", items[last].value == nil { items[last].value = "" }
            else if items[last].value != nil { items[last].value?.append(character) }
            else { items[last].key.append(character) }
            escaped = false
        }
        let values = items.dropFirst().map { ($0.key.trimmingCharacters(in: .whitespaces), $0.value ?? "") }
        return (items[0].key.trimmingCharacters(in: .whitespaces), Dictionary(values, uniquingKeysWith: { first, _ in first }))
    }

    // MARK: - Links

    /// The parts of `scheme://user:password@host:port?query`. URLComponents refuses port lists and unescaped passwords.
    private struct Link {
        let user: String?
        let password: String?
        /// Everything in front of the `@`, for protocols that do not split it.
        let credentials: String?
        let host: String
        let port: Int
        let portRanges: [String]?
        /// Lower case names with `_`: links write `udp_relay_mode` as well as `udp-relay-mode`.
        let query: [String: String]

        init(_ body: String, defaultPort: Int? = nil) throws {
            let invalid = SubscriptionParseError.invalidLine(body)
            guard let scheme = body.range(of: "://") else { throw invalid }
            var authority = String(body[scheme.upperBound...])
            var query: [String: String] = [:]
            if let question = authority.firstIndex(of: "?") {
                for (key, value) in SubscriptionParser.queryValues(String(authority[authority.index(after: question)...])) {
                    query[key.lowercased().replacingOccurrences(of: "-", with: "_")] = value
                }
                authority = String(authority[..<question])
            }
            self.query = query
            while authority.hasSuffix("/") { authority.removeLast() }
            authority = SubscriptionParser.droppingPath(authority)

            var endpoint = authority
            if let at = authority.lastIndex(of: "@") {
                endpoint = String(authority[authority.index(after: at)...])
                var userInfo = String(authority[..<at])
                credentials = userInfo.removingPercentEncoding ?? userInfo
                // Some generators also escape the colon between the two.
                if !userInfo.contains(":"), let decoded = userInfo.removingPercentEncoding, decoded.contains(":") {
                    userInfo = decoded.replacingOccurrences(of: "%", with: "%25")
                }
                let parts = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    .map { $0.removingPercentEncoding ?? String($0) }
                user = parts[0].isEmpty ? nil : parts[0]
                password = parts.count > 1 ? parts[1] : nil
            } else {
                user = nil
                password = nil
                credentials = nil
            }

            var ranges: [String]?
            if let colon = endpoint.lastIndex(of: ":") {
                let ports = String(endpoint[endpoint.index(after: colon)...])
                if ports.contains(where: { ",-".contains($0) }) {
                    let list = try SubscriptionParser.portRanges(ports)
                    endpoint = String(endpoint[...colon]) + String(SubscriptionParser.firstPort(of: list))
                    ranges = list
                }
            }
            portRanges = ranges
            if let defaultPort, SubscriptionParser.hostAndPort(endpoint) == nil { endpoint += ":\(defaultPort)" }
            guard let (host, port) = SubscriptionParser.hostAndPort(endpoint) else { throw invalid }
            self.host = host
            self.port = port
        }

        func value(_ names: String...) -> String? {
            names.lazy.compactMap { SubscriptionParser.nonEmpty(query[$0]) }.first
        }

        func flag(_ names: String...) -> Bool {
            names.contains { ["1", "true"].contains(query[$0]?.lowercased()) }
        }

        func tlsParameters() throws -> [String: String] {
            // Without the pin a self-signed server would be trusted blindly or not at all.
            guard value("pinsha256", "pcs", "fingerprint") == nil else {
                throw SubscriptionNodeValidationError.unsupportedOption("certificate pinning")
            }
            guard value("ech") == nil else { throw SubscriptionNodeValidationError.unsupportedOption("ech") }
            var parameters: [String: String] = [:]
            parameters["alpn"] = value("alpn")
            parameters["security"] = value("security")?.lowercased() == "reality" ? "reality" : nil
            if flag("insecure", "allow_insecure", "allowinsecure", "skip_cert_verify") { parameters["insecure"] = "1" }
            return parameters
        }
    }
}

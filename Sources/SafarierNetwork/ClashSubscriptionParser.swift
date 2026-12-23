import Foundation
import SafarierCore
import Yams

/// Import node data only. Clash listeners, routing, DNS and controller settings are never applied.
enum ClashSubscriptionParser {
    private static func nodeType(_ type: String) -> SubscriptionNodeType? {
        switch type.lowercased() {
        case "ss", "ss2022": return .shadowsocks
        case "socks5": return .socks
        case "https": return .http
        default: return SubscriptionNodeType(rawValue: type.lowercased())
        }
    }

    static let ipVersions: Set<String> = ["dual", "ipv4", "ipv6", "ipv4-prefer", "ipv6-prefer"]

    static func looksLikeClash(_ text: String) -> Bool {
        let pattern = #"(?m)^[ \t]*(?:proxies|"proxies"|'proxies')\s*:"#
        return text.range(of: pattern, options: .regularExpression) != nil || text.hasPrefix("{")
    }

    static func parseIfPresent(_ text: String) throws -> SubscriptionCollector? {
        guard looksLikeClash(text) else { return nil }
        do {
            let document = try YAMLDecoder().decode(Document.self, from: text)
            try SubscriptionLimits.check(entries: document.count)
            var collector = SubscriptionCollector()
            for entry in document.proxies {
                collector.add(name: entry.name, type: entry.type, ignored: { _ in entry.ignored }) { try entry.node.get() }
            }
            return collector
        } catch let error as SubscriptionParseError {
            throw error
        } catch {
            // YAML decoder errors can contain the entire subscription, including credentials.
            throw SubscriptionParseError.invalidClash
        }
    }

    private struct Document: Decodable {
        let count: Int
        /// Empty when there are too many. A few bytes of YAML aliases can stand for any number of large entries.
        let proxies: [Entry]

        enum CodingKeys: String, CodingKey { case proxies }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            count = try values.nestedUnkeyedContainer(forKey: .proxies).count ?? 0
            proxies = count <= SubscriptionLimits.entries ? try values.decode([Entry].self, forKey: .proxies) : []
        }
    }

    /// Unsupported entries need only a type; their protocol-specific fields may have other shapes.
    /// Decoding never throws, because that would take the whole document with it.
    private struct Entry: Decodable {
        let type: String
        let name: String?
        let node: Result<SubscriptionNode, Error>
        let ignored: [String]
        enum CodingKeys: String, CodingKey { case type, name }
        init(from decoder: Decoder) throws {
            let values = try? decoder.container(keyedBy: CodingKeys.self)
            let type = (try? values?.decode(String.self, forKey: .type))?.lowercased()
            self.type = type ?? "?"
            name = try? values?.decode(String.self, forKey: .name)
            node = Result {
                guard let type else { throw SubscriptionParseError.invalidClash }
                guard let nodeType = ClashSubscriptionParser.nodeType(type) else { throw SubscriptionParseError.unsupportedScheme(type) }
                do {
                    switch nodeType {
                    case .tuic, .hysteria, .ssh: return try ClashTunnelProxy(from: decoder).node(type: nodeType)
                    default: return try Proxy(from: decoder).node()
                    }
                } catch is DecodingError {
                    throw SubscriptionParseError.invalidClash
                }
            }
            // The newer protocols refuse these settings instead.
            let isTunnel = type.flatMap(ClashSubscriptionParser.nodeType).map { [.tuic, .hysteria, .ssh].contains($0) } ?? true
            ignored = isTunnel ? [] : IgnoredSettings.names(from: decoder, node: try? node.get())
        }
    }

    /// Settings that sing-box cannot express, although they decide who is trusted or which way the traffic takes. Nodes with
    /// them were always imported, and refusing them now would take away nodes in use. So the import result names them.
    private enum IgnoredSettings {
        private struct ECH: Decodable { let enable: Bool? }
        private struct Plugin: Decodable { let fingerprint: String? }
        private enum Key: String, CodingKey {
            case fingerprint, certificate, plugin
            case nameCertVerify = "name-cert-verify"
            case dialerProxy = "dialer-proxy"
            case ech = "ech-opts"
            case pluginOptions = "plugin-opts"
            case obfsMinimum = "obfs-min-packet-size"
            case obfsMaximum = "obfs-max-packet-size"
        }

        static func names(from decoder: Decoder, node: SubscriptionNode?) -> [String] {
            guard let values = try? decoder.container(keyedBy: Key.self) else { return [] }
            var names = [Key.fingerprint, .nameCertVerify, .certificate, .dialerProxy].filter { key in
                // Any value counts, also one of an unexpected shape. Generators write an empty text for "not set".
                guard values.contains(key), (try? values.decodeNil(forKey: key)) != true else { return false }
                return (try? values.decode(String.self, forKey: key)).map { !$0.isEmpty } ?? true
            }.map(\.rawValue)
            if (try? values.decode(ECH.self, forKey: .ech))?.enable == true { names.append(Key.ech.rawValue) }
            if (try? values.decode(Plugin.self, forKey: .pluginOptions))?.fingerprint?.isEmpty == false {
                names.append("plugin-opts.fingerprint")
            }
            // Sizes that sing-box would refuse. The node runs with the default ones.
            if let node, node.parameters["obfs"] == "gecko", SubscriptionParser.geckoPacketSizes.allSatisfy({ node.parameters[$0] == nil }) {
                names += [Key.obfsMinimum, .obfsMaximum].filter(values.contains).map(\.rawValue)
            }
            return names
        }
    }

    private struct Proxy: Decodable {
        let type: String
        let name: String?
        let server: String?
        let port: Int?
        let ports: String?
        let password: String?
        let sni: String?
        let skipCertVerify: Bool?
        let alpn: [String]?
        let obfs: String?
        let obfsPassword: String?
        let obfsMinimum: LenientInteger?
        let obfsMaximum: LenientInteger?
        let username: String?
        let uuid: String?
        let tls: Bool?
        let servername: String?
        let network: String?
        let transport: String?
        let flow: String?
        let clientFingerprint: String?
        let reality: Reality?
        let multiplexing: String?
        let ipVersion: String?
        let ws: WebSocket?
        let grpc: GRPC?
        let cipher: String?
        let alterID: Int?
        let plugin: String?
        let pluginOptions: [String: Scalar]?

        /// A tuning option of the wrong type must not cost the node.
        struct LenientInteger: Decodable {
            let value: Int
            init(from decoder: Decoder) throws { value = (try? decoder.singleValueContainer().decode(Int.self)) ?? -1 }
        }

        struct Scalar: Decodable {
            let text: String
            init(from decoder: Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let bool = try? value.decode(Bool.self) { text = bool ? "true" : "false" }
                else if let list = try? value.decode([String].self) { text = list.joined(separator: ",") }
                else { text = try value.decode(String.self) }
            }
        }

        struct Reality: Decodable {
            let publicKey: String
            let shortID: String?
            enum CodingKeys: String, CodingKey { case publicKey = "public-key", shortID = "short-id" }
        }
        struct WebSocket: Decodable {
            let path: String?
            let headers: [String: String]?
        }
        struct GRPC: Decodable {
            let serviceName: String?
            enum CodingKeys: String, CodingKey { case serviceName = "grpc-service-name" }
        }

        enum CodingKeys: String, CodingKey {
            case type, name, server, port, ports, password, sni, alpn, obfs
            case skipCertVerify = "skip-cert-verify"
            case obfsPassword = "obfs-password"
            case obfsMinimum = "obfs-min-packet-size"
            case obfsMaximum = "obfs-max-packet-size"
            case username, uuid, tls, servername, network, transport, flow, multiplexing
            case clientFingerprint = "client-fingerprint"
            case reality = "reality-opts"
            case ipVersion = "ip-version"
            case ws = "ws-opts"
            case grpc = "grpc-opts"
            case cipher, plugin
            case alterID = "alterId"
            case pluginOptions = "plugin-opts"
        }

        func node() throws -> SubscriptionNode {
            guard let name, let server, let nodeType = ClashSubscriptionParser.nodeType(type) else {
                throw SubscriptionParseError.invalidClash
            }
            var parameters: [String: String] = [:]
            var firstPort = port
            if nodeType == .hysteria2, let ports {
                let ranges = try SubscriptionParser.portRanges(ports)
                firstPort = SubscriptionParser.firstPort(of: ranges)
                parameters["server_ports"] = ranges.joined(separator: ",")
            }
            guard let firstPort else { throw SubscriptionParseError.invalidClash }
            if let skipCertVerify { parameters["insecure"] = skipCertVerify ? "1" : "0" }
            if let alpn { parameters["alpn"] = alpn.joined(separator: ",") }
            if nodeType == .hysteria2 {
                try SubscriptionParser.setHysteria2Obfuscation(obfs, password: obfsPassword, in: &parameters)
                SubscriptionParser.setGeckoPacketSizes(minimum: obfsMinimum?.value, maximum: obfsMaximum?.value, in: &parameters)
            }
            if let ipVersion {
                guard ClashSubscriptionParser.ipVersions.contains(ipVersion) else {
                    throw SubscriptionNodeValidationError.unsupported("ip-version", ipVersion)
                }
                parameters["ip-version"] = ipVersion
            }
            if let clientFingerprint { parameters["fp"] = clientFingerprint }
            if let reality {
                // Trojan always uses TLS and has no `tls` field.
                guard nodeType == .trojan || [.vless, .vmess].contains(nodeType) && tls == true, !reality.publicKey.isEmpty else {
                    throw SubscriptionParseError.invalidClash
                }
                parameters["security"] = "reality"
                parameters["pbk"] = reality.publicKey
                parameters["sid"] = reality.shortID
            }
            if nodeType == .mieru { parameters["multiplexing"] = multiplexing }
            if nodeType == .shadowsocks, let plugin {
                var options: [String] = []
                switch plugin {
                case "obfs", "obfs-local", "simple-obfs":
                    guard let mode = pluginOptions?["mode"]?.text, ["http", "tls"].contains(mode) else {
                        throw SubscriptionParseError.invalidClash
                    }
                    options.append("obfs=\(mode)")
                    if let host = pluginOptions?["host"]?.text { options.append("obfs-host=\(host)") }
                    parameters["plugin"] = (["obfs-local"] + options).joined(separator: ";")
                case "v2ray-plugin":
                    for key in ["mode", "host", "path"] {
                        if let value = pluginOptions?[key]?.text { options.append("\(key)=\(value)") }
                    }
                    for key in ["tls", "mux", "skip-cert-verify"] where pluginOptions?[key]?.text == "true" {
                        options.append(key)
                    }
                    parameters["plugin"] = ([plugin] + options).joined(separator: ";")
                case "shadow-tls":
                    // https://wiki.metacubex.one/config/proxies/ss/#plugin-opts
                    guard (pluginOptions?["fingerprint"]?.text ?? "").isEmpty else {
                        throw SubscriptionNodeValidationError.unsupportedOption("certificate pinning")
                    }
                    SubscriptionParser.setShadowTLS(
                        host: pluginOptions?["host"]?.text, password: pluginOptions?["password"]?.text,
                        version: pluginOptions?["version"]?.text, alpn: pluginOptions?["alpn"]?.text, in: &parameters)
                    if pluginOptions?["skip-cert-verify"]?.text == "true" { parameters["insecure"] = "1" }
                default: throw SubscriptionNodeValidationError.unsupported("plugin", plugin)
                }
            }
            let nodeTransport = nodeType == .mieru ? (transport ?? "TCP").uppercased() : network?.lowercased()
            if nodeType != .mieru, let nodeTransport, !["tcp", "ws", "grpc"].contains(nodeTransport) {
                throw SubscriptionNodeValidationError.unsupported("network", nodeTransport)
            }
            if [.anytls, .hysteria2, .http, .socks, .shadowsocks].contains(nodeType), let nodeTransport, nodeTransport != "tcp" {
                throw SubscriptionParseError.invalidClash
            }
            if let serviceName = grpc?.serviceName { parameters["serviceName"] = serviceName }
            let node = SubscriptionNode(name: name, type: nodeType, server: server.withoutIPv6Brackets,
                                        serverPort: firstPort, uuid: uuid, username: username, password: password,
                                        method: cipher.map { nodeType == .shadowsocks ? SubscriptionNode.normalizedShadowsocksMethod($0) : $0 },
                                        tls: [.trojan, .anytls, .hysteria2].contains(nodeType) || type.lowercased() == "https" || tls == true,
                                        serverName: sni ?? servername, transport: nodeTransport,
                                        transportPath: ws?.path,
                                        transportHost: ws?.headers?.first(where: { $0.key.lowercased() == "host" })?.value,
                                        flow: flow, alterID: alterID, parameters: parameters)
            return node
        }
    }
}

/// TUIC v5, Hysteria v1 and SSH entries. Options that only tune performance (windows, `fast-open`, `request-timeout`, `max-open-streams`
/// and similar) have no counterpart in sing-box and are ignored. Options that change who is trusted, or where the
/// connection goes, are refused.
/// https://wiki.metacubex.one/config/proxies/tuic/ , https://wiki.metacubex.one/config/proxies/hysteria/ ,
/// https://wiki.metacubex.one/config/proxies/ssh/ , https://wiki.metacubex.one/config/proxies/tls/
private struct ClashTunnelProxy: Decodable {
    let name: String?
    let server: String?
    let port: Int?
    let sni: String?
    let alpn: [String]?
    let skipCertVerify: Bool?
    let ipVersion: String?
    let password: String?
    // TUIC
    let token: String?
    let uuid: String?
    let ip: String?
    let heartbeatInterval: Int?
    let disableSNI: Bool?
    let reduceRTT: Bool?
    let udpRelayMode: String?
    let congestionController: String?
    let udpOverStream: Bool?
    // Hysteria
    let ports: String?
    let hopInterval: Int?
    let transport: String?
    let obfsTransport: String?
    let up: String?
    let down: String?
    let upSpeed: Int?
    let downSpeed: Int?
    let auth: String?
    let authString: String?
    let authStringAlias: String?
    let obfs: String?
    // SSH
    let username: String?
    let privateKey: String?
    let privateKeyPassphrase: String?
    let hostKey: [String]?
    let hostKeyAlgorithms: [String]?
    // Refused
    let fingerprint: String?
    let nameCertVerify: String?
    let certificate: String?
    let dialerProxy: String?
    let ech: ECH?

    struct ECH: Decodable { let enable: Bool? }

    enum CodingKeys: String, CodingKey {
        case name, server, port, sni, alpn, password, token, uuid, ip, ports, up, down, auth, obfs, username, fingerprint, certificate
        case skipCertVerify = "skip-cert-verify"
        case ipVersion = "ip-version"
        case heartbeatInterval = "heartbeat-interval"
        case disableSNI = "disable-sni"
        case reduceRTT = "reduce-rtt"
        case udpRelayMode = "udp-relay-mode"
        case congestionController = "congestion-controller"
        case udpOverStream = "udp-over-stream"
        case hopInterval = "hop-interval"
        case transport = "protocol"
        case obfsTransport = "obfs-protocol"
        case upSpeed = "up-speed"
        case downSpeed = "down-speed"
        case authString = "auth-str"
        case authStringAlias = "auth_str"
        case privateKey = "private-key"
        case privateKeyPassphrase = "private-key-passphrase"
        case hostKey = "host-key"
        case hostKeyAlgorithms = "host-key-algorithms"
        case nameCertVerify = "name-cert-verify"
        case dialerProxy = "dialer-proxy"
        case ech = "ech-opts"
    }

    func node(type: SubscriptionNodeType) throws -> SubscriptionNode {
        func text(_ value: String?) -> String? { SubscriptionParser.nonEmpty(value) }
        guard let name = text(name) else { throw SubscriptionNodeValidationError.emptyName }
        guard let server = text(server) else { throw SubscriptionNodeValidationError.missingField("server") }
        guard text(dialerProxy) == nil else { throw SubscriptionNodeValidationError.unsupportedOption("dialer-proxy") }
        var node = SubscriptionNode(name: name, type: type, server: server.withoutIPv6Brackets, serverPort: port ?? 0, password: text(password))
        if let ipVersion = text(ipVersion) {
            guard ClashSubscriptionParser.ipVersions.contains(ipVersion) else {
                throw SubscriptionNodeValidationError.unsupported("ip-version", ipVersion)
            }
            node.parameters["ip-version"] = ipVersion
        }
        if type != .ssh {
            guard text(fingerprint) == nil, text(nameCertVerify) == nil else {
                throw SubscriptionNodeValidationError.unsupportedOption("certificate pinning")
            }
            guard text(certificate) == nil else { throw SubscriptionNodeValidationError.unsupportedOption("client certificate") }
            guard ech?.enable != true else { throw SubscriptionNodeValidationError.unsupportedOption("ech-opts") }
            node.tls = true
            node.serverName = text(sni)
            node.parameters["alpn"] = text(alpn?.joined(separator: ","))
            node.parameters["insecure"] = skipCertVerify == true ? "1" : nil
        }
        switch type {
        case .tuic: try addTUIC(to: &node)
        case .hysteria: try addHysteria(to: &node)
        default: addSSH(to: &node)
        }
        guard node.serverPort != 0 else { throw SubscriptionNodeValidationError.missingField("port") }
        return node
    }

    private func addTUIC(to node: inout SubscriptionNode) throws {
        guard token?.isEmpty ?? true else { throw SubscriptionNodeValidationError.unsupportedOption("TUIC v4") }
        node.uuid = uuid
        if let ip, !ip.isEmpty {
            // `ip` replaces only the DNS result, so the name is still the one in the certificate.
            node.serverName = node.serverName ?? node.server
            node.server = ip.withoutIPv6Brackets
        }
        node.parameters["congestion_control"] = SubscriptionParser.nonEmpty(congestionController).map(SubscriptionParser.normalizedCongestionControl)
        node.parameters["zero_rtt_handshake"] = reduceRTT == true ? "1" : nil
        node.parameters["disable_sni"] = disableSNI == true ? "1" : nil
        if let heartbeatInterval, heartbeatInterval > 0 { node.parameters["heartbeat"] = "\(heartbeatInterval)ms" }
        // sing-box refuses the two together, and in mihomo the stream mode wins.
        if udpOverStream == true { node.parameters["udp_over_stream"] = "1" }
        else { node.parameters["udp_relay_mode"] = SubscriptionParser.nonEmpty(udpRelayMode)?.lowercased() }
    }

    private func addHysteria(to node: inout SubscriptionNode) throws {
        try SubscriptionParser.requireHysteriaUDP(transport)
        try SubscriptionParser.requireHysteriaUDP(obfsTransport)
        node.password = authString ?? authStringAlias
        node.parameters["auth"] = SubscriptionParser.nonEmpty(auth)
        node.parameters["obfs"] = SubscriptionParser.nonEmpty(obfs)
        // `up-speed` and `down-speed` are the names Stash uses.
        node.parameters["up"] = try SubscriptionParser.bandwidth(up ?? upSpeed.map(String.init), field: "up")
        node.parameters["down"] = try SubscriptionParser.bandwidth(down ?? downSpeed.map(String.init), field: "down")
        if let ports = SubscriptionParser.nonEmpty(ports) {
            let ranges = try SubscriptionParser.portRanges(ports)
            node.serverPort = SubscriptionParser.firstPort(of: ranges)
            node.parameters["server_ports"] = ranges.joined(separator: ",")
            if let hopInterval, hopInterval > 0 { node.parameters["hop_interval"] = "\(hopInterval)s" }
        }
    }

    private func addSSH(to node: inout SubscriptionNode) {
        node.username = SubscriptionParser.nonEmpty(username)
        node.parameters["private_key"] = SubscriptionParser.nonEmpty(privateKey)
        node.parameters["private_key_passphrase"] = SubscriptionParser.nonEmpty(privateKeyPassphrase)
        node.parameters["host_key"] = SubscriptionParser.nonEmpty(hostKey?.joined(separator: "\n"))
        node.parameters["host_key_algorithms"] = SubscriptionParser.nonEmpty(hostKeyAlgorithms?.joined(separator: ","))
    }
}

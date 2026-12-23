import Foundation
import SafarierCore

/// Two JSON formats: a sing-box configuration, of which only `outbounds` is read, and SIP008.
/// Routes, DNS, inbounds and groups are never applied.
enum JSONSubscriptionParser {
    /// sing-box allows comments, also in front of the first brace.
    static func looksLikeJSON(_ text: String) -> Bool {
        ["{", "//", "/*"].contains(where: text.hasPrefix)
    }

    /// `nil` when the text is neither, so that the other parsers can try.
    static func parseIfPresent(_ text: String) throws -> SubscriptionCollector? {
        guard looksLikeJSON(text) else { return nil }
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        guard let root = try? decoder.decode([String: SingboxJSONValue].self, from: Data(text.utf8)), root["proxies"] == nil else { return nil }
        if case .array(let outbounds)? = root["outbounds"] { return try parseSingbox(outbounds) }
        if case .array(let servers)? = root["servers"] { return try parseSIP008(servers) }
        return nil
    }

    // MARK: - SIP008

    /// https://shadowsocks.org/doc/sip008.html
    private static func parseSIP008(_ servers: [SingboxJSONValue]) throws -> SubscriptionCollector {
        try SubscriptionLimits.check(entries: servers.count)
        var collector = SubscriptionCollector()
        for server in servers {
            guard case .object(let values) = server else {
                collector.add(name: nil, type: "ss") { throw SubscriptionNodeValidationError.malformed }
                continue
            }
            let name = values["remarks"]?.scalarText
            collector.add(name: name, type: "ss") {
                // The standard allows custom fields, so unknown ones do not matter.
                var fields = Fields(values)
                let host = try fields.server()
                let method = try fields.shadowsocksMethod()
                var parameters: [String: String] = [:]
                try addPlugin(&fields, options: "plugin_opts", to: &parameters)
                return SubscriptionNode(
                    name: SubscriptionParser.nonEmpty(name) ?? host, type: .shadowsocks, server: host, serverPort: try fields.port(),
                    password: try fields.string("password").map { SubscriptionParser.normalizedShadowsocksPassword($0, method: method) },
                    method: method, parameters: parameters)
            }
        }
        return collector
    }

    /// The bundled sing-box has these two plugins built in and cannot start others. ShadowTLS becomes an outbound of its own.
    private static func addPlugin(_ fields: inout Fields, options: String, to parameters: inout [String: String]) throws {
        let settings = try fields.string(options)
        guard let plugin = try fields.string("plugin") else { return }
        parameters["plugin"] = [plugin, settings].compactMap { $0 }.joined(separator: ";")
        _ = try SubscriptionParser.readShadowTLS(from: &parameters, server: ("", 0))
        guard ["obfs-local", "simple-obfs", "v2ray-plugin", "shadow-tls"].contains(plugin) else {
            throw SubscriptionNodeValidationError.unsupported("plugin", plugin)
        }
    }

    // MARK: - sing-box

    /// Outbounds that lead nowhere by themselves.
    private static let groups: Set<String> = ["direct", "block", "dns", "selector", "urltest"]

    private static let nodeTypes: [String: SubscriptionNodeType] = [
        "vless": .vless, "vmess": .vmess, "trojan": .trojan, "shadowsocks": .shadowsocks, "socks": .socks, "http": .http,
        "anytls": .anytls, "hysteria2": .hysteria2, "tuic": .tuic, "hysteria": .hysteria, "ssh": .ssh,
    ]

    /// https://sing-box.sagernet.org/configuration/outbound/
    private static func parseSingbox(_ outbounds: [SingboxJSONValue]) throws -> SubscriptionCollector {
        try SubscriptionLimits.check(entries: outbounds.count)
        let objects = outbounds.map { value -> [String: SingboxJSONValue]? in
            if case .object(let object) = value { return object }
            return nil
        }
        // Xray also calls its list `outbounds`, but names the protocol differently.
        if !objects.contains(where: { $0?["type"] != nil }), objects.contains(where: { $0?["protocol"] != nil }) {
            throw SubscriptionParseError.unsupportedScheme("Xray JSON")
        }
        var carriers: [String: [String: SingboxJSONValue]] = [:]
        for case let object? in objects where object["type"]?.scalarText == "shadowtls" {
            if let tag = object["tag"]?.scalarText { carriers[tag] = object }
        }
        let used = Set(objects.compactMap { $0?["detour"]?.scalarText })
        var collector = SubscriptionCollector()
        for object in objects {
            guard let object, let type = object["type"]?.scalarText else {
                collector.add(name: nil, type: "?") { throw SubscriptionNodeValidationError.malformed }
                continue
            }
            let tag = object["tag"]?.scalarText
            var ignored: [String] = []
            collector.add(name: tag, type: type, ignored: { _ in ignored }) {
                if groups.contains(type) { return nil }
                if type == "shadowtls" {
                    // It is read together with the Shadowsocks outbound that connects through it.
                    if let tag, used.contains(tag) { return nil }
                    throw SubscriptionNodeValidationError.unsupportedOption("ShadowTLS without Shadowsocks")
                }
                guard let nodeType = nodeTypes[type] else { throw SubscriptionParseError.unsupportedScheme(type) }
                return try node(type: nodeType, object, carriers: carriers, ignored: &ignored)
            }
        }
        return collector
    }

    private static func node(
        type: SubscriptionNodeType, _ object: [String: SingboxJSONValue], carriers: [String: [String: SingboxJSONValue]],
        ignored: inout [String]
    ) throws -> SubscriptionNode {
        var fields = Fields(object)
        // Not a tuning option: a rendezvous service takes the place of the server, so without it there is nothing to connect to.
        guard type != .hysteria2 || fields.peek("realm") ?? .null == .null else {
            throw SubscriptionNodeValidationError.unsupportedOption("realm")
        }
        var parameters: [String: String] = [:]
        let server: String, port: Int
        var tls: TLS?
        if let detour = try fields.string("detour") {
            guard type == .shadowsocks, let carrier = carriers[detour] else {
                throw SubscriptionNodeValidationError.unsupportedOption("detour")
            }
            // The carrier dials, so the Shadowsocks outbound has no server or resolver of its own.
            for unused in ["server", "server_port", "domain_resolver", "domain_strategy", "tls"] { fields.drop(unused) }
            var outer = Fields(carrier)
            outer.drop("tag")
            guard try outer.string("detour") == nil else { throw SubscriptionNodeValidationError.unsupportedOption("detour") }
            server = try outer.server()
            port = try outer.port()
            let version = try outer.integer("version") ?? 1
            guard let shadowTLS = try readTLS(&outer), shadowTLS.reality == nil, !shadowTLS.disableSNI else {
                throw SubscriptionNodeValidationError.invalidField("shadowtls tls")
            }
            SubscriptionParser.setShadowTLS(host: shadowTLS.serverName, password: try outer.string("password"), version: String(version),
                                            alpn: shadowTLS.alpn, in: &parameters)
            parameters["fp"] = shadowTLS.fingerprint
            parameters["insecure"] = shadowTLS.insecure ? "1" : nil
            try readDialFields(&outer, to: &parameters)
            try outer.finish()
        } else {
            server = try fields.server()
            // sing-box ignores `server_port` once a list of ports is given.
            let hops = type == .hysteria || type == .hysteria2
            let ports = try hops ? fields.list("server_ports") : []
            if ports.isEmpty {
                port = try fields.port(default: type == .ssh ? 22 : nil)
            } else {
                fields.drop("server_port")
                let ranges = try SubscriptionParser.portRanges(ports.joined(separator: ",").replacingOccurrences(of: ":", with: "-"))
                parameters["server_ports"] = ranges.joined(separator: ",")
                port = SubscriptionParser.firstPort(of: ranges)
            }
            parameters["hop_interval"] = try hops ? fields.string("hop_interval") : nil
            tls = try readTLS(&fields)
            try readDialFields(&fields, to: &parameters)
        }
        var node = SubscriptionNode(name: SubscriptionParser.nonEmpty(try fields.string("tag")) ?? server, type: type, server: server, serverPort: port,
                                    tls: tls != nil, serverName: tls?.serverName)
        if let tls {
            parameters["alpn"] = tls.alpn
            parameters["insecure"] = tls.insecure ? "1" : nil
            parameters["disable_sni"] = tls.disableSNI ? "1" : nil
            parameters["fp"] = tls.fingerprint
            if let reality = tls.reality {
                parameters["security"] = "reality"
                parameters["pbk"] = reality.publicKey
                parameters["sid"] = reality.shortID
            }
        } else if type.usesQUIC || type == .anytls {
            throw SubscriptionNodeValidationError.missingField("tls")
        }
        for tuning in tuningFields { fields.drop(tuning) }
        // The browser needs TCP. Both networks are on unless this names one.
        let networks = try fields.list("network")
        guard networks.isEmpty || networks.contains("tcp") else { throw SubscriptionNodeValidationError.unsupportedOption("network: udp") }

        switch type {
        case .vless, .vmess:
            node.uuid = try fields.string("uuid")
            node.flow = try fields.string("flow")
            if type == .vmess {
                node.method = try fields.string("security")
                node.alterID = try fields.integer("alter_id")
            }
            try readTransport(&fields, to: &node, parameters: &parameters)
        case .trojan:
            node.password = try fields.string("password")
            try readTransport(&fields, to: &node, parameters: &parameters)
        case .anytls:
            node.password = try fields.string("password")
        case .shadowsocks:
            let method = try fields.shadowsocksMethod()
            node.method = method
            node.password = try fields.string("password").map { SubscriptionParser.normalizedShadowsocksPassword($0, method: method) }
            if parameters["plugin"] == nil { try addPlugin(&fields, options: "plugin_opts", to: &parameters) }
            fields.drop("udp_over_tcp") // It has no effect on TCP.
        case .socks, .http:
            node.username = try fields.string("username")
            node.password = try fields.string("password")
            if type == .socks, let version = try fields.string("version"), version != "5" {
                throw SubscriptionNodeValidationError.unsupported("version", version)
            }
        case .hysteria2:
            node.password = try fields.string("password")
            parameters["up_mbps"] = try fields.integer("up_mbps").map(String.init)
            parameters["down_mbps"] = try fields.integer("down_mbps").map(String.init)
            if var obfs = try fields.object("obfs"), let kind = try obfs.string("type") {
                try SubscriptionParser.setHysteria2Obfuscation(kind, password: try obfs.string("password"), in: &parameters)
                let names = ["min_packet_size", "max_packet_size"].filter(obfs.isSet)
                let sizes = ["min_packet_size", "max_packet_size"].map { name -> Int? in
                    guard obfs.isSet(name) else { return nil }
                    return (try? obfs.integer(name)) ?? -1
                }
                if !SubscriptionParser.setGeckoPacketSizes(minimum: sizes[0], maximum: sizes[1], in: &parameters) {
                    ignored += names.map { "obfs." + $0 }
                }
                for name in names { obfs.drop(name) } // Salamander does not use them.
                try obfs.finish()
            }
            parameters["hop_interval_max"] = fields.tuning("hop_interval_max", ignored: &ignored) {
                $0.range(of: #"^([0-9]{1,9}(ms|s|m|h))+$"#, options: .regularExpression) != nil
            }
            parameters["bbr_profile"] = fields.tuning("bbr_profile", ignored: &ignored) { ["standard", "conservative", "aggressive"].contains($0) }
            // Servers with an Ed25519 certificate cannot be reached without it.
            parameters["disable_chrome_parrot"] = fields.tuning("disable_chrome_parrot", ignored: &ignored) { $0 == "1" }
            _ = fields.tuning("brutal_debug", ignored: &ignored) { _ in false }
        case .tuic:
            node.uuid = try fields.string("uuid")
            node.password = try fields.string("password")
            for field in ["congestion_control", "udp_relay_mode", "heartbeat"] { parameters[field] = try fields.string(field) }
            for field in ["zero_rtt_handshake", "udp_over_stream"] { parameters[field] = try fields.bool(field) ? "1" : nil }
        case .hysteria:
            node.password = try fields.string("auth_str")
            for field in ["auth", "obfs"] { parameters[field] = try fields.string(field) }
            for field in ["up", "down"] {
                let speed = try fields.integer(field + "_mbps").map(String.init)
                parameters[field] = try SubscriptionParser.bandwidth(try fields.string(field) ?? speed, field: field)
            }
        case .ssh:
            node.username = try fields.string("user")
            node.password = try fields.string("password")
            // `private_key_path` stays unread and is refused below: a subscription must not name files on this Mac.
            for field in ["private_key", "host_key"] {
                parameters[field] = SubscriptionParser.nonEmpty(try fields.list(field).joined(separator: "\n"))
            }
            for field in ["private_key_passphrase", "client_version"] { parameters[field] = try fields.string(field) }
            for field in ["cipher", "mac", "kex_algorithm"] {
                parameters[field] = fields.tuning(field, ignored: &ignored) {
                    $0.range(of: #"^[A-Za-z0-9@._+-]+(,[A-Za-z0-9@._+-]+)*$"#, options: .regularExpression) != nil
                }
            }
            parameters["host_key_algorithms"] = SubscriptionParser.nonEmpty(try fields.list("host_key_algorithms").joined(separator: ","))
        case .mieru:
            throw SubscriptionParseError.unsupportedScheme(type.rawValue)
        }
        try fields.finish()
        node.parameters = parameters
        return node
    }

    private struct TLS {
        var serverName: String?
        var alpn: String?
        var insecure = false
        var disableSNI = false
        var fingerprint: String?
        var reality: (publicKey: String, shortID: String?)?
    }

    /// https://sing-box.sagernet.org/configuration/shared/tls/#outbound
    private static func readTLS(_ fields: inout Fields) throws -> TLS? {
        guard var block = try fields.object("tls"), try block.bool("enabled") else { return nil }
        var tls = TLS()
        tls.serverName = try block.string("server_name")
        tls.alpn = SubscriptionParser.nonEmpty(try block.list("alpn").joined(separator: ","))
        tls.insecure = try block.bool("insecure")
        tls.disableSNI = try block.bool("disable_sni")
        if var utls = try block.object("utls"), try utls.bool("enabled") {
            tls.fingerprint = try utls.string("fingerprint") ?? "chrome"
        }
        if var reality = try block.object("reality"), try reality.bool("enabled") {
            guard let key = try reality.string("public_key") else { throw SubscriptionNodeValidationError.missingField("reality public_key") }
            tls.reality = (key, try reality.string("short_id"))
            try reality.finish()
        }
        for local in ["handshake_timeout", "kernel_tx", "kernel_rx"] { block.drop(local) }
        // What is left, such as pinned certificates, ECH or TLS versions, decides whether and whom the node trusts.
        try block.finish()
        return tls
    }

    /// https://sing-box.sagernet.org/configuration/shared/v2ray-transport/
    private static func readTransport(_ fields: inout Fields, to node: inout SubscriptionNode, parameters: inout [String: String]) throws {
        guard var block = try fields.object("transport"), let type = try block.string("type") else { return }
        var headers = try block.object("headers")
        node.transport = type
        switch type {
        case "ws":
            node.transportHost = try headers?.header("host")
            node.transportPath = try block.string("path")
            if let size = try block.integer("max_early_data"), size > 0 {
                // Stored the way Xray links write it, which means this header.
                guard try block.string("early_data_header_name") == "Sec-WebSocket-Protocol" else {
                    throw SubscriptionNodeValidationError.unsupportedOption("early data in the path")
                }
                let path = node.transportPath ?? "/"
                node.transportPath = path + (path.contains("?") ? "&" : "?") + "ed=\(size)"
            }
            block.drop("early_data_header_name")
        case "http":
            node.transportHost = SubscriptionParser.nonEmpty(try block.list("host").joined(separator: ","))
            node.transportPath = try block.string("path")
        case "httpupgrade":
            node.transportHost = try block.string("host")
            node.transportPath = try block.string("path")
        case "grpc":
            parameters["serviceName"] = try block.string("service_name")
        case "quic":
            break
        default:
            throw SubscriptionNodeValidationError.unsupported("transport", type)
        }
        try headers?.finish()
        for timing in ["idle_timeout", "ping_timeout", "permit_without_stream"] { block.drop(timing) }
        try block.finish()
    }

    /// https://sing-box.sagernet.org/configuration/shared/dial/ . Resolver names mean nothing outside of their
    /// configuration, but the preferred address family of the server does.
    private static func readDialFields(_ fields: inout Fields, to parameters: inout [String: String]) throws {
        var strategy = try fields.string("domain_strategy")
        if case .object? = fields.peek("domain_resolver") {
            var resolver = try fields.object("domain_resolver")
            strategy = try resolver?.string("strategy") ?? strategy
        } else {
            fields.drop("domain_resolver")
        }
        let versions = ["ipv4_only": "ipv4", "ipv6_only": "ipv6", "prefer_ipv4": "ipv4-prefer", "prefer_ipv6": "ipv6-prefer"]
        if let strategy {
            guard let version = versions[strategy] else { throw SubscriptionNodeValidationError.unsupported("domain_strategy", strategy) }
            parameters["ip-version"] = version
        }
        for tuning in tuningFields { fields.drop(tuning) }
    }

    /// Options that change speed or timing on this side only. The node works the same without them.
    private static let tuningFields = [
        "type", "tcp_fast_open", "tcp_multi_path", "disable_tcp_keep_alive", "tcp_keep_alive", "tcp_keep_alive_interval",
        "udp_fragment", "connect_timeout", "reuse_addr", "network_strategy", "network_type", "fallback_network_type", "fallback_delay",
        "multiplex", "packet_encoding", "global_padding", "authenticated_length",
        "idle_session_check_interval", "idle_session_timeout", "min_idle_session",
        "recv_window_conn", "recv_window", "disable_mtu_discovery", "initial_packet_size", "disable_path_mtu_discovery",
        "idle_timeout", "keep_alive_period", "stream_receive_window", "connection_receive_window", "max_concurrent_streams",
    ]

    // MARK: - Reading

    /// Takes known fields out one by one. What is left at the end is something the node model cannot express.
    private struct Fields {
        private var values: [String: SingboxJSONValue]

        init(_ values: [String: SingboxJSONValue]) { self.values = values }

        func peek(_ key: String) -> SingboxJSONValue? { values[key] }
        mutating func drop(_ key: String) { values[key] = nil }

        /// An empty text means that the option is not set, as in sing-box.
        mutating func string(_ key: String) throws -> String? {
            guard let value = values.removeValue(forKey: key), value != .null else { return nil }
            guard let text = value.scalarText else { throw SubscriptionNodeValidationError.invalidField(key) }
            return text.isEmpty ? nil : text
        }

        mutating func integer(_ key: String) throws -> Int? {
            guard let text = try string(key) else { return nil }
            guard let number = Int(text) else { throw SubscriptionNodeValidationError.invalidField(key) }
            return number
        }

        mutating func bool(_ key: String) throws -> Bool {
            switch values.removeValue(forKey: key) {
            case nil, .null?: return false
            case .bool(let value)?: return value
            default: throw SubscriptionNodeValidationError.invalidField(key)
            }
        }

        /// sing-box accepts a single text wherever it accepts a list.
        mutating func list(_ key: String) throws -> [String] {
            guard case .array(let items)? = values[key] else { return try string(key).map { [$0] } ?? [] }
            values[key] = nil
            return try items.map { item in
                guard let text = item.scalarText else { throw SubscriptionNodeValidationError.invalidField(key) }
                return text
            }
        }

        mutating func object(_ key: String) throws -> Fields? {
            switch values.removeValue(forKey: key) {
            case nil, .null?: return nil
            case .object(let value)?: return Fields(value)
            default: throw SubscriptionNodeValidationError.invalidField(key)
            }
        }

        func isSet(_ key: String) -> Bool { values[key].map { !Self.isUnset($0) } ?? false }

        /// An option without which the node still works. One that sing-box would refuse is left out and reported.
        mutating func tuning(_ key: String, ignored: inout [String], isValid: (String) -> Bool) -> String? {
            guard isSet(key), let value = values.removeValue(forKey: key) else {
                values[key] = nil
                return nil
            }
            let text: String?
            switch value {
            case .bool: text = "1"
            case .array(let items):
                let texts = items.compactMap(\.scalarText)
                text = texts.count == items.count ? texts.joined(separator: ",") : nil
            default: text = value.scalarText
            }
            if let text, isValid(text) { return text }
            ignored.append(key)
            return nil
        }

        mutating func header(_ name: String) throws -> String? {
            guard let key = values.keys.first(where: { $0.lowercased() == name }) else { return nil }
            let items = try list(key)
            guard items.count <= 1 else { throw SubscriptionNodeValidationError.invalidField("headers") }
            return items.first
        }

        mutating func server() throws -> String {
            guard let host = try string("server") else { throw SubscriptionNodeValidationError.missingField("server") }
            return host.withoutIPv6Brackets
        }

        mutating func port(default defaultPort: Int? = nil) throws -> Int {
            guard let port = try integer("server_port") ?? defaultPort else { throw SubscriptionNodeValidationError.missingField("server_port") }
            return port
        }

        mutating func shadowsocksMethod() throws -> String {
            guard let method = try string("method") else { throw SubscriptionNodeValidationError.missingField("method") }
            return SubscriptionNode.normalizedShadowsocksMethod(method)
        }

        func finish() throws {
            guard let name = values.filter({ !Self.isUnset($0.value) }).keys.min() else { return }
            let isKeyword = name.range(of: #"^[A-Za-z0-9_.-]{1,40}$"#, options: .regularExpression) != nil
            throw SubscriptionNodeValidationError.unsupportedOption(isKeyword ? name : "?")
        }

        /// Generators write out every option, most of them turned off.
        private static func isUnset(_ value: SingboxJSONValue) -> Bool {
            switch value {
            case .null: return true
            case .bool(let value): return !value
            case .number(let value): return value == 0
            case .decimal(let value): return value == 0
            case .string(let value): return value.isEmpty
            case .array(let value): return value.isEmpty
            case .object(let value): return value.isEmpty || value["enabled"] == .bool(false)
            }
        }
    }
}

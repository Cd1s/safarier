import Foundation

/// Protocols understood by the subscription parser and sing-box bridge.
public enum SubscriptionNodeType: String, Codable, Sendable, CaseIterable {
    case vless
    case vmess
    case trojan
    case shadowsocks
    case socks
    case http
    case anytls
    case hysteria2
    case mieru
    case tuic
    case hysteria
    case ssh

    /// Runs over UDP. sing-box refuses uTLS and Reality there, but only when it connects: `sing-box check` accepts both.
    public var usesQUIC: Bool { [.hysteria, .hysteria2, .tuic].contains(self) }

    /// Unknown to the versions that read `subscriptions.json` up to document version 1.
    var needsDocumentVersion2: Bool { [.tuic, .hysteria, .ssh].contains(self) }
}

/// A proxy node cached from a subscription.
public struct SubscriptionNode: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var type: SubscriptionNodeType
    public var server: String
    public var serverPort: Int
    public var uuid: String?
    /// SOCKS / Mieru 认证用户名。
    public var username: String?
    public var password: String?
    public var method: String?
    public var tls: Bool
    public var serverName: String?
    public var transport: String?
    public var transportPath: String?
    public var transportHost: String?
    public var flow: String?
    public var alterID: Int?
    /// Protocol-specific values retained from the URI query string.
    public var parameters: [String: String]

    public init(
        id: UUID = UUID(),
        name: String,
        type: SubscriptionNodeType,
        server: String,
        serverPort: Int,
        uuid: String? = nil,
        username: String? = nil,
        password: String? = nil,
        method: String? = nil,
        tls: Bool = false,
        serverName: String? = nil,
        transport: String? = nil,
        transportPath: String? = nil,
        transportHost: String? = nil,
        flow: String? = nil,
        alterID: Int? = nil,
        parameters: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.server = server
        self.serverPort = serverPort
        self.uuid = uuid
        self.username = username
        self.password = password
        self.method = method
        self.tls = tls
        self.serverName = serverName
        self.transport = transport
        self.transportPath = transportPath
        self.transportHost = transportHost
        self.flow = flow
        self.alterID = alterID
        self.parameters = parameters
    }

    /// sing-box 支持的 Shadowsocks 加密方式（含 SS2022 与旧式流/CFB/CTR）。
    public static let supportedShadowsocksMethods: Set<String> = [
        "aes-128-gcm", "aes-192-gcm", "aes-256-gcm",
        "chacha20-ietf-poly1305", "xchacha20-ietf-poly1305",
        "none",
        "aes-128-ctr", "aes-192-ctr", "aes-256-ctr",
        "aes-128-cfb", "aes-192-cfb", "aes-256-cfb",
        "rc4-md5", "chacha20-ietf", "xchacha20",
        "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305",
    ]

    private static let shadowsocksMethodAliases: [String: String] = [
        "chacha20-poly1305": "chacha20-ietf-poly1305",
        "xchacha20-poly1305": "xchacha20-ietf-poly1305",
        "plain": "none",
        "dummy": "none",
        "aes-128-grm": "aes-128-gcm", "aes-128-gmc": "aes-128-gcm",
        "aes-192-grm": "aes-192-gcm", "aes-192-gmc": "aes-192-gcm",
        "aes-256-grm": "aes-256-gcm", "aes-256-gmc": "aes-256-gcm",
        "2022-blake3-aes-128-grm": "2022-blake3-aes-128-gcm",
        "2022-blake3-aes-128-gmc": "2022-blake3-aes-128-gcm",
        "2022-blake3-aes-256-grm": "2022-blake3-aes-256-gcm",
        "2022-blake3-aes-256-gmc": "2022-blake3-aes-256-gcm",
        "2022-blake3-chacha20-ietf-poly1305": "2022-blake3-chacha20-poly1305",
    ]

    /// 去空白、转小写，并把订阅里常见的别名和 OCR / 手滑写错（`aes-128-grm` 等）改成 sing-box 认的名字。
    /// 不认识的名字原样（小写）返回，由调用方对照 `supportedShadowsocksMethods` 判断。
    public static func normalizedShadowsocksMethod(_ method: String) -> String {
        let lowered = method.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return shadowsocksMethodAliases[lowered] ?? lowered
    }

    /// 能不能交给内置 sing-box 运行。sing-box 的 socks 出站没有 tls 字段：静默丢掉 TLS 会明文发送凭据，
    /// 所以逐个节点拒绝；保存/导入订阅仍用 `validate()`，不会因为这类节点整份订阅失败。
    public func validateForRuntime() throws {
        try validate()
        if type == .socks, tls { throw SubscriptionNodeValidationError.socksTLSUnsupported }
    }

    public func validate() throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw SubscriptionNodeValidationError.emptyName }
        guard !server.isEmpty, !server.contains(where: { $0.isWhitespace }), !server.contains("/") else {
            throw SubscriptionNodeValidationError.invalidServer(server)
        }
        guard (1...65535).contains(serverPort) else {
            throw SubscriptionNodeValidationError.invalidPort(serverPort)
        }
        if type.usesQUIC, parameters["security"]?.lowercased() == "reality" {
            throw SubscriptionNodeValidationError.unsupportedOption("Reality over QUIC")
        }
        switch type {
        case .vless, .vmess:
            guard let uuid, !uuid.isEmpty else { throw SubscriptionNodeValidationError.missingIdentity }
        case .trojan, .anytls, .hysteria2:
            guard let password, !password.isEmpty else { throw SubscriptionNodeValidationError.missingCredential }
        case .mieru:
            guard let username, !username.isEmpty else { throw SubscriptionNodeValidationError.missingIdentity }
            guard let password, !password.isEmpty else { throw SubscriptionNodeValidationError.missingCredential }
            guard ["TCP", "UDP"].contains((transport ?? "TCP").uppercased()),
                  ["MULTIPLEXING_DEFAULT", "MULTIPLEXING_OFF", "MULTIPLEXING_LOW", "MULTIPLEXING_MIDDLE", "MULTIPLEXING_HIGH"]
                    .contains(parameters["multiplexing"] ?? "MULTIPLEXING_DEFAULT") else {
                throw SubscriptionNodeValidationError.invalidMieruOptions
            }
        case .socks, .http:
            // 用户名、密码都可以没有；只给密码没给用户名的代理认证不成立。
            if password?.isEmpty == false, username?.isEmpty ?? true {
                throw SubscriptionNodeValidationError.missingIdentity
            }
        case .shadowsocks:
            guard let method, !method.isEmpty, let password, !password.isEmpty else {
                throw SubscriptionNodeValidationError.missingCredential
            }
            guard Self.supportedShadowsocksMethods.contains(Self.normalizedShadowsocksMethod(method)) else {
                throw SubscriptionNodeValidationError.unsupportedCipher(method)
            }
            try validateShadowTLS()
        case .tuic:
            guard let uuid, !uuid.isEmpty else { throw SubscriptionNodeValidationError.missingField("uuid") }
            // sing-box stops the whole process on a TUIC UUID it cannot parse.
            guard UUID(uuidString: uuid) != nil else { throw SubscriptionNodeValidationError.invalidField("uuid") }
            guard let password, !password.isEmpty else { throw SubscriptionNodeValidationError.missingCredential }
            try requireParameter("congestion_control", in: ["cubic", "new_reno", "bbr"])
            try requireParameter("udp_relay_mode", in: ["native", "quic"])
            try requireDuration("heartbeat")
        case .hysteria:
            for field in ["up", "down"] {
                guard let value = parameters[field] else { throw SubscriptionNodeValidationError.missingField(field) }
                guard NodeBandwidth.canonical(value) == value else { throw SubscriptionNodeValidationError.invalidField(field) }
            }
            if let auth = parameters["auth"], Data(base64Encoded: auth) == nil {
                throw SubscriptionNodeValidationError.invalidField("auth")
            }
            try requirePortRanges()
            try requireDuration("hop_interval")
        case .ssh:
            let key = parameters["private_key"] ?? ""
            guard password?.isEmpty == false || !key.isEmpty else { throw SubscriptionNodeValidationError.missingCredential }
            // A subscription must never make sing-box open a file of its choice, so only the key itself is accepted.
            guard key.isEmpty || key.contains("PRIVATE KEY-----") else {
                throw SubscriptionNodeValidationError.unsupportedOption("private key file")
            }
            for line in (parameters["host_key"] ?? "").split(separator: "\n") {
                let parts = line.split(separator: " ")
                guard parts.count >= 2, Data(base64Encoded: String(parts[1])) != nil else {
                    throw SubscriptionNodeValidationError.invalidField("host key")
                }
            }
        }
    }

    /// ShadowTLS wraps a Shadowsocks node: `plugin=shadow-tls` plus the `shadow-tls-*` parameters.
    public var usesShadowTLS: Bool { type == .shadowsocks && parameters["plugin"] == "shadow-tls" }

    private func validateShadowTLS() throws {
        guard usesShadowTLS else { return }
        guard let host = parameters["shadow-tls-host"], !host.isEmpty else {
            throw SubscriptionNodeValidationError.missingField("shadow-tls host")
        }
        guard let version = parameters["shadow-tls-version"], ["1", "2", "3"].contains(version) else {
            throw SubscriptionNodeValidationError.invalidField("shadow-tls version")
        }
        // Version 1 has no password.
        guard version == "1" || parameters["shadow-tls-password"]?.isEmpty == false else {
            throw SubscriptionNodeValidationError.missingField("shadow-tls password")
        }
    }

    private func requireParameter(_ name: String, in allowed: [String]) throws {
        guard let value = parameters[name] else { return }
        guard allowed.contains(value) else { throw SubscriptionNodeValidationError.unsupported(name, value) }
    }

    /// Go's duration syntax, such as `30s` or `1m30s`.
    private func requireDuration(_ name: String) throws {
        guard let value = parameters[name] else { return }
        guard value.range(of: #"^([0-9]{1,9}(ms|s|m|h))+$"#, options: .regularExpression) != nil else {
            throw SubscriptionNodeValidationError.invalidField(name)
        }
    }

    /// `2000:3000,443:443`, the form sing-box reads.
    private func requirePortRanges() throws {
        guard let value = parameters["server_ports"] else { return }
        for range in value.split(separator: ",", omittingEmptySubsequences: false) {
            let bounds = range.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
            guard bounds.count == 2, bounds[0] >= 1, bounds[0] <= bounds[1], bounds[1] <= 65535 else {
                throw SubscriptionNodeValidationError.invalidField("server_ports")
            }
        }
    }
}

/// Bandwidth as Hysteria v1 needs it. b is bits and B is bytes.
public enum NodeBandwidth {
    /// Returns the form sing-box reads, such as `100 Mbps`. A number without a unit is in Mbps, as in mihomo.
    /// sing-box is strict about the case of the prefix, while subscriptions also write `100 mbps`. The case of the
    /// b decides between bits and bytes, so `MBPS` stays ambiguous and is refused.
    public static func canonical(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
        guard let amount = Int(digits), amount > 0 else { return nil }
        var unit = trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        if unit.isEmpty { unit = "Mbps" }
        guard unit.range(of: #"^[KMGTkmgt]?[bB]ps$"#, options: .regularExpression) != nil else { return nil }
        if unit.count == 4 { unit = unit.prefix(1).uppercased() + unit.dropFirst() }
        let factors = ["K": 1_000, "M": 1_000_000, "G": 1_000_000_000, "T": 1_000_000_000_000]
        let (scaled, overflow) = amount.multipliedReportingOverflow(by: factors[String(unit.prefix(1))] ?? 1)
        let bytes = unit.hasSuffix("Bps") ? scaled : scaled / 8
        // Hysteria refuses less than 16 KiB/s.
        return !overflow && bytes >= 16_384 ? "\(amount) \(unit)" : nil
    }
}

public typealias ProxyNode = SubscriptionNode
public typealias NodeProtocol = SubscriptionNodeType

public enum SubscriptionNodeValidationError: Error, Equatable {
    case emptyName
    case invalidServer(String)
    case invalidPort(Int)
    case missingIdentity
    case missingCredential
    case unsupportedCipher(String)
    case invalidMieruOptions
    case socksTLSUnsupported
    /// The values below are names of fields and options, never credentials.
    case missingField(String)
    case invalidField(String)
    case unsupportedOption(String)
    /// The entry does not have the shape of a node at all.
    case malformed

    /// The value comes from the subscription, so it is shown only when it looks like a plain keyword.
    public static func unsupported(_ option: String, _ value: String) -> Self {
        let isKeyword = value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,31}$"#, options: .regularExpression) != nil
        return .unsupportedOption(isKeyword ? "\(option): \(value)" : option)
    }
}

extension SubscriptionNodeValidationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .socksTLSUnsupported: return "SOCKS5 over TLS isn't supported by the built-in sing-box"
        default: return nil
        }
    }
}

/// A subscription and its last successfully parsed node cache.
public struct Subscription: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var url: URL
    public let createdAt: Date
    public var updatedAt: Date?
    public var nodes: [SubscriptionNode]

    public init(
        id: UUID = UUID(),
        name: String,
        url: URL,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        nodes: [SubscriptionNode] = []
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.nodes = nodes
    }

    public func validate() throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw SubscriptionValidationError.emptyName }
        guard trimmedName.count <= 128 else { throw SubscriptionValidationError.nameTooLong(trimmedName.count) }
        let scheme = url.scheme?.lowercased() ?? ""
        guard ["http", "https", "file"].contains(scheme) else {
            throw SubscriptionValidationError.unsupportedURLScheme(scheme)
        }
        if scheme != "file" && url.host == nil {
            throw SubscriptionValidationError.invalidURL(url.absoluteString)
        }
        for node in nodes { try node.validate() }
    }
}

public enum SubscriptionValidationError: Error, Equatable {
    case emptyName
    case nameTooLong(Int)
    case unsupportedURLScheme(String)
    case invalidURL(String)
}

extension Subscription: ValidatableRecord {}

public typealias SubscriptionRepository = RecordRepository<Subscription>

public extension RecordRepository where Record == Subscription {
    /// File layout: `directory/subscriptions.json`.
    static func subscriptions(in directory: URL) -> SubscriptionRepository {
        RecordRepository(store: JSONDocumentStore<Subscription>(
            fileURL: directory.appendingPathComponent("subscriptions.json"), privateFile: true
        ))
    }
}

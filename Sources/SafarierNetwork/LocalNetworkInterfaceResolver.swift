import Foundation
import Darwin
import SafarierCore

/// 物理网络接口展示类型，用于侧边栏与详情页图标区分。
public enum LocalNetworkInterfaceKind: String, Codable, Equatable, Hashable, Sendable {
    case wifi
    case ethernet
    case usb
    case other
}

/// 解析出的本机物理网卡与直连 DNS 目标。
public struct LocalDirectNetworkTarget: Equatable, Sendable {
    public let interfaceName: String
    public let dnsServers: [String]
    public let serviceID: String?
    public let displayName: String?
    public let kind: LocalNetworkInterfaceKind
    public let candidateDNSServers: [String]

    public init(
        interfaceName: String,
        dnsServers: [String],
        serviceID: String? = nil,
        displayName: String? = nil,
        kind: LocalNetworkInterfaceKind = .other,
        candidateDNSServers: [String]? = nil
    ) {
        self.interfaceName = interfaceName
        self.dnsServers = dnsServers
        self.serviceID = serviceID
        self.displayName = displayName
        self.kind = kind
        self.candidateDNSServers = candidateDNSServers ?? dnsServers
    }

    /// 将探活选中的唯一生效 DNS 回填为新的目标快照，避免调用方手动重装全部字段。
    public func withSelectedDNS(_ selection: LocalNetworkDNSSelection) -> LocalDirectNetworkTarget {
        LocalDirectNetworkTarget(
            interfaceName: interfaceName,
            dnsServers: [selection.server],
            serviceID: serviceID,
            displayName: displayName,
            kind: kind,
            candidateDNSServers: selection.candidates
        )
    }
}

/// 采集到的系统网络服务状态快照（纯数据结构，便于离线单测）。
public struct NetworkServiceState: Equatable, Sendable, Identifiable {
    public let id: String
    public let interfaceName: String
    public let displayName: String?
    public let kind: LocalNetworkInterfaceKind
    public let ipv4Addresses: [String]
    public let router: String?
    public let dnsServers: [String]
    public let isHidden: Bool
    public let isInactive: Bool

    public init(
        id: String,
        interfaceName: String,
        displayName: String? = nil,
        kind: LocalNetworkInterfaceKind = .other,
        ipv4Addresses: [String] = [],
        router: String? = nil,
        dnsServers: [String] = [],
        isHidden: Bool = false,
        isInactive: Bool = false
    ) {
        self.id = id
        self.interfaceName = interfaceName
        self.displayName = displayName
        self.kind = kind
        self.ipv4Addresses = ipv4Addresses
        self.router = router
        self.dnsServers = dnsServers
        self.isHidden = isHidden
        self.isInactive = isInactive
    }

    public var resolvedDisplayName: String {
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? interfaceName : trimmed
    }

    public var primaryIPv4: String? {
        ipv4Addresses.first(where: LocalNetworkInterfaceResolver.isUsableUnicastIPv4)
    }

    /// 过滤空白、回环与 Fake-IP 后的合法网关地址，供摘要卡与候选 DNS 共同消费。
    public var validRouter: String? {
        guard let router else { return nil }
        return LocalNetworkInterfaceResolver.normalizedDirectDNSAddress(router)
    }

    public var isOnline: Bool {
        !isInactive
            && !LocalNetworkInterfaceResolver.isVirtualInterface(interfaceName)
            && primaryIPv4 != nil
    }

    public var pin: LocalNetworkInterfacePin {
        LocalNetworkInterfacePin(
            serviceID: id,
            displayName: resolvedDisplayName,
            interfaceName: interfaceName
        )
    }
}

/// 按用户输入（服务 ID / 接口名 / 展示名）在物理网卡快照中匹配的结果。
public enum PhysicalServiceMatchResult: Equatable, Sendable {
    case matched(NetworkServiceState)
    case ambiguousInterface([NetworkServiceState])
    case ambiguousDisplayName([NetworkServiceState])
    case virtualNotAllowed(String)
    case notFound(available: [NetworkServiceState])
}

/// 本机网络直连目标的唯一权威判定结果，供 Runner、ManagerModel、侧边栏与详情页共用，避免跨文件重复判断产生漂移。
public enum LocalDirectResolution: Equatable, Sendable {
    case automaticOnline(service: NetworkServiceState)
    case automaticUnavailable
    case pinnedOnline(service: NetworkServiceState, primaryService: NetworkServiceState?)
    case pinnedOffline(service: NetworkServiceState)
    case pinnedMissing(pin: LocalNetworkInterfacePin)
    case pinnedInvalid(LocalNetworkDirectError)

    public var onlineService: NetworkServiceState? {
        switch self {
        case .automaticOnline(let service), .pinnedOnline(let service, _):
            return service
        case .automaticUnavailable, .pinnedOffline, .pinnedMissing, .pinnedInvalid:
            return nil
        }
    }
}

public struct NetworkStateSnapshot: Equatable, Sendable {
    public let primaryInterface: String?
    public let primaryServiceID: String?
    public let serviceOrder: [String]
    public let services: [NetworkServiceState]
    public let hasActiveTunnel: Bool

    public init(
        primaryInterface: String? = nil,
        primaryServiceID: String? = nil,
        serviceOrder: [String] = [],
        services: [NetworkServiceState] = [],
        hasActiveTunnel: Bool = false
    ) {
        self.primaryInterface = primaryInterface
        self.primaryServiceID = primaryServiceID
        self.serviceOrder = serviceOrder
        self.services = services
        self.hasActiveTunnel = hasActiveTunnel
    }

    /// 按系统服务顺序排列的可选物理网卡列表（剔除虚拟网卡、停用服务及无 IPv4 的内部隐藏适配器）。
    public var physicalServices: [NetworkServiceState] {
        let orderIndex = Dictionary(uniqueKeysWithValues: serviceOrder.enumerated().map { ($1, $0) })
        return services
            .filter { service in
                !LocalNetworkInterfaceResolver.isVirtualInterface(service.interfaceName)
                    && !service.isInactive
                    && (!service.isHidden || service.primaryIPv4 != nil)
            }
            .sorted { lhs, rhs in
                let lOrder = orderIndex[lhs.id] ?? Int.max
                let rOrder = orderIndex[rhs.id] ?? Int.max
                if lOrder != rOrder { return lOrder < rOrder }
                return lhs.interfaceName < rhs.interfaceName
            }
    }

    /// 自动模式下会选中的当前在线主物理网卡；无可用物理网卡时为 nil。
    public var primaryOnlinePhysicalService: NetworkServiceState? {
        LocalNetworkInterfaceResolver.selectPrimaryOnlineService(from: self)
    }

    public func service(matchingServiceID id: String) -> NetworkServiceState? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return services.first { $0.id == trimmed }
    }

    public func isPrimaryOnlineService(_ service: NetworkServiceState) -> Bool {
        primaryOnlinePhysicalService?.id == service.id
    }

    /// 供 CLI 按服务 ID → BSD 接口名 → 展示名依次匹配物理网卡；
    /// 仅当命中真实虚拟服务或符合严格 BSD 虚拟接口名形态（如 `utun4`/`vmnet8`/`wg0`）时返回 `.virtualNotAllowed`，
    /// 避免拼错的普通展示名（如 `Apple LAN`、`Local Ethernet`）被短前缀误报为虚拟网卡。
    public func matchPhysicalService(_ rawQuery: String) -> PhysicalServiceMatchResult {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let physical = physicalServices

        if let byID = physical.first(where: { $0.id == trimmed }) {
            return .matched(byID)
        }
        let byInterface = physical.filter { $0.interfaceName.caseInsensitiveCompare(trimmed) == .orderedSame }
        if byInterface.count == 1 {
            return .matched(byInterface[0])
        }
        if byInterface.count > 1 {
            return .ambiguousInterface(byInterface)
        }
        let byName = physical.filter { $0.resolvedDisplayName.caseInsensitiveCompare(trimmed) == .orderedSame }
        if byName.count == 1 {
            return .matched(byName[0])
        }
        if byName.count > 1 {
            return .ambiguousDisplayName(byName)
        }

        let matchesKnownVirtualService = services.contains { service in
            LocalNetworkInterfaceResolver.isVirtualInterface(service.interfaceName)
                && (service.id == trimmed
                    || service.interfaceName.caseInsensitiveCompare(trimmed) == .orderedSame
                    || service.resolvedDisplayName.caseInsensitiveCompare(trimmed) == .orderedSame)
        }
        if matchesKnownVirtualService || LocalNetworkInterfaceResolver.isStrictBSDVirtualInterfaceName(trimmed) {
            return .virtualNotAllowed(trimmed)
        }
        return .notFound(available: physical)
    }
}

public enum LocalNetworkDirectError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case noPhysicalInterface
    case invalidInterfaceName(String)
    case noUsableDNSServer
    case pinnedInterfaceUnavailable(displayName: String, interfaceName: String)
    case virtualInterfaceNotAllowed(String)

    public var errorDescription: String? {
        switch self {
        case .noPhysicalInterface:
            return L10n.text("找不到可用的本地物理网络，已中止启动（未回退到系统代理或 VPN）。")
        case .invalidInterfaceName(let name):
            return L10n.text("本地物理网络接口名无效：%@。", name)
        case .noUsableDNSServer:
            return L10n.text("找不到可用的本地 DNS 服务器，已中止启动。")
        case .pinnedInterfaceUnavailable(let displayName, let interfaceName):
            return L10n.text("已锁定的本机网卡「%@」（%@）当前未连接或已不可用，已中止启动（绝不回退到其他网卡或代理软件）。", displayName, interfaceName)
        case .virtualInterfaceNotAllowed(let name):
            return L10n.text("不允许将本机网络直连锁定到虚拟网卡：%@。", name)
        }
    }

    public var description: String {
        errorDescription ?? String(reflecting: self)
    }
}

/// 自动识别活跃物理网卡、枚举可选物理服务、解析锁定网卡与真实本地 DNS，过滤 Clash / VPN / 虚拟机虚拟网卡与 Fake-IP。
public enum LocalNetworkInterfaceResolver {
    public static let fallbackDirectDNSServers = ["223.5.5.5", "1.1.1.1"]

    static let virtualInterfacePrefixes = [
        "utun", "tun", "tap", "ppp", "ipsec", "lo", "bridge",
        "awdl", "llw", "gif", "stf", "anpi", "ap", "vmenet", "feth", "pktap", "xhc",
        "vmnet", "vboxnet", "zt", "wg", "tailscale", "vnic",
    ]

    static let tunnelInterfacePrefixes = [
        "utun", "tun", "ppp", "ipsec", "wg", "tailscale", "zt",
    ]

    static let nonPhysicalSetupTypes: Set<String> = [
        "vpn", "ppp", "ipsec", "modem", "l2tp", "pptp",
    ]

    /// 判断 BSD 接口名是否为虚拟/隧道/点对点/虚拟机/系统保留接口。
    public static func isVirtualInterface(_ rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return true }
        return virtualInterfacePrefixes.contains { name.hasPrefix($0) }
    }

    /// 严格判断用户输入是否形如 BSD 虚拟接口名（无空白、仅限前缀 + 可选数字后缀，如 `utun4`、`vmnet8`、`wg0`、`tailscale0`），
    /// 供 CLI 区分“明确传入虚拟接口名”与“拼错的物理网卡展示名（如 `Apple LAN`、`Local Ethernet`）”。
    public static func isStrictBSDVirtualInterfaceName(_ rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return false }
        return virtualInterfacePrefixes.contains { prefix in
            guard name.hasPrefix(prefix) else { return false }
            let suffix = name.dropFirst(prefix.count)
            return suffix.isEmpty || suffix.allSatisfy(\.isASCII) && suffix.allSatisfy(\.isNumber)
        }
    }

    /// 判断接口名是否为 VPN / TUN 类隧道接口（用于检测 Clash TUN 等活跃虚拟隧道）。
    public static func isTunnelInterface(_ rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return false }
        return tunnelInterfacePrefixes.contains { name.hasPrefix($0) }
    }

    /// 判断 IPv4 是否位于 Clash / sing-box 常用 Fake-IP 网段（RFC 2544 `198.18.0.0/15`）。
    public static func isFakeIPAddress(_ raw: String) -> Bool {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var addr4 = in_addr()
        guard inet_pton(AF_INET, candidate, &addr4) == 1 else { return false }
        let value = UInt32(bigEndian: addr4.s_addr)
        let b1 = (value >> 24) & 0xFF
        let b2 = (value >> 16) & 0xFF
        return b1 == 198 && (b2 == 18 || b2 == 19)
    }

    /// 判断 IPv4 是否为可用于物理直连的非保留单播地址（剔除 0/8、127/8、169.254/16、198.18/15 Fake-IP、多播）。
    static func isUsableUnicastIPv4(_ raw: String) -> Bool {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var addr4 = in_addr()
        guard inet_pton(AF_INET, candidate, &addr4) == 1 else { return false }
        let value = UInt32(bigEndian: addr4.s_addr)
        let b1 = (value >> 24) & 0xFF
        let b2 = (value >> 16) & 0xFF
        if b1 == 0 || b1 == 127 { return false }
        if b1 == 169 && b2 == 254 { return false }
        // Clash / Sing-box TUN 常用 Fake-IP 段（RFC 2544 基准测试网段 198.18.0.0/15）。
        if b1 == 198 && (b2 == 18 || b2 == 19) { return false }
        if b1 >= 224 { return false }
        return true
    }

    /// 规范化并校验单个直连 DNS/网关 IP（去空白、剥 IPv6 括号、IPv6 统一小写，剔除无效/回环/链路本地/Fake-IP/多播）。
    public static func normalizedDirectDNSAddress(_ raw: String) -> String? {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).withoutIPv6Brackets
        guard !candidate.isEmpty, !candidate.contains("%") else { return nil }
        if isUsableUnicastIPv4(candidate) { return candidate }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, candidate, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: addr6) { Array($0) }
            let isZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
            let isMulticast = bytes[0] == 0xFF
            return (!isZero && !isLoopback && !isLinkLocal && !isMulticast) ? candidate.lowercased() : nil
        }
        return nil
    }

    /// 判断是否可用于物理直连 DNS 地址（支持 IPv4 与非回环/非链路本地 IPv6）。
    public static func isUsableDirectDNSAddress(_ raw: String) -> Bool {
        normalizedDirectDNSAddress(raw) != nil
    }

    /// 规范化直连 DNS 列表：去空白、剥 IPv6 括号、过滤无效/回环/Fake-IP，按 IPv4 优先保序去重。
    public static func sanitizedDirectDNSServers(_ rawServers: [String]) -> [String] {
        var ipv4: [String] = []
        var ipv6: [String] = []
        var seen = Set<String>()
        for raw in rawServers {
            guard let normalized = normalizedDirectDNSAddress(raw), seen.insert(normalized).inserted else { continue }
            if isUsableUnicastIPv4(normalized) {
                ipv4.append(normalized)
            } else {
                ipv6.append(normalized)
            }
        }
        return ipv4 + ipv6
    }

    /// 按输入优先级保序去重合法直连 DNS（不改变 IPv4/IPv6 相对顺序，供探活候选集使用）。
    public static func deduplicatedDirectDNSServers(_ rawServers: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in rawServers {
            guard let normalized = normalizedDirectDNSAddress(raw), seen.insert(normalized).inserted else { continue }
            result.append(normalized)
        }
        return result
    }

    /// 构造目标物理网卡的完整候选 DNS 列表：`[有效 DHCP DNS（IPv4 优先）, 有效网卡网关, 223.5.5.5, 1.1.1.1]`，保序去重。
    public static func candidateDNSServers(for service: NetworkServiceState) -> [String] {
        var combined = sanitizedDirectDNSServers(service.dnsServers)
        if let router = service.validRouter {
            combined.append(router)
        }
        combined.append(contentsOf: fallbackDirectDNSServers)
        return deduplicatedDirectDNSServers(combined)
    }

    /// 统一评估当前快照下的本机直连状态（Runner 与 UI 共用此单一真源）。
    public static func evaluate(
        from snapshot: NetworkStateSnapshot,
        pinned: LocalNetworkInterfacePin?
    ) -> LocalDirectResolution {
        if let pinned {
            guard pinned.isStructurallyValid else {
                return .pinnedInvalid(.invalidInterfaceName(pinned.interfaceName))
            }
            guard !isVirtualInterface(pinned.trimmedInterfaceName) else {
                return .pinnedInvalid(.virtualInterfaceNotAllowed(pinned.trimmedInterfaceName))
            }
            guard let matched = snapshot.service(matchingServiceID: pinned.trimmedServiceID), !matched.isInactive else {
                return .pinnedMissing(pin: pinned.normalized)
            }
            guard !isVirtualInterface(matched.interfaceName) else {
                return .pinnedInvalid(.virtualInterfaceNotAllowed(matched.interfaceName))
            }
            guard matched.isOnline else {
                return .pinnedOffline(service: matched)
            }
            return .pinnedOnline(service: matched, primaryService: snapshot.primaryOnlinePhysicalService)
        }

        guard let primary = snapshot.primaryOnlinePhysicalService else {
            return .automaticUnavailable
        }
        return .automaticOnline(service: primary)
    }

    public static func resolveCurrent(pinned: LocalNetworkInterfacePin? = nil) throws -> LocalDirectNetworkTarget {
        try resolve(from: captureCurrentSnapshot(), pinned: pinned)
    }

    public static func resolve(
        from snapshot: NetworkStateSnapshot,
        pinned: LocalNetworkInterfacePin? = nil
    ) throws -> LocalDirectNetworkTarget {
        switch evaluate(from: snapshot, pinned: pinned) {
        case .automaticOnline(let service), .pinnedOnline(let service, _):
            return makeTarget(for: service)
        case .automaticUnavailable:
            throw LocalNetworkDirectError.noPhysicalInterface
        case .pinnedOffline(let service):
            throw LocalNetworkDirectError.pinnedInterfaceUnavailable(
                displayName: service.resolvedDisplayName,
                interfaceName: service.interfaceName
            )
        case .pinnedMissing(let pin):
            throw LocalNetworkDirectError.pinnedInterfaceUnavailable(
                displayName: pin.resolvedDisplayName,
                interfaceName: pin.trimmedInterfaceName
            )
        case .pinnedInvalid(let error):
            throw error
        }
    }

    static func selectPrimaryOnlineService(from snapshot: NetworkStateSnapshot) -> NetworkServiceState? {
        let physicalServices = snapshot.services.filter(\.isOnline)
        guard !physicalServices.isEmpty else { return nil }

        if let primaryID = snapshot.primaryServiceID,
           let match = physicalServices.first(where: { $0.id == primaryID }) {
            return match
        }
        if let primaryIF = snapshot.primaryInterface,
           !isVirtualInterface(primaryIF),
           let match = physicalServices.first(where: { $0.interfaceName == primaryIF }) {
            return match
        }

        let orderIndex = Dictionary(uniqueKeysWithValues: snapshot.serviceOrder.enumerated().map { ($1, $0) })
        return physicalServices.sorted { lhs, rhs in
            let lHasRouter = lhs.validRouter != nil
            let rHasRouter = rhs.validRouter != nil
            if lHasRouter != rHasRouter { return lHasRouter }
            let lOrder = orderIndex[lhs.id] ?? Int.max
            let rOrder = orderIndex[rhs.id] ?? Int.max
            if lOrder != rOrder { return lOrder < rOrder }
            return lhs.interfaceName < rhs.interfaceName
        }.first
    }

    private static func makeTarget(for service: NetworkServiceState) -> LocalDirectNetworkTarget {
        let sanitizedDHCP = sanitizedDirectDNSServers(service.dnsServers)
        let resolvedDNS: [String]
        if !sanitizedDHCP.isEmpty {
            resolvedDNS = sanitizedDHCP
        } else if let router = service.validRouter {
            resolvedDNS = [router]
        } else {
            resolvedDNS = fallbackDirectDNSServers
        }
        return LocalDirectNetworkTarget(
            interfaceName: service.interfaceName,
            dnsServers: resolvedDNS,
            serviceID: service.id,
            displayName: service.resolvedDisplayName,
            kind: service.kind,
            candidateDNSServers: candidateDNSServers(for: service)
        )
    }

    static func isNonPhysicalSetupType(_ type: String?) -> Bool {
        guard let type = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !type.isEmpty else {
            return false
        }
        return nonPhysicalSetupTypes.contains(type)
    }

    static func inferInterfaceKind(
        hardware: String?,
        type: String?,
        displayName: String?
    ) -> LocalNetworkInterfaceKind {
        let hw = hardware?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let ty = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if hw == "airport" || ty == "ieee80211" || name.contains("wi-fi") || name.contains("wifi") {
            return .wifi
        }
        if name.contains("iphone") || name.contains("ipad") || name.contains("android") || name.contains("tether") {
            return .usb
        }
        if hw == "ethernet" || ty == "ethernet" || name.contains("ethernet") || name.contains("lan") || name.contains("thunderbolt") {
            return .ethernet
        }
        return .other
    }
}

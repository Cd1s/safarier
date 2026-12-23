import Foundation

/// Profile 的数据模式。
/// - persistent：绑定 `WKWebsiteDataStore(forIdentifier: profile.id)`，数据落盘且跨启动保留。
/// - ephemeral：`WKWebsiteDataStore.nonPersistent()`，仅存活于 Runner 窗口生命周期内。
public enum ProfileMode: String, Codable, Sendable, CaseIterable {
    case persistent
    case ephemeral
}

/// 本机物理网卡锁定标识：按 macOS 网络服务 ID 精确匹配，兼保存展示名与 BSD 接口名供离线提示与界面回显。
public struct LocalNetworkInterfacePin: Codable, Equatable, Hashable, Sendable {
    public var serviceID: String
    public var displayName: String
    public var interfaceName: String

    public init(serviceID: String, displayName: String, interfaceName: String) {
        self.serviceID = serviceID
        self.displayName = displayName
        self.interfaceName = interfaceName
    }

    public var trimmedServiceID: String {
        serviceID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var trimmedInterfaceName: String {
        interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var resolvedDisplayName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? trimmedInterfaceName : trimmed
    }

    public var normalized: LocalNetworkInterfacePin {
        LocalNetworkInterfacePin(
            serviceID: trimmedServiceID,
            displayName: resolvedDisplayName,
            interfaceName: trimmedInterfaceName
        )
    }

    public var isStructurallyValid: Bool {
        !trimmedServiceID.isEmpty && !trimmedInterfaceName.isEmpty
    }
}

/// 本地环境配置。独立代理、订阅节点、自定义 sing-box 出站互斥。
public struct Profile: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var mode: ProfileMode
    public var proxyID: UUID?
    public let createdAt: Date
    /// BCP-47 语言标签，如 ["en-US", "en"]；空数组按有效时区匹配，没有地区时区时跟随系统。
    public var languages: [String]
    /// IANA 时区标识，如 "America/Los_Angeles"；nil 表示跟随系统。
    public var timeZoneIdentifier: String?
    /// 语言跟随代理：Runner 启动时按出口 IP 的国家自动匹配语言（此时 `languages` 不用）。
    public var followProxyLanguages: Bool
    /// 时区跟随代理：Runner 启动时按出口 IP 的国家自动匹配时区（此时 `timeZoneIdentifier` 不用）。
    public var followProxyTimeZone: Bool
    /// 启动页签按数组顺序打开，暂停项仍保存在配置中。
    public var startupTabs: [StartupTab]
    public var startupURLs: [URL] { startupTabs.filter(\.isEnabled).map(\.url) }

    /// 兼容单网址调用方；赋值表示用一个启用项替换整个列表，nil 清空列表。
    public var startURL: URL? {
        get { startupURLs.first }
        set { startupTabs = newValue.map { [StartupTab(id: startupTabs.first?.id ?? id, url: $0)] } ?? [] }
    }
    public var notes: String
    /// 开启的原生引擎接口能力。新建时默认 `SPIFeatures.defaultFeatures`；旧 JSON 没有这个字段时是空（保持当时的行为）。
    public var spi: SPIFeatures
    /// Safari 接口开启时隐藏银行卡状态；仅影响检测，不授予支付权限。
    public var hideApplePayCardStatus: Bool
    /// 绑定的订阅。节点按名字找：订阅刷新后节点的 id 会变，名字通常不变；重名时取第一个。
    public var subscriptionID: UUID?
    public var nodeName: String?
    /// 单个 sing-box 出站对象，可能包含认证信息；运行时配置的生命周期不影响它。
    public var customOutboundJSON: String?
    /// 仅直连模式可用：通过环境专属本地 sing-box 绑定物理网卡和本地 DNS，绕过系统代理与 TUN。
    public var bypassSystemProxy: Bool
    /// 仅在 `bypassSystemProxy == true` 时可用：nil 表示自动选择主物理网卡，非 nil 表示锁定指定物理网卡。
    public var localNetworkInterface: LocalNetworkInterfacePin?
    /// `MacDeviceModel.id`；nil 表示跟随系统。
    public var deviceModel: String?
    /// 允许公网网页和扩展访问本机、局域网地址。默认 false：由 `LocalNetworkGuard` 拦截，防止端口扫描和局域网探测；
    /// 直接打开的本地网页（路由器后台、本机开发服务器）不受影响。
    public var allowsLocalNetworkAccess: Bool
    /// The `ProfileGroup` this environment is listed under. A group that no longer exists counts as none.
    public var groupID: UUID?
    /// Listed above all groups in the manager.
    public var isPinned: Bool

    /// 环境的唯一有效出站方式；统一封装底层互斥字段，磁盘 JSON 结构保持完全兼容。
    public enum Outbound: Equatable, Sendable {
        case direct(bypassSystemProxy: Bool, localInterface: LocalNetworkInterfacePin? = nil)
        case proxy(UUID)
        case subscriptionNode(subscriptionID: UUID, nodeName: String)
        case customSingbox(String)
    }

    /// 读取当前生效的强类型出站配置。
    public var outbound: Outbound {
        if let json = customOutboundJSON {
            return .customSingbox(json)
        }
        if let subscriptionID {
            return .subscriptionNode(subscriptionID: subscriptionID, nodeName: nodeName ?? "")
        }
        if let proxyID {
            return .proxy(proxyID)
        }
        return .direct(
            bypassSystemProxy: bypassSystemProxy,
            localInterface: bypassSystemProxy ? localNetworkInterface : nil
        )
    }

    /// 原子切换出站方式，自动清零其余互斥字段。
    public mutating func setOutbound(_ newOutbound: Outbound) {
        proxyID = nil
        subscriptionID = nil
        nodeName = nil
        customOutboundJSON = nil
        bypassSystemProxy = false
        localNetworkInterface = nil
        switch newOutbound {
        case .direct(let bypass, let localInterface):
            bypassSystemProxy = bypass
            localNetworkInterface = bypass ? localInterface : nil
        case .proxy(let id):
            proxyID = id
        case .subscriptionNode(let id, let name):
            subscriptionID = id
            nodeName = name
        case .customSingbox(let json):
            customOutboundJSON = json
        }
    }

    /// 当前出站是否依赖本地 sing-box 进程。
    public func requiresSingbox(hasUpstreamProxy: (UUID) -> Bool) -> Bool {
        switch outbound {
        case .direct(let bypass, _):
            return bypass
        case .proxy(let id):
            return hasUpstreamProxy(id)
        case .subscriptionNode, .customSingbox:
            return true
        }
    }

    /// 是否配置了远程出站代理（独立代理、订阅节点或自定义 sing-box 出站）。
    public var hasOutboundProxy: Bool {
        proxyID != nil || subscriptionID != nil || !(customOutboundJSON?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// 自定义语言优先；自动语言按配置或代理解析出的时区匹配，再退回代理国家和系统。
    public func resolvedLanguages(proxyLanguages: [String]? = nil, proxyTimeZone: String? = nil) -> [String] {
        if !followProxyLanguages, !languages.isEmpty { return languages }
        let zone = followProxyTimeZone ? proxyTimeZone : timeZoneIdentifier
        if let zone, let locale = CountryLocaleTable.locale(forTimeZone: zone) { return locale.languages }
        return followProxyLanguages ? proxyLanguages ?? [] : []
    }

    public init(
        id: UUID = UUID(),
        name: String,
        mode: ProfileMode,
        proxyID: UUID? = nil,
        createdAt: Date = Date(),
        languages: [String] = [],
        timeZoneIdentifier: String? = nil,
        followProxyLanguages: Bool = false,
        followProxyTimeZone: Bool = false,
        startURL: URL? = nil,
        notes: String = "",
        spi: SPIFeatures? = nil,
        subscriptionID: UUID? = nil,
        nodeName: String? = nil,
        deviceModel: String? = nil,
        customOutboundJSON: String? = nil,
        bypassSystemProxy: Bool = false,
        localNetworkInterface: LocalNetworkInterfacePin? = nil,
        hideApplePayCardStatus: Bool = true,
        startupTabs: [StartupTab]? = nil,
        allowsLocalNetworkAccess: Bool = false,
        groupID: UUID? = nil,
        isPinned: Bool = false
    ) {
        let hasProxy = proxyID != nil || subscriptionID != nil || !(customOutboundJSON?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        self.id = id
        self.name = name
        self.mode = mode
        self.proxyID = proxyID
        self.createdAt = createdAt
        self.languages = languages
        self.timeZoneIdentifier = timeZoneIdentifier
        self.followProxyLanguages = followProxyLanguages
        self.followProxyTimeZone = followProxyTimeZone
        self.startupTabs = startupTabs ?? startURL.map { [StartupTab(id: id, url: $0)] } ?? []
        self.notes = notes
        self.spi = spi ?? SPIFeatures.defaultFeatures(hasProxy: hasProxy)
        self.hideApplePayCardStatus = hideApplePayCardStatus
        self.subscriptionID = subscriptionID
        self.nodeName = nodeName
        self.deviceModel = deviceModel
        self.customOutboundJSON = customOutboundJSON
        self.bypassSystemProxy = bypassSystemProxy
        self.localNetworkInterface = localNetworkInterface
        self.allowsLocalNetworkAccess = allowsLocalNetworkAccess
        self.groupID = groupID
        self.isPinned = isPinned
    }

    /// 旧版 JSON 只有 id/name/mode/createdAt（及可选 proxyID），新增字段（含 spi）缺失时使用默认值。
    private enum CodingKeys: String, CodingKey {
        case id, name, mode, proxyID, createdAt, languages, timeZoneIdentifier, startURL, notes, spi
        case subscriptionID, nodeName, deviceModel, followProxyLanguages, followProxyTimeZone
        case customOutboundJSON, bypassSystemProxy, localNetworkInterface, hideApplePayCardStatus, startupTabs, allowsLocalNetworkAccess
        case groupID, isPinned
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        mode = try container.decode(ProfileMode.self, forKey: .mode)
        proxyID = try container.decodeIfPresent(UUID.self, forKey: .proxyID)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        languages = try container.decodeIfPresent([String].self, forKey: .languages) ?? []
        timeZoneIdentifier = try container.decodeIfPresent(String.self, forKey: .timeZoneIdentifier)
        if container.contains(.startupTabs), (try? container.decodeNil(forKey: .startupTabs)) != true {
            startupTabs = try container.decode([StartupTab].self, forKey: .startupTabs)
        } else {
            // 旧记录（或显式 null）使用环境 ID，重复读取不会生成不同的草稿身份。
            let tabID = id
            startupTabs = try container.decodeIfPresent(URL.self, forKey: .startURL)
                .map { [StartupTab(id: tabID, url: $0)] } ?? []
        }
        notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        spi = try container.decodeIfPresent(SPIFeatures.self, forKey: .spi) ?? []
        hideApplePayCardStatus = try container.decodeIfPresent(Bool.self, forKey: .hideApplePayCardStatus) ?? true
        subscriptionID = try container.decodeIfPresent(UUID.self, forKey: .subscriptionID)
        nodeName = try container.decodeIfPresent(String.self, forKey: .nodeName)
        customOutboundJSON = try container.decodeIfPresent(String.self, forKey: .customOutboundJSON)
        bypassSystemProxy = try container.decodeIfPresent(Bool.self, forKey: .bypassSystemProxy) ?? false
        localNetworkInterface = try container.decodeIfPresent(LocalNetworkInterfacePin.self, forKey: .localNetworkInterface)
        deviceModel = try container.decodeIfPresent(String.self, forKey: .deviceModel)
        followProxyLanguages = try container.decodeIfPresent(Bool.self, forKey: .followProxyLanguages) ?? false
        followProxyTimeZone = try container.decodeIfPresent(Bool.self, forKey: .followProxyTimeZone) ?? false
        allowsLocalNetworkAccess = try container.decodeIfPresent(Bool.self, forKey: .allowsLocalNetworkAccess) ?? false
        groupID = try container.decodeIfPresent(UUID.self, forKey: .groupID)
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(proxyID, forKey: .proxyID)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(languages, forKey: .languages)
        try container.encodeIfPresent(timeZoneIdentifier, forKey: .timeZoneIdentifier)
        try container.encode(followProxyLanguages, forKey: .followProxyLanguages)
        try container.encode(followProxyTimeZone, forKey: .followProxyTimeZone)
        try container.encode(startupTabs, forKey: .startupTabs)
        // 旧版只能识别一个网址；全部暂停时不输出旧字段，防止回退后误打开。
        try container.encodeIfPresent(startURL, forKey: .startURL)
        try container.encode(notes, forKey: .notes)
        try container.encode(spi, forKey: .spi)
        try container.encode(hideApplePayCardStatus, forKey: .hideApplePayCardStatus)
        try container.encodeIfPresent(subscriptionID, forKey: .subscriptionID)
        try container.encodeIfPresent(nodeName, forKey: .nodeName)
        try container.encodeIfPresent(deviceModel, forKey: .deviceModel)
        try container.encodeIfPresent(customOutboundJSON, forKey: .customOutboundJSON)
        try container.encode(bypassSystemProxy, forKey: .bypassSystemProxy)
        try container.encodeIfPresent(localNetworkInterface, forKey: .localNetworkInterface)
        try container.encode(allowsLocalNetworkAccess, forKey: .allowsLocalNetworkAccess)
        // Written only when used, so the file of somebody without groups stays the same as before.
        // The document version stays 1 as well: a higher one would lock older versions out of all environments.
        try container.encodeIfPresent(groupID, forKey: .groupID)
        if isPinned { try container.encode(isPinned, forKey: .isPinned) }
    }

    // MARK: - 复制环境

    /// 名称上限，和 `validate()` 一致。
    public static let maxNameLength = 64

    /// 复制出来的环境名："原名 副本"，被占用时依次试"原名 副本 2"、"原名 副本 3"……
    /// 超过 64 个字符时截短原名，保留后缀。
    public static func duplicateName(for name: String, existing: Set<String>) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var counter = 1
        while true {
            let suffix = counter == 1 ? L10n.text(" 副本") : L10n.text(" 副本 %lld", counter)
            let candidate = String(base.prefix(max(0, maxNameLength - suffix.count))) + suffix
            if !existing.contains(candidate) { return candidate }
            counter += 1
        }
    }

    /// 复制设置（出站、语言、时区、机型、原生引擎接口、备注……），用新的 id，所以有自己全新的网站数据目录，不带原环境的 Cookie。
    public func duplicated(name newName: String, id newID: UUID = UUID(), createdAt: Date = Date()) -> Profile {
        Profile(
            id: newID, name: newName, mode: mode, proxyID: proxyID, createdAt: createdAt,
            languages: languages, timeZoneIdentifier: timeZoneIdentifier,
            followProxyLanguages: followProxyLanguages, followProxyTimeZone: followProxyTimeZone,
            notes: notes, spi: spi,
            subscriptionID: subscriptionID, nodeName: nodeName, deviceModel: deviceModel,
            customOutboundJSON: customOutboundJSON, bypassSystemProxy: bypassSystemProxy,
            localNetworkInterface: localNetworkInterface,
            hideApplePayCardStatus: hideApplePayCardStatus,
            startupTabs: startupTabs.map { StartupTab(url: $0.url, isEnabled: $0.isEnabled) },
            allowsLocalNetworkAccess: allowsLocalNetworkAccess,
            // The copy belongs next to the original, but pinning is a choice about one environment.
            groupID: groupID
        )
    }

    public func validate() throws {
        if bypassSystemProxy && (proxyID != nil || subscriptionID != nil || nodeName != nil || customOutboundJSON != nil) {
            throw ProfileValidationError.conflictingOutbound
        }
        if let pin = localNetworkInterface {
            if !bypassSystemProxy || proxyID != nil || subscriptionID != nil || nodeName != nil || customOutboundJSON != nil {
                throw ProfileValidationError.conflictingOutbound
            }
            if !pin.isStructurallyValid {
                throw ProfileValidationError.invalidLocalNetworkInterface
            }
        }
        if customOutboundJSON != nil, proxyID != nil || subscriptionID != nil || nodeName != nil {
            throw ProfileValidationError.conflictingOutbound
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            throw ProfileValidationError.emptyName
        }
        if trimmedName.count > 64 {
            throw ProfileValidationError.nameTooLong(trimmedName.count)
        }
        for tag in languages where tag.range(of: Self.languageTagPattern, options: .regularExpression) == nil {
            throw ProfileValidationError.invalidLanguageTag(tag)
        }
        if let identifier = timeZoneIdentifier, TimeZone(identifier: identifier) == nil {
            throw ProfileValidationError.unknownTimeZone(identifier)
        }
        if subscriptionID != nil {
            guard proxyID == nil else { throw ProfileValidationError.conflictingOutbound }
            guard let nodeName, !nodeName.isEmpty else { throw ProfileValidationError.missingNodeName }
        } else if nodeName != nil {
            throw ProfileValidationError.missingNodeName
        }
        if let deviceModel, MacDeviceModel.preset(deviceModel) == nil {
            throw ProfileValidationError.unknownDeviceModel(deviceModel)
        }
        var tabIDs = Set<UUID>()
        for (index, tab) in startupTabs.enumerated() {
            let scheme = tab.url.scheme?.lowercased() ?? ""
            guard scheme == "http" || scheme == "https" else {
                throw ProfileValidationError.unsupportedStartURLScheme(scheme)
            }
            guard AddressInput.webURL(for: tab.url.absoluteString) != nil, tabIDs.insert(tab.id).inserted else {
                throw ProfileValidationError.invalidStartupTab(index + 1)
            }
        }
    }

    private static let languageTagPattern = "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$"
}

public enum ProfileValidationError: Error, Equatable {
    case emptyName
    case nameTooLong(Int)
    case invalidLanguageTag(String)
    case unknownTimeZone(String)
    case unsupportedStartURLScheme(String)
    case invalidStartupTab(Int)
    /// 同时绑定了独立代理和订阅节点。
    case conflictingOutbound
    /// 绑定了订阅却没指定节点（或指定了节点却没有订阅）。
    case missingNodeName
    case unknownDeviceModel(String)
    /// 锁定的本机物理网卡配置缺少有效服务 ID 或接口名。
    case invalidLocalNetworkInterface
}

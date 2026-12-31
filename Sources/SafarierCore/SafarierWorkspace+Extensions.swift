import Foundation

/// 跨进程同步扩展库变更的本机通知标识（例如 CLI 或浏览器修改扩展列表后通知管理器实时刷新）。
/// 通知 `object` 绑定规范化的工作目录路径，确保 `SAFARIER_HOME` 隔离环境与自动化测试互不干扰。
public enum ExtensionsSyncNotification: Sendable {
    public static let notificationName = Notification.Name("sh.safarier.extensions.changed")

    public static func workspaceScope(for root: URL) -> String {
        root.resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func post(scope: String) {
        DistributedNotificationCenter.default().postNotificationName(
            notificationName,
            object: scope,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    public static func post(for root: URL) {
        post(scope: workspaceScope(for: root))
    }
}

/// 扩展导入操作类型：全新安装或原地升级。
public enum ExtensionImportAction: Equatable, Sendable {
    case installed
    case upgraded(previousVersion: String)
}

/// 扩展导入或升级结果。
public struct ExtensionImportResult: Equatable, Sendable {
    public let record: SafarierExtensionRecord
    public let action: ExtensionImportAction

    public init(record: SafarierExtensionRecord, action: ExtensionImportAction) {
        self.record = record
        self.action = action
    }
}

/// 扩展查询结果：支持精确命中、重名歧义与未找到三种语义。
public enum ExtensionLookupResult: Equatable, Sendable {
    case exact(SafarierExtensionRecord)
    case ambiguous([SafarierExtensionRecord])
    case notFound
}

/// 扩展在指定环境下的最终作用域状态。
public enum ExtensionProfileScopeState: Equatable, Sendable {
    /// 扩展已全局启用，且当前环境继承启用
    case globalInherited
    /// 扩展已全局启用，但当前环境单独禁用覆盖
    case globalDisabledForProfile
    /// 扩展未全局启用，但当前环境单独启用
    case profileEnabled
    /// 未在当前环境启用
    case disabled
}

/// 扩展上下文 `uniqueIdentifier` 的生成策略（3A 渐进派生模型）。
public enum ExtensionContextIdentityPolicy: String, Codable, Equatable, Sendable {
    /// 存量老持久环境：继续沿用原 `record.id.uuidString`，绝不静默清空既有扩展的 `storage.local`。
    case legacyRecordID
    /// 新建持久环境：按 `(profileID, recordID)` 确定性 SHA256 派生 UUID，防止跨环境扩展关联。
    case derivedPerProfile
    /// 临时无痕环境：每次启动使用随机 scope UUID 派生，关闭即焚。
    case ephemeralRandom
}

/// 工作区级扩展上下文身份注册表（持久化于 `extension-identities.json`）。
/// 未登记的存量持久环境默认回退 `.legacyRecordID`，仅显式登记的新建持久环境启用 `.derivedPerProfile`。
public struct ExtensionIdentityRegistry: Codable, Equatable, Sendable {
    public var derivedPersistentProfileIDs: Set<UUID>
    public var legacyPersistentProfileIDs: Set<UUID>

    private enum CodingKeys: String, CodingKey {
        case derivedPersistentProfileIDs
        case legacyPersistentProfileIDs
    }

    public init(
        derivedPersistentProfileIDs: Set<UUID> = [],
        legacyPersistentProfileIDs: Set<UUID> = []
    ) {
        self.derivedPersistentProfileIDs = derivedPersistentProfileIDs
        self.legacyPersistentProfileIDs = legacyPersistentProfileIDs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        derivedPersistentProfileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .derivedPersistentProfileIDs) ?? []
        legacyPersistentProfileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .legacyPersistentProfileIDs) ?? []
    }
}

/// manifest 申请的权限摘要，按用户可理解的维度分组（API 权限、站点范围、运行时可选权限）。
public struct ExtensionPermissionSummary: Codable, Equatable, Sendable {
    /// 必需 API 权限（如 `storage`、`tabs`、`cookies`）。
    public var permissions: [String]
    /// 可读写站点范围（`host_permissions`、MV2 `permissions` 中的站点模式以及 `content_scripts[].matches`）。
    public var hosts: [String]
    /// 运行时按需申请的可选权限（`optional_permissions` 与 `optional_host_permissions`），不纳入启动确认指纹。
    public var optional: [String]

    /// 网络过滤规则相关权限。临时无痕环境禁止授予：WebKit 会将编译后的规则写入系统临时目录并在关闭后留痕。
    public static let declarativeNetRequestPermissions: Set<String> = [
        "declarativeNetRequest",
        "declarativeNetRequestWithHostAccess",
        "declarativeNetRequestFeedback",
    ]

    public init(
        permissions: [String] = [],
        hosts: [String] = [],
        optional: [String] = []
    ) {
        self.permissions = Self.unique(permissions)
        self.hosts = Self.unique(hosts)
        self.optional = Self.unique(optional)
    }

    public init(manifest: [String: Any]) {
        func strings(_ key: String) -> [String] {
            guard let raw = manifest[key] as? [Any] else { return [] }
            return raw.compactMap { entry -> String? in
                guard let text = entry as? String else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        func isHost(_ value: String) -> Bool {
            value == "<all_urls>" || value.contains("://")
        }

        let declared = strings("permissions")
        var collectedHosts = strings("host_permissions") + declared.filter(isHost)
        if let contentScripts = manifest["content_scripts"] as? [[String: Any]] {
            for script in contentScripts {
                if let matches = script["matches"] as? [Any] {
                    for entry in matches {
                        if let pattern = entry as? String {
                            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                collectedHosts.append(trimmed)
                            }
                        }
                    }
                }
            }
        }
        self.init(
            permissions: declared.filter { !isHost($0) },
            hosts: collectedHosts,
            optional: strings("optional_permissions") + strings("optional_host_permissions")
        )
    }

    /// 规范化稳定指纹（排序后的必需 API 权限 + 站点权限 JSON 串）。
    /// 使用确定性 JSON 编码既避免分隔符碰撞，也支持后续精确判定升级后的权限扩张与缩减。
    public var fingerprint: String {
        let canonical: [String: [String]] = [
            "hosts": hosts.sorted(),
            "permissions": permissions.sorted(),
            "shown": ["1"],
        ]
        let data = (try? JSONSerialization.data(
            withJSONObject: canonical,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// 从既有指纹字符串还原出已确认的权限与站点集合；若格式不可解析则返回 `nil`。
    public static func decodeFingerprint(_ fingerprint: String) -> (permissions: Set<String>, hosts: Set<String>)? {
        guard let data = fingerprint.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let permissions = object["permissions"] as? [String],
              let hosts = object["hosts"] as? [String] else {
            return nil
        }
        return (permissions: Set(permissions), hosts: Set(hosts))
    }

    /// 计算当前权限摘要相较某条已确认指纹新增的未授权权限（权限扩张部分）。
    /// 返回的摘要若 `isEmpty == true`，表示权限不变或发生缩减，免重复确认。
    public func expansion(relativeTo consentedFingerprint: String) -> ExtensionPermissionSummary {
        if fingerprint == consentedFingerprint {
            return ExtensionPermissionSummary()
        }
        guard let baseline = Self.decodeFingerprint(consentedFingerprint) else {
            // 不可解析的不透明旧指纹与当前指纹不一致时按 Fail-Closed 视为全部当前权限待重新确认。
            return ExtensionPermissionSummary(permissions: permissions, hosts: hosts, optional: [])
        }
        let addedPermissions = permissions.filter { !baseline.permissions.contains($0) }
        let addedHosts = hosts.filter { !baseline.hosts.contains($0) }
        return ExtensionPermissionSummary(permissions: addedPermissions, hosts: addedHosts, optional: [])
    }

    /// 计算当前权限摘要相较一组已确认指纹并集（例如全局确认 + 单环境确认）仍未获授权的新增权限。
    /// 若任一指纹与当前指纹完全一致，直接返回空摘要；若所有指纹均不可解析，按 Fail-Closed 返回全部当前权限。
    public func expansion(relativeToUnionOf consentedFingerprints: [String]) -> ExtensionPermissionSummary {
        guard !consentedFingerprints.isEmpty else {
            return ExtensionPermissionSummary(permissions: permissions, hosts: hosts, optional: [])
        }
        if consentedFingerprints.contains(fingerprint) {
            return ExtensionPermissionSummary()
        }
        var grantedPermissions = Set<String>()
        var grantedHosts = Set<String>()
        var decodedAny = false
        for consentedFingerprint in consentedFingerprints {
            if let baseline = Self.decodeFingerprint(consentedFingerprint) {
                decodedAny = true
                grantedPermissions.formUnion(baseline.permissions)
                grantedHosts.formUnion(baseline.hosts)
            }
        }
        guard decodedAny else {
            return ExtensionPermissionSummary(permissions: permissions, hosts: hosts, optional: [])
        }
        let addedPermissions = permissions.filter { !grantedPermissions.contains($0) }
        let addedHosts = hosts.filter { !grantedHosts.contains($0) }
        return ExtensionPermissionSummary(permissions: addedPermissions, hosts: addedHosts, optional: [])
    }

    /// 是否声明了可读取和修改所有网站的通配符权限。
    public var coversAllSites: Bool {
        hosts.contains { ["<all_urls>", "*://*/*", "http://*/*", "https://*/*"].contains($0) }
    }

    /// 是否不包含任何必需 API 权限与站点权限。
    public var isEmpty: Bool {
        permissions.isEmpty && hosts.isEmpty
    }

    /// 生成供 GUI / Browser / CLI 展示的中文待确认权限摘要行列表。
    public func displayLines(ephemeral: Bool = false) -> [String] {
        var lines: [String] = []
        let effectivePermissions = permissions.filter {
            !(ephemeral && Self.declarativeNetRequestPermissions.contains($0))
        }
        let skippedDNR = ephemeral && permissions.contains { Self.declarativeNetRequestPermissions.contains($0) }

        if coversAllSites {
            lines.append(L10n.text("可读取和修改所有网站的数据"))
        } else if !hosts.isEmpty {
            lines.append(L10n.text("可访问以下网站：%@", hosts.joined(separator: L10n.text("、"))))
        }
        if !effectivePermissions.isEmpty {
            lines.append(L10n.text("请求的浏览器权限：%@", effectivePermissions.joined(separator: L10n.text("、"))))
        }
        if skippedDNR {
            lines.append(L10n.text("临时无痕环境不会授予网络过滤规则权限（declarativeNetRequest）"))
        }
        if lines.isEmpty {
            lines.append(L10n.text("此扩展未请求额外站点或浏览器权限"))
        }
        return lines
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

/// 扩展权限确认的评估作用域。
public enum ExtensionConsentScope: Equatable, Sendable {
    /// 全局启用作用域（对应 `globalConsentFingerprint`）。
    case global
    /// 单环境作用域（继承全局确认或本环境独立确认）。
    case profile(UUID, ignoreGlobal: Bool = false)
}

/// 需要向用户展示权限清单并确认的原因。
public enum ExtensionConsentReason: String, Equatable, Sendable {
    /// 首次启用（或停用后重新启用）扩展。
    case initialEnable
    /// 扩展升级后申请了新的未授权 API 或站点权限。
    case permissionsExpanded
}

/// 扩展权限确认评估状态。
public enum ExtensionConsentStatus: Equatable, Sendable {
    /// 已确认且当前权限不变或缩减，无需再次确认。
    case consented
    /// 存量已启用扩展（尚无历史 consent 记录），平稳继承放行。
    case legacyInherited
    /// 需要用户确认权限后方可启用或继续生效。
    case needsConfirmation(reason: ExtensionConsentReason)
}

/// 扩展权限确认完整评估结果（供 GUI / Browser / CLI 统一消费）。
public struct ExtensionConsentEvaluation: Equatable, Sendable {
    public let recordID: UUID
    public let scope: ExtensionConsentScope
    public let status: ExtensionConsentStatus
    /// 当前 manifest 申请的全部必需权限摘要。
    public let currentSummary: ExtensionPermissionSummary
    /// 新增未授权权限摘要（`initialEnable` 时为全部当前权限；`permissionsExpanded` 时仅含扩张部分；放行时为空）。
    public let addedSummary: ExtensionPermissionSummary
    /// 命中的既有确认指纹（若有）。
    public let matchedConsentFingerprint: String?

    public var requiresConfirmation: Bool {
        if case .needsConfirmation = status { return true }
        return false
    }

    public var isAllowedWithoutPrompt: Bool {
        !requiresConfirmation
    }

    public init(
        recordID: UUID,
        scope: ExtensionConsentScope,
        status: ExtensionConsentStatus,
        currentSummary: ExtensionPermissionSummary,
        addedSummary: ExtensionPermissionSummary = ExtensionPermissionSummary(),
        matchedConsentFingerprint: String? = nil
    ) {
        self.recordID = recordID
        self.scope = scope
        self.status = status
        self.currentSummary = currentSummary
        self.addedSummary = addedSummary
        self.matchedConsentFingerprint = matchedConsentFingerprint
    }
}

/// 已安装 WebExtension 的持久化元数据记录。
public struct SafarierExtensionRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var version: String
    public var manifestVersion: Double
    public var enabledProfileIDs: Set<UUID>
    public var isEnabledGlobally: Bool
    public var disabledProfileIDs: Set<UUID>
    /// 全局启用时用户最近确认过的权限指纹（覆盖所有继承全局启用的环境）。
    public var globalConsentFingerprint: String?
    /// 单环境确认记录（环境 UUID 字符串 → `ExtensionPermissionSummary.fingerprint`）。
    public var profileConsents: [String: String]
    public var logicalID: String?
    public var revision: String?
    public var descriptionText: String?
    public var requiresNativeHost: Bool?
    public var compatibility: WebExtensionCompatibilityReport?
    public var sourceKind: String?
    public var installedAt: Date?
    public var updatedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case version
        case manifestVersion
        case enabledProfileIDs
        case isEnabledGlobally
        case disabledProfileIDs
        case globalConsentFingerprint
        case profileConsents
        case logicalID
        case revision
        case descriptionText
        case requiresNativeHost
        case compatibility
        case sourceKind
        case installedAt
        case updatedAt
    }

    public init(
        id: UUID = UUID(),
        name: String,
        version: String,
        manifestVersion: Double,
        enabledProfileIDs: Set<UUID> = [],
        isEnabledGlobally: Bool = false,
        disabledProfileIDs: Set<UUID> = [],
        globalConsentFingerprint: String? = nil,
        profileConsents: [String: String] = [:],
        logicalID: String? = nil,
        revision: String? = nil,
        descriptionText: String? = nil,
        requiresNativeHost: Bool? = nil,
        compatibility: WebExtensionCompatibilityReport? = nil,
        sourceKind: String? = nil,
        installedAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
        self.enabledProfileIDs = enabledProfileIDs
        self.isEnabledGlobally = isEnabledGlobally
        self.disabledProfileIDs = disabledProfileIDs
        self.globalConsentFingerprint = globalConsentFingerprint
        self.profileConsents = profileConsents
        self.logicalID = logicalID
        self.revision = revision
        self.descriptionText = descriptionText
        self.requiresNativeHost = requiresNativeHost
        self.compatibility = compatibility
        self.sourceKind = sourceKind
        self.installedAt = installedAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        version = try container.decode(String.self, forKey: .version)
        manifestVersion = try container.decode(Double.self, forKey: .manifestVersion)
        enabledProfileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .enabledProfileIDs) ?? []
        isEnabledGlobally = try container.decodeIfPresent(Bool.self, forKey: .isEnabledGlobally) ?? false
        disabledProfileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .disabledProfileIDs) ?? []
        globalConsentFingerprint = try container.decodeIfPresent(String.self, forKey: .globalConsentFingerprint)
        profileConsents = try container.decodeIfPresent([String: String].self, forKey: .profileConsents) ?? [:]
        logicalID = try container.decodeIfPresent(String.self, forKey: .logicalID)
        revision = try container.decodeIfPresent(String.self, forKey: .revision)
        descriptionText = try container.decodeIfPresent(String.self, forKey: .descriptionText)
        requiresNativeHost = try container.decodeIfPresent(Bool.self, forKey: .requiresNativeHost)
        compatibility = try container.decodeIfPresent(WebExtensionCompatibilityReport.self, forKey: .compatibility)
        sourceKind = try container.decodeIfPresent(String.self, forKey: .sourceKind)
        installedAt = try container.decodeIfPresent(Date.self, forKey: .installedAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    /// 将 Manifest 版本号格式化为紧凑数字文本（如 `3.0` → `"3"`、`2.5` → `"2.5"`）。
    public static func formatManifestVersion(_ version: Double) -> String {
        guard version.isFinite else { return String(version) }
        return version.rounded(.towardZero) == version ? String(Int(version)) : String(version)
    }

    /// 紧凑的 Manifest 版本标签（如 `"MV3"`、`"MV2"`），供 GUI 与 CLI 统一展示。
    public var manifestVersionLabel: String {
        "MV\(Self.formatManifestVersion(manifestVersion))"
    }

    /// 判断该扩展在指定环境下是否实际生效。
    /// 当环境开启 `ignoreGlobal` 时，全局启用的扩展一律不继承加载，仅非全局且单独为本环境启用的扩展生效。
    public func isEnabled(for profileID: UUID, ignoreGlobal: Bool = false) -> Bool {
        if isEnabledGlobally {
            return ignoreGlobal ? false : !disabledProfileIDs.contains(profileID)
        }
        return enabledProfileIDs.contains(profileID)
    }

    /// 返回该扩展在指定环境下的详细作用域状态。
    public func scopeState(for profileID: UUID, ignoreGlobal: Bool = false) -> ExtensionProfileScopeState {
        if isEnabledGlobally {
            if ignoreGlobal || disabledProfileIDs.contains(profileID) {
                return .globalDisabledForProfile
            }
            return .globalInherited
        }
        return enabledProfileIDs.contains(profileID) ? .profileEnabled : .disabled
    }
}

// MARK: - SafarierWorkspace 扩展库管理

public extension SafarierWorkspace {
    /// 导入的 WebExtension 资源目录，独立于单个环境元数据之外，便于同一扩展按环境按需启用。
    var extensionsDirectory: URL { root.appendingPathComponent("extensions", isDirectory: true) }
    var extensionsStoreURL: URL { root.appendingPathComponent("extensions.json") }
    /// 工作区级扩展上下文身份注册表路径，用于区分新建持久环境（SHA256 派生）与存量老持久环境（沿用 `record.id`）。
    var extensionIdentityStoreURL: URL { root.appendingPathComponent("extension-identities.json") }
    /// 扩展库跨进程互斥锁文件，保护 `extensions.json`、`extension-identities.json` 与 `extensions/` 目录的一致性。
    var extensionsLockURL: URL { root.appendingPathComponent("extensions.lock") }

    /// 返回指定扩展 ID 对应的根容器目录路径（`extensions/<UUID>/`）。
    func extensionResourceURL(for id: UUID) -> URL {
        extensionsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// 解析指定扩展记录对应的版本化资源目录：
    /// 1. 若 `record.revision` 非空且为合法单层目录名，优先精确命中 `extensions/<UUID>/<revision>/`（存在 `manifest.json` 时直接返回；若不存在而顶层存在旧版 `manifest.json` 则回退顶层）；
    /// 2. 若旧记录无 `revision`：顶层存在 `manifest.json` 时返回 `extensions/<UUID>/`，否则安全兜底扫描 `rev-*` 子目录取最高修订版（并校验符号链接不逃逸容器根目录）。
    func extensionResourceDirectory(for record: SafarierExtensionRecord) -> URL {
        let fm = FileManager.default
        let baseDir = extensionResourceURL(for: record.id)
        let baseManifestPath = baseDir.appendingPathComponent("manifest.json").path

        if let rawRevision = record.revision?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRevision.isEmpty,
           rawRevision != ".",
           rawRevision != "..",
           !rawRevision.contains("/"),
           !rawRevision.contains("\\"),
           !rawRevision.contains("\0") {
            let explicitDir = baseDir.appendingPathComponent(rawRevision, isDirectory: true)
            if fm.fileExists(atPath: explicitDir.appendingPathComponent("manifest.json").path) {
                return explicitDir
            }
            if fm.fileExists(atPath: baseManifestPath) {
                return baseDir
            }
            return explicitDir
        }

        if fm.fileExists(atPath: baseManifestPath) {
            return baseDir
        }

        if let fallbackRevisionDir = Self.highestValidRevisionDirectory(in: baseDir, fileManager: fm) {
            return fallbackRevisionDir
        }
        return baseDir
    }

    func extensionRecords() throws -> [SafarierExtensionRecord] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: extensionsStoreURL.path) || fm.fileExists(atPath: extensionsLockURL.path) else {
            return []
        }
        return try withExtensionsLock(exclusive: false, createIfMissing: false) {
            try extensionsDocumentStore().load()
        }
    }

    /// 本机 App 里的这个 Safari 扩展是否已经安装过（同名同版本，和安装时的查重规则一致）。
    func isInstalled(_ item: InstalledSafariExtension, among records: [SafarierExtensionRecord]) -> Bool {
        records.contains { isSameExtension($0, as: item.name, rawName: item.rawName, version: item.version) }
    }

    /// 早期版本把 `__MSG_x__` 原样记成名称：遇到这样的记录，按它副本里的 manifest 解析出名称再比，
    /// 避免把同一个扩展再装一份。
    private func isSameExtension(_ record: SafarierExtensionRecord, as name: String, rawName: String, version: String) -> Bool {
        guard record.version == version else { return false }
        if record.name == name { return true }
        guard rawName != name, record.name == rawName else { return false }
        let copy = extensionResourceDirectory(for: record)
        return (try? ExtensionManifestInfo(resourceRoot: copy).name) == name
    }

    /// 按「精确 UUID → 精确名 → 大小写不敏感名」查找扩展记录，区分精确命中、多条重名歧义与未找到。
    func lookupExtension(matching query: String) throws -> ExtensionLookupResult {
        Self.lookupExtension(matching: query, in: try extensionRecords())
    }

    /// 在已有记录集合上按「精确 UUID → 精确名 → 大小写不敏感名」查找扩展记录。
    static func lookupExtension(
        matching query: String,
        in records: [SafarierExtensionRecord]
    ) -> ExtensionLookupResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notFound }

        if let id = UUID(uuidString: trimmed),
           let matchedByID = records.first(where: { $0.id == id }) {
            return .exact(matchedByID)
        }

        let exactNameMatches = records.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
        if exactNameMatches.count == 1 {
            return .exact(exactNameMatches[0])
        }
        if exactNameMatches.count > 1 {
            return .ambiguous(exactNameMatches)
        }

        let caseInsensitiveMatches = records.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmed) == .orderedSame
        }
        if caseInsensitiveMatches.count == 1 {
            return .exact(caseInsensitiveMatches[0])
        }
        if caseInsensitiveMatches.count > 1 {
            return .ambiguous(caseInsensitiveMatches)
        }

        return .notFound
    }

    /// 按「规范化 `logicalID` 精确优先 → 至少一方缺少 `logicalID` 时回退大小写不敏感名称」匹配已安装扩展；
    /// 互异非空 `logicalID` 的两款同名扩展绝不互相匹配。供 GUI / CLI / 升级逻辑统一复用。
    static func matchingInstalledExtension(
        forLogicalID logicalID: String?,
        name: String,
        in records: [SafarierExtensionRecord]
    ) -> SafarierExtensionRecord? {
        let candidateID = normalizedLogicalID(logicalID)
        if let candidateID,
           let matchedByID = records.first(where: { normalizedLogicalID($0.logicalID) == candidateID }) {
            return matchedByID
        }
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { return nil }
        return records.first { record in
            let existingID = Self.normalizedLogicalID(record.logicalID)
            if candidateID != nil && existingID != nil {
                return false
            }
            return record.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(normalizedName) == .orderedSame
        }
    }

    /// 按 UUID 字符串精确匹配，或按名称匹配已安装的扩展记录（向后兼容接口）。
    func extensionRecord(matching query: String) throws -> SafarierExtensionRecord? {
        switch try lookupExtension(matching: query) {
        case .exact(let record):
            return record
        case .ambiguous(let matches):
            return matches.first
        case .notFound:
            return nil
        }
    }

    /// 在不写入工作区的前提下安全解包并读取扩展 manifest（供重装前身份核验等只读场景使用）。
    static func inspectExtensionManifest(at sourceURL: URL) throws -> WebExtensionManifest {
        let prepared = try ExtensionArchiveExtractor.prepareResource(from: sourceURL)
        defer {
            if let cleanupDirectory = prepared.cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
        }
        return try WebExtensionManifest.load(from: prepared.resourceRoot)
    }

    /// 导入新扩展或按逻辑 ID / 名称原地升级已有 Safari 扩展（支持解包目录、`.app`、`.appex`、`.zip`）。
    /// - 安装与升级均写入独立的版本化子目录 `extensions/<UUID>/<revision>/`，原地升级安全保留上一版资源，避免覆写运行中 Runner 正在读取的文件；
    /// - 保留既有 `id`、`enabledProfileIDs`、`isEnabledGlobally`、`disabledProfileIDs`；
    /// - 版本相同且 `allowSameVersionReinstall == false` 时抛 `.extensionAlreadyInstalled`；显式传 `true` 时允许同版本重装修复；
    /// - 版本更低抛 `.extensionDowngradeNotAllowed`。
    @discardableResult
    func importOrUpgradeExtension(
        from sourceURL: URL,
        logicalID: String? = nil,
        allowSameVersionReinstall: Bool = false
    ) throws -> ExtensionImportResult {
        // 先在锁外完成归档解压、安全校验与 manifest 解析，避免非法来源污染工作区目录。
        let prepared = try ExtensionArchiveExtractor.prepareResource(from: sourceURL)
        defer {
            if let cleanupDirectory = prepared.cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
        }

        let manifest = try WebExtensionManifest.load(from: prepared.resourceRoot)
        let candidateLogicalID = Self.normalizedLogicalID(logicalID)
        let detectedSourceKind = Self.inferSourceKind(from: sourceURL)
        let now = Date()

        let result: ExtensionImportResult = try withExtensionsLock(exclusive: true) {
            let store = extensionsDocumentStore()
            var records = try store.load()
            let fm = FileManager.default

            if let existingIndex = try findMatchingRecordIndex(
                in: records,
                logicalID: candidateLogicalID,
                name: manifest.name,
                rawName: manifest.rawName
            ) {
                let existing = records[existingIndex]
                let versionOrder = ExtensionVersion.compare(manifest.version, existing.version)
                switch versionOrder {
                case .orderedSame where !allowSameVersionReinstall:
                    throw WorkspaceError.extensionAlreadyInstalled(existing.name)
                case .orderedAscending:
                    throw WorkspaceError.extensionDowngradeNotAllowed(
                        name: existing.name,
                        installedVersion: existing.version,
                        candidateVersion: manifest.version
                    )
                case .orderedDescending, .orderedSame:
                    // 2A 存量兼容防逃逸：在写入新 revision 前先读取旧 revision 权限基线，
                    // 对已全局启用或已单环境启用但尚无确认指纹的记录补记旧基线指纹，
                    // 确保升级后若扩张权限必然触发 `.permissionsExpanded`，绝不永久逃逸为 `.legacyInherited`。
                    let oldSummary = try? extensionPermissions(for: existing)
                    var resolvedGlobalConsentFingerprint = existing.globalConsentFingerprint
                    var resolvedProfileConsents = existing.profileConsents
                    if let oldSummary {
                        let oldFingerprint = oldSummary.fingerprint
                        if existing.isEnabledGlobally, resolvedGlobalConsentFingerprint == nil {
                            resolvedGlobalConsentFingerprint = oldFingerprint
                        }
                        for profileID in existing.enabledProfileIDs {
                            let key = profileID.uuidString
                            if resolvedProfileConsents[key] == nil {
                                resolvedProfileConsents[key] = oldFingerprint
                            }
                        }
                    }

                    try FileSystemSecurity.ensurePrivateDirectory(extensionsDirectory, fileManager: fm)
                    cleanupResidualUpgradeDirectoriesUnlocked()

                    let containerDir = extensionResourceURL(for: existing.id)
                    try FileSystemSecurity.ensurePrivateDirectory(containerDir, fileManager: fm)

                    let newRevision = Self.makeRevisionIdentifier()
                    let newDestination = containerDir.appendingPathComponent(newRevision, isDirectory: true)
                    try fm.copyItem(at: prepared.resourceRoot, to: newDestination)
                    do {
                        try sanitizeManifest(in: newDestination)
                    } catch {
                        try? fm.removeItem(at: newDestination)
                        throw error
                    }

                    let updated = SafarierExtensionRecord(
                        id: existing.id,
                        name: manifest.name,
                        version: manifest.version,
                        manifestVersion: manifest.manifestVersion,
                        enabledProfileIDs: existing.enabledProfileIDs,
                        isEnabledGlobally: existing.isEnabledGlobally,
                        disabledProfileIDs: existing.disabledProfileIDs,
                        globalConsentFingerprint: resolvedGlobalConsentFingerprint,
                        profileConsents: resolvedProfileConsents,
                        logicalID: candidateLogicalID ?? existing.logicalID,
                        revision: newRevision,
                        descriptionText: manifest.description.isEmpty ? nil : manifest.description,
                        requiresNativeHost: manifest.requiresNativeHost,
                        compatibility: manifest.compatibility,
                        sourceKind: detectedSourceKind ?? existing.sourceKind,
                        installedAt: existing.installedAt ?? now,
                        updatedAt: now
                    )
                    records[existingIndex] = updated
                    do {
                        try store.save(records)
                    } catch {
                        // 保存失败时移除新写入的 revision 目录，旧版本目录与记录保持完全完好。
                        try? fm.removeItem(at: newDestination)
                        throw error
                    }
                    // 仅保留当前最新版与紧邻上一版 revision，安全清理更早的陈旧版本目录。
                    pruneStaleRevisionsUnlocked(in: containerDir, preserving: [newRevision, existing.revision].compactMap { $0 })
                    return ExtensionImportResult(
                        record: updated,
                        action: .upgraded(previousVersion: existing.version)
                    )
                }
            }

            let id = UUID()
            try FileSystemSecurity.ensurePrivateDirectory(extensionsDirectory, fileManager: fm)
            cleanupResidualUpgradeDirectoriesUnlocked()

            let containerDir = extensionResourceURL(for: id)
            try FileSystemSecurity.ensurePrivateDirectory(containerDir, fileManager: fm)
            let revision = Self.makeRevisionIdentifier()
            let destination = containerDir.appendingPathComponent(revision, isDirectory: true)
            try fm.copyItem(at: prepared.resourceRoot, to: destination)
            do {
                try sanitizeManifest(in: destination)
            } catch {
                try? fm.removeItem(at: containerDir)
                throw error
            }

            let record = SafarierExtensionRecord(
                id: id,
                name: manifest.name,
                version: manifest.version,
                manifestVersion: manifest.manifestVersion,
                logicalID: candidateLogicalID,
                revision: revision,
                descriptionText: manifest.description.isEmpty ? nil : manifest.description,
                requiresNativeHost: manifest.requiresNativeHost,
                compatibility: manifest.compatibility,
                sourceKind: detectedSourceKind,
                installedAt: now,
                updatedAt: now
            )
            records.append(record)
            do {
                try store.save(records)
            } catch {
                try? fm.removeItem(at: containerDir)
                throw error
            }
            return ExtensionImportResult(record: record, action: .installed)
        }

        ExtensionsSyncNotification.post(for: root)
        return result
    }

    /// 导入扩展包（向后兼容接口，内部委托给 `importOrUpgradeExtension(from:logicalID:)`）。
    @discardableResult
    func importExtension(from source: URL) throws -> SafarierExtensionRecord {
        try importOrUpgradeExtension(from: source).record
    }

    /// 切换指定扩展的全局默认启用状态；关闭全局启用时强制清空所有单环境禁用覆盖记录与全局权限确认指纹。
    func setGlobalExtension(_ id: UUID, enabled: Bool) throws {
        try setGlobalExtension(id, enabled: enabled, consentedTo: nil)
    }

    /// 切换指定扩展的全局默认启用状态，并可选同步记录本次用户确认过的权限指纹（覆盖所有继承全局启用的环境）。
    func setGlobalExtension(
        _ id: UUID,
        enabled: Bool,
        consentedTo summary: ExtensionPermissionSummary?
    ) throws {
        try mutateExtensions { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            records[index].isEnabledGlobally = enabled
            if enabled {
                if let summary {
                    records[index].globalConsentFingerprint = summary.fingerprint
                }
            } else {
                records[index].disabledProfileIDs.removeAll()
                records[index].globalConsentFingerprint = nil
            }
        }
    }

    /// 原子批量为多个环境启用或停用指定扩展：单次加锁、单次写盘、单次发 `ExtensionsSyncNotification`。
    func setExtension(
        _ id: UUID,
        enabled: Bool,
        for profileIDs: some Sequence<UUID>
    ) throws {
        try setExtension(id, enabled: enabled, for: profileIDs, consentedTo: nil)
    }

    /// 原子批量为多个环境启用或停用指定扩展，并可选同步写入各环境的已确认权限指纹。
    func setExtension(
        _ id: UUID,
        enabled: Bool,
        for profileIDs: some Sequence<UUID>,
        consentedTo summary: ExtensionPermissionSummary?
    ) throws {
        let targets = Set(profileIDs)
        guard !targets.isEmpty else { return }

        let didModify = try mutateExtensionsIfChanged { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            let before = records[index]
            if records[index].isEnabledGlobally {
                if enabled {
                    records[index].disabledProfileIDs.subtract(targets)
                    if let summary {
                        let fp = summary.fingerprint
                        for profileID in targets {
                            records[index].profileConsents[profileID.uuidString] = fp
                        }
                    }
                } else {
                    records[index].disabledProfileIDs.formUnion(targets)
                    for profileID in targets {
                        records[index].profileConsents.removeValue(forKey: profileID.uuidString)
                    }
                }
            } else {
                if enabled {
                    records[index].enabledProfileIDs.formUnion(targets)
                    if let summary {
                        let fp = summary.fingerprint
                        for profileID in targets {
                            records[index].profileConsents[profileID.uuidString] = fp
                        }
                    }
                } else {
                    records[index].enabledProfileIDs.subtract(targets)
                    for profileID in targets {
                        records[index].profileConsents.removeValue(forKey: profileID.uuidString)
                    }
                }
            }
            return records[index] != before
        }
        if didModify {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 原子清空指定扩展的全部单环境禁用覆盖记录（恢复全部环境继承全局启用）：单次加锁、单次写盘、单次发通知。
    func clearDisabledProfileOverrides(for id: UUID) throws {
        let didModify = try mutateExtensionsIfChanged { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            guard !records[index].disabledProfileIDs.isEmpty else {
                return false
            }
            records[index].disabledProfileIDs.removeAll()
            return true
        }
        if didModify {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 在指定环境下启用扩展：若为全局扩展则移出禁用覆盖集（恢复继承全局），否则加入该环境的单独启用集。
    func enableExtension(_ id: UUID, for profileID: UUID) throws {
        try setExtension(id, enabled: true, for: CollectionOfOne(profileID), consentedTo: nil)
    }

    /// 在指定环境下启用扩展并记录用户已确认的权限摘要指纹（2A 确认路径）。
    func enableExtension(
        _ id: UUID,
        for profileID: UUID,
        consentedTo summary: ExtensionPermissionSummary
    ) throws {
        try setExtension(id, enabled: true, for: CollectionOfOne(profileID), consentedTo: summary)
    }

    /// 在指定环境下停用扩展：若为全局扩展则加入禁用覆盖集（本环境单独禁用全局），否则从该环境的单独启用集移除，并同步清理本环境确认记录。
    func disableExtension(_ id: UUID, for profileID: UUID) throws {
        try setExtension(id, enabled: false, for: CollectionOfOne(profileID), consentedTo: nil)
    }

    // MARK: - 受管扩展清洗、权限摘要与 2A 权限确认 Core API

    /// 从受管扩展副本中剥离会绕过环境隔离的 `devtools_page`（幂等，只改 Safarier 自己的受管副本，绝不跟随符号链接修改用户源文件）。
    func sanitizeExtensionManifest(for record: SafarierExtensionRecord) throws {
        try sanitizeManifest(in: extensionResourceDirectory(for: record))
    }

    /// 解析指定已安装扩展当前版本 `manifest.json` 申请的权限摘要。
    func extensionPermissions(for record: SafarierExtensionRecord) throws -> ExtensionPermissionSummary {
        let folder = extensionResourceDirectory(for: record)
        let manifestURL = folder.appendingPathComponent("manifest.json")
        guard FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: extensionsDirectory) else {
            throw WorkspaceError.extensionSourceNotFound(manifestURL.path)
        }
        let manifest = try Self.loadRawManifestDictionary(at: manifestURL)
        return ExtensionPermissionSummary(manifest: manifest)
    }

    /// 评估指定扩展在目标作用域下是否需要向用户弹出权限确认（2A 存量兼容 + 权限扩张检测）。
    /// - 存量已启用但无 consent 记录的扩展返回 `.legacyInherited`（平稳放行，不打断 Userscripts）；
    /// - 全局确认 `globalConsentFingerprint` 覆盖所有继承全局启用的环境；
    /// - 权限不变或缩减免重复确认；仅新启用或升级后新增未授权权限时返回 `.needsConfirmation`。
    func evaluateExtensionConsent(
        for record: SafarierExtensionRecord,
        scope: ExtensionConsentScope
    ) throws -> ExtensionConsentEvaluation {
        let currentSummary = try extensionPermissions(for: record)
        return Self.evaluateExtensionConsent(for: record, currentSummary: currentSummary, scope: scope)
    }

    /// 评估指定扩展在目标 `Profile` 下是否需要权限确认。
    func evaluateExtensionConsent(
        for record: SafarierExtensionRecord,
        profile: Profile
    ) throws -> ExtensionConsentEvaluation {
        try evaluateExtensionConsent(
            for: record,
            scope: .profile(profile.id, ignoreGlobal: profile.ignoreGlobalExtensions)
        )
    }

    /// 纯内存评估逻辑，便于单元测试与无重复读盘场景直接复用。
    static func evaluateExtensionConsent(
        for record: SafarierExtensionRecord,
        currentSummary: ExtensionPermissionSummary,
        scope: ExtensionConsentScope
    ) -> ExtensionConsentEvaluation {
        switch scope {
        case .global:
            if let globalFP = record.globalConsentFingerprint {
                let added = currentSummary.expansion(relativeTo: globalFP)
                if added.isEmpty {
                    return ExtensionConsentEvaluation(
                        recordID: record.id,
                        scope: scope,
                        status: .consented,
                        currentSummary: currentSummary,
                        matchedConsentFingerprint: globalFP
                    )
                }
                return ExtensionConsentEvaluation(
                    recordID: record.id,
                    scope: scope,
                    status: .needsConfirmation(reason: .permissionsExpanded),
                    currentSummary: currentSummary,
                    addedSummary: added,
                    matchedConsentFingerprint: globalFP
                )
            }
            if record.isEnabledGlobally {
                return ExtensionConsentEvaluation(
                    recordID: record.id,
                    scope: scope,
                    status: .legacyInherited,
                    currentSummary: currentSummary
                )
            }
            return ExtensionConsentEvaluation(
                recordID: record.id,
                scope: scope,
                status: .needsConfirmation(reason: .initialEnable),
                currentSummary: currentSummary,
                addedSummary: currentSummary
            )

        case .profile(let profileID, let ignoreGlobal):
            let scopeState = record.scopeState(for: profileID, ignoreGlobal: ignoreGlobal)
            let profileFP = record.profileConsents[profileID.uuidString]
            let globalFP = record.globalConsentFingerprint

            switch scopeState {
            case .globalInherited:
                let fingerprints = [globalFP, profileFP].compactMap { $0 }
                guard !fingerprints.isEmpty else {
                    return ExtensionConsentEvaluation(
                        recordID: record.id,
                        scope: scope,
                        status: .legacyInherited,
                        currentSummary: currentSummary
                    )
                }
                let matchedFP: String?
                if let globalFP, currentSummary.expansion(relativeTo: globalFP).isEmpty {
                    matchedFP = globalFP
                } else if let profileFP, currentSummary.expansion(relativeTo: profileFP).isEmpty {
                    matchedFP = profileFP
                } else {
                    matchedFP = profileFP ?? globalFP
                }
                let added = currentSummary.expansion(relativeToUnionOf: fingerprints)
                if added.isEmpty {
                    return ExtensionConsentEvaluation(
                        recordID: record.id,
                        scope: scope,
                        status: .consented,
                        currentSummary: currentSummary,
                        matchedConsentFingerprint: matchedFP
                    )
                }
                return ExtensionConsentEvaluation(
                    recordID: record.id,
                    scope: scope,
                    status: .needsConfirmation(reason: .permissionsExpanded),
                    currentSummary: currentSummary,
                    addedSummary: added,
                    matchedConsentFingerprint: matchedFP
                )

            case .profileEnabled:
                guard let profileFP else {
                    return ExtensionConsentEvaluation(
                        recordID: record.id,
                        scope: scope,
                        status: .legacyInherited,
                        currentSummary: currentSummary
                    )
                }
                let added = currentSummary.expansion(relativeTo: profileFP)
                if added.isEmpty {
                    return ExtensionConsentEvaluation(
                        recordID: record.id,
                        scope: scope,
                        status: .consented,
                        currentSummary: currentSummary,
                        matchedConsentFingerprint: profileFP
                    )
                }
                return ExtensionConsentEvaluation(
                    recordID: record.id,
                    scope: scope,
                    status: .needsConfirmation(reason: .permissionsExpanded),
                    currentSummary: currentSummary,
                    addedSummary: added,
                    matchedConsentFingerprint: profileFP
                )

            case .globalDisabledForProfile:
                let fingerprints = ignoreGlobal
                    ? [profileFP].compactMap { $0 }
                    : [globalFP, profileFP].compactMap { $0 }
                guard !fingerprints.isEmpty else {
                    return ExtensionConsentEvaluation(
                        recordID: record.id,
                        scope: scope,
                        status: .needsConfirmation(reason: .initialEnable),
                        currentSummary: currentSummary,
                        addedSummary: currentSummary
                    )
                }
                let matchedFP: String?
                if !ignoreGlobal, let globalFP, currentSummary.expansion(relativeTo: globalFP).isEmpty {
                    matchedFP = globalFP
                } else if let profileFP, currentSummary.expansion(relativeTo: profileFP).isEmpty {
                    matchedFP = profileFP
                } else {
                    matchedFP = profileFP ?? (ignoreGlobal ? nil : globalFP)
                }
                let added = currentSummary.expansion(relativeToUnionOf: fingerprints)
                if added.isEmpty {
                    return ExtensionConsentEvaluation(
                        recordID: record.id,
                        scope: scope,
                        status: .consented,
                        currentSummary: currentSummary,
                        matchedConsentFingerprint: matchedFP
                    )
                }
                return ExtensionConsentEvaluation(
                    recordID: record.id,
                    scope: scope,
                    status: .needsConfirmation(reason: .permissionsExpanded),
                    currentSummary: currentSummary,
                    addedSummary: added,
                    matchedConsentFingerprint: matchedFP
                )

            case .disabled:
                if let profileFP {
                    let added = currentSummary.expansion(relativeTo: profileFP)
                    if added.isEmpty {
                        return ExtensionConsentEvaluation(
                            recordID: record.id,
                            scope: scope,
                            status: .consented,
                            currentSummary: currentSummary,
                            matchedConsentFingerprint: profileFP
                        )
                    }
                    return ExtensionConsentEvaluation(
                        recordID: record.id,
                        scope: scope,
                        status: .needsConfirmation(reason: .permissionsExpanded),
                        currentSummary: currentSummary,
                        addedSummary: added,
                        matchedConsentFingerprint: profileFP
                    )
                }
                return ExtensionConsentEvaluation(
                    recordID: record.id,
                    scope: scope,
                    status: .needsConfirmation(reason: .initialEnable),
                    currentSummary: currentSummary,
                    addedSummary: currentSummary
                )
            }
        }
    }

    /// 为指定扩展写入全局权限确认指纹（不改变其启用状态）。
    func recordGlobalExtensionConsent(_ id: UUID, summary: ExtensionPermissionSummary) throws {
        let fp = summary.fingerprint
        let didModify = try mutateExtensionsIfChanged { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            guard records[index].globalConsentFingerprint != fp else { return false }
            records[index].globalConsentFingerprint = fp
            return true
        }
        if didModify {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 为指定扩展在单个环境下写入权限确认指纹（不改变其启用状态）。
    func recordProfileExtensionConsent(
        _ id: UUID,
        for profileID: UUID,
        summary: ExtensionPermissionSummary
    ) throws {
        let fp = summary.fingerprint
        let key = profileID.uuidString
        let didModify = try mutateExtensionsIfChanged { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            guard records[index].profileConsents[key] != fp else { return false }
            records[index].profileConsents[key] = fp
            return true
        }
        if didModify {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 对存量已启用但尚无 consent 记录的扩展平稳补记当前 manifest 的基线指纹（不弹窗阻断、不关闭扩展）。
    /// 返回是否实际写入了新的基线指纹。
    @discardableResult
    func recordLegacyBaselineConsentIfNeeded(
        for id: UUID,
        scope: ExtensionConsentScope
    ) throws -> Bool {
        let records = try extensionRecords()
        guard let target = records.first(where: { $0.id == id }) else {
            throw WorkspaceError.extensionNotFound(id)
        }
        let evaluation = try evaluateExtensionConsent(for: target, scope: scope)
        guard evaluation.status == .legacyInherited else {
            return false
        }
        let fp = evaluation.currentSummary.fingerprint
        let didModify = try mutateExtensionsIfChanged { mutableRecords in
            guard let index = mutableRecords.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            switch scope {
            case .global:
                guard mutableRecords[index].isEnabledGlobally,
                      mutableRecords[index].globalConsentFingerprint == nil else {
                    return false
                }
                mutableRecords[index].globalConsentFingerprint = fp
                return true
            case .profile(let profileID, let ignoreGlobal):
                let state = mutableRecords[index].scopeState(for: profileID, ignoreGlobal: ignoreGlobal)
                switch state {
                case .globalInherited:
                    guard mutableRecords[index].globalConsentFingerprint == nil else { return false }
                    mutableRecords[index].globalConsentFingerprint = fp
                    return true
                case .profileEnabled:
                    let key = profileID.uuidString
                    guard mutableRecords[index].profileConsents[key] == nil else { return false }
                    mutableRecords[index].profileConsents[key] = fp
                    return true
                case .globalDisabledForProfile, .disabled:
                    return false
                }
            }
        }
        if didModify {
            ExtensionsSyncNotification.post(for: root)
        }
        return didModify
    }

    /// 返回指定环境下所有已启用但因升级后权限扩张而待重新确认的扩展评估清单（供 GUI / Browser / CLI 提示用户）。
    func pendingConsentEvaluations(for profile: Profile) throws -> [ExtensionConsentEvaluation] {
        let enabled = try enabledExtensions(for: profile)
        var pending: [ExtensionConsentEvaluation] = []
        for record in enabled {
            if let evaluation = try? evaluateExtensionConsent(for: record, profile: profile),
               evaluation.requiresConfirmation {
                pending.append(evaluation)
            }
        }
        return pending
    }

    // MARK: - 3A 持久环境扩展上下文身份策略（新旧环境渐进迁移）

    /// 读取工作区级扩展上下文身份注册表；文件缺失时返回空注册表（所有未登记持久环境视为存量老环境）。
    func extensionIdentityRegistry() throws -> ExtensionIdentityRegistry {
        let fm = FileManager.default
        guard fm.fileExists(atPath: extensionIdentityStoreURL.path) else {
            return ExtensionIdentityRegistry()
        }
        return try withExtensionsLock(exclusive: false, createIfMissing: false) {
            try loadExtensionIdentityRegistryUnlocked()
        }
    }

    /// 查询指定 `Profile` 应采用的扩展上下文 `uniqueIdentifier` 策略：
    /// - 临时无痕环境固定返回 `.ephemeralRandom`；
    /// - 新建且已标记的持久环境返回 `.derivedPerProfile`；
    /// - 未标记的存量老持久环境默认返回 `.legacyRecordID`，保障老用户 `storage.local` 零丢失。
    func extensionIdentityPolicy(for profile: Profile) -> ExtensionContextIdentityPolicy {
        switch profile.mode {
        case .ephemeral:
            return .ephemeralRandom
        case .persistent:
            return extensionIdentityPolicy(forPersistentProfileID: profile.id)
        }
    }

    /// 按持久环境 UUID 查询其扩展上下文身份策略（读盘失败时输出脱敏诊断日志并保守回退 `.legacyRecordID`）。
    func extensionIdentityPolicy(forPersistentProfileID profileID: UUID) -> ExtensionContextIdentityPolicy {
        do {
            let registry = try extensionIdentityRegistry()
            if registry.derivedPersistentProfileIDs.contains(profileID) {
                return .derivedPerProfile
            }
            return .legacyRecordID
        } catch {
            let nsError = error as NSError
            FileHandle.standardError.write(
                Data("[extensions] failed to read extension identity registry (\(nsError.domain):\(nsError.code)); falling back to legacyRecordID\n".utf8)
            )
            return .legacyRecordID
        }
    }

    /// 将新建持久环境标记为启用「按环境 SHA256 派生 `uniqueIdentifier`」（供新建持久环境入口调用）。
    func markPersistentProfileForDerivedExtensionIdentity(_ profileID: UUID) throws {
        try setPersistentProfileExtensionIdentityPolicy(.derivedPerProfile, for: profileID)
    }

    /// 显式设置某个持久环境的扩展上下文身份策略（`.derivedPerProfile` 或 `.legacyRecordID`）。
    func setPersistentProfileExtensionIdentityPolicy(
        _ policy: ExtensionContextIdentityPolicy,
        for profileID: UUID
    ) throws {
        guard policy != .ephemeralRandom else { return }
        try withExtensionsLock(exclusive: true) {
            var registry = try loadExtensionIdentityRegistryUnlocked()
            let before = registry
            switch policy {
            case .derivedPerProfile:
                registry.derivedPersistentProfileIDs.insert(profileID)
                registry.legacyPersistentProfileIDs.remove(profileID)
            case .legacyRecordID:
                registry.derivedPersistentProfileIDs.remove(profileID)
                registry.legacyPersistentProfileIDs.insert(profileID)
            case .ephemeralRandom:
                break
            }
            if registry != before {
                try saveExtensionIdentityRegistryUnlocked(registry)
            }
        }
    }

    /// 清除指定持久环境在身份注册表中的显式标记。
    func clearPersistentProfileExtensionIdentityPolicy(for profileID: UUID) throws {
        guard FileManager.default.fileExists(atPath: extensionIdentityStoreURL.path) else {
            return
        }
        try withExtensionsLock(exclusive: true) {
            var registry = try loadExtensionIdentityRegistryUnlocked()
            let removedDerived = registry.derivedPersistentProfileIDs.remove(profileID) != nil
            let removedLegacy = registry.legacyPersistentProfileIDs.remove(profileID) != nil
            if removedDerived || removedLegacy {
                try saveExtensionIdentityRegistryUnlocked(registry)
            }
        }
    }

    func enabledExtensions(for profileID: UUID, ignoreGlobal: Bool) throws -> [SafarierExtensionRecord] {
        try extensionRecords().filter { $0.isEnabled(for: profileID, ignoreGlobal: ignoreGlobal) }
    }

    func enabledExtensions(for profile: Profile) throws -> [SafarierExtensionRecord] {
        try enabledExtensions(for: profile.id, ignoreGlobal: profile.ignoreGlobalExtensions)
    }

    func enabledExtensions(for profileID: UUID) throws -> [SafarierExtensionRecord] {
        let ignoreGlobal = try profiles.record(id: profileID)?.ignoreGlobalExtensions ?? false
        return try enabledExtensions(for: profileID, ignoreGlobal: ignoreGlobal)
    }

    /// 克隆指定环境的扩展作用域与 Userscripts 单环境脚本配置到目标环境：
    /// 同步复制 `extensions.json` 中的 `enabledProfileIDs` / `disabledProfileIDs` 以及 `UserscriptsNativeHost` 的 `profileConfigs`；
    /// 若 Userscripts 配置克隆失败，自动回滚 `extensions.json` 改动，避免残留孤立目标环境 UUID。
    func cloneExtensionScopes(from sourceProfileID: UUID, to targetProfileID: UUID) throws {
        guard sourceProfileID != targetProfileID else { return }

        var previousTargetScopes: [UUID: (enabled: Bool, disabled: Bool, consent: String?)] = [:]
        var didModifyExtensions = false

        if FileManager.default.fileExists(atPath: extensionsStoreURL.path) {
            let sourceKey = sourceProfileID.uuidString
            let targetKey = targetProfileID.uuidString
            didModifyExtensions = try mutateExtensionsIfChanged { records in
                guard !records.isEmpty else { return false }
                var modified = false
                for index in records.indices {
                    let recordID = records[index].id
                    let sourceEnabled = records[index].enabledProfileIDs.contains(sourceProfileID)
                    let targetEnabled = records[index].enabledProfileIDs.contains(targetProfileID)
                    let sourceDisabled = records[index].disabledProfileIDs.contains(sourceProfileID)
                    let targetDisabled = records[index].disabledProfileIDs.contains(targetProfileID)
                    let sourceConsent = records[index].profileConsents[sourceKey]
                    let targetConsent = records[index].profileConsents[targetKey]

                    if sourceEnabled != targetEnabled || sourceDisabled != targetDisabled || sourceConsent != targetConsent {
                        previousTargetScopes[recordID] = (
                            enabled: targetEnabled,
                            disabled: targetDisabled,
                            consent: targetConsent
                        )
                        if sourceEnabled {
                            records[index].enabledProfileIDs.insert(targetProfileID)
                        } else {
                            records[index].enabledProfileIDs.remove(targetProfileID)
                        }
                        if sourceDisabled {
                            records[index].disabledProfileIDs.insert(targetProfileID)
                        } else {
                            records[index].disabledProfileIDs.remove(targetProfileID)
                        }
                        if let sourceConsent {
                            records[index].profileConsents[targetKey] = sourceConsent
                        } else {
                            records[index].profileConsents.removeValue(forKey: targetKey)
                        }
                        modified = true
                    }
                }
                return modified
            }
        }

        do {
            try UserscriptsNativeHost(workspaceRoot: root).cloneProfileConfig(from: sourceProfileID, to: targetProfileID)
        } catch {
            if didModifyExtensions, FileManager.default.fileExists(atPath: extensionsStoreURL.path) {
                let targetKey = targetProfileID.uuidString
                _ = try? mutateExtensionsIfChanged { records in
                    var restored = false
                    for index in records.indices {
                        guard let previous = previousTargetScopes[records[index].id] else { continue }
                        if previous.enabled {
                            if records[index].enabledProfileIDs.insert(targetProfileID).inserted { restored = true }
                        } else if records[index].enabledProfileIDs.remove(targetProfileID) != nil {
                            restored = true
                        }
                        if previous.disabled {
                            if records[index].disabledProfileIDs.insert(targetProfileID).inserted { restored = true }
                        } else if records[index].disabledProfileIDs.remove(targetProfileID) != nil {
                            restored = true
                        }
                        if records[index].profileConsents[targetKey] != previous.consent {
                            if let oldConsent = previous.consent {
                                records[index].profileConsents[targetKey] = oldConsent
                            } else {
                                records[index].profileConsents.removeValue(forKey: targetKey)
                            }
                            restored = true
                        }
                    }
                    return restored
                }
            }
            throw error
        }

        if didModifyExtensions {
            ExtensionsSyncNotification.post(for: root)
        }
    }

    /// 按扩展 UUID 卸载扩展并清理其本地资源目录。
    @discardableResult
    func removeExtension(id: UUID) throws -> SafarierExtensionRecord {
        try removeExtension { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.extensionNotFound(id)
            }
            return index
        }
    }

    /// 按扩展名称卸载扩展（复用 `lookupExtension`：精确名优先，其次大小写不敏感；命中多条时抛 `.extensionAmbiguousName` 拒绝误删）。
    @discardableResult
    func removeExtension(name: String) throws -> SafarierExtensionRecord {
        try removeExtension { records in
            switch Self.lookupExtension(matching: name, in: records) {
            case .exact(let matched):
                guard let index = records.firstIndex(where: { $0.id == matched.id }) else {
                    throw WorkspaceError.extensionNameNotFound(name)
                }
                return index
            case .ambiguous:
                throw WorkspaceError.extensionAmbiguousName(name)
            case .notFound:
                throw WorkspaceError.extensionNameNotFound(name)
            }
        }
    }
}

// MARK: - 扩展库内部锁、清理与修订目录解析

extension SafarierWorkspace {
    /// 删除环境残留产物时，清理 `extensions.json`、`extension-identities.json` 与 Userscripts 宿主配置中该环境的引用。
    func removeProfileExtensionScopes(for profileID: UUID) {
        if FileManager.default.fileExists(atPath: extensionsStoreURL.path) {
            let profileKey = profileID.uuidString
            let didModify = (try? mutateExtensionsIfChanged { records in
                guard !records.isEmpty else { return false }
                var modified = false
                for index in records.indices {
                    if records[index].enabledProfileIDs.remove(profileID) != nil {
                        modified = true
                    }
                    if records[index].disabledProfileIDs.remove(profileID) != nil {
                        modified = true
                    }
                    if records[index].profileConsents.removeValue(forKey: profileKey) != nil {
                        modified = true
                    }
                }
                return modified
            }) ?? false

            if didModify {
                ExtensionsSyncNotification.post(for: root)
            }
        }

        // 清理 3A 持久环境扩展上下文身份标记。
        try? clearPersistentProfileExtensionIdentityPolicy(for: profileID)

        // 同步清理该环境在 Userscripts 宿主配置中的独立开关记录。
        try? UserscriptsNativeHost(workspaceRoot: root).removeProfileConfig(for: profileID)
    }

    private func sanitizeManifest(in folder: URL) throws {
        let fm = FileManager.default
        let manifestURL = folder.appendingPathComponent("manifest.json")
        guard FileSystemSecurity.isWithinCanonicalRoot(folder, root: extensionsDirectory),
              FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: folder),
              let folderValues = try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]),
              folderValues.isSymbolicLink != true,
              let resourceValues = try? manifestURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
              resourceValues.isSymbolicLink != true,
              fm.fileExists(atPath: manifestURL.path) else {
            throw WorkspaceError.extensionSourceNotFound(manifestURL.path)
        }
        var manifest = try Self.loadRawManifestDictionary(at: manifestURL)
        guard manifest.removeValue(forKey: "devtools_page") != nil else { return }
        // 只读源目录/文件（如 0555/0444）拷贝后保留了原只读位，原子写回前必须先补齐受管副本的 owner 写权限。
        try Self.ensureOwnerWritable(at: folder, isDirectory: true, fileManager: fm)
        try Self.ensureOwnerWritable(at: manifestURL, isDirectory: false, fileManager: fm)
        let data = try JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .withoutEscapingSlashes]
        )
        try data.write(to: manifestURL, options: .atomic)
    }

    /// 确保受管副本中的目录或文件具备所有者写权限（兼容从只读 `.appex` / `0555` / `0444` 源目录拷贝的场景）。
    private static func ensureOwnerWritable(
        at url: URL,
        isDirectory: Bool,
        fileManager: FileManager
    ) throws {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let currentMode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? (isDirectory ? 0o700 : 0o600)
        let requiredBits: UInt16 = isDirectory ? 0o700 : 0o600
        let updatedMode = currentMode | requiredBits
        if updatedMode != currentMode {
            try fileManager.setAttributes([.posixPermissions: Int(updatedMode)], ofItemAtPath: url.path)
        }
    }

    private static func loadRawManifestDictionary(at manifestURL: URL) throws -> [String: Any] {
        let rawData: Data
        do {
            rawData = try Data(contentsOf: manifestURL)
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }
        let cleanedData = WebExtensionManifest.strippingUTF8BOM(rawData)
        guard let manifest = (try? JSONSerialization.jsonObject(with: cleanedData)) as? [String: Any] else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return manifest
    }

    private func loadExtensionIdentityRegistryUnlocked() throws -> ExtensionIdentityRegistry {
        let fm = FileManager.default
        guard fm.fileExists(atPath: extensionIdentityStoreURL.path) else {
            return ExtensionIdentityRegistry()
        }
        let data = try Data(contentsOf: extensionIdentityStoreURL)
        let decoder = JSONDecoder()
        return try decoder.decode(ExtensionIdentityRegistry.self, from: data)
    }

    private func saveExtensionIdentityRegistryUnlocked(_ registry: ExtensionIdentityRegistry) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(registry)
        try FileSystemSecurity.writePrivateAtomically(data, to: extensionIdentityStoreURL)
    }

    private func extensionsDocumentStore() -> JSONDocumentStore<SafarierExtensionRecord> {
        JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL, privateFile: true)
    }

    private static func makeRevisionIdentifier() -> String {
        "rev-\(UUID().uuidString.lowercased())"
    }

    private static func inferSourceKind(from sourceURL: URL) -> String? {
        var isDir: ObjCBool = false
        let standardized = sourceURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir) else {
            return nil
        }
        let ext = standardized.pathExtension.lowercased()
        if isDir.boolValue {
            if ext == "app" || ext == "appex" { return ext }
            return "unpacked"
        }
        return ext.isEmpty ? nil : ext
    }

    /// 清理历史旧版本升级残留的 `.upgrade-*` 与 `.backup-*` 临时目录。
    private func cleanupResidualUpgradeDirectoriesUnlocked() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: extensionsDirectory, includingPropertiesForKeys: nil, options: []) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix("."), (name.contains(".upgrade-") || name.contains(".backup-")) {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// 在保留当前版本与紧邻上一版目录的前提下，安全回收更早的陈旧 `rev-*` 子目录。
    private func pruneStaleRevisionsUnlocked(in containerDir: URL, preserving keepNames: [String]) {
        let keepSet = Set(keepNames)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: containerDir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix("rev-"), !keepSet.contains(name) else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// 当旧记录缺失 `revision` 且容器顶层无 `manifest.json` 时，安全扫描容器内合法 `rev-*` 子目录并返回最高修订版。
    private static func highestValidRevisionDirectory(in baseDir: URL, fileManager: FileManager) -> URL? {
        guard let children = try? fileManager.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates = children.filter { child in
            guard child.lastPathComponent.lowercased().hasPrefix("rev-"),
                  FileSystemSecurity.isWithinCanonicalRoot(child, root: baseDir) else {
                return false
            }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
            let manifestURL = child.appendingPathComponent("manifest.json")
            return fileManager.fileExists(atPath: manifestURL.path)
                && FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: baseDir)
        }
        guard !candidates.isEmpty else { return nil }

        return candidates.sorted { lhs, rhs in
            let lhsNum = extractRevisionNumber(from: lhs.lastPathComponent)
            let rhsNum = extractRevisionNumber(from: rhs.lastPathComponent)
            if let lhsNum, let rhsNum, lhsNum != rhsNum {
                return lhsNum > rhsNum
            }
            if lhsNum != nil && rhsNum == nil {
                return true
            }
            if lhsNum == nil && rhsNum != nil {
                return false
            }
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedDescending
        }.first
    }

    private static func extractRevisionNumber(from directoryName: String) -> Int? {
        let lowered = directoryName.lowercased()
        guard lowered.hasPrefix("rev-") else { return nil }
        return Int(lowered.dropFirst(4))
    }

    private func removeExtension(resolvingIndex: ([SafarierExtensionRecord]) throws -> Int) throws -> SafarierExtensionRecord {
        let removed: SafarierExtensionRecord = try withExtensionsLock(exclusive: true) {
            let store = extensionsDocumentStore()
            var records = try store.load()
            let index = try resolvingIndex(records)
            let removed = records.remove(at: index)
            try store.save(records)
            try? FileManager.default.removeItem(at: extensionResourceURL(for: removed.id))
            cleanupResidualUpgradeDirectoriesUnlocked()
            return removed
        }
        ExtensionsSyncNotification.post(for: root)
        return removed
    }

    private func mutateExtensions(_ body: (inout [SafarierExtensionRecord]) throws -> Void) throws {
        try withExtensionsLock(exclusive: true) {
            let store = extensionsDocumentStore()
            var records = try store.load()
            try body(&records)
            try store.save(records)
        }
        ExtensionsSyncNotification.post(for: root)
    }

    private func mutateExtensionsIfChanged(_ body: (inout [SafarierExtensionRecord]) throws -> Bool) throws -> Bool {
        try withExtensionsLock(exclusive: true) {
            let store = extensionsDocumentStore()
            var records = try store.load()
            let didChange = try body(&records)
            if didChange {
                try store.save(records)
            }
            return didChange
        }
    }

    /// 统一通过 `AdvisoryFileLock` 提供跨进程与进程内互斥保护。
    private func withExtensionsLock<T>(
        exclusive: Bool,
        createIfMissing: Bool? = nil,
        _ body: () throws -> T
    ) throws -> T {
        let lock = AdvisoryFileLock(lockURL: extensionsLockURL)
        return try lock.withLock(
            exclusive: exclusive,
            createIfMissing: createIfMissing ?? exclusive,
            body
        )
    }

    private static func normalizedLogicalID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private func findMatchingRecordIndex(
        in records: [SafarierExtensionRecord],
        logicalID: String?,
        name: String,
        rawName: String
    ) throws -> Int? {
        if let logicalID,
           let matchedByID = records.firstIndex(where: {
               guard let existingID = Self.normalizedLogicalID($0.logicalID) else { return false }
               return existingID == logicalID
           }) {
            return matchedByID
        }
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRawName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        // 仅当待导入项或已有记录至少有一方缺少 logicalID 时才回退按名称匹配，避免互异 logicalID 的两款同名扩展互相覆盖。
        // 早期版本把 `__MSG_x__` 占位原样记成名称：记录名等于待导入项的原始名时，再按记录副本的 manifest 解析出真名比对，
        // 避免把同样写着占位的另一款扩展误判成同一个。
        let nameMatches = records.indices.filter { index in
            let record = records[index]
            let existingID = Self.normalizedLogicalID(record.logicalID)
            if logicalID != nil && existingID != nil {
                return false
            }
            let recordName = record.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if recordName.caseInsensitiveCompare(normalizedName) == .orderedSame {
                return true
            }
            guard !normalizedRawName.isEmpty, normalizedRawName != normalizedName,
                  recordName.caseInsensitiveCompare(normalizedRawName) == .orderedSame else {
                return false
            }
            let copy = extensionResourceDirectory(for: record)
            return (try? ExtensionManifestInfo(resourceRoot: copy).name)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(normalizedName) == .orderedSame
        }
        if nameMatches.count > 1 {
            throw WorkspaceError.extensionAmbiguousName(normalizedName)
        }
        return nameMatches.first
    }
}

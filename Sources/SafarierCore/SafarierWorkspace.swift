import Foundation

/// 本地元数据目录的布局。Manager 和 Runner 用同一个根目录（默认 Application Support，可用 SAFARIER_HOME 覆盖）。
public struct SafarierWorkspace: Sendable {
    public let root: URL
    public var rootDirectory: URL { root }

    public init(root: URL) {
        self.root = root
    }

    public static func `default`() throws -> SafarierWorkspace {
        SafarierWorkspace(root: try FileManager.safarierSupportDirectory())
    }

    public var profiles: ProfileRepository { .profiles(in: root) }
    public var proxies: ProxyRepository { .proxies(in: root) }
    public var subscriptions: SubscriptionRepository { .subscriptions(in: root) }
    public var locksDirectory: URL { root.appendingPathComponent("locks", isDirectory: true) }
    public var logsDirectory: URL { root.appendingPathComponent("logs", isDirectory: true) }
    /// AI Agent 自动化桥接的本地 Unix Domain Socket 目录（每个运行中的环境一个 `.sock`）。
    public var agentSocketDirectory: URL { rootDirectory.appendingPathComponent("agent", isDirectory: true) }
    /// sing-box 的配置和 pid 文件（每个 profile 一份）。配置里有节点凭据，Runner 退出时删除。
    public var singboxDirectory: URL { root.appendingPathComponent("sing-box", isDirectory: true) }
    /// Imported WebExtension resources, kept outside profile metadata so the same resource can be enabled per Profile.
    public var extensionsDirectory: URL { root.appendingPathComponent("extensions", isDirectory: true) }
    public var extensionsStoreURL: URL { root.appendingPathComponent("extensions.json") }

    public func extensionRecords() throws -> [SafarierExtensionRecord] {
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL).load()
    }

    /// Imports an unpacked extension directory or an app-extension bundle's Resources directory.
    /// The copied resource is addressed by a generated ID; the source path is never persisted.
    @discardableResult
    public func importExtension(from source: URL, replaceExisting: Bool = false) throws -> SafarierExtensionRecord {
        let resourceRoot = try Self.extensionResourceRoot(source)
        let manifestURL = resourceRoot.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: manifestURL)
        guard let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawName = manifest["name"] as? String, !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let rawVersion = manifest["version"] as? String, !rawVersion.isEmpty,
              let manifestVersion = manifest["manifest_version"] as? NSNumber else {
            throw WorkspaceError.invalidExtensionManifest
        }
        guard manifestVersion.doubleValue == 2 || manifestVersion.doubleValue == 3 else {
            throw WorkspaceError.unsupportedExtensionManifestVersion(manifestVersion.doubleValue)
        }
        var records = try extensionRecords()
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existingIndex = records.firstIndex(where: { $0.name == name && $0.version == rawVersion }) {
            guard replaceExisting else {
                throw WorkspaceError.extensionAlreadyInstalled(name)
            }
            let existing = records[existingIndex]
            let destination = extensionsDirectory.appendingPathComponent(existing.id.uuidString, isDirectory: true)
            let staging = extensionsDirectory.appendingPathComponent("\(existing.id.uuidString).staging", isDirectory: true)
            try FileManager.default.createDirectory(at: extensionsDirectory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.copyItem(at: resourceRoot, to: staging)
            _ = try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: staging, to: destination)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
            return existing
        }
        let id = UUID()
        let destination = extensionsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: extensionsDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: resourceRoot, to: destination)
        let record = SafarierExtensionRecord(id: id, name: name, version: rawVersion, manifestVersion: manifestVersion.doubleValue)
        records.append(record)
        do {
            try JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL).save(records)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return record
    }

    public func enableExtension(_ id: UUID, for profileID: UUID) throws {
        var records = try extensionRecords()
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw WorkspaceError.extensionNotFound(id) }
        records[index].enabledProfileIDs.insert(profileID)
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL).save(records)
    }

    public func disableExtension(_ id: UUID, for profileID: UUID) throws {
        var records = try extensionRecords()
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw WorkspaceError.extensionNotFound(id) }
        records[index].enabledProfileIDs.remove(profileID)
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL).save(records)
    }

    public func setExtensionPrivateBrowsing(_ id: UUID, allowed: Bool) throws {
        var records = try extensionRecords()
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw WorkspaceError.extensionNotFound(id) }
        records[index].allowInPrivateBrowsing = allowed
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL).save(records)
    }

    public func enabledExtensions(for profileID: UUID) throws -> [SafarierExtensionRecord] {
        try extensionRecords().filter { $0.enabledProfileIDs.contains(profileID) }
    }

    @discardableResult
    public func removeExtension(id: UUID) throws -> SafarierExtensionRecord {
        var records = try extensionRecords()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw WorkspaceError.extensionNotFound(id)
        }
        let removed = records.remove(at: index)
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL).save(records)
        try? FileManager.default.removeItem(at: extensionsDirectory.appendingPathComponent(removed.id.uuidString, isDirectory: true))
        return removed
    }

    @discardableResult
    public func removeExtension(name: String) throws -> SafarierExtensionRecord {
        let records = try extensionRecords()
        guard let target = records.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw WorkspaceError.extensionNameNotFound(name)
        }
        return try removeExtension(id: target.id)
    }

    private static func extensionResourceRoot(_ source: URL) throws -> URL {
        var root = source.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            throw WorkspaceError.extensionSourceNotFound(root.path)
        }
        if root.pathExtension.lowercased() == "appex" {
            root.appendPathComponent("Contents/Resources", isDirectory: true)
        }
        let manifest = root.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return root
    }

    public func isRunning(_ profileID: UUID) -> Bool {
        ProfileLock.isHeld(profileID: profileID, in: locksDirectory)
    }

    /// 正在运行的 Runner 的 pid（从锁文件读）。
    public func runnerPID(_ profileID: UUID) -> Int32? {
        ProfileLock.holderPID(profileID: profileID, in: locksDirectory)
    }

    /// 图形管理器是否正在运行（按 `locks/manager.lock` 判断）。
    public func isManagerRunning() -> Bool {
        ManagerLock.isHeld(in: locksDirectory)
    }

    /// 正在运行的图形管理器 pid（从 `locks/manager.lock` 读）。
    public func managerPID() -> Int32? {
        ManagerLock.holderPID(in: locksDirectory)
    }

    /// 当前工作目录对应的跨进程唤醒通知隔离键。
    public var managerWakeupScope: String {
        ManagerWakeup.workspaceScope(for: root)
    }

    /// Runner 的 stdout/stderr 追加到这里，和 `RunnerLauncher` 的命名一致。
    public func runnerLogURL(for profileID: UUID) -> URL {
        logsDirectory.appendingPathComponent("\(profileID.uuidString).log")
    }

    /// 指定环境的 AI Agent 本地自动化 socket 路径。
    public func agentSocketURL(for profileID: UUID) -> URL {
        agentSocketDirectory.appendingPathComponent("\(profileID.uuidString).sock")
    }

    /// 持久环境的浏览历史和上次会话的标签（每个环境一个文件，见 `BrowsingHistoryStore`）。
    public var historyDirectory: URL { root.appendingPathComponent("history", isDirectory: true) }

    public func historyURL(for profileID: UUID) -> URL {
        historyDirectory.appendingPathComponent("\(profileID.uuidString).json")
    }

    /// 删除环境之后清掉它留下的文件：Runner 日志、锁文件、Agent socket、sing-box 的配置（含节点凭据）和 pid、浏览历史。
    /// 只在环境没在运行时调用。
    public func removeRunnerArtifacts(for profileID: UUID) {
        let id = profileID.uuidString
        for url in [
            runnerLogURL(for: profileID),
            historyURL(for: profileID),
            locksDirectory.appendingPathComponent("\(id).lock"),
            agentSocketURL(for: profileID),
            singboxDirectory.appendingPathComponent("\(id).json"),
            singboxDirectory.appendingPathComponent("\(id).pid"),
            singboxDirectory.appendingPathComponent("mieru/\(id).json"),
            singboxDirectory.appendingPathComponent("mieru/\(id).pid"),
        ] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 显式网址覆盖本次启动列表；否则按顺序打开启用项，探针只取第一项。
    public func runnerSpec(
        for profile: Profile,
        url: URL? = nil,
        probe: Bool = false,
        spiOverride: SPIFeatures? = nil,
        background: Bool = false
    ) -> RunnerLaunchSpec {
        let urls = url.map { [$0] } ?? profile.startupURLs
        return RunnerLaunchSpec(
            profileID: profile.id,
            languages: profile.resolvedLanguages(),
            timeZoneIdentifier: profile.followProxyTimeZone ? nil : profile.timeZoneIdentifier,
            probe: probe,
            spiOverride: spiOverride,
            background: background,
            startURLs: probe ? Array(urls.prefix(1)) : urls
        )
    }

    /// 起一个独立的 Runner 窗口进程，返回 pid。命令行 `launch` 和图形管理器共用。
    /// `launcher` 为 nil 时用当前可执行文件，日志写到 `logsDirectory`。
    @discardableResult
    public func launch(
        _ profile: Profile,
        url: URL? = nil,
        spiOverride: SPIFeatures? = nil,
        background: Bool = false,
        launcher: RunnerLauncher? = nil
    ) throws -> Int32 {
        guard !isRunning(profile.id) else { throw WorkspaceError.alreadyRunning(profile.id) }
        let launcher = launcher ?? RunnerLauncher(logDirectory: logsDirectory)
        return try launcher.launch(runnerSpec(for: profile, url: url, spiOverride: spiOverride, background: background))
    }
}

public extension SafarierWorkspace {
    /// profile 绑定的订阅节点；没绑定时返回 nil，绑定了但找不到时抛错。
    func boundNode(for profile: Profile) throws -> (subscription: Subscription, node: SubscriptionNode)? {
        guard let subscriptionID = profile.subscriptionID else { return nil }
        guard let subscription = try subscriptions.record(id: subscriptionID) else {
            throw WorkspaceError.subscriptionNotFound(subscriptionID)
        }
        let name = profile.nodeName ?? ""
        guard let node = subscription.nodes.first(where: { $0.name == name }) else {
            throw WorkspaceError.nodeNotFound(subscription: subscription.name, node: name)
        }
        return (subscription, node)
    }
}

public enum WorkspaceError: Error, Equatable {
    case alreadyRunning(UUID)
    case subscriptionNotFound(UUID)
    case nodeNotFound(subscription: String, node: String)
    case extensionSourceNotFound(String)
    case invalidExtensionManifest
    case unsupportedExtensionManifestVersion(Double)
    case extensionAlreadyInstalled(String)
    case extensionNotFound(UUID)
    case extensionNameNotFound(String)
}

public struct SafarierExtensionRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let version: String
    public let manifestVersion: Double
    public var enabledProfileIDs: Set<UUID>
    /// 是否允许该扩展访问临时无痕（ephemeral）环境的数据，默认关闭（与 Safari 默认安全策略一致）。
    public var allowInPrivateBrowsing: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        version: String,
        manifestVersion: Double,
        enabledProfileIDs: Set<UUID> = [],
        allowInPrivateBrowsing: Bool = false
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
        self.enabledProfileIDs = enabledProfileIDs
        self.allowInPrivateBrowsing = allowInPrivateBrowsing
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, version, manifestVersion, enabledProfileIDs, allowInPrivateBrowsing
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decode(String.self, forKey: .version)
        manifestVersion = try c.decode(Double.self, forKey: .manifestVersion)
        enabledProfileIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .enabledProfileIDs) ?? []
        allowInPrivateBrowsing = try c.decodeIfPresent(Bool.self, forKey: .allowInPrivateBrowsing) ?? false
    }
}

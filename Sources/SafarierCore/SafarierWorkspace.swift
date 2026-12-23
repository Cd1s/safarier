import Foundation

/// 本地元数据目录的布局。Manager 和 Runner 用同一个根目录（默认 Application Support，可用 SAFARIER_HOME 覆盖）。
public struct SafarierWorkspace: Sendable {
    public let root: URL
    public var rootDirectory: URL { root }

    public init(root: URL) {
        self.root = root
    }

    public static func `default`() throws -> SafarierWorkspace {
        let root = try FileManager.safarierSupportDirectory()
        // Closing the folder also protects files that older versions left readable for other accounts. A folder that the
        // user named in SAFARIER_HOME may hold other things; its mode is theirs.
        let isOverridden = ProcessInfo.processInfo.environment["SAFARIER_HOME"]?.isEmpty == false
        try PrivateFile.createDirectory(at: root, closing: !isOverridden)
        return SafarierWorkspace(root: root)
    }

    public var profiles: ProfileRepository { .profiles(in: root) }
    public var proxies: ProxyRepository { .proxies(in: root) }
    public var subscriptions: SubscriptionRepository { .subscriptions(in: root) }
    public var profileGroups: ProfileGroupRepository { .profileGroups(in: root) }
    public var locksDirectory: URL { root.appendingPathComponent("locks", isDirectory: true) }
    public var logsDirectory: URL { root.appendingPathComponent("logs", isDirectory: true) }
    /// AI Agent 自动化桥接的本地 Unix Domain Socket 目录（每个运行中的环境一个 `.sock`）。
    public var agentSocketDirectory: URL { rootDirectory.appendingPathComponent("agent", isDirectory: true) }
    /// sing-box 的配置和 pid 文件（每个 profile 一份）。配置里有节点凭据，Runner 退出时删除。
    public var singboxDirectory: URL { root.appendingPathComponent("sing-box", isDirectory: true) }
    /// Imported WebExtension resources, kept outside profile metadata so the same resource can be enabled per Profile.
    public var extensionsDirectory: URL { root.appendingPathComponent("extensions", isDirectory: true) }
    public var extensionsStoreURL: URL { root.appendingPathComponent("extensions.json") }

    /// 所有读改写都在 `extensions.json.lock` 文件锁里完成：管理器、命令行和各环境的 Runner 会同时改这份文件。
    private var extensionRepository: RecordRepository<SafarierExtensionRecord> {
        RecordRepository(store: JSONDocumentStore<SafarierExtensionRecord>(fileURL: extensionsStoreURL))
    }

    public func extensionRecords() throws -> [SafarierExtensionRecord] {
        try extensionRepository.all()
    }

    /// Imports an unpacked extension directory or an app-extension bundle's Resources directory.
    /// The copied resource is addressed by a generated ID; the source path is never persisted.
    @discardableResult
    public func importExtension(from source: URL, replaceExisting: Bool = false) throws -> SafarierExtensionRecord {
        try importExtension(from: source, replaceExisting: replaceExisting) { try FileManager.default.copyItem(at: $0, to: $1) }
    }

    /// The source can change at any time, so everything that is recorded or trusted comes from the finished copy.
    func importExtension(from source: URL, replaceExisting: Bool, copy: (URL, URL) throws -> Void) throws -> SafarierExtensionRecord {
        let resourceRoot = try Self.extensionResourceRoot(source)
        try FileManager.default.createDirectory(at: extensionsDirectory, withIntermediateDirectories: true)
        let id = UUID()
        let staging = extensionsDirectory.appendingPathComponent(".\(id.uuidString).staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try copy(resourceRoot, staging)
        try BoundedFile.checkTree(staging)
        try sanitizeManifest(in: staging)
        let manifest = try ExtensionManifestInfo(resourceRoot: staging)
        func isInstalled(_ record: SafarierExtensionRecord) -> Bool {
            isSameExtension(record, as: manifest.name, rawName: manifest.rawName, version: manifest.version)
        }
        if replaceExisting, let existing = try extensionRecords().first(where: isInstalled) {
            try replaceFiles(of: existing, with: staging)
            return existing
        }
        let destination = extensionsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.moveItem(at: staging, to: destination)
        let record = SafarierExtensionRecord(id: id, name: manifest.name, version: manifest.version, manifestVersion: manifest.manifestVersion)
        do {
            // Checked under the store's lock: the manager, the CLI and every Runner can install at the same time.
            try extensionRepository.insert(record) { records in
                if records.contains(where: isInstalled) { throw WorkspaceError.extensionAlreadyInstalled(manifest.name) }
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return record
    }

    /// Swaps in a new copy of an installed extension. The copy has been cleaned before it takes the installed folder's
    /// place, so a running environment never loads the original manifest. Environments where the new copy asks for other
    /// permissions than the user confirmed stay off until they are confirmed again (see `isExtensionEnabled`).
    private func replaceFiles(of record: SafarierExtensionRecord, with staging: URL) throws {
        let destination = extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: staging, to: destination)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
    }

    /// 本机 App 里的这个 Safari 扩展是否已经安装过（同名同版本，和安装时的查重规则一致）。
    public func isInstalled(_ item: InstalledSafariExtension, among records: [SafarierExtensionRecord]) -> Bool {
        records.contains { isSameExtension($0, as: item.name, rawName: item.rawName, version: item.version) }
    }

    /// 早期版本把 `__MSG_x__` 原样记成名称：遇到这样的记录，按它副本里的 manifest 解析出名称再比，
    /// 避免把同一个扩展再装一份。
    private func isSameExtension(_ record: SafarierExtensionRecord, as name: String, rawName: String, version: String) -> Bool {
        guard record.version == version else { return false }
        if record.name == name { return true }
        guard rawName != name, record.name == rawName else { return false }
        let copy = extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
        return (try? ExtensionManifestInfo(resourceRoot: copy).name) == name
    }

    /// 在环境里启用扩展，同时记下用户确认过的权限。权限和确认时不一致（例如升级前启用、没确认过）的不算启用。
    public func enableExtension(_ id: UUID, for profileID: UUID, consentedTo summary: ExtensionPermissionSummary) throws {
        try mutateExtension(id) { record in
            record.enabledProfileIDs.insert(profileID)
            record.consents[profileID.uuidString] = summary.fingerprint
        }
    }

    public func disableExtension(_ id: UUID, for profileID: UUID) throws {
        try mutateExtension(id) { record in
            record.enabledProfileIDs.remove(profileID)
            record.consents.removeValue(forKey: profileID.uuidString)
        }
    }

    /// 在环境里实际生效的扩展：已启用，且用户确认过的权限就是扩展现在申请的权限。
    public func enabledExtensions(for profileID: UUID) throws -> [SafarierExtensionRecord] {
        try extensionRecords().filter { isExtensionEnabled($0, for: profileID) }
    }

    public func isExtensionEnabled(_ record: SafarierExtensionRecord, for profileID: UUID) -> Bool {
        guard record.enabledProfileIDs.contains(profileID), let consent = record.consents[profileID.uuidString] else { return false }
        return (try? extensionPermissions(for: record).fingerprint) == consent
    }

    @discardableResult
    public func removeExtension(name: String) throws -> SafarierExtensionRecord {
        try removeExtension(id: try extensionRecord(matching: name).id)
    }

    @discardableResult
    public func removeExtension(id: UUID) throws -> SafarierExtensionRecord {
        let removed: SafarierExtensionRecord
        do {
            removed = try extensionRepository.delete(id: id)
        } catch RepositoryError.notFound {
            throw WorkspaceError.extensionNotFound(id)
        }
        try? FileManager.default.removeItem(at: extensionsDirectory.appendingPathComponent(removed.id.uuidString, isDirectory: true))
        return removed
    }

    /// 按 ID 或名称（不区分大小写）找已安装的扩展。
    public func extensionRecord(matching nameOrID: String) throws -> SafarierExtensionRecord {
        let records = try extensionRecords()
        if let id = UUID(uuidString: nameOrID), let record = records.first(where: { $0.id == id }) { return record }
        let named = records.filter { $0.name.caseInsensitiveCompare(nameOrID) == .orderedSame }
        guard let record = named.first else { throw WorkspaceError.extensionNameNotFound(nameOrID) }
        // 同名的多个版本：不猜，让调用方改用 ID。
        guard named.count == 1 else {
            throw WorkspaceError.extensionNameAmbiguous(nameOrID, named.map { "\($0.id.uuidString) \($0.version)" })
        }
        return record
    }

    /// 删除环境时，把它从所有扩展的启用列表里去掉。
    public func forgetExtensions(for profileID: UUID) throws {
        try extensionRepository.mutateAll { records in
            for index in records.indices {
                records[index].enabledProfileIDs.remove(profileID)
                records[index].consents.removeValue(forKey: profileID.uuidString)
            }
        }
    }

    /// 复制环境时沿用原环境启用的扩展和已确认的权限；扩展数据不复制（新环境是新的扩展身份）。
    public func copyExtensionEnablement(from source: UUID, to target: UUID) throws {
        try extensionRepository.mutateAll { records in
            for index in records.indices where records[index].enabledProfileIDs.contains(source) {
                records[index].enabledProfileIDs.insert(target)
                records[index].consents[target.uuidString] = records[index].consents[source.uuidString]
            }
        }
    }

    /// 扩展在 manifest 里申请的权限，启用前给用户确认；运行时按同一份清单授权。
    public func extensionPermissions(for record: SafarierExtensionRecord) throws -> ExtensionPermissionSummary {
        ExtensionPermissionSummary(manifest: try extensionManifest(for: record))
    }

    /// 去掉会绕开环境隔离的 manifest 项（幂等，只改 Safarier 自己的副本）：
    /// `devtools_page` 在网页检查器里用检查器自己的数据存储和进程池加载，不走环境的代理和 Cookie。
    public func sanitizeExtensionManifest(for record: SafarierExtensionRecord) throws {
        try sanitizeManifest(in: extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true))
    }

    private func sanitizeManifest(in folder: URL) throws {
        let url = folder.appendingPathComponent("manifest.json")
        // 只改受管副本：安装目录或 manifest 若是指向别处的链接（早期版本按链接复制），拒绝而不是改写用户的源文件。
        let managed = extensionsDirectory.resolvingSymlinksInPath().appendingPathComponent(folder.lastPathComponent, isDirectory: true).path + "/"
        guard url.resolvingSymlinksInPath().path.hasPrefix(managed) else {
            throw WorkspaceError.extensionSourceNotFound(url.path)
        }
        var manifest = try Self.manifest(at: url)
        guard manifest.removeValue(forKey: "devtools_page") != nil else { return }
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    private func extensionManifest(for record: SafarierExtensionRecord) throws -> [String: Any] {
        try Self.manifest(at: extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true).appendingPathComponent("manifest.json"))
    }

    private static func manifest(at url: URL) throws -> [String: Any] {
        guard let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return manifest
    }

    private func mutateExtension(_ id: UUID, _ body: (inout SafarierExtensionRecord) -> Void) throws {
        do {
            try extensionRepository.mutate(id: id) { body(&$0) }
        } catch RepositoryError.notFound {
            throw WorkspaceError.extensionNotFound(id)
        }
    }

    private static func extensionResourceRoot(_ source: URL) throws -> URL {
        // 解析链接：复制的是真实文件，之后对副本的修改不会碰到用户的源目录。
        var root = source.standardizedFileURL.resolvingSymlinksInPath()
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
        try BoundedFile.checkTree(root)
        return root
    }

    public func isRunning(_ profileID: UUID) -> Bool {
        ProfileLock.isHeldByRunner(profileID: profileID, in: locksDirectory)
    }

    /// 正在运行的 Runner 的 pid（从锁文件读）。
    public func runnerPID(_ profileID: UUID) -> Int32? {
        ProfileLock.holderPID(profileID: profileID, in: locksDirectory)
    }

    /// 其它进程正持有锁的环境，包括已经从 `profiles.json` 里删掉的。
    public func runningProfileIDs() -> [UUID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: locksDirectory.path)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix(".lock"), let id = UUID(uuidString: String(name.dropLast(5))),
                  isRunning(id), runnerPID(id) != getpid() else { return nil }
            return id
        }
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

    /// 删除环境之后清掉它留下的文件：Runner 日志、锁文件、Agent socket、sing-box 的配置（含节点凭据）和 pid、浏览历史、它自己的书签。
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
            userScriptStorageDirectory.appendingPathComponent(id, isDirectory: true),
        ] {
            try? FileManager.default.removeItem(at: url)
        }
        bookmarks.removeBookmarks(of: profileID)
    }

    /// Deletes what a session of a temporary environment wrote that can name websites: its log (sing-box names the host of
    /// a connection that failed) and userscript data. Does nothing for a persistent environment. A Runner calls this
    /// when it ends; it may still write to the deleted log until then.
    public func removeTemporaryTraces(of profile: Profile) {
        guard profile.mode == .ephemeral else { return }
        for url in [
            runnerLogURL(for: profile.id),
            userScriptStorageDirectory.appendingPathComponent(profile.id.uuidString, isDirectory: true),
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
        // Normally gone already; a crash or an older version leaves them.
        removeTemporaryTraces(of: profile)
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
    /// 同名扩展装了多个版本；附带每个版本的「ID 版本」。
    case extensionNameAmbiguous(String, [String])
}

/// manifest 申请的权限，按用户能看懂的方式分组。启用扩展时这些都会授予（可选权限除外）。
public struct ExtensionPermissionSummary: Equatable, Sendable {
    /// API 权限，例如 storage、tabs、cookies。
    public var permissions: [String]
    /// 能读取和修改的网站（host 权限和内容脚本匹配的网址）。
    public var hosts: [String]
    /// 运行时才申请、会单独询问的可选权限。
    public var optional: [String]

    public init(permissions: [String], hosts: [String], optional: [String]) {
        self.permissions = permissions
        self.hosts = hosts
        self.optional = optional
    }

    public init(manifest: [String: Any]) {
        func strings(_ key: String) -> [String] { manifest[key] as? [String] ?? [] }
        func isHost(_ value: String) -> Bool { value == "<all_urls>" || value.contains("://") }
        let declared = strings("permissions")
        var hosts = strings("host_permissions") + declared.filter(isHost)
        for script in manifest["content_scripts"] as? [[String: Any]] ?? [] {
            hosts += script["matches"] as? [String] ?? []
        }
        self.init(
            permissions: Self.unique(declared.filter { !isHost($0) }),
            hosts: Self.unique(hosts),
            optional: Self.unique(strings("optional_permissions") + strings("optional_host_permissions"))
        )
    }

    /// 用户确认的内容：API 权限和网站。可选权限运行时另行询问，不在其中。
    public var fingerprint: String {
        // JSON 数组编码：条目里含逗号等分隔符也不会和别的集合撞成同一个指纹。
        // `shown` marks consents given after the permissions were listed: 1.7.0 recorded the same fingerprint without
        // showing anything, so those do not match and the extension stays off until the user confirms it.
        let canonical: [String: [String]] = ["hosts": hosts.sorted(), "permissions": permissions.sorted(), "shown": ["1"]]
        let data = (try? JSONSerialization.data(withJSONObject: canonical, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// 网络过滤规则相关权限。临时环境不授予：WebKit 会把编译后的规则写进系统临时目录，关闭环境后仍留在磁盘上。
    public static let declarativeNetRequestPermissions: Set<String> = [
        "declarativeNetRequest", "declarativeNetRequestWithHostAccess", "declarativeNetRequestFeedback",
    ]

    /// 是否能读取和修改所有网站。
    public var coversAllSites: Bool {
        hosts.contains { ["<all_urls>", "*://*/*", "http://*/*", "https://*/*"].contains($0) }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

public struct SafarierExtensionRecord: Codable, Equatable, Identifiable, Sendable, ValidatableRecord {
    public let id: UUID
    public let name: String
    public let version: String
    public let manifestVersion: Double
    public var enabledProfileIDs: Set<UUID>
    /// 每个环境里用户确认过的权限（环境 ID → `ExtensionPermissionSummary.fingerprint`）。
    /// 早期版本只记 `enabledProfileIDs`、从没让用户确认权限，这些记录在重新确认前不生效。
    public var consents: [String: String]

    public init(id: UUID = UUID(), name: String, version: String, manifestVersion: Double, enabledProfileIDs: Set<UUID> = [], consents: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
        self.enabledProfileIDs = enabledProfileIDs
        self.consents = consents
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        version = try container.decode(String.self, forKey: .version)
        manifestVersion = try container.decode(Double.self, forKey: .manifestVersion)
        enabledProfileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .enabledProfileIDs) ?? []
        consents = try container.decodeIfPresent([String: String].self, forKey: .consents) ?? [:]
    }

    public func validate() throws {}
}

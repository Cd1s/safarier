import Foundation
import SafarierCore
import SafarierNetwork

/// What an import would do in a workspace. Shown to the user before anything happens.
public struct BackupImportPlan: Sendable {
    public struct Environment: Equatable, Sendable {
        public let name: String
        /// Different from `name` when the workspace already has an environment of that name.
        public let newName: String
        public let mode: ProfileMode
        /// Extensions that stay off until the user has confirmed their permissions on this Mac.
        public let extensionsToConfirm: [String]
        /// Userscripts that will run on websites.
        public let scripts: [String]
    }

    /// Something other than an environment.
    public struct Item: Equatable, Sendable {
        public enum Kind: Sendable { case proxy, subscription, group, webExtension, userScript }

        public let kind: Kind
        public let name: String
        /// The workspace has the same one already, and the new environments will use that.
        public let isReused: Bool
    }

    public let environments: [Environment]
    public let items: [Item]
    /// The workspace is empty, so this restores it: IDs stay as they were.
    public let isRestore: Bool
    /// Bookmarks that will be added to the collection all environments share. Those that are there stay.
    public let newSharedBookmarks: Int
    public let replacesStartPage: Bool
    public let notes: [BackupNote]

    let ids: [UUID: UUID]
    let reused: Set<UUID>
    let newNames: [UUID: String]
    /// The workspace as the plan saw it.
    let fingerprint: Fingerprint

    struct Fingerprint: Equatable, Sendable {
        var profiles: [UUID: String]
        var others: Set<UUID>
    }

    func id(_ old: UUID) -> UUID { ids[old]! }
}

public struct BackupImporter: Sendable {
    /// Points at which tests make an import fail.
    enum Step: CaseIterable { case extract, subscriptions, groups, proxies, scripts, extensions, history, bookmarks, startPage, websiteData, sharedBookmarks, profiles }

    let workspace: SafarierWorkspace
    let credentials: any CredentialStore
    let websiteData: any WebsiteDataTransferring
    var willPerform: @Sendable (Step) throws -> Void = { _ in }

    public init(workspace: SafarierWorkspace, credentials: any CredentialStore = KeychainCredentialStore(), websiteData: any WebsiteDataTransferring = WebKitWebsiteData()) {
        self.workspace = workspace
        self.credentials = credentials
        self.websiteData = websiteData
    }

    // MARK: - Plan

    /// `replacingStartPage`: the start page belongs to all environments, so an existing one is only replaced on request.
    public func plan(for archive: BackupArchive, replacingStartPage: Bool = false) async throws -> BackupImportPlan {
        let profiles = try workspace.profiles.all()
        let proxies = try workspace.proxies.all()
        let subscriptions = try workspace.subscriptions.all()
        let groups = try workspace.profileGroups.all()
        let extensions = try workspace.extensionRecords()
        let scripts = try workspace.userScriptRecords()
        let isEmpty = profiles.isEmpty && proxies.isEmpty && subscriptions.isEmpty && groups.isEmpty && extensions.isEmpty && scripts.isEmpty

        var ids: [UUID: UUID] = [:]
        var reused = Set<UUID>()
        var items: [BackupImportPlan.Item] = []
        func use(_ existing: UUID?, for old: UUID, _ kind: BackupImportPlan.Item.Kind, _ name: String) {
            ids[old] = existing ?? (isEmpty ? old : UUID())
            if existing != nil { reused.insert(old) }
            items.append(BackupImportPlan.Item(kind: kind, name: name, isReused: existing != nil))
        }

        for subscription in archive.subscriptions {
            let nodes = Self.nodes(of: subscription.id, usedIn: archive)
            let existing = subscriptions.first { candidate in
                return isSame(subscription, candidate, in: archive) && nodes.isSubset(of: candidate.nodes.map(\.name))
            }
            use(existing?.id, for: subscription.id, .subscription, existing?.name ?? subscription.name)
        }
        // Names of groups are unique, because the command line refers to them by name.
        func key(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: .caseInsensitive, locale: nil) }
        var groupIDs = Dictionary(groups.map { (key($0.name), $0.id) }, uniquingKeysWith: { first, _ in first })
        for group in archive.groups {
            use(groupIDs[key(group.name)], for: group.id, .group, group.name)
            groupIDs[key(group.name)] = ids[group.id]
        }
        // A proxy in front of another one comes first, so the comparison below knows its new ID.
        for proxy in archive.proxies.sorted(by: { ($0.upstream == nil ? 0 : 1) < ($1.upstream == nil ? 0 : 1) }) {
            let existing = proxies.first { isSame(proxy, $0, in: archive, ids: ids) }
            use(existing?.id, for: proxy.id, .proxy, existing?.name ?? proxy.name)
            // The Keychain is shared by all workspaces of this Mac, and its entries are found by the ID.
            if existing == nil, isEmpty, mayHavePassword(proxy) { ids[proxy.id] = UUID() }
        }
        for record in archive.extensions {
            use(extensions.first { $0.name == record.name && $0.version == record.version }?.id, for: record.id, .webExtension, record.name)
        }
        for script in archive.scripts {
            let source = try archive.source(of: script)
            let existing = scripts.first { $0.name == script.name && (try? workspace.userScriptSource(for: $0.id)) == source }
            use(existing?.id, for: script.id, .userScript, script.name)
        }

        var taken = Set(profiles.map(\.name))
        var newNames: [UUID: String] = [:]
        for profile in archive.profiles {
            let name = taken.contains(profile.name) ? Profile.duplicateName(for: profile.name, existing: taken) : profile.name
            taken.insert(name)
            newNames[profile.id] = name
            // Website data is shared by all workspaces as well; an environment never takes over what another one left.
            let hasData = await websiteData.hasData(for: profile.id)
            ids[profile.id] = isEmpty && !hasData ? profile.id : UUID()
        }

        // On a copy: this also finds out whether the result would be too large.
        var shared = try workspace.bookmarks.tree(.shared)
        let newSharedBookmarks = try archive.sharedBookmarks.isEmpty ? 0 : shared.merge(archive.sharedBookmarks).bookmarks

        var notes = archive.manifest.notes.filter { $0.message != nil }
        let hasStartPage = FileManager.default.fileExists(atPath: startPageURL.path)
        let replacesStartPage = archive.startPage != nil && (replacingStartPage || !hasStartPage)
        if archive.startPage != nil, !replacesStartPage { notes.append(BackupNote(.startPageKept)) }
        let invalid = archive.profiles.filter { profile in profile.customOutboundJSON.map { (try? CustomOutbound.parse($0)) == nil } ?? false }
        if !archive.manifest.isCredentialFree, !invalid.isEmpty { notes.append(BackupNote(.invalidOutbound, invalid.map(\.name))) }
        if !archive.unknown.isEmpty { notes.append(BackupNote(.unknownContent, archive.unknown)) }

        return BackupImportPlan(
            environments: archive.profiles.map { profile in
                BackupImportPlan.Environment(
                    name: profile.name, newName: newNames[profile.id] ?? profile.name, mode: profile.mode,
                    extensionsToConfirm: archive.extensions.filter { $0.profiles.contains(profile.id) }.map(\.name),
                    scripts: archive.scripts.filter { $0.profiles.contains(profile.id) }.map(\.name)
                )
            },
            items: items, isRestore: isEmpty, newSharedBookmarks: newSharedBookmarks, replacesStartPage: replacesStartPage, notes: notes,
            ids: ids, reused: reused, newNames: newNames, fingerprint: try fingerprint()
        )
    }

    private func fingerprint() throws -> BackupImportPlan.Fingerprint {
        let others: [[UUID]] = [
            try workspace.proxies.all().map(\.id), try workspace.subscriptions.all().map(\.id), try workspace.profileGroups.all().map(\.id),
            try workspace.extensionRecords().map(\.id), try workspace.userScriptRecords().map(\.id),
        ]
        let names = try workspace.profiles.all().map { ($0.id, $0.name) }
        return BackupImportPlan.Fingerprint(profiles: Dictionary(names, uniquingKeysWith: { first, _ in first }), others: Set(others.flatMap { $0 }))
    }

    private static func nodes(of subscription: UUID, usedIn archive: BackupArchive) -> Set<String> {
        let exits = archive.profiles.filter { $0.subscriptionID == subscription }.compactMap(\.nodeName)
        let entries = archive.proxies.filter { $0.upstream?.subscriptionID == subscription }.compactMap { $0.upstream?.nodeName }
        return Set(exits + entries)
    }

    /// The same address, or the same pasted links. Without credentials there is only the name.
    private func isSame(_ subscription: Subscription, _ existing: Subscription, in archive: BackupArchive) -> Bool {
        if archive.manifest.isCredentialFree { return subscription.name == existing.name }
        guard subscription.url.isFileURL else { return subscription.url == existing.url }
        guard InlineSubscription.isInline(existing.url, in: workspace.root), let links = try? archive.reader.data(BackupPath.inlineSubscription(subscription.id)) else { return false }
        return (try? Data(contentsOf: existing.url)) == links
    }

    /// The same server with the same login. The name does not matter.
    private func isSame(_ proxy: ProxySettings, _ existing: ProxySettings, in archive: BackupArchive, ids: [UUID: UUID]) -> Bool {
        guard proxy.kind == existing.kind, proxy.host.lowercased() == existing.host.lowercased(), proxy.port == existing.port else { return false }
        // Without credentials, an equal name is the only sign that the login belongs to it.
        if archive.manifest.isCredentialFree {
            guard proxy.name == existing.name else { return false }
            if case .custom? = proxy.upstream { return false }
        } else {
            guard proxy.username ?? "" == existing.username ?? "" else { return false }
        }
        guard Self.remapped(proxy.upstream, ids) == existing.upstream else { return false }
        guard let password = archive.passwords[proxy.id] else { return true }
        return (try? credentials.password(forKey: existing.credentialKey)) == password
    }

    private func mayHavePassword(_ proxy: ProxySettings) -> Bool {
        do { return try credentials.password(forKey: proxy.credentialKey) != nil } catch { return true }
    }

    // MARK: - New IDs

    /// A reference to something that is not in the backup gets an ID that nothing has. It must not lead to whatever this
    /// workspace has under the old one, and an environment whose proxy is missing does not connect.
    private static func remapped(_ upstream: ProxyUpstream?, _ ids: [UUID: UUID]) -> ProxyUpstream? {
        switch upstream {
        case .proxy(let id): return .proxy(ids[id] ?? UUID())
        case .node(let id, let name): return .node(subscriptionID: ids[id] ?? UUID(), name: name)
        case .custom, nil: return upstream
        }
    }

    /// Field by field in JSON, so that references a later version of `Profile` adds are handled here in one place.
    private static func remapped(_ profile: Profile, _ plan: BackupImportPlan) throws -> Profile {
        var tree = try JSONTree(encoding: profile)
            .mapping("id") { _ in .string(plan.id(profile.id).uuidString) }
            .mapping("name") { _ in .string(plan.newNames[profile.id] ?? profile.name) }
        for key in ["proxyID", "subscriptionID", "groupID"] {
            tree = tree.mapping(key) { value in
                if let id = value.text.flatMap(UUID.init(uuidString:)).flatMap({ plan.ids[$0] }) { return .string(id.uuidString) }
                // Being in no group is fine. Having no proxy is not what the user asked for.
                return key == "groupID" ? .null : .string(UUID().uuidString)
            }
        }
        return try tree.decoded(as: Profile.self)
    }

    // MARK: - Import

    private var startPageURL: URL { workspace.root.appendingPathComponent(StartPageStore.fileName) }

    /// Imports everything, or changes nothing. The environments appear last and all at once, when what they need is there.
    public func perform(_ plan: BackupImportPlan, from archive: BackupArchive) async throws {
        let lock = try BackupLock(workspace)
        defer { withExtendedLifetime(lock) {} }
        try await rollBackInterruptedImport()
        // Names and IDs were chosen for the workspace as it was then.
        guard try fingerprint() == plan.fingerprint else { throw BackupError.workspaceChanged }

        let staging = try StagingFolder(in: workspace)
        defer { staging.remove() }
        let startPage = plan.replacesStartPage ? try ImportJournal.StartPage(url: startPageURL) : nil
        var journal = ImportJournal(plan: plan, archive: archive, startPage: startPage)
        try PrivateFile.write(JSONEncoder().encode(journal), to: journalURL)
        do {
            try await write(plan, archive, staging: staging.url, journal: &journal)
        } catch {
            do {
                try await rollBack(journal)
            } catch let failure {
                throw BackupError.rollbackIncomplete(failure.localizedDescription)
            }
            throw error
        }
        // The environments are there, which is what a later start looks at if this fails.
        try? FileManager.default.removeItem(at: journalURL)
    }

    private func write(_ plan: BackupImportPlan, _ archive: BackupArchive, staging: URL, journal: inout ImportJournal) async throws {
        try willPerform(.extract)
        try requireSpace(for: archive)
        for path in archive.manifest.entries.map(\.path) where ["extensions/", "extension-data/", "website-data/"].contains(where: path.hasPrefix) {
            try archive.reader.extract(path, to: staging.appendingPathComponent(path))
        }

        try willPerform(.subscriptions)
        for var subscription in archive.subscriptions where !plan.reused.contains(subscription.id) {
            let old = subscription.id
            let inline = BackupPath.inlineSubscription(old)
            let file = InlineSubscription.fileURL(for: plan.id(old), in: workspace.root)
            if archive.reader.has(inline) {
                try PrivateFile.createDirectory(at: InlineSubscription.directory(in: workspace.root))
                try PrivateFile.write(archive.reader.data(inline), to: file)
                subscription.url = file
            } else if subscription.url.isFileURL, subscription.url.deletingLastPathComponent().lastPathComponent == InlineSubscription.directoryName {
                // The file was missing when the backup was made; the path is one of the other Mac.
                subscription.url = file
            }
            try workspace.subscriptions.insert(Subscription(id: plan.id(old), name: subscription.name, url: subscription.url, createdAt: subscription.createdAt,
                                                            updatedAt: subscription.updatedAt, nodes: subscription.nodes))
        }

        try willPerform(.groups)
        for group in archive.groups where !plan.reused.contains(group.id) {
            var imported = ProfileGroup(id: plan.id(group.id), name: group.name)
            imported.colorName = group.colorName
            try workspace.profileGroups.insert(imported)
        }

        try willPerform(.proxies)
        for proxy in archive.proxies where !plan.reused.contains(proxy.id) {
            let imported = ProxySettings(id: plan.id(proxy.id), name: proxy.name, kind: proxy.kind, host: proxy.host, port: proxy.port,
                                         username: proxy.username, upstream: Self.remapped(proxy.upstream, plan.ids))
            if let password = archive.passwords[proxy.id] { try credentials.setPassword(password, forKey: imported.credentialKey) }
            // Not `insertProxy`: a backup may hold a chain whose first hop had already been deleted. It is refused when used.
            try workspace.proxies.insert(imported)
        }

        try willPerform(.scripts)
        try importScripts(plan, archive)
        try willPerform(.extensions)
        try importExtensions(plan, archive, staging: staging)

        try willPerform(.history)
        for profile in archive.profiles where archive.reader.has(BackupPath.history(profile.id)) {
            guard var history = try? JSONDecoder().decode(HistoryDocument.self, from: archive.reader.data(BackupPath.history(profile.id))) else { continue }
            history.entries.removeAll { !BrowsingHistoryStore.isRecordable($0.url) }
            history.lastSessionTabURLs.removeAll { !BrowsingHistoryStore.isRecordable($0) }
            try PrivateFile.createDirectory(at: workspace.historyDirectory)
            try PrivateFile.write(JSONEncoder().encode(history), to: workspace.historyURL(for: plan.id(profile.id)))
        }

        try willPerform(.bookmarks)
        for profile in archive.profiles {
            guard let nodes = archive.bookmarks[profile.id], !nodes.isEmpty else { continue }
            try workspace.bookmarks.edit(.profile(plan.id(profile.id))) { $0 = BookmarkTree(nodes) }
        }

        try willPerform(.startPage)
        if plan.replacesStartPage, let settings = archive.startPage { try PrivateFile.write(JSONEncoder().encode(settings), to: startPageURL) }

        try willPerform(.websiteData)
        for profile in archive.profiles {
            let new = plan.id(profile.id)
            for record in archive.extensions {
                let folder = staging.appendingPathComponent(BackupPath.extensionData(profile.id, record.id))
                guard FileManager.default.fileExists(atPath: folder.path) else { continue }
                try websiteData.importExtensionData(from: folder, plan.id(record.id), for: new)
            }
            let folder = staging.appendingPathComponent(BackupPath.websiteData(profile.id))
            if FileManager.default.fileExists(atPath: folder.path) { try await websiteData.importWebsiteData(from: folder, for: new) }
        }

        try willPerform(.sharedBookmarks)
        try mergeSharedBookmarks(archive.sharedBookmarks, journal: &journal)

        try willPerform(.profiles)
        try Task.checkCancellation()
        let profiles = try archive.profiles.map { try Self.remapped($0, plan) }
        for profile in profiles { try profile.validate() }
        try workspace.profiles.mutateAll { $0 += profiles }
    }

    /// The one thing an import adds to that others may be changing right now. The journal gets the IDs of the additions
    /// before they are saved, so that undoing removes exactly those and keeps what a browser window added since.
    private func mergeSharedBookmarks(_ nodes: [BookmarkNode], journal: inout ImportJournal) throws {
        guard !nodes.isEmpty else { return }
        var updated = journal
        try workspace.bookmarks.edit(.shared) { tree in
            let before = Self.ids(in: tree)
            try tree.merge(nodes)
            updated.sharedBookmarks = Array(Self.ids(in: tree).subtracting(before))
            try PrivateFile.write(JSONEncoder().encode(updated), to: journalURL)
        }
        journal = updated
    }

    private static func ids(in tree: BookmarkTree) -> Set<UUID> {
        var ids = Set<UUID>()
        tree.forEach { node, _ in ids.insert(node.id) }
        return ids
    }

    /// Without `ids`, except for folders in which somebody has put something else.
    private static func removing(_ ids: Set<UUID>, from nodes: [BookmarkNode]) -> [BookmarkNode] {
        nodes.compactMap { node in
            var node = node
            node.children = removing(ids, from: node.children)
            return ids.contains(node.id) && node.children.isEmpty ? nil : node
        }
    }

    private func requireSpace(for archive: BackupArchive) throws {
        let needed = archive.manifest.entries.reduce(0) { $0 + $1.size }
        let values = try workspace.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        // Once in the staging folder and once in its place. Some volumes cannot say how much is free and report 0.
        if let free = values.volumeAvailableCapacityForImportantUsage, free > 0, free / 2 < Int64(needed) { throw BackupError.notEnoughSpace }
    }

    private func importScripts(_ plan: BackupImportPlan, _ archive: BackupArchive) throws {
        guard !archive.scripts.isEmpty else { return }
        let store = JSONDocumentStore<SafarierUserScriptRecord>(fileURL: workspace.userScriptsStoreURL)
        try PrivateFile.createDirectory(at: workspace.userScriptsDirectory, closing: false)
        for script in archive.scripts {
            let id = plan.id(script.id)
            if !plan.reused.contains(script.id) {
                let source = try archive.source(of: script)
                let address = script.sourceURL.flatMap { URL(string: $0) }.flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0.absoluteString : nil }
                try PrivateFile.write(Data(source.utf8), to: workspace.userScriptFileURL(for: id))
                try store.save(store.load() + [SafarierUserScriptRecord(
                    // What it may do comes from the source, not from what the backup says about it.
                    id: id, metadata: UserScriptParser.parse(source, fallbackName: script.name),
                    disabledProfileIDs: plan.isRestore && script.isForAllProfiles ? Set(archive.profiles.map(\.id)).subtracting(script.profiles).mapSet(plan.id) : [],
                    // Only for a restored workspace. Anywhere else it would start to run in environments that already exist.
                    enabledForAllProfiles: plan.isRestore && script.isForAllProfiles, sourceURL: address
                )])
            }
            for profile in script.profiles {
                let new = plan.id(profile)
                try workspace.enableUserScript(id, for: new)
                let path = BackupPath.scriptValues(profile, script.id)
                guard archive.reader.has(path) else { continue }
                let file = workspace.userScriptStorageDirectory.appendingPathComponent(new.uuidString, isDirectory: true).appendingPathComponent("\(id.uuidString).json")
                try PrivateFile.createDirectory(at: file.deletingLastPathComponent())
                try PrivateFile.write(archive.reader.data(path), to: file)
            }
        }
    }

    /// Puts the extensions on the list of each environment, but without a consent. `isExtensionEnabled` is false until the
    /// user has seen the permissions on this Mac and agreed.
    private func importExtensions(_ plan: BackupImportPlan, _ archive: BackupArchive, staging: URL) throws {
        guard !archive.extensions.isEmpty else { return }
        for record in archive.extensions where !plan.reused.contains(record.id) {
            try workspace.importExtension(from: staging.appendingPathComponent(BackupPath.extensionFiles(record.id), isDirectory: true), as: plan.id(record.id))
        }
        try extensionRepository.mutateAll { records in
            for record in archive.extensions {
                guard let index = records.firstIndex(where: { $0.id == plan.id(record.id) }) else { throw WorkspaceError.extensionNotFound(plan.id(record.id)) }
                for profile in record.profiles {
                    records[index].enabledProfileIDs.insert(plan.id(profile))
                    records[index].consents.removeValue(forKey: plan.id(profile).uuidString)
                }
            }
        }
    }

    private var extensionRepository: RecordRepository<SafarierExtensionRecord> {
        RecordRepository(store: JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL))
    }

    // MARK: - Undo

    private var journalURL: URL { workspace.root.appendingPathComponent(ImportJournal.fileName) }

    /// Whether an import was cut off, for example because the Mac lost power.
    public var hasInterruptedImport: Bool { FileManager.default.fileExists(atPath: journalURL.path) }

    /// Removes what an interrupted import left behind. Does nothing while an import is running.
    public func recoverInterruptedImport() async throws {
        guard hasInterruptedImport else { return }
        let lock: BackupLock
        do { lock = try BackupLock(workspace) } catch BackupError.importInProgress { return }
        defer { withExtendedLifetime(lock) {} }
        try await rollBackInterruptedImport()
    }

    private func rollBackInterruptedImport() async throws {
        guard hasInterruptedImport else { return }
        try await rollBack(JSONDecoder().decode(ImportJournal.self, from: Data(contentsOf: journalURL)))
    }

    /// An import only adds things under IDs the journal names, so this removes those and touches nothing else. Steps that
    /// were not reached have nothing to remove. The journal goes last: if something fails, the next start tries again.
    private func rollBack(_ journal: ImportJournal) async throws {
        // The environments are written in one step at the end. If they are there, the import was complete.
        if try workspace.profiles.all().contains(where: { journal.profiles.contains($0.id) }) {
            try FileManager.default.removeItem(at: journalURL)
            return
        }
        let proxies = Set(journal.proxies), subscriptions = Set(journal.subscriptions), groups = Set(journal.groups)
        if try workspace.proxies.all().contains(where: { proxies.contains($0.id) }) {
            try workspace.proxies.mutateAll { $0.removeAll { proxies.contains($0.id) } }
        }
        for id in journal.proxies { try credentials.removePassword(forKey: "proxy." + id.uuidString) }
        if try workspace.subscriptions.all().contains(where: { subscriptions.contains($0.id) }) {
            try workspace.subscriptions.mutateAll { $0.removeAll { subscriptions.contains($0.id) } }
        }
        for id in journal.subscriptions { try? FileManager.default.removeItem(at: InlineSubscription.fileURL(for: id, in: workspace.root)) }
        let groupRepository = workspace.profileGroups
        if try groupRepository.all().contains(where: { groups.contains($0.id) }) {
            try groupRepository.mutateAll { $0.removeAll { groups.contains($0.id) } }
        }
        for id in journal.scripts {
            if try workspace.userScriptRecords().contains(where: { $0.id == id }) { try workspace.removeUserScript(id.uuidString) }
            try? FileManager.default.removeItem(at: workspace.userScriptFileURL(for: id))
        }
        let scripts = try workspace.userScriptRecords()
        for profile in journal.profiles {
            for script in scripts where script.enabledProfileIDs.contains(profile) { try workspace.disableUserScript(script.id, for: profile) }
        }
        for id in journal.extensions {
            if try workspace.extensionRecords().contains(where: { $0.id == id }) { try workspace.removeExtension(id: id) }
            try? FileManager.default.removeItem(at: workspace.extensionsDirectory.appendingPathComponent(id.uuidString, isDirectory: true))
        }
        let isListed = try workspace.extensionRecords().contains { !$0.enabledProfileIDs.isDisjoint(with: journal.profiles) }
        for profile in journal.profiles {
            if isListed { try workspace.forgetExtensions(for: profile) }
            workspace.removeRunnerArtifacts(for: profile)
            try await websiteData.removeData(for: profile)
        }
        let shared = Set(journal.sharedBookmarks ?? [])
        if !shared.isEmpty { try workspace.bookmarks.edit(.shared) { $0 = BookmarkTree(Self.removing(shared, from: $0.nodes)) } }
        try journal.startPage?.restore(to: startPageURL)
        try FileManager.default.removeItem(at: journalURL)
    }
}

/// What an import is about to add, written before it starts.
struct ImportJournal: Codable {
    static let fileName = "import-journal.json"

    struct StartPage: Codable {
        /// `nil`: there was none.
        var previous: Data?

        init(url: URL) throws {
            previous = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        }

        func restore(to url: URL) throws {
            if let previous {
                try PrivateFile.write(previous, to: url)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    var profiles: [UUID]
    var proxies: [UUID]
    var subscriptions: [UUID]
    var groups: [UUID]
    var scripts: [UUID]
    var extensions: [UUID]
    /// IDs of the additions, known only when they are made.
    var sharedBookmarks: [UUID]?
    var startPage: StartPage?

    init(plan: BackupImportPlan, archive: BackupArchive, startPage: StartPage?) {
        func new(_ ids: [UUID]) -> [UUID] { ids.filter { !plan.reused.contains($0) }.map(plan.id) }
        profiles = new(archive.profiles.map(\.id))
        proxies = new(archive.proxies.map(\.id))
        subscriptions = new(archive.subscriptions.map(\.id))
        groups = new(archive.groups.map(\.id))
        scripts = new(archive.scripts.map(\.id))
        extensions = new(archive.extensions.map(\.id))
        self.startPage = startPage
    }
}

private extension Set {
    func mapSet<T: Hashable>(_ transform: (Element) -> T) -> Set<T> { Set<T>(map(transform)) }
}

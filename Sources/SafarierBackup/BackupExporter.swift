import Foundation
import SafarierCore
import SafarierNetwork

public struct BackupOptions: Sendable {
    /// `nil`: every environment.
    public var profileIDs: [UUID]?
    /// `nil`: not encrypted, and then without anything that is or may contain a credential.
    public var passphrase: String?
    /// Passwords of the proxies from the Keychain.
    public var includesPasswords: Bool
    /// Cookies, local storage and IndexedDB: whoever has them is signed in.
    public var includesWebsiteData: Bool
    var iterations = ChunkSealer.defaultIterations

    public init(profileIDs: [UUID]? = nil, passphrase: String?, includesPasswords: Bool = false, includesWebsiteData: Bool = false) {
        self.profileIDs = profileIDs
        self.passphrase = passphrase
        self.includesPasswords = includesPasswords
        self.includesWebsiteData = includesWebsiteData
    }
}

public struct BackupExporter: Sendable {
    let workspace: SafarierWorkspace
    let credentials: any CredentialStore
    let websiteData: any WebsiteDataTransferring

    public init(workspace: SafarierWorkspace, credentials: any CredentialStore = KeychainCredentialStore(), websiteData: any WebsiteDataTransferring = WebKitWebsiteData()) {
        self.workspace = workspace
        self.credentials = credentials
        self.websiteData = websiteData
    }

    @discardableResult
    public func export(to destination: URL, options: BackupOptions, replacing: Bool = false) async throws -> BackupManifest {
        if let passphrase = options.passphrase {
            try BackupPassphrase.check(passphrase)
        } else if options.includesPasswords || options.includesWebsiteData {
            throw BackupError.secretsNeedEncryption
        }
        if !replacing, FileManager.default.fileExists(atPath: destination.path) { throw BackupError.fileExists(destination.lastPathComponent) }
        let lock = try BackupLock(workspace)
        let staging = try StagingFolder(in: workspace)
        defer {
            staging.remove()
            withExtendedLifetime(lock) {}
        }
        var collector = Collector(workspace: workspace, credentials: credentials, options: options, folder: staging.url)
        try collector.collectRecords()
        for profile in collector.profiles where profile.mode == .persistent && options.passphrase != nil {
            try await collectStorage(of: profile, into: &collector, options: options)
        }
        collector.finishNotes()
        return try BackupWriter(passphrase: options.passphrase, iterations: options.iterations)
            .write(collector.sources, manifest: collector.manifest, to: destination, replacing: replacing)
    }

    /// Everything the running browser writes to at any time. The lock keeps the environment from starting meanwhile; it is
    /// held only while the files are copied, which takes a moment, and a start in that moment waits.
    private func collectStorage(of profile: Profile, into collector: inout Collector, options: BackupOptions) async throws {
        let extensions = collector.extensions.filter { $0.profiles.contains(profile.id) }
        guard options.includesWebsiteData || !extensions.isEmpty else { return }
        let lock: ProfileLock
        do {
            lock = try await acquireLock(profile.id)
        } catch ProfileLockError.alreadyRunning {
            guard !options.includesWebsiteData else { throw BackupError.environmentRunning([profile.name]) }
            collector.skippedExtensionData.append(profile.name)
            return
        }
        defer { lock.release() }
        for record in extensions {
            let path = BackupPath.extensionData(profile.id, record.id)
            if try websiteData.exportExtensionData(record.id, for: profile.id, to: collector.folder.appendingPathComponent(path)) {
                try collector.addFolder(path)
            }
        }
        if options.includesWebsiteData {
            let path = BackupPath.websiteData(profile.id)
            let folder = collector.folder.appendingPathComponent(path)
            if try await !websiteData.exportWebsiteData(for: profile.id, to: folder) { collector.withoutWebsiteFiles.append(profile.name) }
            if FileManager.default.fileExists(atPath: folder.path) { try collector.addFolder(path) }
        }
    }

    /// The manager takes the lock of idle environments as well, for an instant, to stop what a crashed browser left behind.
    /// That does not mean that the environment is running.
    private func acquireLock(_ id: UUID) async throws -> ProfileLock {
        for attempt in 0... {
            do {
                return try ProfileLock.acquire(profileID: id, in: workspace.locksDirectory, purpose: .cleanup)
            } catch ProfileLockError.alreadyRunning {
                // The first attempts also cover an owner that has not written down yet what it is.
                let isRunning = ProfileLock.isHeldByRunner(profileID: id, in: workspace.locksDirectory)
                guard attempt < 3 || (!isRunning && attempt < 200) else { throw ProfileLockError.alreadyRunning(id) }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        throw ProfileLockError.alreadyRunning(id)
    }

    /// Copies what belongs to the chosen environments into the staging folder.
    private struct Collector {
        let workspace: SafarierWorkspace
        let credentials: any CredentialStore
        let options: BackupOptions
        let folder: URL
        var sources: [BackupWriter.Source] = []
        var profiles: [Profile] = []
        var extensions: [BackupExtension] = []
        var skippedExtensionData: [String] = []
        var withoutWebsiteFiles: [String] = []
        var filter = CredentialFilter()
        var manifest: BackupManifest

        init(workspace: SafarierWorkspace, credentials: any CredentialStore, options: BackupOptions, folder: URL) {
            self.workspace = workspace
            self.credentials = credentials
            self.options = options
            self.folder = folder
            let system = ProcessInfo.processInfo.operatingSystemVersion
            manifest = BackupManifest(
                createdAt: Date(), appVersion: BackupManifest.currentAppVersion,
                systemVersion: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
                containsPasswords: options.includesPasswords, containsWebsiteData: options.includesWebsiteData,
                isCredentialFree: options.passphrase == nil, notes: [], requiredFeatures: [], entries: []
            )
        }

        private var isCredentialFree: Bool { options.passphrase == nil }

        mutating func add(_ data: Data, _ path: String) throws {
            let file = folder.appendingPathComponent(path)
            try PrivateFile.createDirectory(at: file.deletingLastPathComponent(), closing: false)
            try PrivateFile.create(file, contents: data)
            sources.append(BackupWriter.Source(path: path, file: file))
        }

        /// A folder that has been copied to its place in the staging folder.
        mutating func addFolder(_ path: String) throws {
            for file in try FileTree.files(in: folder.appendingPathComponent(path)) {
                sources.append(BackupWriter.Source(path: path + "/" + file.name, file: file.url))
            }
        }

        private mutating func add<Record: ValidatableRecord>(_ records: [Record], _ path: String, filtered: (Record) throws -> JSONTree) throws {
            guard !records.isEmpty else { return }
            // The document as the app stores it, with its version: records of a later version are recognized by that.
            let document = try JSONDocumentStore<Record>.encode(records)
            guard isCredentialFree else { return try add(document, path) }
            let tree = try JSONDecoder().decode(JSONTree.self, from: document)
            try add(JSONEncoder().encode(tree.mappingRecords(records.map(filtered))), path)
        }

        mutating func collectRecords() throws {
            let all = try workspace.profiles.all()
            if let ids = options.profileIDs {
                profiles = all.filter { ids.contains($0.id) }
                guard Set(ids).isSubset(of: all.map(\.id)) else { throw BackupError.nothingToExport }
            } else {
                profiles = all
            }
            guard !profiles.isEmpty else { throw BackupError.nothingToExport }

            // What the environments use, and what that uses.
            let allProxies = try workspace.proxies.all()
            var proxyIDs = Set(profiles.compactMap(\.proxyID))
            proxyIDs.formUnion(allProxies.filter { proxyIDs.contains($0.id) }.compactMap { $0.upstream?.proxyID })
            let proxies = allProxies.filter { proxyIDs.contains($0.id) }
            let subscriptionIDs = Set(profiles.compactMap(\.subscriptionID) + proxies.compactMap { $0.upstream?.subscriptionID })
            let subscriptions = try workspace.subscriptions.all().filter { subscriptionIDs.contains($0.id) }
            // A backup that cannot be imported would be found out about too late.
            for profile in profiles { do { try profile.validate() } catch { throw BackupError.invalidRecord(profile.name) } }
            for proxy in proxies { do { try proxy.validate() } catch { throw BackupError.invalidRecord(proxy.name) } }
            for subscription in subscriptions { do { try subscription.validate() } catch { throw BackupError.invalidRecord(subscription.name) } }

            var filter = self.filter
            try add(profiles, BackupPath.profiles) { try filter.profile($0) }
            try add(proxies, BackupPath.proxies) { try filter.proxy($0) }
            try add(subscriptions, BackupPath.subscriptions) { try filter.subscription($0) }

            let groupIDs = Set(profiles.compactMap(\.groupID))
            let groups = try workspace.profileGroups.all().filter { groupIDs.contains($0.id) }
            try add(groups, BackupPath.groups) { try JSONTree(encoding: $0).keeping(CredentialFilter.groupFields) }

            // Read through the store, which refuses a damaged file: a backup without the bookmarks must not look complete.
            try add(workspace.bookmarks.tree(.shared).nodes, BackupPath.sharedBookmarks) { try filter.bookmark($0, owner: L10n.text("共享书签")) }
            for profile in profiles where profile.mode == .persistent {
                try add(workspace.bookmarks.tree(.profile(profile.id)).nodes, BackupPath.bookmarks(profile.id)) { try filter.bookmark($0, owner: profile.name) }
            }

            if let data = try? Data(contentsOf: workspace.root.appendingPathComponent(StartPageStore.fileName)),
               let settings = try? JSONDecoder().decode(StartPageSettings.self, from: data) {
                try add(JSONEncoder().encode(isCredentialFree ? filter.startPage(settings) : settings), BackupPath.startPage)
            }
            self.filter = filter
            if !isCredentialFree {
                try collectSubscriptionFiles(subscriptions)
                try collectPasswords(proxies)
                try collectHistory()
                try collectScripts()
                try collectExtensions()
            } else if try hasUncheckedContent() {
                manifest.notes.append(BackupNote(.contentLeftOut))
            }
        }

        private func hasUncheckedContent() throws -> Bool {
            let ids = Set(profiles.map(\.id))
            return try profiles.contains { profile in
                !profile.notes.isEmpty || FileManager.default.fileExists(atPath: workspace.historyURL(for: profile.id).path)
            } || workspace.extensionRecords().contains { !$0.enabledProfileIDs.isDisjoint(with: ids) }
                || workspace.userScriptRecords().contains { script in ids.contains { script.isEnabled(for: $0) } }
        }

        private mutating func collectSubscriptionFiles(_ subscriptions: [Subscription]) throws {
            var external: [String] = []
            for subscription in subscriptions where subscription.url.isFileURL {
                guard InlineSubscription.isInline(subscription.url, in: workspace.root) else { external.append(subscription.name); continue }
                // Without the file the nodes that were read from it are still there.
                guard let text = try? BoundedFile.read(subscription.url, megabytes: 16) else { continue }
                try add(text, BackupPath.inlineSubscription(subscription.id))
            }
            if !external.isEmpty { manifest.notes.append(BackupNote(.localFileSubscription, external)) }
        }

        private mutating func collectPasswords(_ proxies: [ProxySettings]) throws {
            let withLogin = proxies.filter { $0.username?.isEmpty == false }
            guard options.includesPasswords else {
                if !withLogin.isEmpty { manifest.notes.append(BackupNote(.passwordsNotIncluded, withLogin.map(\.name))) }
                return
            }
            var passwords: [String: String] = [:]
            var missing: [String] = []
            for proxy in withLogin {
                if let password = try credentials.password(forKey: proxy.credentialKey) { passwords[proxy.id.uuidString] = password } else { missing.append(proxy.name) }
            }
            if !passwords.isEmpty { try add(JSONEncoder().encode(passwords), BackupPath.passwords) }
            if !missing.isEmpty { manifest.notes.append(BackupNote(.passwordsNotIncluded, missing)) }
        }

        /// Temporary environments keep nothing, and what an earlier version left on disk for them is not brought back.
        private mutating func collectHistory() throws {
            for profile in profiles where profile.mode == .persistent {
                guard let data = try? Data(contentsOf: workspace.historyURL(for: profile.id)),
                      (try? JSONDecoder().decode(HistoryDocument.self, from: data)) != nil else { continue }
                try add(data, BackupPath.history(profile.id))
            }
        }

        private mutating func collectScripts() throws {
            var scripts: [BackupScript] = []
            for record in try workspace.userScriptRecords() {
                let users = profiles.filter { record.isEnabled(for: $0.id) }
                guard !users.isEmpty, let source = try? workspace.userScriptSource(for: record.id) else { continue }
                scripts.append(BackupScript(id: record.id, name: record.name, sourceURL: record.sourceURL, profiles: users.map(\.id), isForAllProfiles: record.enabledForAllProfiles))
                try add(Data(source.utf8), BackupPath.script(record.id))
                // Only the values. Which hosts the user allowed the script to reach is asked again.
                for profile in users where profile.mode == .persistent {
                    let values = UserScriptValueStore(baseDirectory: workspace.userScriptStorageDirectory).allValues(profileID: profile.id, scriptID: record.id)
                    guard !values.isEmpty else { continue }
                    try add(JSONSerialization.data(withJSONObject: values), BackupPath.scriptValues(profile.id, record.id))
                }
            }
            if !scripts.isEmpty { try add(JSONEncoder().encode(RecordList(records: scripts)), BackupPath.scripts) }
        }

        private mutating func collectExtensions() throws {
            for record in try workspace.extensionRecords() {
                let users = profiles.filter { record.enabledProfileIDs.contains($0.id) }
                let source = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
                guard !users.isEmpty, FileManager.default.fileExists(atPath: source.appendingPathComponent("manifest.json").path) else { continue }
                let path = BackupPath.extensionFiles(record.id)
                try FileTree.copy(source, to: folder.appendingPathComponent(path)) { $0 == ".DS_Store" }
                try addFolder(path)
                extensions.append(BackupExtension(id: record.id, name: record.name, version: record.version, profiles: users.map(\.id)))
            }
            if !extensions.isEmpty { try add(JSONEncoder().encode(RecordList(records: extensions)), BackupPath.extensions) }
        }

        mutating func finishNotes() {
            let pinned = profiles.filter { $0.localNetworkInterface != nil }.map(\.name)
            let found: [(BackupNote.Code, [String])] = [
                (.credentialsRemoved, filter.incomplete), (.addressesShortened, filter.shortened),
                (.extensionDataSkipped, skippedExtensionData), (.websiteFilesNotFound, withoutWebsiteFiles), (.networkPinned, pinned),
            ]
            for (code, names) in found where !names.isEmpty {
                manifest.notes.append(BackupNote(code, names))
            }
        }
    }
}

private extension JSONTree {
    /// A stored document with other records.
    func mappingRecords(_ records: [JSONTree]) -> JSONTree { mapping("records") { _ in .array(records) } }
}

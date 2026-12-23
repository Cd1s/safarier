import CryptoKit
import XCTest
import SafarierCore
import SafarierNetwork
@testable import SafarierBackup

let testPassphrase = "correct horse battery"

func temporaryFolder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("backup-tests-\(UUID().uuidString)", isDirectory: true)
}

extension BackupOptions {
    /// With a key derivation that does not slow the tests down.
    static func quick(_ profileIDs: [UUID]? = nil, passwords: Bool = false, websiteData: Bool = false) -> BackupOptions {
        var options = BackupOptions(profileIDs: profileIDs, passphrase: testPassphrase, includesPasswords: passwords, includesWebsiteData: websiteData)
        options.iterations = 1000
        return options
    }
}

extension BackupManifest {
    static func empty() -> BackupManifest {
        BackupManifest(createdAt: Date(), appVersion: nil, systemVersion: "15.0.0", containsPasswords: false, containsWebsiteData: false,
                       isCredentialFree: true, notes: [], requiredFeatures: [], entries: [])
    }
}

/// Writes files that Safarier itself would never write.
enum RawBackup {
    static func plain(_ entries: [(path: String, data: Data)], change: (inout BackupManifest) -> Void = { _ in }) throws -> Data {
        var manifest = BackupManifest.empty()
        manifest.entries = entries.map { .init(path: $0.path, size: $0.data.count, checksum: SHA256.hash(data: $0.data).hexadecimal) }
        change(&manifest)
        return try container(manifest: JSONEncoder().encode(manifest), body: entries.reduce(into: Data()) { $0.append($1.data) })
    }

    static func container(manifest: Data, body: Data, header: Data = Data("{}".utf8), version: UInt16 = BackupContainer.version) -> Data {
        let preamble = BackupContainer.magic + BackupContainer.bytes(version) + BackupContainer.bytes(UInt32(header.count)) + header
        return preamble + Data(SHA256.hash(data: preamble)) + BackupContainer.bytes(UInt32(manifest.count)) + manifest
            + Data(SHA256.hash(data: manifest)) + body
    }
}

/// Keeps "website data" in a folder of the test.
struct FakeWebsiteData: WebsiteDataTransferring {
    let root: URL

    nonisolated init(root: URL) { self.root = root }

    nonisolated func file(_ profile: UUID, _ name: String = "session") -> URL { root.appendingPathComponent(profile.uuidString).appendingPathComponent(name) }

    nonisolated func set(_ text: String, _ profile: UUID, _ name: String = "session") throws {
        try PrivateFile.createDirectory(at: file(profile, name).deletingLastPathComponent())
        try PrivateFile.write(Data(text.utf8), to: file(profile, name))
    }

    nonisolated func text(_ profile: UUID, _ name: String = "session") -> String? { try? String(contentsOf: file(profile, name), encoding: .utf8) }

    func hasData(for profileID: UUID) async -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(profileID.uuidString).path) }

    func exportWebsiteData(for profileID: UUID, to folder: URL) async throws -> Bool {
        guard let data = try? Data(contentsOf: file(profileID)) else { return true }
        try PrivateFile.createDirectory(at: folder)
        try PrivateFile.create(folder.appendingPathComponent("session"), contents: data)
        return true
    }

    func importWebsiteData(from folder: URL, for profileID: UUID) async throws {
        try set(String(contentsOf: folder.appendingPathComponent("session"), encoding: .utf8), profileID)
    }

    nonisolated func exportExtensionData(_ extensionID: UUID, for profileID: UUID, to folder: URL) throws -> Bool {
        guard let data = try? Data(contentsOf: file(profileID, extensionID.uuidString)) else { return false }
        try PrivateFile.createDirectory(at: folder)
        try PrivateFile.create(folder.appendingPathComponent("storage"), contents: data)
        return true
    }

    nonisolated func importExtensionData(from folder: URL, _ extensionID: UUID, for profileID: UUID) throws {
        try set(String(contentsOf: folder.appendingPathComponent("storage"), encoding: .utf8), profileID, extensionID.uuidString)
    }

    func removeData(for profileID: UUID) async throws { try? FileManager.default.removeItem(at: root.appendingPathComponent(profileID.uuidString)) }
}

/// One Mac: a workspace, a Keychain and website data.
struct TestMac {
    let workspace: SafarierWorkspace
    let credentials = InMemoryCredentialStore()
    let websiteData: FakeWebsiteData
    let folder: URL

    init() throws {
        folder = temporaryFolder()
        workspace = SafarierWorkspace(root: folder.appendingPathComponent("workspace", isDirectory: true))
        websiteData = FakeWebsiteData(root: folder.appendingPathComponent("webkit", isDirectory: true))
        try PrivateFile.createDirectory(at: workspace.root)
    }

    var exporter: BackupExporter { BackupExporter(workspace: workspace, credentials: credentials, websiteData: websiteData) }
    var importer: BackupImporter { BackupImporter(workspace: workspace, credentials: credentials, websiteData: websiteData) }

    @discardableResult
    func importBackup(_ url: URL, passphrase: String? = testPassphrase) async throws -> BackupImportPlan {
        let archive = try BackupArchive(url: url, passphrase: passphrase)
        let plan = try await importer.plan(for: archive)
        try await importer.perform(plan, from: archive)
        return plan
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    /// Everything an import could change. Sets have no order on disk, so records are compared as records.
    struct State: Equatable {
        var profiles: [Profile]
        var proxies: [ProxySettings]
        var subscriptions: [Subscription]
        var groups: [ProfileGroup]
        var sharedBookmarks: [BookmarkNode]
        var extensions: [SafarierExtensionRecord]
        var scripts: [SafarierUserScriptRecord]
        var files: [String: Data]
    }

    func state() throws -> State {
        var files: [String: Data] = [:]
        for (base, name) in [(workspace.root, "workspace"), (websiteData.root, "webkit")] where FileManager.default.fileExists(atPath: base.path) {
            for file in try FileTree.files(in: base, skipping: { $0 == "locks" || $0.hasSuffix(".lock") || $0 == "shared.json" }) {
                let isStore = !file.name.contains("/") && file.name.hasSuffix(".json") && file.name != StartPageStore.fileName && file.name != ImportJournal.fileName
                if !isStore { files[name + "/" + file.name] = try Data(contentsOf: file.url) }
            }
        }
        return State(
            profiles: try workspace.profiles.all(), proxies: try workspace.proxies.all(), subscriptions: try workspace.subscriptions.all(),
            groups: try workspace.profileGroups.all(), sharedBookmarks: try workspace.bookmarks.tree(.shared).nodes, extensions: try workspace.extensionRecords(),
            scripts: try workspace.userScriptRecords(), files: files
        )
    }
}

/// An environment with everything a backup can contain. Every secret is a text that can be searched for.
struct FullEnvironment {
    static let script = """
    // ==UserScript==
    // @name Helper
    // @namespace test
    // @version 1.2
    // @match https://example.com/*
    // @grant GM_setValue
    // ==/UserScript==
    const key = 'SECRET-in-script-source';
    """

    let profile: Profile
    let temporary: Profile
    let exit: ProxySettings
    let entry: ProxySettings
    let remote: Subscription
    let inline: Subscription
    let nodeProfile: Profile
    let customProfile: Profile
    let inlineProfile: Profile
    let scriptID: UUID
    let extensionID: UUID
    let groupID: UUID

    init(on mac: TestMac) throws {
        let workspace = mac.workspace
        let node = SubscriptionNode(name: "Tokyo 1", type: .trojan, server: "SECRET-node.example.com", serverPort: 443, password: "SECRET-node-password", tls: true)
        remote = Subscription(name: "Provider", url: URL(string: "https://user:SECRET-user@sub.example.com/SECRET-path?token=SECRET-token")!, nodes: [node])
        let inlineID = UUID()
        let link = "trojan://SECRET-inline@example.com:443#Osaka"
        let stored = try InlineSubscription.store(link, id: inlineID, in: workspace.root)
        inline = Subscription(id: inlineID, name: "Pasted", url: stored.url, nodes: stored.result.nodes)
        for subscription in [remote, inline] { try workspace.subscriptions.insert(subscription) }

        entry = ProxySettings(name: "Entry", kind: .socks5, host: "entry.example.com", port: 1080, username: "SECRET-entry-user")
        exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "exit.example.com", port: 8080, username: "SECRET-exit-user", upstream: .proxy(entry.id))
        for proxy in [entry, exit] {
            try workspace.proxies.insert(proxy)
            try mac.credentials.setPassword("SECRET-password-\(proxy.name)", forKey: proxy.credentialKey)
        }

        groupID = try workspace.createProfileGroup(name: "Shops", color: .teal).id

        profile = Profile(
            name: "Shop", mode: .persistent, proxyID: exit.id, languages: ["ja-JP"], timeZoneIdentifier: "Asia/Tokyo", notes: "SECRET-note",
            startupTabs: [StartupTab(url: URL(string: "https://example.com/start")!), StartupTab(url: URL(string: "https://example.com/login?key=SECRET-tab")!, isEnabled: false)],
            groupID: groupID, isPinned: true
        )
        inlineProfile = Profile(name: "Links", mode: .persistent, subscriptionID: inline.id, nodeName: "Osaka")
        temporary = Profile(name: "Temporary", mode: .ephemeral)
        nodeProfile = Profile(name: "Node", mode: .persistent, subscriptionID: remote.id, nodeName: "Tokyo 1")
        customProfile = Profile(name: "Custom", mode: .persistent, customOutboundJSON: """
        {"type": "shadowsocks", "server": "custom.example.com", "server_port": 8388, "method": "aes-128-gcm", "password": "SECRET-custom"}
        """)
        for profile in [profile, temporary, nodeProfile, customProfile, inlineProfile] { try workspace.profiles.insert(profile) }

        let secret = URL(string: "https://user:SECRET-bookmark@example.com/page?token=SECRET-query")!
        try workspace.bookmarks.edit(.shared) {
            try $0.insert([BookmarkNode(folder: "Tools", children: [BookmarkNode(title: "Shared", url: URL(string: "https://shared.example.com/")!)]), BookmarkNode(title: "https://SECRET-title", url: secret)])
        }
        try workspace.bookmarks.edit(.profile(profile.id)) { try $0.insert([BookmarkNode(folder: "Own", children: [BookmarkNode(title: "Page", url: secret)])]) }
        // Left over from a time when this environment was not temporary.
        try workspace.bookmarks.edit(.profile(temporary.id)) { try $0.insert([BookmarkNode(title: "Old", url: secret)]) }

        let history = HistoryDocument(version: 1, entries: [BrowsingHistoryEntry(url: URL(string: "https://example.com/SECRET-history")!, title: "Visited", visitedAt: Date(timeIntervalSinceReferenceDate: 1000))],
                                      lastSessionTabURLs: [URL(string: "https://example.com/open")!])
        try PrivateFile.createDirectory(at: workspace.historyDirectory)
        try PrivateFile.write(JSONEncoder().encode(history), to: workspace.historyURL(for: profile.id))

        let script = try workspace.importUserScript(code: Self.script, sourceURL: URL(string: "https://scripts.example.com/helper.user.js?SECRET-source")).record
        scriptID = script.id
        let values = UserScriptValueStore(baseDirectory: workspace.userScriptStorageDirectory)
        for profile in [profile, temporary] {
            try workspace.enableUserScript(script.id, for: profile.id)
            values.setValue("SECRET-value", profileID: profile.id, scriptID: script.id, key: "token")
        }
        try UserScriptConnectStore(baseDirectory: workspace.userScriptStorageDirectory).set(.allow, host: "*", profileID: profile.id, scriptID: script.id)

        let source = mac.folder.appendingPathComponent("extension-\(UUID().uuidString)", isDirectory: true)
        try PrivateFile.createDirectory(at: source.appendingPathComponent("js"))
        try Data(#"{"manifest_version": 3, "name": "Blocker", "version": "2.0", "permissions": ["storage", "tabs"], "host_permissions": ["<all_urls>"]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data("'SECRET-in-extension'".utf8).write(to: source.appendingPathComponent("js/background.js"))
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("js/link.js").path, withDestinationPath: "background.js")
        let record = try workspace.importExtension(from: source)
        extensionID = record.id
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: workspace.extensionPermissions(for: record))

        try mac.websiteData.set("SECRET-session", profile.id)
        try mac.websiteData.set("SECRET-storage", profile.id, record.id.uuidString)

        var startPage = StartPageSettings()
        startPage.hiddenSections = [.suggestions]
        startPage.favorites = [StartPageFavorite(title: "Mail", url: URL(string: "https://mail.example.com/?auth=SECRET-favorite")!, background: "#000000", foreground: "#FFFFFF")]
        try PrivateFile.write(JSONEncoder().encode(startPage), to: workspace.root.appendingPathComponent(StartPageStore.fileName))
    }
}

func assertThrows<T>(_ expected: BackupError, _ body: @autoclosure () throws -> T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertThrowsError(try body(), message, file: file, line: line) { XCTAssertEqual($0 as? BackupError, expected, message, file: file, line: line) }
}

func assertThrowsAsync<T>(_ expected: BackupError, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> T) async {
    do {
        _ = try await body()
        XCTFail("no error", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? BackupError, expected, "\(error)", file: file, line: line)
    }
}

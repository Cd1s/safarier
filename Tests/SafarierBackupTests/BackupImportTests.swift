import XCTest
import SafarierCore
import SafarierNetwork
@testable import SafarierBackup

final class BackupImportTests: XCTestCase {
    private var source: TestMac!
    private var target: TestMac!
    private var environment: FullEnvironment!
    private var file: URL { source.folder.appendingPathComponent("full.safarierbackup") }

    override func setUpWithError() throws {
        source = try TestMac()
        target = try TestMac()
        environment = try FullEnvironment(on: source)
    }

    override func tearDownWithError() throws {
        source.remove()
        target.remove()
    }

    private func imported(_ name: String, on mac: TestMac? = nil) throws -> Profile {
        try XCTUnwrap(try (mac ?? target).workspace.profiles.all().first { $0.name == name })
    }

    /// Gives the target something to lose.
    private func fillTarget() throws {
        let workspace = target.workspace
        let proxy = ProxySettings(name: "Mine", kind: .socks5, host: "mine.example.com", port: 1080)
        try workspace.proxies.insert(proxy)
        let profile = Profile(name: "Shop", mode: .persistent, proxyID: proxy.id, notes: "existing")
        try workspace.profiles.insert(profile)
        try workspace.subscriptions.insert(Subscription(name: "Other", url: URL(string: "https://other.example.com/")!))
        try workspace.createProfileGroup(name: "Work", color: .red)
        try workspace.bookmarks.edit(.shared) {
            try $0.insert([BookmarkNode(folder: "Tools", children: [BookmarkNode(title: "Mine", url: URL(string: "https://mine.example.com/")!)]),
                           BookmarkNode(title: "Already here", url: URL(string: "https://existing.example.com/")!)])
        }
        try workspace.bookmarks.edit(.profile(profile.id)) { try $0.insert([BookmarkNode(title: "Own", url: URL(string: "https://own.example.com/")!)]) }
        let script = try workspace.importUserScript(code: "// ==UserScript==\n// @name Helper\n// @namespace test\n// @version 9\n// ==/UserScript==\n").record
        try workspace.enableUserScript(script.id, for: profile.id)
        let folder = target.folder.appendingPathComponent("extension")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"manifest_version": 3, "name": "Other", "version": "1"}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try workspace.importExtension(from: folder)
        try Data(#"{"favorites": [], "hiddenSections": []}"#.utf8).write(to: workspace.root.appendingPathComponent(StartPageStore.fileName))
        try target.websiteData.set("existing", profile.id)
    }

    // MARK: - Round trip

    func testRestoreOntoAnEmptyWorkspace() async throws {
        let manifest = try await source.exporter.export(to: file, options: .quick(passwords: true, websiteData: true))
        XCTAssertEqual(manifest.notes, [])
        XCTAssertNil(try Data(contentsOf: file).range(of: Data("SECRET".utf8)))
        let plan = try await target.importBackup(file)
        XCTAssertTrue(plan.isRestore)

        let before = try source.state(), after = try target.state()
        XCTAssertEqual(after.profiles, before.profiles, "same IDs, same settings")
        XCTAssertEqual(after.proxies, before.proxies)
        XCTAssertEqual(after.groups, before.groups)
        XCTAssertEqual(after.subscriptions.map(\.nodes), before.subscriptions.map(\.nodes))
        XCTAssertEqual(after.subscriptions[0], environment.remote)
        XCTAssertEqual(after.scripts, before.scripts)
        for name in ["Entry", "Exit"] {
            let proxy = try XCTUnwrap(after.proxies.first { $0.name == name })
            XCTAssertEqual(try target.credentials.password(forKey: proxy.credentialKey), "SECRET-password-\(name)")
        }
        let id = environment.profile.id
        for path in [
            "workspace/history/\(id.uuidString).json", "workspace/bookmarks/\(id.uuidString).json", "workspace/start-page.json", "workspace/subscriptions-inline/\(environment.inline.id.uuidString).txt",
            "workspace/userscripts/\(environment.scriptID.uuidString).user.js", "workspace/extensions/\(environment.extensionID.uuidString)/js/background.js",
            "workspace/userscript-storage/\(id.uuidString)/\(environment.scriptID.uuidString).json", "webkit/\(id.uuidString)/session",
            "webkit/\(id.uuidString)/\(environment.extensionID.uuidString)",
        ] {
            XCTAssertNotNil(after.files[path], path)
            if path.hasSuffix("json") { continue }
            XCTAssertEqual(after.files[path], before.files[path], path)
        }
        XCTAssertEqual(after.subscriptions[1].url, InlineSubscription.fileURL(for: environment.inline.id, in: target.workspace.root), "the path is one of this Mac")
        XCTAssertEqual(after.files["workspace/extensions/\(environment.extensionID.uuidString)/js/link.js"], Data("'SECRET-in-extension'".utf8), "a link became a file")
        XCTAssertEqual(target.websiteData.text(id), "SECRET-session")
        XCTAssertFalse(target.importer.hasInterruptedImport)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.workspace.root.path).filter { $0.hasPrefix(".") }, [])
    }

    /// The consent belongs to one Mac and one environment, and so do the hosts a userscript may reach.
    func testConsentsAreNeverImported() async throws {
        XCTAssertTrue(source.workspace.isExtensionEnabled(try source.workspace.extensionRecords()[0], for: environment.profile.id))
        try await source.exporter.export(to: file, options: .quick())
        let plan = try await target.importBackup(file)
        XCTAssertEqual(plan.environments.first { $0.name == "Shop" }?.extensionsToConfirm, ["Blocker"])

        let record = try XCTUnwrap(target.workspace.extensionRecords().first)
        XCTAssertEqual(record.consents, [:])
        XCTAssertEqual(record.enabledProfileIDs, [environment.profile.id], "waits for the user")
        XCTAssertEqual(try target.workspace.enabledExtensions(for: environment.profile.id), [])
        let decisions = UserScriptConnectStore(baseDirectory: target.workspace.userScriptStorageDirectory).decisions(profileID: environment.profile.id, scriptID: environment.scriptID)
        XCTAssertEqual(decisions, [:])
        XCTAssertFalse(try BackupReader(url: file, passphrase: testPassphrase).data(BackupPath.extensions).contains(Data("consent".utf8)))
    }

    /// A backup that claims a consent anyway, or whose IDs are those of an extension that was confirmed on this Mac.
    func testAForgedConsentHasNoEffect() async throws {
        try await source.exporter.export(to: file, options: .quick())
        try await target.importBackup(file)
        let record = try XCTUnwrap(target.workspace.extensionRecords().first)
        try target.workspace.enableExtension(record.id, for: environment.profile.id, consentedTo: target.workspace.extensionPermissions(for: record))

        try await target.importBackup(file)
        let copy = try XCTUnwrap(target.workspace.profiles.all().first { $0.name.hasPrefix("Shop") && $0.id != environment.profile.id })
        let records = try target.workspace.extensionRecords()
        XCTAssertEqual(records.count, 1, "the installed one is used")
        XCTAssertTrue(target.workspace.isExtensionEnabled(records[0], for: environment.profile.id), "the existing consent stays")
        XCTAssertFalse(target.workspace.isExtensionEnabled(records[0], for: copy.id))
    }

    func testTemporaryEnvironmentsLeaveNothingInABackup() async throws {
        try await source.exporter.export(to: file, options: .quick([environment.temporary.id], websiteData: true))
        let reader = try BackupReader(url: file, passphrase: testPassphrase)
        XCTAssertTrue(reader.has(BackupPath.script(environment.scriptID)))
        XCTAssertEqual(reader.manifest.entries.map(\.path).filter { $0.contains(environment.temporary.id.uuidString) }, [])
    }

    func testOnlyWhatTheChosenEnvironmentsUseIsExported() async throws {
        try await source.exporter.export(to: file, options: .quick([environment.nodeProfile.id], passwords: true))
        let archive = try BackupArchive(url: file, passphrase: testPassphrase)
        XCTAssertEqual(archive.profiles.map(\.name), ["Node"])
        XCTAssertEqual(archive.subscriptions.map(\.name), ["Provider"])
        XCTAssertEqual(archive.proxies, [])
        XCTAssertEqual(archive.passwords, [:])
        XCTAssertEqual(archive.scripts, [])
        XCTAssertEqual(archive.extensions, [])
    }

    func testPasswordsAndWebsiteDataAreOffByDefault() async throws {
        let manifest = try await source.exporter.export(to: file, options: .quick())
        XCTAssertEqual(manifest.notes, [BackupNote(.passwordsNotIncluded, ["Entry", "Exit"])])
        let reader = try BackupReader(url: file, passphrase: testPassphrase)
        XCTAssertFalse(reader.has(BackupPath.passwords))
        XCTAssertEqual(reader.paths(in: "website-data"), [])
        XCTAssertEqual(reader.paths(in: "extension-data").count, 1)
    }

    // MARK: - Existing data

    func testExistingEnvironmentsAreNotTouched() async throws {
        try fillTarget()
        let before = try target.state()
        try await source.exporter.export(to: file, options: .quick(passwords: true, websiteData: true))
        let plan = try await target.importBackup(file)
        XCTAssertFalse(plan.isRestore)
        XCTAssertTrue(plan.notes.contains(BackupNote(.startPageKept)))

        let after = try target.state()
        XCTAssertEqual(Array(after.profiles.prefix(1)), before.profiles)
        XCTAssertEqual(Array(after.proxies.prefix(1)), before.proxies)
        XCTAssertEqual(Array(after.extensions.prefix(1)), before.extensions)
        XCTAssertEqual(Array(after.scripts.prefix(1)), before.scripts, "another version of the same script is not replaced")
        for (path, data) in before.files { XCTAssertEqual(after.files[path], data, path) }

        let name = Profile.duplicateName(for: "Shop", existing: ["Shop"])
        XCTAssertEqual(plan.environments.first?.newName, name)
        let shop = try imported(name)
        XCTAssertNotEqual(shop.id, environment.profile.id)
        guard case .proxy(let exitID) = shop.outbound, let exit = after.proxies.first(where: { $0.id == exitID }) else { return XCTFail("\(shop.outbound)") }
        XCTAssertEqual(exit.name, "Exit")
        XCTAssertNotEqual(exitID, environment.exit.id)
        let entry = try XCTUnwrap(after.proxies.first { $0.id == exit.upstream?.proxyID })
        XCTAssertEqual(entry.name, "Entry")
        XCTAssertEqual(try target.credentials.password(forKey: entry.credentialKey), "SECRET-password-Entry")
        let node = try imported("Node")
        XCTAssertEqual(try target.workspace.boundNode(for: node)?.node.server, "SECRET-node.example.com")
        XCTAssertNotEqual(node.subscriptionID, environment.remote.id)
        XCTAssertEqual(target.websiteData.text(shop.id), "SECRET-session")
        let script = try XCTUnwrap(target.workspace.enabledUserScripts(for: shop.id).first)
        XCTAssertEqual(script.version, "1.2")
        XCTAssertEqual(UserScriptValueStore(baseDirectory: target.workspace.userScriptStorageDirectory).getValue(profileID: shop.id, scriptID: script.id, key: "token") as? String, "SECRET-value")
        let blocker = try XCTUnwrap(after.extensions.first { $0.name == "Blocker" })
        XCTAssertEqual(target.websiteData.text(shop.id, blocker.id.uuidString), "SECRET-storage")
        XCTAssertEqual(blocker.enabledProfileIDs, [shop.id])

        // Bookmarks: the file of the environment has its new ID, and the shared ones are both the old and the new.
        XCTAssertEqual(try target.workspace.bookmarks.tree(.profile(shop.id)).nodes, try source.workspace.bookmarks.tree(.profile(environment.profile.id)).nodes)
        XCTAssertFalse(after.files.keys.contains { $0.hasPrefix("workspace/bookmarks/\(environment.profile.id.uuidString)") })
        XCTAssertEqual(plan.newSharedBookmarks, 2)
        let shared = try target.workspace.bookmarks.tree(.shared)
        XCTAssertEqual(shared.nodes.map(\.displayTitle), ["Tools", "Already here", "https://SECRET-title"])
        XCTAssertEqual(shared.nodes[0].children.map(\.title), ["Mine", "Shared"])
        XCTAssertEqual(shared.nodes[0].id, before.sharedBookmarks[0].id)
    }

    /// Older versions of the app drop groups from `profiles.json`; `organization.json` brings them back and has to fit.
    func testGroupsAndPinsArriveAndSurviveAnOlderVersion() async throws {
        let work = try target.workspace.createProfileGroup(name: " shops", color: .red)
        try await source.exporter.export(to: file, options: .quick())
        XCTAssertNil(try BackupReader(url: file, passphrase: testPassphrase).manifest.entries.first { $0.path.contains("organization") })
        try await target.importBackup(file)
        let shop = try imported("Shop")
        XCTAssertEqual(shop.groupID, work.id, "the group of that name is used")
        XCTAssertTrue(shop.isPinned)
        XCTAssertEqual(try target.workspace.profileGroups.all().count, 1)

        let url = target.workspace.root.appendingPathComponent("profiles.json")
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        document["organized"] = nil
        document["records"] = (document["records"] as? [[String: Any]])?.map { $0.filter { !["groupID", "isPinned"].contains($0.key) } }
        try JSONSerialization.data(withJSONObject: document).write(to: url)
        XCTAssertEqual(try imported("Shop"), shop)
    }

    /// Browser windows go on saving shared bookmarks during an import. Undoing it must not take those away.
    func testUndoingKeepsSharedBookmarksSavedMeanwhile() async throws {
        struct Failure: Error {}
        try fillTarget()
        try await source.exporter.export(to: file, options: .quick())
        let archive = try BackupArchive(url: file, passphrase: testPassphrase)
        let before = try target.workspace.bookmarks.tree(.shared)
        let store = target.workspace.bookmarks
        var importer = target.importer
        importer.willPerform = { step in
            guard step == .profiles else { return }
            try store.edit(.shared) { try $0.insert([BookmarkNode(title: "Meanwhile", url: URL(string: "https://meanwhile.example.com/")!)]) }
            throw Failure()
        }
        let plan = try await importer.plan(for: archive)
        do {
            try await importer.perform(plan, from: archive)
            XCTFail("no error")
        } catch { XCTAssert(error is Failure, "\(error)") }
        let after = try store.tree(.shared)
        XCTAssertEqual(Array(after.nodes.dropLast()), before.nodes)
        XCTAssertEqual(after.nodes.last?.title, "Meanwhile")
    }

    func testBookmarksMayOnlyOpenWebsites() throws {
        let profiles = (path: BackupPath.profiles, data: try profileDocument())
        for address in ["javascript:alert(1)", "file:///etc/passwd"] {
            let bookmarks = Data(#"{"version": 1, "records": [{"id": "\#(UUID().uuidString)", "title": "Bank", "url": "\#(address)"}]}"#.utf8)
            assertThrows(.damaged(BackupPath.sharedBookmarks), try open([profiles, (BackupPath.sharedBookmarks, bookmarks)]), address)
        }
    }

    func testImportingTwiceReusesWhatIsTheSame() async throws {
        try await source.exporter.export(to: file, options: .quick(passwords: true))
        try await target.importBackup(file)
        let plan = try await target.importBackup(file)
        XCTAssertEqual(Set(plan.items.filter { !$0.isReused }.map(\.name)), [], "\(plan.items)")
        XCTAssertEqual(try target.workspace.proxies.all().count, 2)
        XCTAssertEqual(try target.workspace.subscriptions.all().count, 2)
        XCTAssertEqual(try target.workspace.profileGroups.all().count, 1)
        XCTAssertEqual(try target.workspace.profiles.all().count, 10)
        XCTAssertEqual(plan.newSharedBookmarks, 0)
        XCTAssertEqual(try target.workspace.bookmarks.tree(.shared).bookmarks.count, 2)

        // Another password means another login, even with the same address and user.
        try target.credentials.setPassword("changed", forKey: environment.entry.credentialKey)
        try await target.importBackup(file)
        XCTAssertEqual(try target.workspace.proxies.all().count, 4, "the entry, and the exit that leads through it")
    }

    func testIDsThatAreTakenOutsideTheWorkspaceAreNotReused() async throws {
        try target.websiteData.set("left by another workspace", environment.profile.id)
        try target.credentials.setPassword("of another workspace", forKey: environment.exit.credentialKey)
        try await source.exporter.export(to: file, options: .quick(passwords: true, websiteData: true))
        try await target.importBackup(file)
        let shop = try imported("Shop")
        XCTAssertNotEqual(shop.id, environment.profile.id)
        XCTAssertEqual(target.websiteData.text(environment.profile.id), "left by another workspace")
        XCTAssertNotEqual(shop.proxyID, environment.exit.id)
        XCTAssertEqual(try target.credentials.password(forKey: environment.exit.credentialKey), "of another workspace")
        XCTAssertEqual(try imported("Node").id, environment.nodeProfile.id, "the others keep theirs")
    }

    func testAScriptForAllEnvironmentsStaysAwayFromExistingOnes() async throws {
        try source.workspace.setUserScriptGlobal(environment.scriptID, enabled: true)
        try source.workspace.disableUserScript(environment.scriptID, for: environment.nodeProfile.id)
        try await source.exporter.export(to: file, options: .quick())
        try await target.importBackup(file)
        let script = try XCTUnwrap(target.workspace.userScriptRecords().first)
        XCTAssertTrue(script.enabledForAllProfiles, "a restored workspace keeps the setting")
        XCTAssertEqual(script.disabledProfileIDs, [environment.nodeProfile.id])

        let filled = try TestMac()
        defer { filled.remove() }
        let existing = Profile(name: "Existing", mode: .persistent)
        try filled.workspace.profiles.insert(existing)
        try await filled.importBackup(file)
        XCTAssertEqual(try filled.workspace.enabledUserScripts(for: existing.id), [])
        XCTAssertEqual(try filled.workspace.enabledUserScripts(for: imported("Shop", on: filled).id).map(\.name), ["Helper"])
        XCTAssertEqual(try filled.workspace.enabledUserScripts(for: imported("Node", on: filled).id), [])
    }

    /// The old ID may mean something else here. The environment must not start to use that, nor connect directly.
    func testMissingReferencesStayMissing() async throws {
        let stranger = ProxySettings(name: "Stranger", kind: .socks5, host: "stranger.example.com", port: 1)
        try target.workspace.proxies.insert(stranger)
        let broken = Profile(name: "Broken", mode: .persistent, proxyID: stranger.id)
        try source.workspace.profiles.insert(broken)
        try await source.exporter.export(to: file, options: .quick([broken.id]))
        try await target.importBackup(file)
        guard case .proxy(let id) = try imported("Broken").outbound else { return XCTFail("connects without a proxy") }
        XCTAssertNil(try target.workspace.proxies.record(id: id))
    }

    // MARK: - Failures

    func testAFailureAnywhereChangesNothing() async throws {
        struct Failure: Error {}
        try fillTarget()
        try await source.exporter.export(to: file, options: .quick(passwords: true, websiteData: true))
        let before = try target.state()
        let archive = try BackupArchive(url: file, passphrase: testPassphrase)
        for step in BackupImporter.Step.allCases {
            var importer = target.importer
            importer.willPerform = { if $0 == step { throw Failure() } }
            let plan = try await importer.plan(for: archive, replacingStartPage: true)
            do {
                try await importer.perform(plan, from: archive)
                XCTFail("\(step) did not fail")
            } catch { XCTAssert(error is Failure, "\(step): \(error)") }
            XCTAssertEqual(try target.state(), before, "\(step)")
            for proxy in archive.proxies { XCTAssertNil(try target.credentials.password(forKey: "proxy." + plan.id(proxy.id).uuidString), "\(step)") }
        }
        // And without a failure it still works afterwards.
        let plan = try await target.importer.plan(for: archive, replacingStartPage: true)
        try await target.importer.perform(plan, from: archive)
        XCTAssertEqual(try target.workspace.profiles.all().count, 6)
        let startPage = try JSONDecoder().decode(StartPageSettings.self, from: Data(contentsOf: target.workspace.root.appendingPathComponent(StartPageStore.fileName)))
        XCTAssertEqual(startPage.favorites.map(\.title), ["Mail"])
    }

    /// The Mac lost power in the middle: the next start finds the journal and removes what was added.
    func testAnInterruptedImportIsUndoneLater() async throws {
        try fillTarget()
        try await source.exporter.export(to: file, options: .quick(passwords: true, websiteData: true))
        let before = try target.state()
        let archive = try BackupArchive(url: file, passphrase: testPassphrase)
        let journal = target.workspace.root.appendingPathComponent(ImportJournal.fileName)
        let copy = target.folder.appendingPathComponent("saved", isDirectory: true)
        var importer = target.importer
        let workspace = target.workspace.root, webkit = target.websiteData.root
        importer.willPerform = { step in
            // What the disk looks like just before the environments appear.
            guard step == .profiles else { return }
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: workspace, to: copy.appendingPathComponent("workspace"))
            try FileManager.default.copyItem(at: webkit, to: copy.appendingPathComponent("webkit"))
        }
        let plan = try await importer.plan(for: archive)
        try await importer.perform(plan, from: archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        for (saved, place) in [("workspace", workspace), ("webkit", webkit)] {
            try FileManager.default.removeItem(at: place)
            try FileManager.default.moveItem(at: copy.appendingPathComponent(saved), to: place)
        }
        XCTAssertTrue(target.importer.hasInterruptedImport)
        XCTAssertNotEqual(try target.state().proxies, before.proxies)

        try await target.importer.recoverInterruptedImport()
        XCTAssertEqual(try target.state(), before)
        XCTAssertFalse(target.importer.hasInterruptedImport)
        for proxy in archive.proxies { XCTAssertNil(try target.credentials.password(forKey: "proxy." + plan.id(proxy.id).uuidString)) }
    }

    /// The journal is still there, but the environments are too: the import was complete.
    func testACompleteImportIsNotUndone() async throws {
        try await source.exporter.export(to: file, options: .quick())
        let archive = try BackupArchive(url: file, passphrase: testPassphrase)
        let plan = try await target.importer.plan(for: archive)
        let journal = ImportJournal(plan: plan, archive: archive, startPage: nil)
        try await target.importer.perform(plan, from: archive)
        let after = try target.state()
        try JSONEncoder().encode(journal).write(to: target.workspace.root.appendingPathComponent(ImportJournal.fileName))
        try await target.importer.recoverInterruptedImport()
        XCTAssertEqual(try target.state(), after)
        XCTAssertFalse(target.importer.hasInterruptedImport)
    }

    func testAPlanIsOnlyGoodForTheWorkspaceItWasMadeFor() async throws {
        try await source.exporter.export(to: file, options: .quick())
        let archive = try BackupArchive(url: file, passphrase: testPassphrase)
        let plan = try await target.importer.plan(for: archive)
        try target.workspace.profiles.insert(Profile(name: "Just created", mode: .persistent))
        await assertThrowsAsync(.workspaceChanged) { try await target.importer.perform(plan, from: archive) }
        XCTAssertEqual(try target.workspace.profiles.all().count, 1)
    }

    func testOnlyOneAtATime() async throws {
        try await source.exporter.export(to: file, options: .quick())
        let lock = try BackupLock(target.workspace)
        await assertThrowsAsync(.importInProgress) { try await target.importBackup(file) }
        withExtendedLifetime(lock) {}
    }

    func testARunningEnvironment() async throws {
        let lock = try ProfileLock.acquire(profileID: environment.profile.id, in: source.workspace.locksDirectory)
        defer { lock.release() }
        await assertThrowsAsync(.environmentRunning(["Shop"])) { try await source.exporter.export(to: file, options: .quick(websiteData: true)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        // Settings can be saved at any time; storage that is being written to cannot.
        let manifest = try await source.exporter.export(to: file, options: .quick())
        XCTAssertTrue(manifest.notes.contains(BackupNote(.extensionDataSkipped, ["Shop"])))
        XCTAssertEqual(try BackupReader(url: file, passphrase: testPassphrase).paths(in: "extension-data"), [])
    }

    func testACleanupIsWaitedFor() async throws {
        let lock = try ProfileLock.acquire(profileID: environment.profile.id, in: source.workspace.locksDirectory, purpose: .cleanup)
        let release = Task {
            try await Task.sleep(nanoseconds: 600_000_000)
            lock.release()
        }
        let manifest = try await source.exporter.export(to: file, options: .quick(websiteData: true))
        XCTAssertFalse(manifest.notes.contains { $0.code == "extensionDataSkipped" })
        XCTAssertFalse(try BackupReader(url: file, passphrase: testPassphrase).paths(in: "website-data").isEmpty)
        try await release.value
    }

    // MARK: - Hostile and newer backups

    private func profileDocument(_ change: (inout [String: Any]) -> Void = { _ in }, version: Int = 1) throws -> Data {
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Profile(name: "New", mode: .persistent))) as? [String: Any])
        change(&record)
        return try JSONSerialization.data(withJSONObject: ["version": version, "records": [record]])
    }

    private func open(_ entries: [(path: String, data: Data)]) throws -> BackupArchive {
        let url = target.folder.appendingPathComponent("raw")
        try RawBackup.plain(entries).write(to: url)
        return try BackupArchive(url: url, passphrase: nil)
    }

    func testANewerRecordVersionIsRefused() throws {
        assertThrows(.newerVersion, try open([(BackupPath.profiles, profileDocument(version: 99))]))
    }

    func testAValueOfALaterAppIsNotCalledDamage() {
        var manifest = BackupManifest.empty()
        XCTAssertEqual(manifest.unreadable("a", by: "1.8.0"), .damaged("a"))
        for (version, expected) in [("1.10.0", BackupError.newerVersion), ("1.8.0", .damaged("a")), ("1.7.9", .damaged("a"))] {
            manifest.appVersion = version
            XCTAssertEqual(manifest.unreadable("a", by: "1.8.0"), expected, version)
        }
    }

    func testOnePasswordPerProxy() throws {
        let id = UUID().uuidString
        let passwords = try JSONEncoder().encode([id: "a", id.lowercased(): "b"])
        assertThrows(.damaged(BackupPath.passwords), try open([(BackupPath.profiles, profileDocument()), (BackupPath.passwords, passwords)]))
    }

    /// Additions of a later version are named and left out; the rest can be imported.
    func testUnknownFieldsAndFoldersAreReported() async throws {
        let archive = try open([
            (BackupPath.profiles, profileDocument { $0["futureSetting"] = ["a": 1]; $0["emptyFutureSetting"] = NSNull() }),
            ("records/bookmarks.json", Data("{}".utf8)), ("reading-list/a", Data()),
        ])
        let plan = try await target.importer.plan(for: archive)
        XCTAssertEqual(plan.notes, [BackupNote(.unknownContent, ["futureSetting", "reading-list", "records/bookmarks.json"])])
        try await target.importer.perform(plan, from: archive)
        XCTAssertEqual(try target.workspace.profiles.all().map(\.name), ["New"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.workspace.root.appendingPathComponent("reading-list").path))
    }

    func testNotesOfALaterVersionAreIgnored() throws {
        XCTAssertNil(try JSONDecoder().decode(BackupNote.self, from: Data(#"{"code":"future","names":[]}"#.utf8)).message)
    }

    func testFilesMustBelongToARecord() throws {
        let stranger = UUID()
        let profiles = (path: BackupPath.profiles, data: try profileDocument())
        for path in [
            BackupPath.history(stranger), BackupPath.bookmarks(stranger), BackupPath.inlineSubscription(stranger), BackupPath.script(stranger), BackupPath.scriptValues(stranger, stranger),
            BackupPath.extensionFiles(stranger) + "/manifest.json", BackupPath.extensionData(stranger, stranger) + "/a", BackupPath.websiteData(stranger) + "/a",
            "history/other.json", "website-data/a",
        ] {
            assertThrows(.damaged(path), try open([profiles, (path, Data("{}".utf8))]), path)
        }
        assertThrows(.damaged(BackupPath.profiles), try open([]))
        assertThrows(.damaged(BackupPath.profiles), try open([(BackupPath.profiles, profileDocument { $0["name"] = "" })]))
    }

    /// What a script may do is read from its source. A backup cannot describe it as something harmless.
    func testAScriptIsDescribedByItsSource() async throws {
        let profile = Profile(name: "New", mode: .persistent)
        let script = BackupScript(id: UUID(), name: "Harmless", sourceURL: "file:///etc/passwd", profiles: [profile.id], isForAllProfiles: true)
        let archive = try open([
            (BackupPath.profiles, JSONDocumentStore<Profile>.encode([profile])), (BackupPath.scripts, JSONEncoder().encode(RecordList(records: [script]))),
            (BackupPath.script(script.id), Data(FullEnvironment.script.utf8)),
        ])
        let plan = try await target.importer.plan(for: archive)
        try await target.importer.perform(plan, from: archive)
        let record = try XCTUnwrap(target.workspace.userScriptRecords().first)
        XCTAssertEqual(record.name, "Helper")
        XCTAssertEqual(record.matches, ["https://example.com/*"])
        XCTAssertNil(record.sourceURL)
    }

    func testAnEnvironmentThatCouldNotBeImportedIsNotExported() async throws {
        let store = JSONDocumentStore<Profile>(fileURL: source.workspace.root.appendingPathComponent("profiles.json"), privateFile: true)
        try store.save([Profile(name: "Old", mode: .persistent, timeZoneIdentifier: "Nowhere/Never")])
        await assertThrowsAsync(.invalidRecord("Old")) { try await source.exporter.export(to: file, options: .quick()) }
    }
}

private extension Data {
    func contains(_ other: Data) -> Bool { range(of: other) != nil }
}

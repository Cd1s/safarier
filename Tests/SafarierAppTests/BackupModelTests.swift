import XCTest
import SafarierBackup
import SafarierCore
@testable import Safarier

/// What the manager does with a backup, without its dialogs.
@MainActor
final class BackupModelTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("backup-model-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func makeModel(_ name: String) -> ManagerModel {
        ManagerModel(workspace: SafarierWorkspace(root: folder.appendingPathComponent(name)), credentials: InMemoryCredentialStore(),
                     localNetworkSnapshotProvider: { NetworkStateSnapshot() })
    }

    func testExportAndImportSelectTheNewEnvironment() async throws {
        let source = makeModel("a"), target = makeModel("b")
        let proxy = ProxySettings(name: "Exit", kind: .socks5, host: "exit.example.com", port: 1080, username: "user")
        try source.saveProxy(proxy, password: "secret", isNew: true)
        try source.save(Profile(name: "Shop", mode: .persistent, proxyID: proxy.id), isNew: true)
        try target.save(Profile(name: "Shop", mode: .persistent), isNew: true)
        let existing = try XCTUnwrap(target.profiles.first)

        let file = folder.appendingPathComponent("test.safarierbackup")
        let options = BackupOptions(passphrase: "a long passphrase", includesPasswords: true)
        _ = try await source.exportBackup(to: file, options: options)
        let archive = try BackupArchive(url: file, passphrase: "a long passphrase")
        let importer = BackupImporter(workspace: target.workspace, credentials: target.credentials)
        let plan = try await importer.plan(for: archive)
        let message = try await target.importBackup(plan, from: archive)
        XCTAssertFalse(message.detail.isEmpty)

        XCTAssertEqual(target.profiles.count, 2)
        XCTAssertEqual(target.profiles.first, existing)
        let imported = try XCTUnwrap(target.profiles.last)
        XCTAssertEqual(target.selection, .profile(imported.id))
        let copy = try XCTUnwrap(target.proxies.first)
        XCTAssertEqual(imported.proxyID, copy.id)
        XCTAssertEqual(try target.credentials.password(forKey: copy.credentialKey), "secret")
    }

    func testRunningEnvironmentsAreNamedBeforeAnExportWithWebsiteData() throws {
        let model = makeModel("a")
        let running = Profile(name: "Running", mode: .persistent), temporary = Profile(name: "Temporary", mode: .ephemeral)
        for profile in [running, temporary, Profile(name: "Closed", mode: .persistent)] { try model.save(profile, isNew: true) }
        let locks = try [running, temporary].map { try ProfileLock.acquire(profileID: $0.id, in: model.workspace.locksDirectory) }
        defer { locks.forEach { $0.release() } }
        model.refreshRunningState()
        XCTAssertEqual(model.runningNames(in: Set(model.profiles.map(\.id))), ["Running"], "a temporary one has no data that could be in use")
    }
}

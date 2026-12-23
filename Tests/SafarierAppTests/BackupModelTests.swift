import AppKit
import SwiftUI
import XCTest
import SafarierBackup
import SafarierCore
import SafarierNetwork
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

    /// Lays out both sheets with real content. The import shows its plan without being asked when there is no passphrase.
    func testSheetsShowTheirContent() async throws {
        let model = makeModel("a")
        for name in ["Shop Tokyo", "Shop Osaka", "Research"] { try model.save(Profile(name: name, mode: .persistent, notes: "note"), isNew: true) }
        let file = folder.appendingPathComponent("settings.safarierbackup")
        _ = try await model.exportBackup(to: file, options: BackupOptions(passphrase: nil))
        for (name, view) in [
            ("export", AnyView(BackupExportView(model: model, selected: Set(model.profiles.map(\.id))))),
            ("import", AnyView(BackupImportView(model: model, url: file))),
        ] {
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 540, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            try await Task.sleep(nanoseconds: 1_500_000_000)
            XCTAssertGreaterThan(host.fittingSize.height, 300, "\(name): the import is taller once it shows its plan")
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                let text = (rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6]) ?? Data()).base64EncodedString()
                var index = text.startIndex
                while index < text.endIndex {
                    let end = text.index(index, offsetBy: 3000, limitedBy: text.endIndex) ?? text.endIndex
                    print("IMG \(name) \(text[index..<end])")
                    index = end
                }
            }
            window.close()
        }
    }
}

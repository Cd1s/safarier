import XCTest
import SafarierCore
@testable import Safarier

/// 扩展关联和环境记录在两份文件里：任一步失败都不能留下设置不完整的环境，也不能让计数算进不存在的环境。
@MainActor
final class ExtensionCLITests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        workspace = SafarierWorkspace(root: root)
        setenv("SAFARIER_HOME", root.path, 1)
    }

    override func tearDown() async throws {
        unsetenv("SAFARIER_HOME")
        try? FileManager.default.removeItem(at: root)
    }

    private func install(_ name: String, version: String = "1") throws -> SafarierExtensionRecord {
        let source = root.appendingPathComponent("source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"\#(name)","version":"\#(version)","permissions":["storage"]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        return try workspace.importExtension(from: source)
    }

    func testCloneIsNotPublishedWhenExtensionSettingsCannotBeCopied() throws {
        let source = Profile(name: "source", mode: .persistent)
        try workspace.profiles.insert(source)
        try Data("{".utf8).write(to: workspace.extensionsStoreURL)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "clone", source.id.uuidString]), 0)
        XCTAssertEqual(try workspace.profiles.all().map(\.id), [source.id], "no half-copied profile")
    }

    func testCloneCarriesConfirmedExtensions() throws {
        let source = Profile(name: "source", mode: .persistent)
        try workspace.profiles.insert(source)
        let record = try install("Carry")
        try workspace.enableExtension(record.id, for: source.id, consentedTo: try workspace.extensionPermissions(for: record))
        XCTAssertEqual(ManagerCLI.run(["profile", "clone", source.id.uuidString]), 0)
        let clone = try XCTUnwrap(try workspace.profiles.all().first { $0.id != source.id })
        XCTAssertEqual(try workspace.enabledExtensions(for: clone.id).map(\.id), [record.id])
    }

    /// The extension links are written, then publishing the profile fails: the command fails, no copy appears and the
    /// links to the unpublished ID are cleaned up.
    func testClonePublishFailureCleansUpLinks() throws {
        let source = Profile(name: "source", mode: .persistent)
        try workspace.profiles.insert(source)
        let record = try install("Linked")
        try workspace.enableExtension(record.id, for: source.id, consentedTo: try workspace.extensionPermissions(for: record))
        let lock = root.appendingPathComponent("profiles.json.lock")
        try? FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)   // profile writes fail
        defer { try? FileManager.default.removeItem(at: lock) }
        XCTAssertNotEqual(ManagerCLI.run(["profile", "clone", source.id.uuidString]), 0)
        XCTAssertEqual(try workspace.profiles.all().map(\.id), [source.id])
        XCTAssertEqual(try workspace.extensionRecord(matching: record.id.uuidString).enabledProfileIDs, [source.id])
    }

    /// What `ext list` prints: links to an environment that no longer exists (a cleanup that failed) are not counted,
    /// and a link waiting for a new confirmation is counted as pending.
    func testExtListOutputCountsOnlyExistingEnvironments() throws {
        let kept = Profile(name: "kept", mode: .persistent)
        let waiting = Profile(name: "waiting", mode: .persistent)
        try workspace.profiles.insert(kept)
        try workspace.profiles.insert(waiting)
        let record = try install("Listed")
        let summary = try workspace.extensionPermissions(for: record)
        try workspace.enableExtension(record.id, for: kept.id, consentedTo: summary)
        try workspace.enableExtension(record.id, for: UUID(), consentedTo: summary)                 // left behind
        var stored = try workspace.extensionRecord(matching: record.id.uuidString)
        stored.enabledProfileIDs.insert(waiting.id)                                                // never confirmed
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([stored])

        let output = Self.captureStandardOutput { XCTAssertEqual(ManagerCLI.run(["ext", "list"]), 0) }
        let row = try XCTUnwrap(output.split(separator: "\n").first { $0.contains(record.id.uuidString) })
        let columns = row.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        XCTAssertEqual(Array(columns.suffix(2)), ["1", "1"], "PROFILES and PENDING: \(row)")
    }

    func testSafariListsAppExtensionsAndMarksInstalledOnes() throws {
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        // Grabber 放在带 emoji 的文件夹里：表格不能截断路径，输出的 PATH 要能直接交给 `ext add`。
        for (app, name) in [("Vault", "Vault"), ("Tools🧰/Grabber", "Grabber")] {
            let appex = apps.appendingPathComponent("\(app).app/Contents/PlugIns/safari.appex/Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: appex.appendingPathComponent("Resources"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["NSExtension": ["NSExtensionPointIdentifier": "com.apple.Safari.web-extension"]], format: .xml, options: 0)
                .write(to: appex.appendingPathComponent("Info.plist"))
            try Data(#"{"manifest_version":3,"name":"\#(name)","version":"1"}"#.utf8).write(to: appex.appendingPathComponent("Resources/manifest.json"))
        }
        let saved = ManagerCLI.safariExtensionRoots
        ManagerCLI.safariExtensionRoots = [apps]
        defer { ManagerCLI.safariExtensionRoots = saved }
        XCTAssertEqual(ManagerCLI.run(["ext", "add", apps.appendingPathComponent("Vault.app/Contents/PlugIns/safari.appex").path]), 0)

        let output = Self.captureStandardOutput { XCTAssertEqual(ManagerCLI.run(["ext", "safari"]), 0) }
        let rows = output.split(separator: "\n").dropFirst().map { $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) }
        let grabber = apps.appendingPathComponent("Tools🧰/Grabber.app/Contents/PlugIns/safari.appex").resolvingSymlinksInPath().path
        let vault = apps.appendingPathComponent("Vault.app/Contents/PlugIns/safari.appex").resolvingSymlinksInPath().path
        // INSTALLED 为空时这一列在按空格切分后消失；临时目录可能带 /private 前缀，路径统一后再比。
        XCTAssertEqual(rows.map { Array($0.dropLast()) }, [["Grabber", "1", "Grabber"], ["Vault", "1", "Vault", "*"]])
        XCTAssertEqual(rows.map { URL(fileURLWithPath: $0.last ?? "").resolvingSymlinksInPath().path }, [grabber, vault])
        XCTAssertEqual(ManagerCLI.run(["ext", "add", try XCTUnwrap(rows.first?.last)]), 0)
    }

    private static func captureStandardOutput(_ body: () -> Void) -> String {
        let pipe = Pipe()
        fflush(stdout)
        let saved = dup(STDOUT_FILENO)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        body()
        fflush(stdout)
        dup2(saved, STDOUT_FILENO)
        close(saved)
        pipe.fileHandleForWriting.closeFile()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    /// Links written, publishing fails and so does the rollback: the command fails, no copy appears, the links stay
    /// behind, and `ext list` on the same store counts neither the PROFILES nor the PENDING of that unpublished ID.
    func testClonePublishAndRollbackFailuresLeaveLinksUncounted() throws {
        let source = Profile(name: "source", mode: .persistent)
        try workspace.profiles.insert(source)
        let record = try install("Stuck")
        try workspace.enableExtension(record.id, for: source.id, consentedTo: try workspace.extensionPermissions(for: record))
        let profileLock = root.appendingPathComponent("profiles.json.lock")
        let extensionLock = root.appendingPathComponent("extensions.json.lock")
        try? FileManager.default.removeItem(at: profileLock)
        try FileManager.default.createDirectory(at: profileLock, withIntermediateDirectories: true)        // publish fails
        ManagerCLI.afterCloneLinksWritten = {
            try? FileManager.default.removeItem(at: extensionLock)
            try? FileManager.default.createDirectory(at: extensionLock, withIntermediateDirectories: true)  // rollback fails
        }
        defer {
            ManagerCLI.afterCloneLinksWritten = nil
            try? FileManager.default.removeItem(at: profileLock)
            try? FileManager.default.removeItem(at: extensionLock)
        }
        XCTAssertNotEqual(ManagerCLI.run(["profile", "clone", source.id.uuidString]), 0)
        XCTAssertEqual(try workspace.profiles.all().map(\.id), [source.id], "the copy was not published")
        let links = try workspace.extensionRecord(matching: record.id.uuidString).enabledProfileIDs
        XCTAssertEqual(links.count, 2, "the rollback failed, so the link to the unpublished ID is still there")

        let output = Self.captureStandardOutput { XCTAssertEqual(ManagerCLI.run(["ext", "list"]), 0) }
        let row = try XCTUnwrap(output.split(separator: "\n").first { $0.contains(record.id.uuidString) })
        XCTAssertEqual(Array(row.split(separator: " ").map(String.init).suffix(2)), ["1", "0"], "PROFILES and PENDING: \(row)")
    }

    func testDeleteSucceedsWhenExtensionCleanupFails() throws {
        let profile = Profile(name: "doomed", mode: .persistent)
        try workspace.profiles.insert(profile)
        try Data("{".utf8).write(to: workspace.extensionsStoreURL)
        XCTAssertEqual(ManagerCLI.run(["profile", "delete", profile.id.uuidString]), 0)
        XCTAssertTrue(try workspace.profiles.all().isEmpty)
    }

    /// Links left behind by a failed clone or cleanup, and links waiting for a new confirmation, are counted apart.
    func testExtensionCountsOnlyExistingEnvironments() throws {
        let record = try install("Counted")
        let summary = try workspace.extensionPermissions(for: record)
        let confirmed = UUID(), unconfirmed = UUID(), gone = UUID()
        try workspace.enableExtension(record.id, for: confirmed, consentedTo: summary)
        try workspace.enableExtension(record.id, for: gone, consentedTo: summary)
        var stored = try workspace.extensionRecord(matching: record.id.uuidString)
        stored.enabledProfileIDs.insert(unconfirmed)
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([stored])
        let counts = ManagerCLI.extensionCounts(stored, in: workspace, existing: [confirmed, unconfirmed])
        XCTAssertEqual(counts.enabled, 1)
        XCTAssertEqual(counts.pending, 1)
    }

    /// `ext add --profile` and `ext enable` list the permissions and enable nothing without --yes.
    func testEnableListsPermissionsAndNeedsYes() throws {
        let profile = Profile(name: "ask", mode: .ephemeral)
        try workspace.profiles.insert(profile)
        let source = root.appendingPathComponent("asking", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Asking","version":"1","permissions":["cookies","declarativeNetRequest"],"host_permissions":["https://shop.example.com/*"],"optional_permissions":["history"]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        func assertListed(_ output: String, line: UInt = #line) {
            for item in ["cookies", "https://shop.example.com/*", "history", L10n.text("临时环境里不启用网络过滤规则（declarativeNetRequest），以免关闭后在磁盘留下规则文件")] {
                XCTAssertTrue(output.contains(item), "\(item) is not listed in: \(output)", line: line)
            }
        }

        assertListed(Self.captureStandardOutput { XCTAssertEqual(ManagerCLI.run(["ext", "add", source.path, "--profile", profile.id.uuidString]), 64) })
        let record = try workspace.extensionRecord(matching: "Asking")
        XCTAssertTrue(record.enabledProfileIDs.isEmpty)
        assertListed(Self.captureStandardOutput { XCTAssertEqual(ManagerCLI.run(["ext", "enable", "Asking", "--profile", profile.id.uuidString]), 64) })
        XCTAssertTrue(try workspace.extensionRecord(matching: "Asking").enabledProfileIDs.isEmpty)
        assertListed(Self.captureStandardOutput { XCTAssertEqual(ManagerCLI.run(["ext", "enable", "Asking", "--profile", profile.id.uuidString, "--yes"]), 0) })
        XCTAssertEqual(try workspace.enabledExtensions(for: profile.id).map(\.id), [record.id])
    }

    func testRemoveUninstallsFromEveryEnvironment() throws {
        let first = Profile(name: "one", mode: .persistent), second = Profile(name: "two", mode: .persistent)
        let record = try install("Everywhere")
        for profile in [first, second] {
            try workspace.profiles.insert(profile)
            try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
        }
        XCTAssertEqual(ManagerCLI.run(["ext", "remove", "Everywhere"]), 0)
        XCTAssertTrue(try workspace.enabledExtensions(for: first.id).isEmpty)
        XCTAssertTrue(try workspace.enabledExtensions(for: second.id).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString).path))
    }

    func testAmbiguousNameChangesNothing() throws {
        let profile = Profile(name: "target", mode: .persistent)
        try workspace.profiles.insert(profile)
        _ = try install("Twin", version: "1")
        let second = try install("Twin", version: "2")
        try workspace.enableExtension(second.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: second))
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", "Twin", "--profile", profile.id.uuidString]), 64)
        XCTAssertEqual(try workspace.enabledExtensions(for: profile.id).map(\.id), [second.id], "nothing was disabled")
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", second.id.uuidString, "--profile", profile.id.uuidString]), 0)
        XCTAssertTrue(try workspace.enabledExtensions(for: profile.id).isEmpty)
    }
}

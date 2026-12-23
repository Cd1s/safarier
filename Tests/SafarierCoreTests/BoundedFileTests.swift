import Darwin
import XCTest
@testable import SafarierCore

final class BoundedFileTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("ext/sub"), withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Tools","version":"1"}"#.utf8).write(to: root.appendingPathComponent("ext/manifest.json"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var source: URL { root.appendingPathComponent("ext", isDirectory: true) }

    private func link(_ name: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: source.path + "/" + name, withDestinationPath: destination)
    }

    private func importError() -> FileImportError? {
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store"))
        do { _ = try workspace.importExtension(from: source); return nil } catch { return error as? FileImportError }
    }

    func testReadsOnlyRegularFilesUpToTheLimit() throws {
        let file = root.appendingPathComponent("file")
        try Data(count: 1 << 20).write(to: file)
        XCTAssertEqual(try BoundedFile.read(file, megabytes: 1).count, 1 << 20)
        try Data(count: 1 << 20 + 1).write(to: file)
        XCTAssertThrowsError(try BoundedFile.read(file, megabytes: 1)) { XCTAssertEqual($0 as? FileImportError, .tooLarge(megabytes: 1)) }

        let pipe = root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        for url in [pipe, root!, URL(fileURLWithPath: "/dev/zero")] {
            XCTAssertThrowsError(try BoundedFile.read(url, megabytes: 1), url.path) {
                XCTAssertEqual($0 as? FileImportError, .notRegularFile(url.lastPathComponent))
            }
        }
        XCTAssertThrowsError(try BoundedFile.read(root.appendingPathComponent("missing"), megabytes: 1))
    }

    func testExtensionMayLinkOnlyInsideItself() throws {
        try link("sub/inside", to: "../manifest.json")
        XCTAssertNil(importError())
        for destination in ["/etc/hosts", "../../..", "missing", source.path + "/manifest.json"] {
            try link("sub/bad", to: destination)
            XCTAssertEqual(importError(), .linkLeavesFolder("sub/bad"), destination)
            try FileManager.default.removeItem(at: source.appendingPathComponent("sub/bad"))
        }
    }

    /// The source folder changes after it was checked and before it is copied.
    func testRecordAndPermissionsDescribeTheInstalledCopy() throws {
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store"))
        let manifest = source.appendingPathComponent("manifest.json")
        func importChanging(replaceExisting: Bool = false, _ change: @escaping () throws -> Void) throws -> SafarierExtensionRecord {
            try workspace.importExtension(from: source, replaceExisting: replaceExisting) { from, to in
                try change()
                try FileManager.default.copyItem(at: from, to: to)
            }
        }
        let changed = #"{"manifest_version":2,"name":"Changed","version":"9","devtools_page":"d.html","permissions":["cookies"]}"#
        let record = try importChanging { try Data(changed.utf8).write(to: manifest) }
        XCTAssertEqual(record.name, "Changed")
        XCTAssertEqual(record.version, "9")
        XCTAssertEqual(record.manifestVersion, 2)
        XCTAssertEqual(try workspace.extensionRecords(), [record])
        XCTAssertEqual(try workspace.extensionPermissions(for: record).permissions, ["cookies"])
        let installed = try String(contentsOf: workspace.extensionsDirectory.appendingPathComponent("\(record.id.uuidString)/manifest.json"), encoding: .utf8)
        XCTAssertFalse(installed.contains("devtools_page"))

        // Replacing must match the installed extension by the copy, too: this one turned into another extension.
        let other = try importChanging(replaceExisting: true) {
            try Data(#"{"manifest_version":3,"name":"Other","version":"1"}"#.utf8).write(to: manifest)
        }
        XCTAssertNotEqual(other.id, record.id)
        XCTAssertEqual(try workspace.extensionPermissions(for: record).permissions, ["cookies"], "the first extension keeps its files")

        XCTAssertThrowsError(try importChanging { try self.link("sub/late", to: "/etc/hosts") }) {
            XCTAssertEqual($0 as? FileImportError, .linkLeavesFolder("sub/late"))
        }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: workspace.extensionsDirectory.path)),
                       [record.id.uuidString, other.id.uuidString], "a refused import leaves nothing behind")
    }

    func testExtensionWithPipeOrTooMuchContentIsRefused() throws {
        XCTAssertThrowsError(try BoundedFile.checkTree(source, maximumItems: 1)) { XCTAssertEqual($0 as? FileImportError, .tooLarge(megabytes: 512)) }
        try Data(count: 2 << 20).write(to: source.appendingPathComponent("big"))
        XCTAssertThrowsError(try BoundedFile.checkTree(source, megabytes: 1)) { XCTAssertEqual($0 as? FileImportError, .tooLarge(megabytes: 1)) }
        XCTAssertEqual(mkfifo(source.path + "/pipe", 0o600), 0)
        XCTAssertEqual(importError(), .notRegularFile("pipe"))
    }

    func testUserscriptFromAPipeDoesNotBlock() throws {
        let pipe = root.appendingPathComponent("a.user.js")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertThrowsError(try SafarierWorkspace(root: root.appendingPathComponent("store")).importUserScriptWithReport(from: pipe))
    }
}

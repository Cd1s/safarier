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

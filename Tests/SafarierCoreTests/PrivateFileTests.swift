import Darwin
import XCTest
@testable import SafarierCore

final class PrivateFileTests: XCTestCase {
    private var root: URL!
    private var previousMask: mode_t = 0

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("private-\(UUID().uuidString)", isDirectory: true)
        // The default mode of a new file must not matter.
        previousMask = umask(0)
    }

    override func tearDownWithError() throws {
        umask(previousMask)
        try? FileManager.default.removeItem(at: root)
    }

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func testCreatesPrivateFilesAndFolders() throws {
        let folder = root.appendingPathComponent("a/b", isDirectory: true)
        try PrivateFile.createDirectory(at: folder)
        XCTAssertEqual(try mode(folder), 0o700)
        XCTAssertEqual(try mode(root), 0o700, "missing parents are private too")

        let file = folder.appendingPathComponent("file")
        try PrivateFile.write(Data("one".utf8), to: file)
        XCTAssertEqual(try mode(file), 0o600)
        try PrivateFile.write(Data("two".utf8), to: file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "two")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["file"])
        XCTAssertThrowsError(try PrivateFile.create(file), "an existing file is not reused")
    }

    func testDoesNotFollowLinks() throws {
        try PrivateFile.createDirectory(at: root)
        let victim = root.appendingPathComponent("victim"), link = root.appendingPathComponent("link")
        try Data("keep".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        XCTAssertThrowsError(try PrivateFile.openForAppending(link))
        XCTAssertThrowsError(try PrivateFile.create(link))
        try PrivateFile.write(Data("new".utf8), to: link)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "keep", "the link is replaced, not its target")
    }

    func testClosesOnlyFoldersItWasAskedTo() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try PrivateFile.createDirectory(at: root, closing: false)
        XCTAssertEqual(try mode(root), 0o755)
        try PrivateFile.createDirectory(at: root)
        XCTAssertEqual(try mode(root), 0o700)
        let file = root.appendingPathComponent("file")
        try PrivateFile.create(file)
        XCTAssertThrowsError(try PrivateFile.createDirectory(at: file))
    }

    func testRunnerLogIsPrivateAndKeepsItsContent() throws {
        try PrivateFile.createDirectory(at: root)
        let log = root.appendingPathComponent("runner.log")
        try Data("old\n".utf8).write(to: log)
        chmod(log.path, 0o644)
        let exited = expectation(description: "exit")
        _ = try FoundationProcessSpawner { _ in exited.fulfill() }.spawn(
            executableURL: URL(fileURLWithPath: "/bin/echo"), arguments: ["new"], environment: [:], logURL: log
        )
        wait(for: [exited], timeout: 10)
        XCTAssertEqual(try mode(log), 0o600)
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "old\nnew\n")
    }

    func testLongAgentSocketPathStaysOutOfTheSharedTemporaryFolder() throws {
        let long = URL(fileURLWithPath: "/Users/" + String(repeating: "n", count: 60) + "/agent/\(UUID().uuidString).sock")
        let path = AgentSocketPath.bindablePath(for: long)
        XCTAssertLessThan(path.utf8.count, 100)
        XCTAssertEqual(path, AgentSocketPath.bindablePath(for: long), "the command line must find the same path")
        XCTAssertFalse(path.hasPrefix("/tmp/"), path)
        XCTAssertEqual(try mode(URL(fileURLWithPath: path).deletingLastPathComponent()) & 0o077, 0, "other accounts cannot reach it")
        XCTAssertEqual(AgentSocketPath.bindablePath(for: URL(fileURLWithPath: "/short/a.sock")), "/short/a.sock")
    }
}

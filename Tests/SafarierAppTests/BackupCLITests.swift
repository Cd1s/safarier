import XCTest
import SafarierBackup
import SafarierCore
@testable import Safarier

@MainActor
final class BackupCLITests: XCTestCase {
    private var folder: URL!
    private var previousHome: String?
    private var file: String { folder.appendingPathComponent("test.safarierbackup").path }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("backup-cli-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        previousHome = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        use("a")
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("SAFARIER_HOME", previousHome, 1) } else { unsetenv("SAFARIER_HOME") }
        try? FileManager.default.removeItem(at: folder)
    }

    private func use(_ home: String) { setenv("SAFARIER_HOME", folder.appendingPathComponent(home).path, 1) }

    private func workspace(_ home: String) -> SafarierWorkspace { SafarierWorkspace(root: folder.appendingPathComponent(home)) }

    /// Runs a command with the passphrase in a pipe.
    private func run(_ arguments: [String], passphrase: String) throws -> Int32 {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data((passphrase + "\n").utf8))
        try pipe.fileHandleForWriting.close()
        return ManagerCLI.run(["backup"] + arguments + ["--passphrase-fd", "\(pipe.fileHandleForReading.fileDescriptor)"])
    }

    func testExportInspectAndImport() throws {
        let profile = Profile(name: "Travel", mode: .persistent, notes: "window seat")
        try workspace("a").profiles.insert(profile)
        XCTAssertEqual(try run(["export", file, "--profile", "Travel"], passphrase: "a long passphrase"), 0)
        XCTAssertTrue(try BackupArchive.isEncrypted(URL(fileURLWithPath: file)))
        XCTAssertEqual(try run(["export", file], passphrase: "a long passphrase"), 1, "an existing file is not replaced")

        use("b")
        XCTAssertEqual(try run(["inspect", file], passphrase: "a long passphrase"), 0)
        XCTAssertEqual(try run(["import", file, "--yes"], passphrase: "another passphrase"), 1)
        XCTAssertEqual(try run(["import", file], passphrase: "a long passphrase"), 64, "only shows what it would do")
        XCTAssertEqual(try workspace("b").profiles.all(), [])
        XCTAssertEqual(try run(["import", file, "--yes"], passphrase: "a long passphrase"), 0)
        XCTAssertEqual(try workspace("b").profiles.all(), [profile])
        XCTAssertEqual(try run(["import", file, "--yes"], passphrase: "a long passphrase"), 0)
        XCTAssertEqual(try workspace("b").profiles.all().map(\.name), ["Travel", Profile.duplicateName(for: "Travel", existing: ["Travel"])])
    }

    func testWithoutEncryption() throws {
        try workspace("a").profiles.insert(Profile(name: "Travel", mode: .persistent))
        XCTAssertEqual(ManagerCLI.run(["backup", "export", file, "--no-encryption", "--website-data"]), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        XCTAssertEqual(ManagerCLI.run(["backup", "export", file, "--no-encryption"]), 0)
        use("b")
        XCTAssertEqual(ManagerCLI.run(["backup", "import", file, "--yes"]), 0)
        XCTAssertEqual(try workspace("b").profiles.all().map(\.name), ["Travel"])
    }

    /// A name from a file must not look like a line of ours or move the cursor of the terminal.
    func testNamesCannotForgeTheSummary() async throws {
        let workspace = self.workspace("a")
        try workspace.profiles.insert(Profile(name: "Shop\u{1B}[2K\nEncrypted\u{202E}", mode: .persistent))
        let url = URL(fileURLWithPath: file)
        try await BackupExporter(workspace: workspace, credentials: InMemoryCredentialStore()).export(to: url, options: BackupOptions(passphrase: nil))
        let plan = try await BackupImporter(workspace: self.workspace("b"), credentials: InMemoryCredentialStore()).plan(for: BackupArchive(url: url, passphrase: nil))
        let lines = BackupText.lines(plan)
        XCTAssertTrue(lines[0].contains("Shop[2KEncrypted"), lines[0])
        XCTAssertFalse(lines.contains { $0.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x202E } })
    }

    /// The command line of a process is visible to every other one, so there is no option that takes the passphrase.
    func testAPassphraseIsNotAcceptedAsAnArgument() throws {
        try workspace("a").profiles.insert(Profile(name: "Travel", mode: .persistent))
        for option in ["--passphrase", "--password", "--passphrase=a long passphrase", "--website-dta"] {
            XCTAssertEqual(try run(["export", file, option, "a long passphrase"], passphrase: "a long passphrase"), 64, option)
        }
        XCTAssertEqual(try run(["export", file], passphrase: "short"), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
    }
}

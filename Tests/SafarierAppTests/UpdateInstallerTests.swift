import CryptoKit
import XCTest
import SafarierCore
@testable import Safarier

/// Installs real, ad-hoc signed app bundles from real zip files into a scratch folder.
@MainActor
final class UpdateInstallerTests: XCTestCase {
    private typealias InstallError = UpdateInstaller.InstallError
    private struct RelaunchFailed: Error {}

    private var root: URL!
    private var applications: URL { root.appendingPathComponent("Applications", isDirectory: true) }
    private var target: URL { applications.appendingPathComponent("Safarier.app", isDirectory: true) }
    private let zip = ReleaseAsset(name: "Safarier-v2.0.0-macOS-arm64.zip", downloadURL: URL(string: "https://github.com/Cd1s/safarier/releases/download/v2.0.0/Safarier-v2.0.0-macOS-arm64.zip")!)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try makeApp(at: target, version: "1.0.0")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: applications.path)
        try? FileManager.default.removeItem(at: root)
    }

    func testInstallsVerifiedUpdateAndRemovesTheOldVersion() async throws {
        let relaunched = try await install(try makeZip(version: "2.0.0"))
        XCTAssertEqual(relaunched, [target])
        XCTAssertEqual(installedVersion, "2.0.0")
        XCTAssertEqual(try leftovers(), [])
    }

    func testRefusesReleaseWithoutChecksum() async throws {
        await assertRefused(try makeZip(version: "2.0.0"), .checksumMissing, checksum: .missing)
    }

    func testRefusesWrongOrUnreachableChecksum() async throws {
        let package = try makeZip(version: "2.0.0")
        await assertRefused(package, .checksumMismatch, checksum: .text(String(repeating: "0", count: 64)))
        await assertRefused(package, .checksumMismatch, checksum: .text(""))
        await assertRefused(package, .checksumDownloadFailed, checksum: .unreachable)
    }

    func testRefusesAnotherAppOrAnotherVersion() async throws {
        await assertRefused(try makeZip(version: "2.0.0", identifier: "com.example.other"), .wrongApp)
        await assertRefused(try makeZip(version: "3.0.0"), .versionMismatch(found: "3.0.0", expected: "v2.0.0"))
        await assertRefused(try makeZip(version: "0.9.0"), .versionMismatch(found: "0.9.0", expected: "v2.0.0"))
    }

    func testRefusesDowngradeOfTheRunningOrInstalledVersion() async throws {
        let package = try makeZip(version: "2.0.0")
        await assertRefused(package, .notNewer(found: "2.0.0", installed: "2.0.0"), runningVersion: "2.0.0")
        await assertRefused(package, .notNewer(found: "2.0.0", installed: "2.1.0"), runningVersion: "2.1.0")
        // Another updater replaced the files while this process kept running.
        try FileManager.default.removeItem(at: target)
        try makeApp(at: target, version: "2.5.0")
        await assertRefused(package, .notNewer(found: "2.0.0", installed: "2.5.0"), keeps: "2.5.0")
    }

    func testRefusesVersionThatNeedsANewerSystem() async throws {
        await assertRefused(try makeZip(version: "2.0.0", minimumSystem: "99.1"), .systemTooOld("99.1"))
    }

    func testRefusesContentNextToTheApp() async throws {
        let package = try makeZip(version: "2.0.0", extra: { folder in
            try self.makeApp(at: folder.appendingPathComponent("Helper.app", isDirectory: true), version: "2.0.0")
        })
        await assertRefused(package, .unexpectedContent("Helper.app"))
    }

    func testRefusesPackageWithoutTheApp() async throws {
        let folder = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("README"))
        await assertRefused(try archive(folder), .appMissing)
    }

    func testRefusesLinksThatLeaveTheApp() async throws {
        func package(linkTo destination: String) throws -> Data {
            try makeZip(version: "2.0.0", extra: { folder in
                try FileManager.default.createSymbolicLink(atPath: folder.path + "/Safarier.app/Contents/link", withDestinationPath: destination)
            })
        }
        for destination in ["/etc/hosts", "../..", "missing"] {
            await assertRefused(try package(linkTo: destination), .unexpectedContent("Contents/link"))
        }
        let folder = try makePackageFolder { folder in
            try FileManager.default.createSymbolicLink(atPath: folder.path + "/Safarier.app/Contents/link", withDestinationPath: "Info.plist")
        }
        XCTAssertEqual(try UpdateInstaller.packagedApp(in: folder).lastPathComponent, "Safarier.app", "a link inside the app is normal bundle structure")
    }

    func testRefusesWhenTheAppItselfIsALink() throws {
        let folder = root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Safarier.app"), withDestinationURL: target)
        XCTAssertThrowsError(try UpdateInstaller.packagedApp(in: folder)) {
            XCTAssertEqual($0 as? InstallError, .unexpectedContent("Safarier.app"))
        }
    }

    func testRefusesModifiedApp() async throws {
        let package = try makeZip(version: "2.0.0", afterSigning: { app in
            try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/Resources/data.txt"))
        })
        do {
            try await install(package)
            XCTFail("a broken signature must stop the installation")
        } catch InstallError.commandFailed(let tool, _) {
            XCTAssertEqual(tool, "codesign")
        }
        XCTAssertEqual(installedVersion, "1.0.0")
    }

    func testRefusesWhileEnvironmentsRun() async throws {
        let package = try makeZip(version: "2.0.0")
        await assertRefused(package, .environmentsRunning(2), running: { 2 })
        // Started during the download.
        var checks = 0
        await assertRefused(package, .environmentsRunning(1), running: { checks += 1; return checks > 1 ? 1 : 0 })
        XCTAssertEqual(checks, 2)
    }

    func testRefusesReadOnlyAndTranslocatedLocationsBeforeDownloading() async throws {
        let package = try makeZip(version: "2.0.0")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: applications.path)
        await assertRefused(package, .locationNotWritable(applications.path), downloads: 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: applications.path)

        var installer = makeInstaller(package, checksum: .correct)
        installer.target = URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/0000/d/Safarier.app", isDirectory: true)
        XCTAssertThrowsError(try installer.checkTarget()) { XCTAssertEqual($0 as? InstallError, .translocated) }
    }

    func testFailedReplacementKeepsTheOldVersion() async throws {
        var installer = makeInstaller(try makeZip(version: "2.0.0"), checksum: .correct)
        installer.swap = { _, _ in throw POSIXError(.EPERM) }
        do {
            try await installer.install(release(checksum: .correct), zip: zip) { _ in XCTFail("nothing to relaunch") }
            XCTFail("the error must reach the caller")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EPERM)
        }
        XCTAssertEqual(installedVersion, "1.0.0")
        XCTAssertEqual(try leftovers(), [])
    }

    func testFailedRelaunchPutsTheOldVersionBack() async throws {
        let installer = makeInstaller(try makeZip(version: "2.0.0"), checksum: .correct)
        do {
            try await installer.install(release(checksum: .correct), zip: zip) { app in
                XCTAssertEqual(self.installedVersion, "2.0.0")
                throw RelaunchFailed()
            }
            XCTFail("the error must reach the caller")
        } catch is RelaunchFailed {}
        XCTAssertEqual(installedVersion, "1.0.0")
        XCTAssertEqual(try leftovers(), [])
    }

    /// Volumes that cannot swap two folders in one step.
    func testSwapByMovingIsReversible() throws {
        let other = applications.appendingPathComponent("New.app", isDirectory: true)
        try makeApp(at: other, version: "2.0.0")
        try UpdateInstaller.swapByMoving(other, target)
        XCTAssertEqual(installedVersion, "2.0.0")
        XCTAssertEqual(version(of: other), "1.0.0")
        XCTAssertThrowsError(try UpdateInstaller.swapByMoving(applications.appendingPathComponent("Missing.app"), target))
        XCTAssertEqual(installedVersion, "2.0.0", "a failed move must leave the installed app in place")
        XCTAssertEqual(try leftovers(), ["New.app"])
    }

    /// Each of the renames fails once, and with `stuck` every later one as well.
    func testFailedStepOfASwapPutsTheOldVersionBackOrNamesItsPlace() throws {
        let other = applications.appendingPathComponent("New.app", isDirectory: true)
        try makeApp(at: other, version: "2.0.0")
        func swap(failingAt step: Int, stuck: Bool = false) -> Error? {
            var count = 0
            do {
                try UpdateInstaller.swapByMoving(other, target) { from, to in
                    count += 1
                    if count == step || (stuck && count > step) { throw CocoaError(.fileWriteNoPermission) }
                    try FileManager.default.moveItem(at: from, to: to)
                }
                return nil
            } catch { return error }
        }
        for step in 1...3 {
            XCTAssertTrue(swap(failingAt: step) is CocoaError, "\(step)")
            XCTAssertEqual(installedVersion, "1.0.0", "\(step)")
            XCTAssertEqual(version(of: other), "2.0.0", "\(step)")
            XCTAssertEqual(try leftovers(), ["New.app"], "\(step)")
        }
        guard case .previousVersionMoved(let path)? = swap(failingAt: 3, stuck: true) as? InstallError else { return XCTFail("must say where the old version is") }
        XCTAssertEqual(version(of: URL(fileURLWithPath: path)), "1.0.0")
        XCTAssertTrue(InstallError.previousVersionMoved(path).localizedDescription.contains(path))
    }

    func testOldVersionIsNamedWhenItCannotBePutBackAfterAFailedRelaunch() async throws {
        var installer = makeInstaller(try makeZip(version: "2.0.0"), checksum: .correct)
        var swaps = 0
        installer.swap = { first, second in
            swaps += 1
            if swaps > 1 { throw POSIXError(.EPERM) }
            try UpdateInstaller.swapDirectories(first, second)
        }
        do {
            try await installer.install(release(checksum: .correct), zip: zip) { _ in throw RelaunchFailed() }
            XCTFail("the error must reach the caller")
        } catch InstallError.previousVersionMoved(let path) {
            XCTAssertEqual(version(of: URL(fileURLWithPath: path)), "1.0.0")
            XCTAssertFalse(UpdateInstaller.isStagedName((path as NSString).lastPathComponent), "a later update must not delete it")
        }
    }

    func testOldVersionStaysUntilTheNewOneHasStarted() async throws {
        let installer = makeInstaller(try makeZip(version: "2.0.0"), checksum: .correct)
        try await installer.install(release(checksum: .correct), zip: zip) { _ in
            try await Task.sleep(for: .milliseconds(200))
            let kept = try XCTUnwrap(self.leftovers().first)
            XCTAssertEqual(self.version(of: self.applications.appendingPathComponent(kept)), "1.0.0")
        }
        XCTAssertEqual(try leftovers(), [])
    }

    func testCleanUpDeletesOnlyItsOwnFolders() async throws {
        let stale = UpdateInstaller.stagedPrefix + UUID().uuidString + ".app"
        let link = UpdateInstaller.stagedPrefix + UUID().uuidString + ".app"
        let others = [UpdateInstaller.stagedPrefix + "notes.app", UpdateInstaller.stagedPrefix + UUID().uuidString, ".Safarier-previous-\(UUID().uuidString).app"]
        for name in [stale] + others {
            try FileManager.default.createDirectory(at: applications.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(atPath: applications.path + "/" + link, withDestinationPath: root.path)
        _ = try await install(try makeZip(version: "2.0.0"))
        XCTAssertEqual(Set(try leftovers()), Set(others + [link]))
    }

    func testRunningProfileIDsListsLocksOfOtherProcessesOnly() throws {
        let workspace = SafarierWorkspace(root: root)
        let own = UUID(), foreign = UUID(), stale = UUID()
        let ownLock = try ProfileLock.acquire(profileID: own, in: workspace.locksDirectory)
        let foreignLock = try ProfileLock.acquire(profileID: foreign, in: workspace.locksDirectory)
        try Data("1\n".utf8).write(to: workspace.locksDirectory.appendingPathComponent("\(foreign.uuidString).lock"))
        try ProfileLock.acquire(profileID: stale, in: workspace.locksDirectory).release()
        XCTAssertEqual(workspace.runningProfileIDs(), [foreign])
        ownLock.release()
        foreignLock.release()
    }

    // MARK: - Fixtures

    private enum Checksum { case correct, missing, unreachable, text(String) }

    private var installedVersion: String? { version(of: target) }

    private func version(of app: URL) -> String? {
        UpdateInstaller.infoDictionary(of: app)?["CFBundleShortVersionString"] as? String
    }

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: applications.path).filter { $0 != "Safarier.app" }
    }

    private func release(checksum: Checksum) -> ReleaseInfo {
        var assets = [zip]
        if case .missing = checksum {} else {
            assets.append(ReleaseAsset(name: zip.name + ".sha256", downloadURL: zip.downloadURL.appendingPathExtension("sha256")))
        }
        return ReleaseInfo(tagName: "v2.0.0", name: "2.0.0", body: "", htmlURL: UpdateChecker.releasesURL, assets: assets)
    }

    private var downloadCount = 0

    private func makeInstaller(
        _ package: Data, checksum: Checksum, runningVersion: String = "1.0.0", running: @escaping () -> Int = { 0 }
    ) -> UpdateInstaller {
        UpdateInstaller(
            target: target,
            runningVersion: runningVersion,
            download: { url in
                self.downloadCount += 1
                guard url.pathExtension == "sha256" else { return package }
                switch checksum {
                case .correct: return Data((SHA256.hash(data: package).map { String(format: "%02x", $0) }.joined() + "  update.zip\n").utf8)
                case .text(let text): return Data(text.utf8)
                case .missing, .unreachable: throw URLError(.timedOut)
                }
            },
            runningEnvironments: running
        )
    }

    @discardableResult
    private func install(_ package: Data) async throws -> [URL] {
        var relaunched: [URL] = []
        try await makeInstaller(package, checksum: .correct).install(release(checksum: .correct), zip: zip) { relaunched.append($0) }
        return relaunched
    }

    private func assertRefused(
        _ package: @autoclosure () throws -> Data, _ expected: UpdateInstaller.InstallError, checksum: Checksum = .correct,
        runningVersion: String = "1.0.0", keeps: String = "1.0.0", downloads: Int? = nil, running: @escaping () -> Int = { 0 },
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        downloadCount = 0
        do {
            let installer = makeInstaller(try package(), checksum: checksum, runningVersion: runningVersion, running: running)
            try await installer.install(release(checksum: checksum), zip: zip) { _ in XCTFail("must not relaunch", file: file, line: line) }
            XCTFail("the update must be refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? InstallError, expected, "\(error)", file: file, line: line)
        }
        XCTAssertEqual(installedVersion, keeps, file: file, line: line)
        XCTAssertEqual(try? leftovers(), [], file: file, line: line)
        if let downloads { XCTAssertEqual(downloadCount, downloads, file: file, line: line) }
    }

    private func makePackageFolder(
        version: String = "2.0.0", identifier: String = "sh.safarier.app", minimumSystem: String = "14.0",
        extra: (URL) throws -> Void = { _ in }
    ) throws -> URL {
        let folder = root.appendingPathComponent("package-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try makeApp(at: folder.appendingPathComponent("Safarier.app", isDirectory: true), version: version, identifier: identifier, minimumSystem: minimumSystem)
        try extra(folder)
        return folder
    }

    private func makeZip(
        version: String, identifier: String = "sh.safarier.app", minimumSystem: String = "14.0",
        extra: (URL) throws -> Void = { _ in }, afterSigning: (URL) throws -> Void = { _ in }
    ) throws -> Data {
        let folder = try makePackageFolder(version: version, identifier: identifier, minimumSystem: minimumSystem, extra: extra)
        try afterSigning(folder.appendingPathComponent("Safarier.app", isDirectory: true))
        return try archive(folder)
    }

    private func archive(_ folder: URL) throws -> Data {
        let file = root.appendingPathComponent("\(UUID().uuidString).zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", folder.path, file.path])
        return try Data(contentsOf: file)
    }

    private func makeApp(at app: URL, version: String, identifier: String = "sh.safarier.app", minimumSystem: String = "14.0") throws {
        let files = FileManager.default
        for folder in ["MacOS", "Resources"] {
            try files.createDirectory(at: app.appendingPathComponent("Contents/\(folder)"), withIntermediateDirectories: true)
        }
        try files.copyItem(atPath: "/usr/bin/true", toPath: app.path + "/Contents/MacOS/Safarier")
        try Data("data".utf8).write(to: app.appendingPathComponent("Contents/Resources/data.txt"))
        let info: [String: Any] = [
            "CFBundleExecutable": "Safarier", "CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version, "LSMinimumSystemVersion": minimumSystem,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
    }

    private func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
    }
}

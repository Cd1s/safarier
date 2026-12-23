import AppKit
import SafarierCore
import WebKit
import XCTest
@testable import SafarierWebKit
@testable import Safarier

/// A temporary environment leaves nothing that names a website when it ends.
@MainActor
final class TemporaryEnvironmentTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/sfr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Quitting (⌘Q, or closing the last window).
    func testQuittingRemovesTheLogOfTemporaryEnvironmentsOnly() throws {
        _ = NSApplication.shared
        let workspace = SafarierWorkspace(root: root)
        try FileManager.default.createDirectory(at: workspace.logsDirectory, withIntermediateDirectories: true)
        for (mode, remains) in [(ProfileMode.ephemeral, false), (.persistent, true)] {
            let profile = Profile(name: "quit", mode: mode)
            let values = UserScriptValueStore(baseDirectory: workspace.userScriptStorageDirectory)
            let script = UUID()
            let configuration = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil)
            let session = BrowserSession(
                profile: profile, output: try configuration.make(profile: profile, proxy: nil, processLanguages: []),
                outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: workspace
            )
            let log = workspace.runnerLogURL(for: profile.id)
            try Data("[load-error] example.com".utf8).write(to: log)
            values.setValue("example.com", profileID: profile.id, scriptID: script, key: "k")
            session.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            XCTAssertEqual(FileManager.default.fileExists(atPath: log.path), remains, "\(mode)")
            XCTAssertEqual(values.getValue(profileID: profile.id, scriptID: script, key: "k") != nil, remains, "\(mode)")
        }
    }

    /// The manager ends an environment with a signal, which AppKit does not see. This runs the real Runner.
    func testEndedRunnerRemovesItsLog() throws {
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Safarier")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: executable.path), "needs the built executable")
        let workspace = SafarierWorkspace(root: root)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("XCTest") }
        environment["SAFARIER_HOME"] = root.path
        let group = try workspace.createProfileGroup(name: "Work")
        for (mode, remains) in [(ProfileMode.ephemeral, false), (.persistent, true)] {
            let profile = Profile(name: "ended", mode: mode, groupID: group.id, isPinned: true)
            try workspace.profiles.insert(profile)
            let log = workspace.runnerLogURL(for: profile.id)
            let exited = expectation(description: "the Runner ends")
            let spawner = FoundationProcessSpawner { _ in exited.fulfill() }
            let pid = try RunnerLauncher(executableURL: executable, spawner: spawner, logDirectory: workspace.logsDirectory)
                .launch(workspace.runnerSpec(for: profile, background: true), baseEnvironment: environment)
            let deadline = Date().addingTimeInterval(30)
            // The first window prints the capability report.
            func isReady() -> Bool { (try? String(contentsOf: log, encoding: .utf8))?.contains("[capability]") == true }
            while !isReady(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            XCTAssertTrue(isReady(), "\(mode): \((try? String(contentsOf: log, encoding: .utf8)) ?? "no log")")
            kill(pid, SIGTERM)
            wait(for: [exited], timeout: 15)
            XCTAssertEqual(FileManager.default.fileExists(atPath: log.path), remains, "\(mode)")
            XCTAssertEqual(try workspace.profiles.record(id: profile.id), profile, "the environment stays, in its group and pinned")
            let mirror = try String(contentsOf: root.appendingPathComponent("organization.json"), encoding: .utf8)
            XCTAssertTrue(mirror.contains(profile.id.uuidString), "\(mode)")
        }
    }
}

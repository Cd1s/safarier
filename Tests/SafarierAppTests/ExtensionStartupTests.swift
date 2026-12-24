import XCTest
import AppKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 启动页签等扩展载入，但扩展一直不就绪时也只等到超时。
@MainActor
final class ExtensionStartupTests: XCTestCase {
    func testTimeoutStartsEvenWhenExtensionsNeverSettle() async throws {
        var runs = 0
        BrowserSession.runOnce(after: { await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in } }, timeout: 0.1) { runs += 1 }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(runs, 1)
    }

    func testReadyStartsOnceBeforeTimeout() async throws {
        var runs = 0
        BrowserSession.runOnce(after: {}, timeout: 0.3) { runs += 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(runs, 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(runs, 1, "the timeout must not start a second time")
    }

    /// Without enabled extensions there is nothing to wait for: the window is there when `start` returns.
    func testStartsImmediatelyWithoutExtensions() throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/safarier-start-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let profile = Profile(name: "start", mode: .ephemeral)
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, extensionWorkspace: workspace)
            .make(profile: profile, proxy: nil, processLanguages: [])
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: workspace)
        defer {
            session.stopAgentBridge()
            for controller in session.openControllers { controller.window.close() }
        }
        session.start(urls: [], background: true)
        XCTAssertEqual(session.openControllers.count, 1)
    }
}

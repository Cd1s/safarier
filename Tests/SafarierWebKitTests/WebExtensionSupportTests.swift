import XCTest
import WebKit
import SafarierCore
@testable import SafarierWebKit

@MainActor
final class WebExtensionSupportTests: XCTestCase {
    func testAttachLoadsEnabledManifestAndGrantsExplicitPermissions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("webextension-runtime-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Runtime Test","version":"1.0","permissions":["storage"],"host_permissions":["https://example.com/*"],"externally_connectable":{"matches":["https://external.example.org/*"]},"content_scripts":[{"matches":["https://example.com/*"],"js":["content.js"]}]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data("document.documentElement.dataset.extInjected = 'yes';".utf8).write(to: source.appendingPathComponent("content.js"))

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "extensions", mode: .ephemeral)
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id)
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        if #available(macOS 15.4, *) {
            let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
            XCTAssertNotNil(configuration.webExtensionController)
            XCTAssertNotNil(runtime.controller.delegate)
            await runtime.waitUntilSettled()
            XCTAssertEqual(runtime.states[record.id], .loaded, "native extension loading failed: \(String(describing: runtime.states[record.id]))")
            XCTAssertGreaterThan(runtime.grantedMatchPatternCounts[record.id] ?? 0, 0)
            let context = try XCTUnwrap(runtime.context(for: record.id))
            XCTAssertFalse(context.hasAccessToPrivateData)
            XCTAssertFalse(context.isInspectable)
            let targetURL = URL(string: "https://example.com/hello")!
            XCTAssertEqual(context.permissionStatus(for: targetURL), .grantedExplicitly)
            let externalURL = URL(string: "https://external.example.org/hello")!
            XCTAssertNotEqual(context.permissionStatus(for: externalURL), .grantedExplicitly)
        } else {
            XCTAssertNil(mount.runtime)
            XCTAssertEqual(mount.state.name, "unavailable")
        }
    }

    func testSyncExtensionsRevokesAndReloadsOnConfigChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("webextension-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Sync Test","version":"1.0","permissions":["storage"],"host_permissions":["https://example.com/*"]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "sync-ext", mode: .ephemeral)
        var record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id)
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        if #available(macOS 15.4, *) {
            let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
            await runtime.waitUntilSettled()
            XCTAssertEqual(runtime.states[record.id], .loaded)
            XCTAssertEqual(runtime.context(for: record.id)?.hasAccessToPrivateData, false)

            record.allowInPrivateBrowsing = true
            let reloadReport = await runtime.syncExtensions([record])
            XCTAssertFalse(reloadReport.hasFailures)
            XCTAssertTrue(reloadReport.unloadedIDs.contains(record.id))
            XCTAssertEqual(reloadReport.states[record.id], .loaded)
            XCTAssertEqual(runtime.context(for: record.id)?.hasAccessToPrivateData, true)

            let revokeReport = await runtime.syncExtensions([])
            XCTAssertFalse(revokeReport.hasFailures)
            XCTAssertTrue(revokeReport.unloadedIDs.contains(record.id))
            XCTAssertNil(runtime.context(for: record.id))
            XCTAssertNil(runtime.states[record.id])
        } else {
            XCTAssertNil(mount.runtime)
            XCTAssertEqual(mount.state.name, "unavailable")
        }
    }

    func testAttachWithoutEnabledRecordsKeepsControllerReadyForLaterInstall() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("webextension-empty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: Profile(name: "empty", mode: .ephemeral), workspace: workspace, to: configuration)
        if #available(macOS 15.4, *) {
            XCTAssertNotNil(mount.runtime)
            XCTAssertEqual(mount.state.name, "notRequested")
            XCTAssertNotNil(configuration.webExtensionController)
        } else {
            XCTAssertNil(mount.runtime)
            XCTAssertEqual(mount.state.name, "unavailable")
        }
    }

    func testSyncReportSupersededDefaultsFalseAndPreservesFlag() {
        let normal = WebExtensionSyncReport()
        XCTAssertFalse(normal.superseded)
        XCTAssertFalse(normal.hasFailures)

        let stale = WebExtensionSyncReport(superseded: true)
        XCTAssertTrue(stale.superseded)
        XCTAssertFalse(stale.hasFailures)
        XCTAssertNotEqual(normal, stale)
    }

    func testForceReloadAndInPlaceReplaceTriggersReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("webextension-force-reload-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Reload Signature Test","version":"1.0","permissions":["storage"]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data("console.log('initial');".utf8).write(to: source.appendingPathComponent("content.js"))

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "reload-ext", mode: .ephemeral)
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id)
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        if #available(macOS 15.4, *) {
            let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
            await runtime.waitUntilSettled()
            XCTAssertEqual(runtime.states[record.id], .loaded)

            let noopReport = await runtime.syncExtensions([record])
            XCTAssertFalse(noopReport.superseded)
            XCTAssertFalse(noopReport.hasFailures)
            XCTAssertTrue(noopReport.unloadedIDs.isEmpty)

            let forcedReport = await runtime.syncExtensions([record], forceReload: true)
            XCTAssertFalse(forcedReport.superseded)
            XCTAssertFalse(forcedReport.hasFailures)
            XCTAssertTrue(forcedReport.unloadedIDs.contains(record.id))
            XCTAssertEqual(forcedReport.states[record.id], .loaded)

            let installedDir = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
            let sigBefore = WebExtensionRuntime.computeResourceSignature(at: installedDir)
            try Data("console.log('updated-in-place-payload');".utf8).write(to: source.appendingPathComponent("content.js"))
            _ = try workspace.importExtension(from: source, replaceExisting: true)
            let sigAfter = WebExtensionRuntime.computeResourceSignature(at: installedDir)
            XCTAssertNotEqual(sigBefore, sigAfter)

            let diffReport = await runtime.syncExtensions([record])
            XCTAssertFalse(diffReport.superseded)
            XCTAssertFalse(diffReport.hasFailures)
            XCTAssertTrue(diffReport.unloadedIDs.contains(record.id))
            XCTAssertEqual(diffReport.states[record.id], .loaded)
        } else {
            XCTAssertNil(mount.runtime)
            XCTAssertEqual(mount.state.name, "unavailable")
        }
    }

    func testUserScriptInjectsIntoWKWebViewWithGMAPIs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-wk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let scriptURL = root.appendingPathComponent("inject-test.user.js")
        try Data("""
        // ==UserScript==
        // @name         WK Inject Test
        // @version      1.0.0
        // @match        https://example.com/*
        // @run-at       document-end
        // @grant        GM_setValue
        // @grant        GM_getValue
        // @grant        GM_addStyle
        // ==/UserScript==
        GM_addStyle('body { background-color: rgb(1, 2, 3); }');
        GM_setValue('k1', 'v1');
        window.__sfrUserScriptRan = GM_info.script.name + ':' + GM_getValue('k1');
        """.utf8).write(to: scriptURL)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "userscripts", mode: .ephemeral)
        let record = try workspace.importUserScript(from: scriptURL)
        try workspace.enableUserScript(record.id, for: profile.id)

        let configuration = WKWebViewConfiguration()
        let mount = try UserScriptSupport.attach(profile: profile, workspace: workspace, to: configuration)
        XCTAssertEqual(mount.state.name, "active")
        XCTAssertEqual(configuration.userContentController.userScripts.count, 1)

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        let navDelegate = NavigationWaiter()
        webView.navigationDelegate = navDelegate
        webView.loadHTMLString("<html><body><h1>Hello</h1></body></html>", baseURL: URL(string: "https://example.com/test"))
        await navDelegate.waitForFinish()

        let value = try await webView.callAsyncJavaScript(
            "return window.__sfrUserScriptRan;",
            arguments: [:],
            in: nil,
            contentWorld: UserScriptRuntime.contentWorld(for: record.id)
        ) as? String
        XCTAssertEqual(value, "WK Inject Test:v1")
        let pageBridgeExposed = try await webView.evaluateJavaScript(
            "Boolean(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.safarierGM)"
        ) as? Bool
        XCTAssertEqual(pageBridgeExposed, false)
        let bg = try await webView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
        XCTAssertEqual(bg, "rgb(1, 2, 3)")
    }

    func testUserScriptZeroInjectionWhenNoneEnabled() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-empty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let configuration = WKWebViewConfiguration()
        let mount = try UserScriptSupport.attach(profile: Profile(name: "clean", mode: .ephemeral), workspace: workspace, to: configuration)
        XCTAssertEqual(mount.state.name, "notRequested")
        XCTAssertTrue(configuration.userContentController.userScripts.isEmpty)
    }
}

@MainActor
private final class NavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false

    func waitForFinish() async {
        if finished { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
        continuation?.resume()
        continuation = nil
    }
}

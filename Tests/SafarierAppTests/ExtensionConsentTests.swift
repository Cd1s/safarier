import XCTest
import AppKit
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// What docs/web-extensions.md promises about a running browser window: nothing is enabled or granted without the user
/// seeing it, and an extension stays inside its environment.
@MainActor
final class ExtensionConsentTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!
    private var sessions: [BrowserSession] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        // Short path: the Agent socket lives under the workspace and Unix socket paths are limited in length.
        root = URL(fileURLWithPath: "/tmp/safarier-consent-\(UUID().uuidString.prefix(8))", isDirectory: true)
        workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
    }

    override func tearDown() async throws {
        let persistent = sessions.filter { !$0.isPrivate }.map(\.profile.id)
        for session in sessions {
            session.stopAgentBridge()
            for controller in session.openControllers {
                if let sheet = controller.window.attachedSheet { controller.window.endSheet(sheet) }
                controller.window.close()
            }
        }
        sessions = []
        for id in persistent { try? await DataStoreManager().removePersistentData(for: id) }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Consent

    /// An extension enabled by an earlier version shows as off. Turning it on lists its permissions first, and only
    /// agreeing enables it, with the listed permissions and no others.
    func testPanelAsksBeforeEnabling() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "Panel", mode: .ephemeral)
        var record = try install(#"{"manifest_version":3,"name":"Asker","version":"1","permissions":["cookies"],"host_permissions":["https://shop.example.com/*"],"optional_permissions":["tabs"]}"#)
        record.enabledProfileIDs = [profile.id]
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([record])
        let session = try makeSession(profile)
        let controller = session.openWindow(url: nil)
        let panel = UserScriptsPopoverController(windowController: controller)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()
        XCTAssertTrue(runtime.contexts.isEmpty)

        XCTAssertEqual(try toggle(in: panel).state, .off, "never confirmed, so it is not on")
        try turnOn(panel)
        var sheet = try await sheet(of: controller)
        let text = Self.text(in: sheet)
        for item in ["Panel", "Asker", "cookies", "https://shop.example.com/*", "tabs"] { XCTAssertTrue(text.contains(item), "\(item) is missing from: \(text)") }
        XCTAssertTrue(runtime.contexts.isEmpty)
        XCTAssertTrue(try workspace.enabledExtensions(for: profile.id).isEmpty)

        controller.window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        await wait { controller.window.attachedSheet == nil }
        XCTAssertTrue(try workspace.enabledExtensions(for: profile.id).isEmpty, "declined")
        panel.rebuildContent()
        XCTAssertEqual(try toggle(in: panel).state, .off)

        try turnOn(panel)
        sheet = try await self.sheet(of: controller)
        controller.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await wait { runtime.states[record.id] == .loaded }
        XCTAssertEqual(try workspace.enabledExtensions(for: profile.id).map(\.id), [record.id])
        let context = try XCTUnwrap(runtime.contexts[record.id])
        XCTAssertEqual(context.grantedPermissions.keys.map(\.rawValue), ["cookies"])
        XCTAssertEqual(context.grantedPermissionMatchPatterns.keys.map(\.string), ["https://shop.example.com/*"])
        panel.rebuildContent()
        XCTAssertEqual(try toggle(in: panel).state, .on)
    }

    /// Optional permissions: asked for by name, for this environment, and refused unless the user allows them.
    /// Temporary Private environments never get network filtering rules, not even by asking later.
    func testOptionalPermissionsAreAskedFor() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "Optional", mode: .ephemeral)
        let record = try install(#"{"manifest_version":3,"name":"Later","version":"1","optional_permissions":["cookies"]}"#, enabledFor: profile)
        let (session, bridge, context) = try await loadedSession(profile, record)
        let controller = session.openWindow(url: nil)
        let tab = bridge.tab(for: controller)

        let answers: [(NSApplication.ModalResponse, Set<WKWebExtension.Permission>)] = [(.alertSecondButtonReturn, []), (.alertFirstButtonReturn, [.cookies])]
        for (code, expected) in answers {
            var answer: Set<WKWebExtension.Permission>?
            bridge.webExtensionController(bridge.controller, promptForPermissions: [.cookies, .declarativeNetRequest], in: tab, for: context) { granted, _ in answer = granted }
            let sheet = try await sheet(of: controller)
            let text = Self.text(in: sheet)
            XCTAssertTrue(text.contains("cookies") && text.contains("Optional") && text.contains("Later"), text)
            XCTAssertNil(answer, "waits for the user")
            controller.window.endSheet(sheet, returnCode: code)
            await wait { answer != nil && controller.window.attachedSheet == nil }
            XCTAssertEqual(answer, expected)
        }

        var rules: Set<WKWebExtension.Permission>?
        bridge.webExtensionController(bridge.controller, promptForPermissions: [.declarativeNetRequest], in: tab, for: context) { granted, _ in rules = granted }
        XCTAssertEqual(rules, [])
        XCTAssertNil(controller.window.attachedSheet)

        let pattern = try WKWebExtension.MatchPattern(string: "https://bank.example.com/*")
        var sites: Set<WKWebExtension.MatchPattern>?
        bridge.webExtensionController(bridge.controller, promptForPermissionMatchPatterns: [pattern], in: tab, for: context) { granted, _ in sites = granted }
        let sheet = try await sheet(of: controller)
        XCTAssertTrue(Self.text(in: sheet).contains("https://bank.example.com/*"))
        controller.window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        await wait { sites != nil }
        XCTAssertEqual(sites, [])
    }

    // MARK: - Isolation

    /// `windows.create({ incognito: true })` in a persistent environment fails and opens nothing.
    func testPrivateWindowIsRefusedInPersistentEnvironment() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "Persistent", mode: .persistent)
        // The badge carries the outcome back without a network request. An ordinary window afterwards proves the API works.
        let record = try install(#"{"manifest_version":3,"name":"Private","version":"1","action":{},"background":{"service_worker":"background.js"}}"#, files: ["background.js": """
        const api = globalThis.browser ?? globalThis.chrome;
        (async () => {
          let text = '';
          try { await api.windows.create({ incognito: true, url: 'about:blank' }); text = 'opened'; } catch (e) { text = 'refused'; }
          try { await api.windows.create({ url: 'about:blank' }); text += ' normal'; } catch (e) { text += ' ' + e.message; }
          await api.action.setBadgeText({ text });
        })();
        """], enabledFor: profile)
        let session = try makeSession(profile)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        await wait(20) { runtime.contexts[record.id]?.action(for: nil)?.badgeText.isEmpty == false }
        XCTAssertEqual(runtime.contexts[record.id]?.action(for: nil)?.badgeText, "refused normal")
        XCTAssertEqual(session.openControllers.count, 1, "only the ordinary window opened")
        XCTAssertFalse(session.isPrivate)
    }

    /// A background service worker should send the same user agent as the environment's pages. Known gap: WebKit hands a
    /// new worker its user agent in a separate message, and a worker that starts first keeps WebKit's default, without
    /// "Version/… Safari/…". Seen in 3 of 60 real Runner launches on CI; no setting we control prevents it.
    func testServiceWorkerUsesTheEnvironmentsUserAgent() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "Agent", mode: .ephemeral)
        let record = try install(#"{"manifest_version":3,"name":"Agent","version":"1","action":{},"background":{"service_worker":"background.js"}}"#,
                                 files: ["background.js": "(globalThis.browser ?? globalThis.chrome).action.setBadgeText({ text: navigator.userAgent });"], enabledFor: profile)
        let (session, _, context) = try await loadedSession(profile, record)
        let controller = session.openWindow(url: URL(string: "about:blank"), background: true)
        await wait(10) { context.action(for: nil)?.badgeText.isEmpty == false }
        let page = try await controller.webView.evaluateJavaScript("navigator.userAgent") as? String
        let options = XCTExpectedFailure.Options()
        options.isStrict = false        // most launches are fine
        XCTExpectFailure("WebKit can start a worker before it has the environment's user agent", options: options) {
            XCTAssertEqual(context.action(for: nil)?.badgeText, page)
        }
        XCTAssertEqual(page?.contains("Safari/"), true, page ?? "")
    }

    /// The same extension in two environments: each copy sees only its own environment's tabs and windows.
    func testExtensionSeesOnlyItsOwnEnvironmentsTabs() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let first = Profile(name: "First", mode: .ephemeral), second = Profile(name: "Second", mode: .ephemeral)
        let record = try install(#"{"manifest_version":3,"name":"Tabs","version":"1","permissions":["tabs"]}"#, enabledFor: first, second)
        let (firstSession, _, firstContext) = try await loadedSession(first, record)
        let (secondSession, _, secondContext) = try await loadedSession(second, record)
        let window = firstSession.openWindow(url: nil, background: true)
        firstSession.openTab(in: window, url: nil, background: true)
        secondSession.openWindow(url: nil, background: true)
        await wait { firstContext.openTabs.count == 2 && secondContext.openTabs.count == 1 }
        XCTAssertEqual(firstContext.openTabs.count, 2)
        XCTAssertEqual(firstContext.openWindows.count, 1)
        XCTAssertEqual(secondContext.openTabs.count, 1)
        XCTAssertEqual(secondContext.openWindows.count, 1)
    }

    // MARK: - Browser window

    /// The toolbar button shows the extension's popup, with the simulated device's pixel ratio like a tab.
    func testOpeningAnExtensionShowsItsPopup() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let device = try XCTUnwrap(MacDeviceModel.presets.first { CGFloat($0.scale) != (NSScreen.main?.backingScaleFactor ?? 1) } ?? MacDeviceModel.presets.first)
        let profile = Profile(name: "Popup", mode: .ephemeral, deviceModel: device.id)
        let record = try install(#"{"manifest_version":3,"name":"Popup","version":"1","action":{"default_popup":"popup.html"}}"#,
                                 files: ["popup.html": "<!doctype html><title>popup</title><body style='width:200px;height:80px'>Popup</body>"], enabledFor: profile)
        let (session, bridge, context) = try await loadedSession(profile, record)
        let controller = session.openWindow(url: URL(string: "about:blank"))
        let button = try XCTUnwrap(controller.extensionsButton)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(button.action), to: button.target, from: button))
        let action = try XCTUnwrap(context.action(for: bridge.tab(for: controller)))
        await wait(10) { action.popupPopover?.isShown == true }
        XCTAssertEqual(action.popupPopover?.isShown, true)
        let popup = try XCTUnwrap(action.popupWebView)
        await wait(10) { !popup.isLoading }
        let ratio = try await popup.evaluateJavaScript("devicePixelRatio") as? Double
        let expected = try await controller.webView.evaluateJavaScript("devicePixelRatio") as? Double
        XCTAssertNotNil(ratio)
        XCTAssertEqual(ratio, expected)
        action.closePopup()
    }

    // MARK: - Helpers

    @discardableResult
    private func install(_ manifest: String, files: [String: String] = [:], enabledFor profiles: Profile...) throws -> SafarierExtensionRecord {
        let source = root.appendingPathComponent("source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: source.appendingPathComponent("manifest.json"))
        for (name, contents) in files { try Data(contents.utf8).write(to: source.appendingPathComponent(name)) }
        let record = try workspace.importExtension(from: source)
        for profile in profiles {
            try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
        }
        return try workspace.extensionRecord(matching: record.id.uuidString)
    }

    private func makeSession(_ profile: Profile) throws -> BrowserSession {
        let choice = SafarierWebKitInfo.userAgentSafariVersion(loadedWebKit: "20621.3.11.11.3", installedSafari: "27.0", safariStagedWebKit: "20625.1.29.18.28")
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), userAgentVersion: choice, extensionWorkspace: workspace)
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: workspace)
        session.onProfilesDidChange = { _ in }
        sessions.append(session)
        return session
    }

    @available(macOS 15.4, *)
    private func loadedSession(_ profile: Profile, _ record: SafarierExtensionRecord) async throws -> (BrowserSession, WebExtensionBridge, WKWebExtensionContext) {
        let session = try makeSession(profile)
        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()
        return (session, try XCTUnwrap(session.extensionHooks as? WebExtensionBridge), try XCTUnwrap(runtime.contexts[record.id]))
    }

    private func wait(_ timeout: TimeInterval = 5, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    private func sheet(of controller: BrowserWindowController) async throws -> NSWindow {
        await wait { controller.window.attachedSheet != nil }
        return try XCTUnwrap(controller.window.attachedSheet, "no question was asked")
    }

    private func toggle(in panel: UserScriptsPopoverController) throws -> NSSwitch {
        let switches = Self.views(NSSwitch.self, in: panel.view)
        XCTAssertEqual(switches.count, 1)
        return try XCTUnwrap(switches.first)
    }

    private func turnOn(_ panel: UserScriptsPopoverController) throws {
        let toggle = try toggle(in: panel)
        toggle.state = .on
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(toggle.action), to: toggle.target, from: toggle))
    }

    private static func views<View: NSView>(_ type: View.Type, in view: NSView) -> [View] {
        (view as? View).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    private static func text(in window: NSWindow) -> String {
        guard let content = window.contentView else { return "" }
        let fields = views(NSTextField.self, in: content).map(\.stringValue)
        return (fields + views(NSTextView.self, in: content).map(\.string)).joined(separator: "\n")
    }
}

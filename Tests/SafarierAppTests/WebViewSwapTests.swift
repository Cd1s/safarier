import AppKit
import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit
@testable import Safarier

/// A tab changes its web view when it goes to an extension's page or back. Everything that is set up once per web view has to
/// work in the next one too, and what belongs to the tab or to the user must not change with it.
@MainActor
final class WebViewSwapTests: XCTestCase {
    private var root: URL!
    private var session: BrowserSession!
    private var extensionURL: URL!
    private var server: HeldHTTPServer?

    override func setUp() async throws {
        _ = NSApplication.shared
        // Short path: the Agent socket lives under the workspace and Unix socket paths are limited in length.
        root = URL(fileURLWithPath: "/tmp/safarier-swap-\(UUID().uuidString.prefix(8))", isDirectory: true)
    }

    override func tearDown() async throws {
        session?.stopAgentBridge()
        for controller in session?.openControllers ?? [] { controller.window.close() }
        session = nil
        server?.stop()
        server = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Agent

    /// The request monitor and the frame names belong to a web view: a wait for a quiet network that still asked the old one
    /// would report an idle page.
    func testAgentFollowsTheTabIntoTheNextWebView() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        try await makeSession()
        let site = try await serve("<title>Site</title><button id='go' onclick=\"fetch('/slow')\">Go</button>")
        let bridge = try session.startAgentBridge()
        let tab = session.openWindow(url: extensionURL)
        try await waitForPage("Extension Page", in: tab)
        let before = await bridge.handle(AgentRequest(action: .snapshot))
        XCTAssertTrue(before.ok, before.error ?? "")
        let quiet = await bridge.handle(AgentRequest(action: .wait, timeoutMs: 8000, condition: "network-idle"))
        XCTAssertTrue(quiet.ok, quiet.error ?? "")

        // A wait that began in the old web view goes on in the new one.
        let old = tab.webView
        let wait = Task { @MainActor in await bridge.handle(AgentRequest(action: .wait, target: "#go", timeoutMs: 15000)) }
        try await Task.sleep(nanoseconds: 300_000_000)
        tab.openURL(site)
        let found = await wait.value
        XCTAssertTrue(found.ok, found.error ?? "")
        XCTAssertFalse(tab.webView === old)

        let click = await bridge.handle(AgentRequest(action: .click, target: "#go"))
        XCTAssertTrue(click.ok, click.error ?? "")
        let held = await waitUntil { self.server?.isHolding == true }
        XCTAssertTrue(held)
        let busy = await bridge.handle(AgentRequest(action: .wait, timeoutMs: 700, condition: "network-idle"))
        XCTAssertFalse(busy.ok)
        XCTAssertTrue(busy.error?.contains("/slow") == true, "the monitor of the new web view names the request: \(busy.error ?? "-")")
        server?.release(body: "")
        let idle = await bridge.handle(AgentRequest(action: .wait, timeoutMs: 8000, condition: "network-idle"))
        XCTAssertTrue(idle.ok, idle.error ?? "")
    }

    /// A script that never answers must not hold up the agent after its page has left the tab.
    func testAgentScriptEndsWithTheReplacedPage() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        try await makeSession()
        let site = try await serve("<title>Site</title>")
        let bridge = try session.startAgentBridge()
        let tab = session.openWindow(url: site)
        try await waitForPage("Site", in: tab)
        let script = Task { @MainActor in await bridge.handle(AgentRequest(action: .eval, script: "await new Promise(() => {});")) }
        try await Task.sleep(nanoseconds: 300_000_000)
        tab.openURL(extensionURL)
        let answer = await script.value
        XCTAssertFalse(answer.ok)
        XCTAssertTrue(answer.error?.contains("another page") == true, answer.error ?? "-")
        try await waitForPage("Extension Page", in: tab)
    }

    /// The time limit of a command and the tab of a download are about the tab, not about the web view it began with.
    func testAgentTimeLimitAndDownloadsBelongToTheTab() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        try await makeSession()
        session.downloads.directory = root
        let site = try await serve("<title>Site</title><a id='file' download='note.txt' href='data:text/plain,note'>File</a>")
        let bridge = try session.startAgentBridge()
        let tab = session.openWindow(url: extensionURL)
        try await waitForPage("Extension Page", in: tab)
        _ = await bridge.handle(AgentRequest(action: .snapshot, tab: 1))
        tab.openURL(site)
        try await waitForPage("Site", in: tab)
        session.openTab(in: tab, url: nil, background: true)

        let endless = await bridge.handle(AgentRequest(action: .eval, tab: 1, script: "await new Promise(() => {});", timeoutMs: 500))
        XCTAssertFalse(endless.ok)
        XCTAssertTrue(endless.error?.contains("did not end within 0.5 seconds") == true, endless.error ?? "-")

        let click = await bridge.handle(AgentRequest(action: .click, tab: 1, target: "#file"))
        XCTAssertTrue(click.ok, click.error ?? "")
        let ended = await bridge.handle(AgentRequest(action: .downloads, tab: 1, timeoutMs: 8000, waits: true))
        XCTAssertEqual(ended.downloads?.map(\.tab), [1], ended.error ?? "")
        // The tab goes back to an extension's page and is still the one the download began in.
        tab.openURL(extensionURL)
        try await waitForPage("Extension Page", in: tab)
        let own = await bridge.handle(AgentRequest(action: .downloads, tab: 1))
        XCTAssertEqual(own.downloads?.map(\.number), [1])
        let other = await bridge.handle(AgentRequest(action: .downloads, tab: 2))
        XCTAssertEqual(other.downloads?.count, 0)
    }

    /// A bookmark is opened like a typed address, which chooses the web view that can show it.
    func testABookmarkOpensFromAnExtensionPage() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        try await makeSession()
        let site = try await serve("<title>Site</title>")
        let tab = session.openWindow(url: extensionURL)
        try await waitForPage("Extension Page", in: tab)
        let item = NSMenuItem(title: "Site", action: nil, keyEquivalent: "")
        item.representedObject = site
        tab.openBookmark(item)
        XCTAssertFalse(tab.isExtensionPage)
        try await waitForPage("Site", in: tab)
        XCTAssertEqual(session.openControllers.count, 1)
    }

    // MARK: - Questions

    /// The dialog of a page that left the tab would block the new page, and files meant for the old page must not reach the new one.
    func testQuestionsOfTheOldPageEndAndTheNewPageCanAsk() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        try await makeSession()
        let site = try await serve("<title>Site</title><script>setTimeout(() => alert('old'), 100);</script>")
        let tab = session.openWindow(url: site)
        let asked = await waitUntil { tab.pageQuestions.first?.message == "old" }
        XCTAssertTrue(asked)
        tab.agentUpload = try AgentUpload(paths: ["/etc/hosts"], frame: nil)

        tab.openURL(extensionURL)
        try await waitForPage("Extension Page", in: tab)
        XCTAssertNil(tab.agentUpload)
        let ended = await waitUntil { tab.pageQuestions.isEmpty && tab.window.attachedSheet == nil }
        XCTAssertTrue(ended, "\(tab.pageQuestions.map(\.message))")

        _ = try await tab.webView.evaluateJavaScript("setTimeout(() => alert('new'), 10); 0")
        let askedAgain = await waitUntil { tab.pageQuestions.first?.message == "new" }
        XCTAssertTrue(askedAgain)
        tab.pageQuestions.first?.answer(true, nil)
        let answered = await waitUntil { tab.pageQuestions.isEmpty }
        XCTAssertTrue(answered)
    }

    /// A site that a swap brought into the tab asks before unsaved input is lost, as in a tab that never showed an extension.
    func testLeavingAPageAsksInTheNewWebView() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        try await makeSession()
        let site = try await serve("""
        <title>Site</title><input id='i'><script>addEventListener('beforeunload', e => { e.preventDefault(); e.returnValue = 'x'; });</script>
        """)
        let bridge = try session.startAgentBridge()
        let tab = session.openWindow(url: extensionURL)
        try await waitForPage("Extension Page", in: tab)
        tab.openURL(site)
        try await waitForPage("Site", in: tab)
        _ = await bridge.handle(AgentRequest(action: .click, target: "#i"))
        let leaving = await bridge.handle(AgentRequest(action: .open, url: "data:text/html,%3Ctitle%3ENext%3C%2Ftitle%3E"))
        XCTAssertEqual(leaving.dialog?.kind, "beforeunload", leaving.message ?? leaving.error ?? "")
        _ = await bridge.handle(AgentRequest(action: .dialog, answer: "dismiss"))
        XCTAssertEqual(tab.webView.title, "Site")
    }

    /// A page may not ask again after a refusal until the user does something in it. Neither the swap nor an extension that
    /// is reloaded is something the user did in the page.
    func testARefusalOutlivesTheWebView() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        try await makeSession()
        let site = try await serve("<title>Site</title>")
        let tab = session.openWindow(url: extensionURL)
        try await waitForPage("Extension Page", in: tab)
        var asked = 0
        tab.externalAppResolver = { _ in .init(appURL: URL(fileURLWithPath: "/Applications/Other.app"), displayName: "Other") }
        tab.externalAppOpener = { _, _ in }
        tab.externalAppConfirmationPresenter = { _, _, _, answer in asked += 1; answer(false) }
        let app = try XCTUnwrap(URL(string: "otherapp://example.invalid/x"))
        func ask() { tab.handlePageExternalAppURL(app, sourceHost: "example.invalid", isSubframe: false, fromSubframe: false) }
        ask()
        ask()
        XCTAssertEqual(asked, 1)

        let runtime = try XCTUnwrap(session.extensionRuntime as? WebExtensionRuntime)
        let record = try XCTUnwrap(try session.workspace.extensionRecords().first)
        XCTAssertEqual(runtime.unload(record), .unloaded)
        XCTAssertFalse(tab.isExtensionPage)
        await runtime.load(record)
        try await waitForPage("Extension Page", in: tab)
        XCTAssertTrue(tab.isExtensionPage)
        ask()
        XCTAssertEqual(asked, 1, "the extension was reloaded")

        let own = try XCTUnwrap(runtime.contexts[record.id]).baseURL
        XCTAssertTrue(tab.load(site, initiator: .content(source: own)))
        try await waitForPage("Site", in: tab)
        ask()
        XCTAssertEqual(asked, 1, "the page left by itself")

        // A real click counts in the new web view as well.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 300, y: 20), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: tab.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { tab.webView.mouseDown(with: event) } else { tab.webView.mouseUp(with: event) }
        }
        ask()
        XCTAssertEqual(asked, 2)
        tab.openURL(extensionURL)
        ask()
        XCTAssertEqual(asked, 3, "the user went to a page")
    }

    // MARK: - Userscripts

    /// The requests a userscript sent for a page end when another page takes its place, whichever web view that one is in.
    func testUserscriptRequestsEndWithTheReplacedPage() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let site = try await serve("<title>Site</title>")
        let slow = site.appendingPathComponent("slow").absoluteString
        try await makeSession(userScript: """
        // ==UserScript==
        // @name Slow
        // @version 1
        // @match *://*/*
        // @grant GM_xmlhttpRequest
        // @connect 127.0.0.1
        // ==/UserScript==
        GM_xmlhttpRequest({ url: '\(slow)' });
        """)
        let scripts = try XCTUnwrap(session.userScriptRuntime)
        scripts.onConnectRequest = { _, answer in answer(.allowOnce) }
        let tab = session.openWindow(url: site)
        let sent = await waitUntil { scripts.activeRequestCount == 1 && self.server?.isHolding == true }
        XCTAssertTrue(sent, "\(scripts.activeRequestCount) requests")
        tab.openURL(extensionURL)
        try await waitForPage("Extension Page", in: tab)
        XCTAssertEqual(scripts.activeRequestCount, 0)
    }

    /// A script keeps the tab it opened when that tab shows an extension's page, and the commands of a page go with it.
    func testScriptsKeepTheTabTheyOpened() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let site = try await serve("<title>Site</title>")
        try await makeSession(userScript: """
        // ==UserScript==
        // @name Opener
        // @version 1
        // @match *://*/*
        // @grant GM_openInTab
        // @grant GM_registerMenuCommand
        // ==/UserScript==
        if (location.pathname === '/') {
          GM_registerMenuCommand('Command', () => {});
          const tab = GM_openInTab(location.origin + '/opened', { active: false });
          tab.onclose = () => { document.title = 'It was closed'; };
          window.addEventListener('close-tab', () => tab.close());
        }
        """)
        let scripts = try XCTUnwrap(session.userScriptRuntime)
        let tab = session.openWindow(url: site)
        let ready = await waitUntil { self.session.openControllers.count == 2 && scripts.menuItems(in: tab.webView).count == 1 }
        XCTAssertTrue(ready)
        let opened = try XCTUnwrap(session.openControllers.first { $0 !== tab })
        opened.openURL(extensionURL)
        try await waitForPage("Extension Page", in: opened)

        // Closing some other tab must not look like the end of this one.
        session.openTab(in: tab, url: nil, background: true).window.close()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(tab.webView.title, "Site")
        _ = try await tab.webView.evaluateJavaScript("window.dispatchEvent(new Event('close-tab')); 0")
        let closed = await waitUntil { self.session.openControllers.count == 1 && tab.webView.title == "It was closed" }
        XCTAssertTrue(closed, "\(session.openControllers.count) tabs, \(tab.webView.title ?? "-")")

        tab.openURL(extensionURL)
        try await waitForPage("Extension Page", in: tab)
        XCTAssertTrue(scripts.menuItems(in: tab.webView).isEmpty)
        XCTAssertTrue(scripts.documents.isEmpty, "nothing is kept about the page that left")
    }

    /// Back from an error page brings back the page that was there, with its script commands and for the agent as well.
    func testBackFromAnErrorPageBringsThePageBackWhole() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let site = try await serve("<title>Site</title>")
        try await makeSession(userScript: """
        // ==UserScript==
        // @name Commands
        // @version 1
        // @match *://*/*
        // @grant GM_registerMenuCommand
        // ==/UserScript==
        GM_registerMenuCommand('Command', () => { document.title = 'Ran'; });
        """)
        let scripts = try XCTUnwrap(session.userScriptRuntime)
        let bridge = try session.startAgentBridge()
        let tab = session.openWindow(url: site)
        let ready = await waitUntil { tab.webView.title == "Site" && scripts.menuItems(in: tab.webView).count == 1 }
        XCTAssertTrue(ready)
        let first = tab.webView
        tab.openURL(extensionURL.deletingLastPathComponent().appendingPathComponent("missing.html"))
        try await waitForPage("无法打开页面", in: tab)
        XCTAssertFalse(tab.webView === first)
        XCTAssertTrue(scripts.menuItems(in: tab.webView).isEmpty)

        tab.goBack(nil)
        XCTAssertTrue(tab.webView === first)
        let command = try XCTUnwrap(scripts.menuItems(in: tab.webView).first)
        scripts.run(command)
        try await waitForPage("Ran", in: tab)
        let title = await bridge.handle(AgentRequest(action: .eval, script: "return document.title;"))
        XCTAssertEqual(title.evalResultJSON, "\"Ran\"", title.error ?? "")
    }

    /// A page that is set aside while it was on its way to another site must not come back under the address it never reached.
    func testAPageThatWasLeavingComesBackUnderItsOwnAddress() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let site = try await serve("<title>Site</title>")
        try await makeSession()
        let tab = session.openWindow(url: site)
        try await waitForPage("Site", in: tab)
        let page = tab.webView
        let other = try XCTUnwrap(URL(string: "http://localhost:\(try XCTUnwrap(server?.port))/slow"))
        var stuck = 0
        for milliseconds in [2, 10, 25, 50] {
            tab.openURL(other)
            try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
            tab.openURL(extensionURL)
            XCTAssertFalse(tab.webView === page)
            tab.stopLoading(nil)
            XCTAssertTrue(tab.webView === page, "\(milliseconds) ms")
            for wait in [0, 400] {
                try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
                XCTAssertEqual(tab.displayURL, site, "\(milliseconds) ms, +\(wait) ms")
                XCTAssertFalse(tab.isPageLoading, "\(milliseconds) ms, +\(wait) ms")
            }
            if tab.webView.url?.host == "localhost" { stuck += 1 }
        }
        print("[stop-test] WebKit kept the abandoned address in \(stuck) of 4 swaps")
    }

    // MARK: - Proxy

    /// Both web views of a tab keep every door around the proxy shut, and so do the pop-ups of an extension's page.
    func testNoWebViewOfAProxiedTabGoesAroundTheProxy() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        for popupsAreOpen in [false, true] {
            try await makeSession(proxied: true, popupsBypassTheProxy: popupsAreOpen)
            let tab = session.openWindow(url: nil)
            let ordinary = tab.webView
            func check(_ page: String, line: UInt = #line) throws {
                XCTAssertTrue(ProxyBypassGuard.isProxied(tab.webView), page, line: line)
                XCTAssertFalse(tab.webView.allowsLinkPreview, page, line: line)
                let measured = try SPIRuntimeBridge.getBool(
                    ProxyBypassGuard.Symbols.webKit.clickMeasurementGetter, on: tab.webView.configuration.preferences
                ).get()
                XCTAssertFalse(measured, page, line: line)
                XCTAssertFalse(tab.webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically, page, line: line)
            }
            try check("start page")
            tab.openURL(extensionURL)
            try await waitForPage("Extension Page", in: tab)
            XCTAssertFalse(tab.webView === ordinary)
            try check("extension page")

            _ = try await tab.webView.evaluateJavaScript("window.open('about:blank'); 0")
            let opened = await waitUntil(1.5) { self.session.openControllers.count == 2 }
            XCTAssertEqual(opened, !popupsAreOpen)

            tab.openURL(try XCTUnwrap(URL(string: "https://site.example.invalid/")))
            XCTAssertFalse(tab.isExtensionPage)
            try check("site")
            for controller in session.openControllers { controller.window.close() }
        }
    }

    // MARK: - Helpers

    @available(macOS 15.4, *)
    private func makeSession(userScript: String? = nil, proxied: Bool = false, popupsBypassTheProxy: Bool = false) async throws {
        let folder = root.appendingPathComponent(UUID().uuidString.prefix(6).description, isDirectory: true)
        let source = folder.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Swap","version":"1"}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
        try Data("<!doctype html><title>Extension Page</title><p>Extension</p>".utf8).write(to: source.appendingPathComponent("page.html"))
        let workspace = SafarierWorkspace(root: folder.appendingPathComponent("s", isDirectory: true))
        let proxy = ProxySettings(name: "x", kind: .socks5, host: "127.0.0.1", port: 9)
        let profile = Profile(name: "swap", mode: .ephemeral, proxyID: proxied ? proxy.id : nil)
        try workspace.profiles.insert(profile)
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
        if let userScript {
            let script = try workspace.importUserScript(code: userScript, sourceURL: nil, replacing: nil).record
            try workspace.enableUserScript(script.id, for: profile.id)
        }
        // As the Runner does it: pop-ups of a proxied environment also need WebRTC to be off.
        let privacy = RunnerMain.privacyAdapter(features: proxied ? [.disableWebRTC] : [], diagnostics: SPIDiagnostics())
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), privacy: privacy, extensionWorkspace: workspace)
            .make(profile: profile, proxy: proxied ? proxy : nil, processLanguages: [])
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()
        session = BrowserSession(profile: profile, output: .init(
            configuration: output.configuration, extensionRuntime: output.extensionRuntime, userScriptRuntime: output.userScriptRuntime,
            report: output.report,
            preparePopup: { popup in
                var report = output.preparePopup(popup)
                if popupsBypassTheProxy { report.set(.degraded("still on"), for: .proxyBypassGuard) }
                return report
            },
            prepareNavigationPreferences: output.prepareNavigationPreferences
        ), outboundDescription: "x", diagnostics: SPIDiagnostics(), workspace: workspace)
        extensionURL = try XCTUnwrap(runtime.contexts[record.id]).baseURL.appendingPathComponent("page.html")
    }

    /// Serves `page` at `/` and holds requests for `/slow`.
    private func serve(_ page: String) async throws -> URL {
        let server = try HeldHTTPServer(page: "<!doctype html>" + page)
        self.server = server
        _ = await waitUntil { server.port != nil }
        return try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(server.port))/"))
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        return condition()
    }

    private func waitForPage(_ title: String, in tab: BrowserWindowController, line: UInt = #line) async throws {
        let shown = await waitUntil { tab.webView.title == title && !tab.webView.isLoading }
        XCTAssertTrue(shown, "\(tab.webView.url?.absoluteString ?? "-") \(tab.webView.title ?? "-")", line: line)
    }
}

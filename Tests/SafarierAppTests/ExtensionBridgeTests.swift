import XCTest
import AppKit
import Network
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 扩展看到的标签和窗口要跟浏览器一致，扩展的操作也不能打乱用户当前的标签。
@MainActor
final class ExtensionBridgeTests: XCTestCase {
    private var root: URL!
    private var session: BrowserSession?

    override func setUp() async throws {
        _ = NSApplication.shared
        // Short path: the Agent socket lives under the workspace and Unix socket paths are limited in length.
        root = URL(fileURLWithPath: "/tmp/safarier-ext-\(UUID().uuidString.prefix(8))", isDirectory: true)
    }

    override func tearDown() async throws {
        session?.stopAgentBridge()
        for controller in session?.openControllers ?? [] { controller.window.close() }
        session = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    @available(macOS 15.4, *)
    private func makeSession(
        background: String? = nil, files: [String: String] = [:], settle: Bool = true, hostPermissions: Bool = false,
        blocksLocalNetwork: Bool = false
    ) async throws -> (BrowserSession, WebExtensionBridge, WKWebExtensionContext?, SafarierWorkspace, Profile) {
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let hosts = hostPermissions ? #","host_permissions":["http://127.0.0.1/*"]"# : ""
        let manifest = background == nil
            ? #"{"manifest_version":3,"name":"Tabs","version":"1","permissions":["tabs"]\#(hosts)}"#
            : #"{"manifest_version":3,"name":"Tabs","version":"1","permissions":["tabs"]\#(hosts),"background":{"service_worker":"background.js"}}"#
        try Data(manifest.utf8).write(to: source.appendingPathComponent("manifest.json"))
        if let background { try Data(background.utf8).write(to: source.appendingPathComponent("background.js")) }
        for (name, text) in files { try Data(text.utf8).write(to: source.appendingPathComponent(name)) }
        let profile = Profile(name: "tabs", mode: .ephemeral)
        try workspace.profiles.insert(profile)
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
        let choice = SafarierWebKitInfo.userAgentSafariVersion(loadedWebKit: "20621.3.11.11.3", installedSafari: "27.0", safariStagedWebKit: "20625.1.29.18.28")
        let rules = blocksLocalNetwork ? try await LocalNetworkGuard.load(from: try XCTUnwrap(WKContentRuleListStore(url: root.appendingPathComponent("rules")))) : nil
        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(), userAgentVersion: choice, extensionWorkspace: workspace, localNetworkRules: rules
        )
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        if settle { await runtime.waitUntilSettled() }
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: workspace)
        self.session = session
        let bridge = try XCTUnwrap(session.extensionHooks as? WebExtensionBridge)
        return (session, bridge, runtime.contexts[record.id], workspace, profile)
    }

    /// The extension itself calls `tabs.create({windowId, active: false})` while the window's second tab is selected:
    /// the new tab joins that window and the user stays on the selected tab.
    func testExtensionBackgroundTabKeepsTheSelectedTab() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let script = """
        const api = globalThis.browser ?? globalThis.chrome;
        // One check at a time: ticks that overlap while the browser is slow to answer would each see two tabs and each
        // open one, whatever `done` says by then.
        const check = async () => {
          for (const w of await api.windows.getAll({ populate: true })) {
            if (w.tabs && w.tabs.length === 2 && w.tabs[1].active) {
              return api.tabs.create({ windowId: w.id, active: false, url: 'about:blank' });
            }
          }
          setTimeout(check, 100);
        };
        check();
        """
        let (session, _, _, _, _) = try await makeSession(background: script)
        let first = session.openWindow(url: nil, background: true)
        let second = session.openTab(in: first, url: nil)
        XCTAssertTrue(first.window.tabGroup?.selectedWindow === second.window)
        spin(until: { session.openControllers.count == 3 })
        XCTAssertEqual(session.openControllers.count, 3, "the extension did not open its tab")
        XCTAssertEqual(first.window.tabGroup?.windows.count, 3, "the new tab joins the extension's window")
        XCTAssertTrue(first.window.tabGroup?.selectedWindow === second.window, "the user's selected tab must not change")
    }

    /// Every `tabs.create` call opens a tab of its own, also when an extension asks for the same page several times in a
    /// row, and the background script that asks runs once.
    func testEveryTabsCreateOpensItsOwnTab() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let script = """
        const api = globalThis.browser ?? globalThis.chrome;
        const report = (e) => fetch('http://127.0.0.1:\(port)/e?d=' + encodeURIComponent(JSON.stringify(e))).catch(() => {});
        report({ type: 'started' });
        const run = async () => {
          const [w] = await api.windows.getAll();
          if (!w) return setTimeout(run, 100);
          const page = { windowId: w.id, active: false, url: 'http://127.0.0.1:\(port)/same' };
          const tabs = await Promise.all([api.tabs.create(page), api.tabs.create(page)]);
          tabs.push(await api.tabs.create(page));
          report({ type: 'created', ids: tabs.map((t) => t.id) });
        };
        run();
        """
        let (session, _, _, _, _) = try await makeSession(background: script, hostPermissions: true)
        session.openWindow(url: nil, background: true)
        try await recorder.waitForEvents(timeout: 20) { $0.contains { $0["type"] as? String == "created" } }
        try await Task.sleep(nanoseconds: 500_000_000)
        let ids = recorder.events.first { $0["type"] as? String == "created" }?["ids"] as? [Int] ?? []
        XCTAssertEqual(Set(ids).count, 3, "\(recorder.events)")
        XCTAssertEqual(session.openControllers.count, 4)
        XCTAssertEqual(recorder.events.filter { $0["type"] as? String == "started" }.count, 1)
    }

    /// Background script that, once a browser window exists, runs `body` exactly once.
    private static func onFirstWindow(_ body: String) -> String {
        """
        const api = globalThis.browser ?? globalThis.chrome;
        let busy = false;
        const timer = setInterval(async () => {
          if (busy) return;
          busy = true;
          if ((await api.windows.getAll()).length === 0) { busy = false; return; }
          clearInterval(timer);
          \(body)
        }, 100);
        """
    }

    private func waitFor<T>(_ value: () -> T?, timeout: TimeInterval = 10) async throws -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = value() { return found }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return value()
    }

    private func describe(_ session: BrowserSession) -> String {
        session.openControllers.map { "\($0.webView.url?.absoluteString ?? "-") \($0.webView.title ?? "-")" }.joined(separator: ", ")
    }

    /// The extension opens its own page with `tabs.create` and `windows.create` (as Bitwarden does for its passkey
    /// prompt): the tab joins the current window, the window is separate, and both pages load. WebKit refuses
    /// extension pages in web views not built from the extension's configuration (NSURLErrorResourceUnavailable).
    func testExtensionOpensItsOwnPageInATabAndAWindow() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let script = Self.onFirstWindow("""
        await api.tabs.create({ url: api.runtime.getURL('page.html') });
        await api.windows.create({ url: api.runtime.getURL('page.html?window'), type: 'popup' });
        """)
        let (session, _, _, _, _) = try await makeSession(background: script, files: ["page.html": "<title>Extension Page</title>"])
        let first = session.openWindow(url: nil, background: true)
        func page(_ query: String?) -> BrowserWindowController? {
            session.openControllers.first { $0.webView.url?.path == "/page.html" && $0.webView.url?.query == query && $0.webView.title == "Extension Page" }
        }
        _ = try await waitFor { page(nil).flatMap { _ in page("window") } }
        let tab = try XCTUnwrap(page(nil), describe(session))
        let window = try XCTUnwrap(page("window"), describe(session))
        XCTAssertEqual(session.openControllers.count, 3, "each call opens one page: \(describe(session))")
        XCTAssertTrue(first.window.tabGroup?.windows.contains(tab.window) == true, "tabs.create joins the current window")
        XCTAssertFalse(first.window.tabGroup?.windows.contains(window.window) == true, "windows.create opens its own window")
        XCTAssertTrue(tab.isExtensionPage && window.isExtensionPage)
        XCTAssertFalse(first.isExtensionPage, "ordinary tabs keep the environment's configuration")
    }

    /// An extension page's web view cannot load web pages. With local network blocking on: the page itself cannot
    /// reach a local address, typing one in its tab (browser-initiated, no trailing slash) loads it in the same tab, in an
    /// ordinary web view.
    func testExtensionPageTabMovesWebPagesToAnOrdinaryWebView() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let script = Self.onFirstWindow("await api.tabs.create({ url: api.runtime.getURL('page.html') });")
        let (session, _, _, _, _) = try await makeSession(
            background: script, files: ["page.html": "<title>Extension Page</title>"], blocksLocalNetwork: true
        )
        XCTAssertTrue(session.blocksLocalNetwork)
        let first = session.openWindow(url: nil, background: true)
        let page = try await waitFor { session.openControllers.first { $0.webView.title == "Extension Page" && !$0.webView.isLoading } }
        let extensionTab = try XCTUnwrap(page, describe(session))

        _ = try await extensionTab.webView.evaluateJavaScript("location.href = 'http://127.0.0.1:\(port)/web'; 0")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(recorder.served.isEmpty, "the extension page reached a local address: \(recorder.served)")
        XCTAssertTrue(session.openControllers.contains { $0 === extensionTab })

        let target = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        XCTAssertFalse(extensionTab.load(target, initiator: .content(source: extensionTab.webView.url)), "nor can `tabs.update`")
        XCTAssertTrue(extensionTab.isExtensionPage, "a refused load changes nothing in the tab")
        extensionTab.openURL(target)
        let loaded = try await waitFor { session.openControllers.first { $0.webView.title == "Served Page" } }
        let web = try XCTUnwrap(loaded, describe(session))
        XCTAssertEqual(recorder.served, ["GET /"])
        XCTAssertFalse(web.isExtensionPage)
        XCTAssertTrue(web === extensionTab, "the tab stays: extensions know it by its ID")
        XCTAssertEqual(session.openControllers.count, 2, describe(session))
        XCTAssertTrue(first.window.tabGroup?.windows.contains(web.window) == true, "the page stays in the same window")
        XCTAssertTrue(web.window.tabGroup?.selectedWindow === web.window, "the tab stays selected")
        XCTAssertTrue(session.closedItems.isEmpty, "no tab was closed: \(session.closedItems)")
    }

    /// A background extension page: a form it posts to a website is refused (an ordinary web view could only send a
    /// GET without the form data), and going to a web page leaves the user's selected tab selected.
    func testBackgroundExtensionPageRefusesPostsAndKeepsTheSelectedTab() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let script = Self.onFirstWindow("await api.tabs.create({ url: api.runtime.getURL('page.html'), active: false });")
        let page = "<title>Extension Page</title><form method=\"post\" action=\"http://127.0.0.1:\(port)/post\"><input name=\"a\" value=\"b\"></form>"
        let (session, _, _, _, _) = try await makeSession(background: script, files: ["page.html": page])
        let first = session.openWindow(url: nil, background: true)
        let opened = try await waitFor { session.openControllers.first { $0.webView.title == "Extension Page" && !$0.webView.isLoading } }
        let extensionTab = try XCTUnwrap(opened, describe(session))
        XCTAssertTrue(first.window.tabGroup?.selectedWindow === first.window, "the extension opened its page in the background")

        _ = try await extensionTab.webView.evaluateJavaScript("document.forms[0].submit(); 0")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(recorder.served.isEmpty, "the form was sent: \(recorder.served)")
        XCTAssertEqual(session.openControllers.count, 2, describe(session))

        extensionTab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/web")))
        let loaded = try await waitFor { session.openControllers.first { $0.webView.title == "Served Page" } }
        let web = try XCTUnwrap(loaded, describe(session))
        XCTAssertEqual(recorder.served, ["GET /web"])
        XCTAssertTrue(first.window.tabGroup?.windows.contains(web.window) == true)
        XCTAssertTrue(first.window.tabGroup?.selectedWindow === first.window, "the user's selected tab must not change")
    }

    /// `window.open` and `target=_blank` from an extension page (WebKit hands over the extension's configuration): a
    /// POST is refused, and a sized GET opens an ordinary window of that size.
    func testExtensionPageNewWindowsUseTheOrdinaryConfiguration() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let script = Self.onFirstWindow("await api.tabs.create({ url: api.runtime.getURL('page.html') });")
        let (session, _, _, _, _) = try await makeSession(background: script, files: ["page.html": "<title>Extension Page</title>"])
        let first = session.openWindow(url: nil, background: true)
        let page = try await waitFor { session.openControllers.first { $0.webView.title == "Extension Page" && !$0.webView.isLoading } }
        let tab = try XCTUnwrap(page, describe(session))
        let frame = StubFrame(url: try XCTUnwrap(tab.webView.url), webView: tab.webView)
        let target = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/new"))
        var post = URLRequest(url: target)
        post.httpMethod = "POST"
        post.httpBody = Data("a=b".utf8)

        let refused = tab.webView(tab.webView, createWebViewWith: tab.webView.configuration, for: StubLinkClick(request: post, frame: frame, opensNewView: true), windowFeatures: StubWindowFeatures())
        XCTAssertNil(refused)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(recorder.served.isEmpty, "the form was sent: \(recorder.served)")
        XCTAssertEqual(session.openControllers.count, 2, describe(session))

        let size = NSSize(width: 600, height: 400)
        let handedBack = tab.webView(
            tab.webView, createWebViewWith: tab.webView.configuration, for: StubLinkClick(url: target, frame: frame, opensNewView: true),
            windowFeatures: StubWindowFeatures(size: size)
        )
        XCTAssertNil(handedBack, "WebKit's view would carry the extension's configuration")
        let loaded = try await waitFor { session.openControllers.first { $0.webView.title == "Served Page" } }
        let opened = try XCTUnwrap(loaded, describe(session))
        XCTAssertEqual(recorder.served, ["GET /new"])
        XCTAssertFalse(opened.isExtensionPage)
        XCTAssertFalse(first.window.tabGroup?.windows.contains(opened.window) == true, "a sized window.open opens a window")
        XCTAssertEqual(opened.window.contentView?.frame.size, size)
    }

    // MARK: - Tabs that go to an extension page and back

    private static let extensionPage = ["page.html": "<title>Extension Page</title><script src='page.js'></script>", "page.js": ""]

    @available(macOS 15.4, *)
    private func pageURL(_ context: WKWebExtensionContext?, _ name: String = "page.html") throws -> URL {
        try XCTUnwrap(context).baseURL.appendingPathComponent(name)
    }

    private func waitForPage(_ title: String, in tab: BrowserWindowController, file: StaticString = #filePath, line: UInt = #line) async throws {
        let shown = try await waitFor { tab.webView.title == title && !tab.webView.isLoading ? true : nil }
        XCTAssertEqual(shown, true, "\(tab.webView.url?.absoluteString ?? "-") \(tab.webView.title ?? "-")", file: file, line: line)
    }

    /// `tabs.update` takes an ordinary tab to the extension's page and back to the web. For the extension it stays one tab
    /// with one ID, and `tabs.getCurrent` in the page names that tab; for the user it stays in its place, unselected.
    func testTabsUpdateKeepsTheTabAcrossExtensionPages() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let script = """
        const api = globalThis.browser ?? globalThis.chrome;
        const report = (e) => fetch('http://127.0.0.1:\(port)/e?d=' + encodeURIComponent(JSON.stringify(e))).catch(() => {});
        const ids = async () => (await api.tabs.query({})).sort((a, b) => a.index - b.index).map((t) => t.id);
        let target;
        api.tabs.onRemoved.addListener((id) => report({ type: 'removed', id }));
        api.runtime.onMessage.addListener((message) => {
          if (message.current === undefined) return;
          (async () => {
            await report({ type: 'page', current: message.current });
            const back = await api.tabs.update(target, { url: 'http://127.0.0.1:\(port)/back' });
            await report({ type: 'back', id: back?.id, ids: await ids() });
          })();
        });
        const run = async () => {
          const tabs = await ids();
          if (tabs.length !== 3) return setTimeout(run, 100);
          target = tabs[1];
          const updated = await api.tabs.update(target, { url: api.runtime.getURL('page.html') });
          await report({ type: 'updated', target, id: updated?.id, ids: await ids(), before: tabs });
        };
        run();
        """
        let page = """
        const api = globalThis.browser ?? globalThis.chrome;
        api.tabs.getCurrent().then((tab) => api.runtime.sendMessage({ current: tab?.id ?? null }));
        """
        let (session, _, _, _, _) = try await makeSession(
            background: script, files: ["page.html": "<title>Extension Page</title><script src='page.js'></script>", "page.js": page], hostPermissions: true
        )
        let first = session.openWindow(url: URL(string: "http://127.0.0.1:\(port)/one"), background: true)
        let middle = session.openTab(in: first, url: URL(string: "http://127.0.0.1:\(port)/two"), background: true)
        let last = session.openTab(in: middle, url: URL(string: "http://127.0.0.1:\(port)/three"), background: true)
        first.window.tabGroup?.selectedWindow = first.window
        try await recorder.waitForEvents(timeout: 20) { events in
            ["updated", "page", "back"].allSatisfy { type in events.contains { $0["type"] as? String == type } }
        }

        func event(_ type: String) throws -> [String: Any] {
            try XCTUnwrap(recorder.events.first { $0["type"] as? String == type }, "\(type): \(recorder.events)")
        }
        let updated = try event("updated")
        let target = try XCTUnwrap(updated["target"] as? Int)
        XCTAssertEqual(updated["id"] as? Int, target, "\(updated)")
        XCTAssertEqual(updated["ids"] as? [Int], updated["before"] as? [Int], "no tab was added, removed or moved")
        XCTAssertEqual(try event("page")["current"] as? Int, target, "the page knows its tab")
        XCTAssertEqual(try event("back")["id"] as? Int, target)
        XCTAssertEqual(try event("back")["ids"] as? [Int], updated["before"] as? [Int])
        XCTAssertFalse(recorder.events.contains { $0["type"] as? String == "removed" }, "\(recorder.events)")

        try await waitForPage("Served Page", in: middle)
        XCTAssertEqual(middle.webView.url?.path, "/back")
        XCTAssertFalse(middle.isExtensionPage)
        XCTAssertEqual(first.window.tabGroup?.windows, [first.window, middle.window, last.window])
        XCTAssertTrue(first.window.tabGroup?.selectedWindow === first.window, "the user's selected tab must not change")
    }

    /// The user can open an extension's page like any page: typed in an ordinary tab, duplicated, reloaded, and brought back
    /// after closing the tab.
    func testUserOpensDuplicatesReloadsAndReopensAnExtensionPage() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, context, _, _) = try await makeSession(files: Self.extensionPage)
        let url = try pageURL(context)
        XCTAssertEqual(AddressInput.url(for: url.absoluteString), url, "the address bar takes the address as typed")
        let tab = session.openWindow(url: URL(string: "http://127.0.0.1:\(port)/web"), background: true)
        try await waitForPage("Served Page", in: tab)

        tab.openURL(url)
        try await waitForPage("Extension Page", in: tab)
        XCTAssertTrue(tab.isExtensionPage)
        XCTAssertNil(tab.failedURL)
        let web = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/again"))
        for (address, title) in [(web, "Served Page"), (url, "Extension Page")] {
            tab.load(address)
            try await waitForPage(title, in: tab)
            let focused = tab.window.firstResponder as? NSView
            XCTAssertTrue(focused?.isDescendant(of: tab.webView) == true, "keys go on to the page: \(String(describing: focused))")
        }

        _ = try await tab.webView.evaluateJavaScript("document.title = 'Changed'; 0")
        tab.reloadPage(nil)
        try await waitForPage("Extension Page", in: tab)

        tab.duplicateTab(nil)
        let copy = try XCTUnwrap(session.openControllers.last)
        XCTAssertFalse(copy === tab)
        try await waitForPage("Extension Page", in: copy)

        copy.window.close()
        XCTAssertEqual(session.closedTabURLs, [url])
        let reopened = try XCTUnwrap(session.reopenLastClosed(in: tab))
        try await waitForPage("Extension Page", in: reopened)
        XCTAssertTrue(reopened.isExtensionPage)
        XCTAssertEqual(session.openControllers.count, 2)

        // Home and blank pages are ordinary ones: the extension's web view could not show them.
        reopened.goHome(nil)
        XCTAssertFalse(reopened.isExtensionPage)
        XCTAssertTrue(reopened.isShowingStartPage)
    }

    /// Turning an extension off ends its open pages with an error that says why; turning it on again brings them back,
    /// although the extension has a new address by then. An address no extension owns shows the same error.
    func testExtensionPagesFollowTheirExtension() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let (session, _, context, workspace, _) = try await makeSession(files: Self.extensionPage)
        let url = try pageURL(context)
        let tab = session.openWindow(url: url, background: true)
        try await waitForPage("Extension Page", in: tab)

        let record = try XCTUnwrap(try workspace.extensionRecords().first)
        let runtime = try XCTUnwrap(session.extensionRuntime)
        XCTAssertEqual(runtime.unload(record), .unloaded)
        XCTAssertFalse(tab.isExtensionPage, "the page stops together with its extension")
        try await waitForPage("无法打开页面", in: tab)
        XCTAssertEqual(tab.failedURL, url)
        let text = try await tab.webView.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertTrue(text?.contains("只有扩展在这个环境里启用时") == true, text ?? "-")
        XCTAssertEqual(session.openControllers.count, 1)

        let unknown = session.openTab(in: tab, url: URL(string: "webkit-extension://\(UUID().uuidString)/page.html"), background: true)
        try await waitForPage("无法打开页面", in: unknown)
        XCTAssertFalse(unknown.isExtensionPage)

        await runtime.load(record)
        try await waitForPage("Extension Page", in: tab)
        XCTAssertTrue(tab.isExtensionPage)
        XCTAssertNil(tab.failedURL)
        XCTAssertNotEqual(tab.webView.url?.host, url.host, "WebKit gives a reloaded extension a new address")
        XCTAssertEqual(tab.webView.url?.path, "/page.html")
        XCTAssertEqual(unknown.webView.title, "无法打开页面")
    }

    /// Only the user and the extension itself open its pages: a website that knows the address gets nowhere, in its own tab
    /// or in a new one.
    func testWebPagesCannotOpenExtensionPages() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, context, _, _) = try await makeSession(files: Self.extensionPage)
        let url = try pageURL(context)
        let tab = session.openWindow(url: URL(string: "http://127.0.0.1:\(port)/web"), background: true)
        try await waitForPage("Served Page", in: tab)
        let fromPage = session.openTab(in: tab, url: url, background: true, initiator: .content(source: tab.webView.url))
        _ = try await tab.webView.evaluateJavaScript("location.href = '\(url.absoluteString)'; 0")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        for opened in [tab, fromPage] {
            XCTAssertFalse(opened.isExtensionPage)
            XCTAssertNotEqual(opened.webView.title, "Extension Page")
        }
    }

    /// Leaving an extension page for something that is no page keeps it, as in any tab: a link to a file downloads it,
    /// Stop gives up a site that does not answer, and a redirect leads out of the browser.
    func testExtensionPageStaysWhenTheLoadEndsWithoutAPage() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, context, _, _) = try await makeSession(files: Self.extensionPage)
        let tab = session.openWindow(url: try pageURL(context), background: true)
        try await waitForPage("Extension Page", in: tab)
        _ = try await tab.webView.evaluateJavaScript("window.kept = 'yes'; 0")
        func assertKept(_ event: String, line: UInt = #line) async throws {
            XCTAssertTrue(tab.isExtensionPage, event, line: line)
            XCTAssertEqual(tab.webView.title, "Extension Page", event, line: line)
            let kept = try await tab.webView.evaluateJavaScript("window.kept") as? String
            XCTAssertEqual(kept, "yes", "\(event): the page itself, not a new copy", line: line)
        }

        _ = try await tab.webView.evaluateJavaScript("location.href = 'http://127.0.0.1:\(port)/file'; 0")
        let download = try await waitFor { session.downloads.items.first { $0.finished || $0.failure != nil } }
        let item = try XCTUnwrap(download, "\(recorder.served)")
        defer { if let file = item.destination { try? FileManager.default.removeItem(at: file) } }
        XCTAssertNil(item.failure)
        XCTAssertTrue(item.finished)
        _ = try await waitFor { tab.isExtensionPage ? true : nil }
        try await assertKept("download")

        tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/hang")))
        _ = try await waitFor { recorder.served.contains("GET /hang") ? true : nil }
        XCTAssertFalse(tab.isExtensionPage, "the site is loading in an ordinary web view")
        tab.stopLoading(nil)
        try await assertKept("stop")

        // A redirect the browser does not follow in the tab, here to another app; one to a local address ends the same way.
        var asked: [URL] = []
        tab.externalAppConfirmationPresenter = { url, _, _, answer in asked.append(url); answer(false) }
        tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/app")))
        _ = try await waitFor { asked.isEmpty || !tab.isExtensionPage ? nil : true }
        XCTAssertEqual(asked.map(\.scheme), ["safarier-test"])
        try await assertKept("refused redirect")

        // A site that cannot be reached shows its error page, and Back returns from there.
        let closed = try EventRecorder()
        let closedPort = try await closed.start()
        closed.stop()
        tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(closedPort)/down")))
        try await waitForPage("无法打开页面", in: tab)
        XCTAssertFalse(tab.isExtensionPage)
        tab.stopLoading(nil)
        XCTAssertEqual(tab.webView.title, "无法打开页面", "Stop stays on the error page, the page the user sees")
        XCTAssertTrue(tab.validateMenuItem(NSMenuItem(title: "", action: #selector(BrowserWindowController.goBack(_:)), keyEquivalent: "")))
        tab.goBack(nil)
        try await assertKept("back from the error page")
        XCTAssertNil(tab.failedURL)
    }

    /// A website, then an extension page, then another address before the extension page is there: when that address turns out
    /// to be no page, the tab is on the website, the page the user saw last, and it still runs.
    func testQuickChangesEndOnThePageTheUserSawLast() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, context, _, _) = try await makeSession(files: Self.extensionPage)
        let page = try pageURL(context)
        let tab = session.openWindow(url: URL(string: "http://127.0.0.1:\(port)/first"), background: true)
        try await waitForPage("Served Page", in: tab)
        _ = try await tab.webView.evaluateJavaScript("window.kept = 'yes'; 0")
        var asked = 0
        tab.externalAppConfirmationPresenter = { _, _, _, answer in asked += 1; answer(false) }
        func open(_ path: String) throws { tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))) }
        func assertOnFirst(_ event: String, line: UInt = #line) async throws {
            // WebKit takes back the address of a load that ended once its web process has answered.
            _ = try await waitFor({ tab.webView.url?.path == "/first" ? true : nil }, timeout: 3)
            XCTAssertFalse(tab.isExtensionPage, event, line: line)
            XCTAssertEqual(tab.webView.url?.path, "/first", event, line: line)
            let kept = try await tab.webView.evaluateJavaScript("window.kept ?? 'no'") as? String
            XCTAssertEqual(kept, "yes", event, line: line)
        }

        tab.openURL(page)
        try open("/hang")
        _ = try await waitFor { recorder.served.contains("GET /hang") ? true : nil }
        tab.stopLoading(nil)
        try await assertOnFirst("stopped")

        tab.openURL(page)
        try open("/file")
        let download = try await waitFor { session.downloads.items.first { $0.finished || $0.failure != nil } }
        let item = try XCTUnwrap(download, "\(recorder.served)")
        defer { if let file = item.destination { try? FileManager.default.removeItem(at: file) } }
        XCTAssertTrue(item.finished)
        try await assertOnFirst("download")

        tab.openURL(page)
        try open("/app")
        _ = try await waitFor { asked > 0 ? true : nil }
        XCTAssertEqual(asked, 1)
        try await Task.sleep(nanoseconds: 300_000_000)
        try await assertOnFirst("sent to another app")

        // Stop also ends a load that was under way before the extension page was asked for.
        try open("/slow")
        _ = try await waitFor { recorder.served.contains("GET /slow") ? true : nil }
        tab.openURL(page)
        tab.stopLoading(nil)
        try await Task.sleep(nanoseconds: 1_800_000_000)
        try await assertOnFirst("stopped twice")
    }

    /// Every way an extension stops or changes in a running environment reaches its open pages: the switch in the panel, what
    /// the manager and `safarier ext` do (change the store, then ask the environment to reload its extensions), the manager's
    /// broadcast, new files, other permissions, and uninstalling.
    func testEveryWayAnExtensionStopsEndsItsPages() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let (session, _, context, workspace, profile) = try await makeSession(files: Self.extensionPage)
        // The panel's own broadcast would start another sync in the middle of the next step.
        session.onProfilesDidChange = { _ in }
        let agent = try session.startAgentBridge()
        let tab = session.openWindow(url: try pageURL(context), background: true)
        try await waitForPage("Extension Page", in: tab)
        let record = try XCTUnwrap(try workspace.extensionRecords().first)

        func reload() async { let answer = await agent.handle(AgentRequest(action: .reloadExtensions)); XCTAssertTrue(answer.ok, answer.error ?? "-") }
        func confirm() throws { try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record)) }
        func assertStopped(_ way: String, line: UInt = #line) async throws {
            XCTAssertFalse(tab.isExtensionPage, way, line: line)
            try await waitForPage("无法打开页面", in: tab, line: line)
        }
        func replaceFiles(title: String, permissions: String) throws {
            let source = root.appendingPathComponent("source", isDirectory: true)
            try Data(#"{"manifest_version":3,"name":"Tabs","version":"1","permissions":[\#(permissions)]}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
            try Data("<title>\(title)</title>".utf8).write(to: source.appendingPathComponent("page.html"))
            try workspace.importExtension(from: source, replaceExisting: true)
        }

        let panel = UserScriptsPopoverController(windowController: tab)
        let toggle = try XCTUnwrap(Self.switches(in: panel.view).first)
        toggle.state = .off
        toggle.sendAction(toggle.action, to: toggle.target)
        try await assertStopped("panel")
        try confirm()
        await reload()
        try await waitForPage("Extension Page", in: tab)

        try workspace.disableExtension(record.id, for: profile.id)
        await reload()
        try await assertStopped("manager and ext disable")
        try confirm()
        try await session.syncExtensionsFromDisk()
        try await waitForPage("Extension Page", in: tab)

        try workspace.disableExtension(record.id, for: profile.id)
        try await session.syncExtensionsFromDisk()
        try await assertStopped("broadcast")
        try confirm()
        await reload()
        try await waitForPage("Extension Page", in: tab)

        try replaceFiles(title: "New Copy", permissions: #""tabs""#)
        await reload()
        try await waitForPage("New Copy", in: tab)
        XCTAssertTrue(tab.isExtensionPage)

        try replaceFiles(title: "Asks For More", permissions: #""tabs","storage""#)
        await reload()
        try await assertStopped("other permissions")
        try confirm()
        await reload()
        try await waitForPage("Asks For More", in: tab)

        try workspace.removeExtension(id: record.id)
        await reload()
        try await assertStopped("uninstalled")
    }

    private static func switches(in view: NSView) -> [NSSwitch] {
        view.subviews.flatMap { subview in (subview as? NSSwitch).map { [$0] } ?? switches(in: subview) }
    }

    /// Popups a script in an extension page opens: the extension's own page loads in one, and a blank one can go to a website.
    func testPopupsOfExtensionPages() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, context, _, _) = try await makeSession(files: Self.extensionPage)
        let tab = session.openWindow(url: try pageURL(context), background: true)
        try await waitForPage("Extension Page", in: tab)

        _ = try await tab.webView.evaluateJavaScript("window.open('page.html?popup'); 0")
        _ = try await waitFor { session.openControllers.count == 2 ? true : nil }
        let own = try XCTUnwrap(session.openControllers.last)
        try await waitForPage("Extension Page", in: own)
        XCTAssertEqual(own.webView.url?.query, "popup")
        XCTAssertTrue(own.isExtensionPage)

        _ = try await tab.webView.evaluateJavaScript("window.open('about:blank').location = 'http://127.0.0.1:\(port)/popup'; 0")
        _ = try await waitFor { session.openControllers.count == 3 ? true : nil }
        let site = try XCTUnwrap(session.openControllers.last)
        try await waitForPage("Served Page", in: site)
        XCTAssertFalse(site.isExtensionPage)
        XCTAssertEqual(recorder.served, ["GET /popup"])
        XCTAssertTrue(tab.isExtensionPage, "the page that opened them stays")
    }

    /// A prompt that closes itself does not take the place of the tab the user closed last.
    func testPagesThatCloseThemselvesAreNotReopened() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let script = Self.onFirstWindow("await api.tabs.create({ url: api.runtime.getURL('page.html') });")
        let (session, _, _, _, _) = try await makeSession(background: script, files: Self.extensionPage)
        session.openWindow(url: nil, background: true)
        let page = try await waitFor { session.openControllers.first { $0.webView.title == "Extension Page" && !$0.webView.isLoading } }
        let prompt = try XCTUnwrap(page, describe(session))
        _ = try? await prompt.webView.evaluateJavaScript("window.close(); 0")
        _ = try await waitFor { session.openControllers.count == 1 ? true : nil }
        XCTAssertEqual(session.openControllers.count, 1, describe(session))
        XCTAssertTrue(session.closedItems.isEmpty, "\(session.closedItems)")
    }

    /// Closing a tab is reported as a removal only; the tabs after it shift but did not move.
    func testClosingATabReportsNoMoves() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let (session, bridge, _, _, _) = try await makeSession()
        var moves: [(BrowserWindowController, Int)] = []
        bridge.onTabMoved = { moves.append(($0, $1)) }
        let a = session.openWindow(url: nil, background: true)
        let b = session.openTab(in: a, url: nil)
        let c = session.openTab(in: a, url: nil)
        a.window.close()
        bridge.tabActivated(b)
        bridge.tabActivated(c)
        spin(until: { false }, timeout: 1.3)
        XCTAssertTrue(moves.isEmpty, "unexpected moves: \(moves.map(\.1))")
    }

    /// Dragging a tab into another window, without the window becoming key: the periodic check reports the move
    /// and closes the emptied window for the extension.
    func testMovingTabIntoAnotherWindowUpdatesExtensionWindows() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let (session, bridge, context, _, _) = try await makeSession()
        let context_ = try XCTUnwrap(context)
        var moves: [(BrowserWindowController, Int)] = []
        bridge.onTabMoved = { moves.append(($0, $1)) }
        let left = session.openWindow(url: nil, background: true)
        let right = session.openWindow(url: nil, background: true)
        XCTAssertEqual(context_.openWindows.count, 2)

        left.window.addTabbedWindow(right.window, ordered: .above)
        spin(until: { context_.openWindows.count == 1 }, timeout: 3)
        XCTAssertEqual(context_.openWindows.count, 1, "the window that lost its only tab is closed for the extension")
        XCTAssertEqual(moves.count, 1)
        XCTAssertTrue(moves.first?.0 === right)
        XCTAssertEqual(moves.first?.1, 0)
        let merged = try XCTUnwrap(context_.openWindows.first)
        XCTAssertEqual(merged.tabs?(for: context_).count, 2)
        XCTAssertTrue((bridge.tab(for: right).window(for: context_) as AnyObject?) === (merged as AnyObject))
    }

    /// Background script that keeps its own copy of every window's tab order purely from tab events, the way a real
    /// extension does, and reports each event plus (every 150 ms) that copy next to the actual order from `tabs.query`.
    private static func eventScript(port: UInt16) -> String {
        """
        const api = globalThis.browser ?? globalThis.chrome;
        let chain = Promise.resolve();
        const report = (e) => { chain = chain.then(() => fetch('http://127.0.0.1:\(port)/e?d=' + encodeURIComponent(JSON.stringify(e))).catch(() => {})); };
        const urls = new Map();
        const replay = new Map();
        const list = (w) => { if (!replay.has(w)) replay.set(w, []); return replay.get(w); };
        const name = (id) => (urls.get(id) || '').split('/').pop();
        const drop = (w, id) => { const l = list(w); const i = l.indexOf(id); if (i >= 0) l.splice(i, 1); };
        api.tabs.onCreated.addListener((t) => { urls.set(t.id, t.url); list(t.windowId).splice(t.index, 0, t.id); });
        api.tabs.onUpdated.addListener((id, change, t) => { if (t.url) urls.set(id, t.url); });
        api.tabs.onRemoved.addListener((id, info) => { drop(info.windowId, id); report({ type: 'removed', tab: name(id), window: info.windowId }); });
        api.tabs.onMoved.addListener((id, info) => {
          if (list(info.windowId)[info.fromIndex] !== id) report({ type: 'mismatch', tab: name(id), from: info.fromIndex });
          drop(info.windowId, id); list(info.windowId).splice(info.toIndex, 0, id);
          report({ type: 'moved', tab: name(id), from: info.fromIndex, to: info.toIndex, window: info.windowId });
        });
        api.tabs.onDetached.addListener((id, info) => { drop(info.oldWindowId, id); report({ type: 'detached', tab: name(id), window: info.oldWindowId, position: info.oldPosition }); });
        api.tabs.onAttached.addListener((id, info) => { list(info.newWindowId).splice(info.newPosition, 0, id); report({ type: 'attached', tab: name(id), window: info.newWindowId, position: info.newPosition }); });
        api.windows.onCreated.addListener((w) => report({ type: 'windowCreated', window: w.id }));
        api.windows.onRemoved.addListener((w) => { replay.delete(w); report({ type: 'windowRemoved', window: w }); });
        setInterval(async () => {
          const actual = {}, replayed = {};
          for (const t of await api.tabs.query({})) { urls.set(t.id, t.url); (actual[t.windowId] ||= [])[t.index] = name(t.id); }
          for (const [w, ids] of replay) if (ids.length) replayed[w] = ids.map(name);
          report({ type: 'state', actual, replayed });
        }, 150);
        """
    }

    /// Opens `names` as tabs of one window (first name first) at URLs the extension may read.
    private func openTabs(_ names: [String], port: UInt16, in session: BrowserSession) -> [String: BrowserWindowController] {
        var tabs: [String: BrowserWindowController] = [:]
        var previous: BrowserWindowController?
        for name in names {
            let url = URL(string: "http://127.0.0.1:\(port)/\(name)")
            let opened = previous.map { session.openTab(in: $0, url: url, background: true) } ?? session.openWindow(url: url, background: true)
            tabs[name] = opened
            previous = opened
        }
        spin(until: { tabs.values.allSatisfy { $0.webView.url != nil } })
        return tabs
    }

    private func order(of tabs: [String: BrowserWindowController], in window: NSWindow) -> [String] {
        (window.tabGroup?.windows ?? [window]).compactMap { w in tabs.first { $0.value.window === w }?.key }
    }

    /// Waits until the extension's own replay of tab events matches `expected` (actual order per window) and
    /// returns the events received since `recorder` was last reset.
    @discardableResult
    private func settle(_ recorder: EventRecorder, expected: [[String]]) throws -> [[String: Any]] {
        func matches(_ state: [String: Any]) -> Bool {
            guard let actual = state["actual"] as? [String: [String]], let replayed = state["replayed"] as? [String: [String]] else { return false }
            return Set(actual.values) == Set(expected) && actual == replayed
        }
        spin(until: { recorder.events.last { $0["type"] as? String == "state" }.map(matches) ?? false }, timeout: 8)
        let last = try XCTUnwrap(recorder.events.last { $0["type"] as? String == "state" })
        XCTAssertTrue(matches(last), "extension replay does not match the browser: \(last)")
        return recorder.events.filter { $0["type"] as? String != "state" }
    }

    /// The move algorithm: an adjacent swap is reported for whichever tab was dragged, inserting or closing tabs is
    /// never a move, and for every reordering of four tabs (with any dragged tab or none) replaying the reported
    /// moves in order, as an extension does, gives the new order.
    func testMovesNameTheDraggedTabAndReplayExactly() throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let ids = (0..<5).map { _ in NSObject() }
        let a = ObjectIdentifier(ids[0]), b = ObjectIdentifier(ids[1]), c = ObjectIdentifier(ids[2]), d = ObjectIdentifier(ids[3])
        let x = ObjectIdentifier(ids[4])
        func summary(_ moves: [(tab: ObjectIdentifier, from: Int, to: Int)]) -> [String] {
            moves.map { "\($0.tab == a ? "A" : $0.tab == b ? "B" : $0.tab == c ? "C" : "D") \($0.from)→\($0.to)" }
        }
        XCTAssertEqual(summary(WebExtensionBridge.moves(from: [a, b, c], to: [b, a, c], preferring: a)), ["A 0→1"])
        XCTAssertEqual(summary(WebExtensionBridge.moves(from: [a, b, c], to: [b, a, c], preferring: b)), ["B 1→0"])
        XCTAssertTrue(WebExtensionBridge.moves(from: [a, b, c], to: [b, c], preferring: nil).isEmpty, "closing A is not a move")
        XCTAssertTrue(WebExtensionBridge.moves(from: [a, b, c], to: [a, x, b, c], preferring: x).isEmpty, "opening X is not a move")

        func permutations(_ items: [ObjectIdentifier]) -> [[ObjectIdentifier]] {
            items.count <= 1 ? [items] : items.indices.flatMap { i -> [[ObjectIdentifier]] in
                var rest = items
                let head = rest.remove(at: i)
                return permutations(rest).map { [head] + $0 }
            }
        }
        let old = [a, b, c, d]
        for new in permutations(old) {
            for mover in [nil, a, b, c, d] {
                var replayed = old
                for move in WebExtensionBridge.moves(from: old, to: new, preferring: mover) {
                    XCTAssertEqual(replayed[move.from], move.tab)
                    replayed.remove(at: move.from)
                    replayed.insert(move.tab, at: move.to)
                }
                XCTAssertEqual(replayed, new)
            }
        }
    }

    /// A drag that only one tab can explain (A to the end) reaches the extension as exactly that move, and the
    /// extension's replay matches the browser.
    func testSingleDragReachesTheExtension() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, _, _, _) = try await makeSession(background: Self.eventScript(port: port), hostPermissions: true)
        let tabs = openTabs(["A", "B", "C"], port: port, in: session)
        try settle(recorder, expected: [["A", "B", "C"]])
        recorder.reset()
        tabs["B"]!.window.addTabbedWindow(tabs["A"]!.window, ordered: .above)
        let order = order(of: tabs, in: tabs["B"]!.window)
        XCTAssertEqual(order, ["B", "C", "A"])
        let events = try settle(recorder, expected: [order])
        XCTAssertEqual(events.map(Self.describe), ["moved A 0→2"])
    }

    /// Two drags in separate event-loop turns are reported step by step and replay to the real order.
    func testSuccessiveDragsReplayToTheRealOrder() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, _, _, _) = try await makeSession(background: Self.eventScript(port: port), hostPermissions: true)
        let tabs = openTabs(["A", "B", "C", "D"], port: port, in: session)
        try settle(recorder, expected: [["A", "B", "C", "D"]])
        recorder.reset()
        // Each step is checked on its own: the extension's replay of that step's events must match the browser.
        var reported = 0
        for (anchor, dragged) in [("D", "A"), ("A", "B"), ("C", "D")] {
            let before = order(of: tabs, in: tabs["A"]!.window)
            tabs[anchor]!.window.addTabbedWindow(tabs[dragged]!.window, ordered: .above)
            let after = order(of: tabs, in: tabs["A"]!.window)
            let events = try settle(recorder, expected: [after])
            let moves = events.filter { $0["type"] as? String == "moved" }
            if before != after { XCTAssertFalse(moves.isEmpty, "\(before) → \(after) was not reported") }
            reported += moves.count
            recorder.reset()
        }
        XCTAssertGreaterThan(reported, 0)
    }

    /// Merging a window into another and splitting the tab out again: detach/attach with the right windows and
    /// positions, a window removed and a window created, and no tab in the other window reported as moved.
    func testMergeAndSplitReportDetachAndAttach() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, _, _, _) = try await makeSession(background: Self.eventScript(port: port), hostPermissions: true)
        var tabs = openTabs(["A", "B"], port: port, in: session)
        let other = openTabs(["D"], port: port, in: session)
        tabs.merge(other) { $1 }
        try settle(recorder, expected: [["A", "B"], ["D"]])
        let windowIDs = try XCTUnwrap(recorder.events.last { $0["type"] as? String == "state" }?["actual"] as? [String: [String]])
        let left = try XCTUnwrap(windowIDs.first { $0.value == ["A", "B"] }?.key)
        let right = try XCTUnwrap(windowIDs.first { $0.value == ["D"] }?.key)
        recorder.reset()

        tabs["B"]!.window.addTabbedWindow(tabs["D"]!.window, ordered: .above)       // merge D after B
        let merged = try settle(recorder, expected: [["A", "B", "D"]])
        XCTAssertEqual(merged.map(Self.describe), ["detached D \(right)@0", "attached D \(left)@2", "windowRemoved \(right)"])

        recorder.reset()
        tabs["D"]!.window.moveTabToNewWindow(nil)                                     // split D out again
        let split = try settle(recorder, expected: [["A", "B"], ["D"]])
        let created = try XCTUnwrap(split.first { $0["type"] as? String == "windowCreated" }?["window"] as? Int)
        XCTAssertEqual(split.map(Self.describe), ["windowCreated \(created)", "detached D \(left)@2", "attached D \(created)@0"])
    }

    private static func describe(_ event: [String: Any]) -> String {
        let type = event["type"] as? String ?? "?"
        let window = event["window"].map { "\($0)" } ?? "?"
        switch type {
        case "detached", "attached": return "\(type) \(event["tab"] ?? "?") \(window)@\(event["position"] ?? "?")"
        case "moved": return "moved \(event["tab"] ?? "?") \(event["from"] ?? "?")→\(event["to"] ?? "?")"
        case "removed": return "removed \(event["tab"] ?? "?") \(window)"
        default: return "\(type) \(window)"
        }
    }

    /// Window identity: a tab dragged from a two-tab window into a one-tab window moves while both windows keep their
    /// identity; splitting keeps the original for one side; merging keeps one of the two.
    func testWindowMatchingKeepsBothWindowsAcrossADrag() throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let ids = (0..<3).map { _ in NSObject() }
        let a = ObjectIdentifier(ids[0]), b = ObjectIdentifier(ids[1]), c = ObjectIdentifier(ids[2])
        let before = [a: 1, b: 1, c: 2]
        XCTAssertEqual(WebExtensionBridge.matchWindows([[a], [c, b]], previous: before), [0: 1, 1: 2])
        XCTAssertEqual(WebExtensionBridge.matchWindows([[c, b], [a]], previous: before), [0: 2, 1: 1])
        // Split [A,B]: the tab that stayed keeps the window, by native continuity or because B was the one moved.
        XCTAssertEqual(WebExtensionBridge.matchWindows([[a], [b]], previous: [a: 1, b: 1], continuity: [0: 1]), [0: 1])
        XCTAssertEqual(WebExtensionBridge.matchWindows([[a], [b]], previous: [a: 1, b: 1], mover: b), [0: 1])
        XCTAssertEqual(WebExtensionBridge.matchWindows([[b], [a]], previous: [a: 1, b: 1], mover: b), [1: 1])
        XCTAssertEqual(WebExtensionBridge.matchWindows([[a, c]], previous: [a: 1, c: 2]).count, 1)

        // Eight groups: W1=[A,B,C], W2=[D] become [A] and [D,B,C], six other windows unchanged. Both W1 and W2 survive.
        let more = (0..<7).map { _ in NSObject() }
        let d = ObjectIdentifier(more[0])
        let others = more.dropFirst().map(ObjectIdentifier.init)
        var previous: [ObjectIdentifier: Int] = [a: 1, b: 1, c: 1, d: 2]
        for (offset, other) in others.enumerated() { previous[other] = 10 + offset }
        let groups = [[d, b, c], [a]] + others.map { [$0] }
        let matched = WebExtensionBridge.matchWindows(groups, previous: previous)
        XCTAssertEqual(matched[0], 2, "[D,B,C] keeps W2")
        XCTAssertEqual(matched[1], 1, "[A] keeps W1")
        for index in 2..<groups.count { XCTAssertEqual(matched[index], 10 + index - 2) }
    }

    /// A drag from a two-tab window into a one-tab window, and closing the only tab of a window, as the extension
    /// sees them: the dragged tab detaches and attaches, the closed tab is removed from its own window, and no window
    /// is created or removed by mistake.
    func testDragBetweenWindowsAndClosingAWindowKeepWindowIDs() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, _, _, _) = try await makeSession(background: Self.eventScript(port: port), hostPermissions: true)
        var tabs = openTabs(["A", "B"], port: port, in: session)
        tabs.merge(openTabs(["C"], port: port, in: session)) { $1 }
        try settle(recorder, expected: [["A", "B"], ["C"]])
        let ids = try XCTUnwrap(recorder.events.last { $0["type"] as? String == "state" }?["actual"] as? [String: [String]])
        let first = try XCTUnwrap(ids.first { $0.value == ["A", "B"] }?.key)
        let second = try XCTUnwrap(ids.first { $0.value == ["C"] }?.key)
        recorder.reset()

        tabs["C"]!.window.addTabbedWindow(tabs["B"]!.window, ordered: .above)       // drag B into C's window
        let dragged = try settle(recorder, expected: [["A"], ["C", "B"]])
        XCTAssertEqual(dragged.map(Self.describe), ["detached B \(first)@1", "attached B \(second)@1"])

        recorder.reset()
        tabs["A"]!.window.close()                                                       // the first window's only tab
        let closed = try settle(recorder, expected: [["C", "B"]])
        XCTAssertEqual(closed.map(Self.describe), ["removed A \(first)", "windowRemoved \(first)"])
    }

    /// Several reorders in one event-loop turn are reported in one pass as several moves; the extension checks that
    /// every `fromIndex` names the tab it moves and its replay still matches the browser.
    func testCoalescedReordersCarryValidFromIndexes() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, bridge, _, _, _) = try await makeSession(background: Self.eventScript(port: port), hostPermissions: true)
        let tabs = openTabs(["A", "B", "C", "D"], port: port, in: session)
        try settle(recorder, expected: [["A", "B", "C", "D"]])
        recorder.reset()
        var batches: [Int] = []
        bridge.onTabMoved = { _, _ in batches.append(bridge.reconcileBatch) }
        // No run-loop turn in between: both changes reach the extension from one reconcile.
        tabs["D"]!.window.addTabbedWindow(tabs["A"]!.window, ordered: .above)
        tabs["A"]!.window.addTabbedWindow(tabs["B"]!.window, ordered: .above)
        let final = order(of: tabs, in: tabs["C"]!.window)
        let id = { (name: String) in ObjectIdentifier(tabs[name]!) }
        XCTAssertGreaterThanOrEqual(WebExtensionBridge.moves(from: ["A", "B", "C", "D"].map(id), to: final.map(id), preferring: nil).count, 2,
                                    "the final order \(final) must need at least two moves")
        let events = try settle(recorder, expected: [final])
        XCTAssertFalse(events.contains { $0["type"] as? String == "mismatch" }, "a fromIndex did not name its tab: \(events)")
        XCTAssertGreaterThanOrEqual(events.filter { $0["type"] as? String == "moved" }.count, 2)
        XCTAssertGreaterThanOrEqual(batches.count, 2)
        XCTAssertEqual(Set(batches).count, 1, "all moves came from one reconcile: \(batches)")
    }

    /// Moving the selected second tab of a two-tab window to a new window: the tab that stayed keeps the window ID,
    /// only the moved tab detaches and attaches to the new window.
    func testSplitKeepsTheWindowForTheTabThatStayed() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let recorder = try EventRecorder()
        let port = try await recorder.start()
        defer { recorder.stop() }
        let (session, _, _, _, _) = try await makeSession(background: Self.eventScript(port: port), hostPermissions: true)
        let tabs = openTabs(["A", "B"], port: port, in: session)
        try settle(recorder, expected: [["A", "B"]])
        let original = try XCTUnwrap((recorder.events.last { $0["type"] as? String == "state" }?["actual"] as? [String: [String]])?.keys.first)
        recorder.reset()
        tabs["B"]!.window.tabGroup?.selectedWindow = tabs["B"]!.window
        tabs["B"]!.window.moveTabToNewWindow(nil)
        let events = try settle(recorder, expected: [["A"], ["B"]])
        let created = try XCTUnwrap(events.first { $0["type"] as? String == "windowCreated" }?["window"] as? Int)
        XCTAssertEqual(events.map(Self.describe), ["windowCreated \(created)", "detached B \(original)@1", "attached B \(created)@0"])
    }

    /// ⌘Z brings a closed window back: the extension sees every restored tab again, including the lazy background ones.
    func testRestoredWindowTabsReachTheExtension() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let (session, _, context, _, _) = try await makeSession()
        let context_ = try XCTUnwrap(context)
        session.confirmsBeforeClose = false
        let first = session.openWindow(url: URL(string: "https://restored-one.example.invalid/"), background: true)
        session.openTab(in: first, url: URL(string: "https://restored-two.example.invalid/"))
        first.closeWindow(nil)
        spin(until: { context_.openTabs.isEmpty })
        XCTAssertTrue(context_.openTabs.isEmpty)
        try XCTUnwrap(session.reopenLastClosed(in: nil))
        spin(until: { context_.openTabs.count == 2 })
        XCTAssertEqual(context_.openTabs.count, 2, "both restored tabs are announced to the extension")
    }

    /// The Extensions button, which opens an extension's popup, is in the toolbar while an extension is enabled.
    func testExtensionsButtonFollowsEnabledExtensions() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let (session, _, _, workspace, _) = try await makeSession()
        let controller = session.openWindow(url: nil, background: true)
        let button = NSToolbarItem.Identifier("extensions")
        func isShown() -> Bool { controller.window.toolbar?.items.contains { $0.itemIdentifier == button } ?? false }
        XCTAssertTrue(isShown())
        XCTAssertNotNil(controller.extensionsButton, "popups are anchored to it")

        let record = try XCTUnwrap(try workspace.extensionRecords().first)
        let runtime = try XCTUnwrap(session.extensionRuntime)
        runtime.unload(record)
        session.refreshOpenUserScriptsPopovers()
        XCTAssertFalse(isShown())
        await runtime.load(record)
        session.refreshOpenUserScriptsPopovers()
        XCTAssertTrue(isShown())
    }

    /// Startup tabs open after the extensions have loaded, so messages from their content scripts find a listener.
    func testStartupTabsWaitForExtensions() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let (session, _, _, _, _) = try await makeSession(settle: false)
        let runtime = try XCTUnwrap(session.extensionRuntime)
        session.start(urls: [URL(string: "about:blank#one")!], background: true)
        XCTAssertTrue(session.openControllers.isEmpty, "opened a tab before the extensions were loaded")
        let deadline = Date().addingTimeInterval(BrowserSession.extensionStartupTimeout + 5)
        while session.openControllers.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertFalse(runtime.states.values.contains(.pending), "\(runtime.states)")
    }

    /// The first `status` an Agent receives already lists the startup tabs, in order, with the first one selected.
    func testAgentSeesStartupTabsOnFirstStatus() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let (session, _, _, workspace, profile) = try await makeSession(settle: false)
        let urls = [URL(string: "about:blank#one")!, URL(string: "about:blank#two")!, URL(string: "about:blank#three")!]
        session.start(urls: urls, background: true)
        // Poll from a background thread, as the CLI does, so the main actor stays free to finish the startup.
        let socket = workspace.agentSocketURL(for: profile.id)
        let status = try await Task.detached { try AgentIPCClient.waitUntilReady(socketURL: socket, timeout: 10) }.value
        let tabs = try XCTUnwrap(status.tabs)
        XCTAssertEqual(tabs.map(\.url), urls.map(\.absoluteString), "the first successful status lists every startup tab in order")
        XCTAssertEqual(tabs.map(\.isActive), [true, false, false], "the first configured tab is selected")
        XCTAssertEqual(tabs.filter(\.isActive).count, 1)
    }
}

/// Records `GET /e?d=<json>` reports from an extension on 127.0.0.1.
private final class EventRecorder: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "EventRecorder")
    private var recorded: [[String: Any]] = []
    private var servedRequests: [String] = []
    /// Connections of `/hang`, which never gets an answer.
    private var unanswered: [NWConnection] = []

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var events: [[String: Any]] { queue.sync { recorded } }
    /// Page loads (not reports), as "METHOD /path".
    var served: [String] { queue.sync { servedRequests } }
    func reset() { queue.sync { recorded = [] } }
    func stop() { listener.cancel() }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func waitForEvents(timeout: TimeInterval, until done: @escaping ([[String: Any]]) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if done(events) { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("events not received in time: \(events)")
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data, let head = String(data: data, encoding: .utf8),
                  let method = head.split(separator: " ").first, let target = head.split(separator: " ").dropFirst().first else {
                connection.cancel()
                return
            }
            // Reports carry `d=<json>`; anything else is a tab loading its page.
            var body = ""
            var headers = ""
            if target == "/hang" {
                self.servedRequests.append("\(method) \(target)")
                self.unanswered.append(connection)
                return
            }
            if let item = URLComponents(string: "http://local" + target)?.queryItems?.first(where: { $0.name == "d" })?.value,
               let event = try? JSONSerialization.jsonObject(with: Data(item.utf8)) as? [String: Any] {
                self.recorded.append(event)
            } else if target != "/favicon.ico" {
                self.servedRequests.append("\(method) \(target)")
                body = "<title>Served Page</title>"
                if target == "/file" { headers = "Content-Disposition: attachment; filename=safarier-test.txt\r\n" }
            }
            let status = target == "/app" ? "302 Found" : "200 OK"
            if target == "/app" { headers = "Location: safarier-test://open\r\n" }
            let delay = target == "/slow" ? 1.0 : 0
            let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nAccess-Control-Allow-Origin: *\r\n\(headers)Connection: close\r\n\r\n\(body)"
            self.queue.asyncAfter(deadline: .now() + delay) {
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}

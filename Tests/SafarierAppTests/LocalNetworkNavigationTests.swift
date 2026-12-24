import XCTest
import AppKit
import Network
import WebKit
import SafarierCore
@testable import SafarierWebKit
@testable import Safarier

/// 顶层导航和弹窗去本地地址：内容拦截规则按顶层 URL 放行本地页面，网页或扩展把标签、弹窗跳到本地地址要由浏览器按发起方拦下；
/// 用户在浏览器里直接打开（含重定向）、本地网页里的跳转、回到历史里的页面照常。每个用例都断言本地监听端有没有收到 TCP 连接。
/// 同步测试：WebKit 的回调要靠主线程 run loop 处理主队列，async 测试里转 run loop 处理不到。
@MainActor
final class LocalNetworkNavigationTests: XCTestCase {
    private var session: BrowserSession?
    private var root: URL!
    private var target: LocalServer!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("local-network-navigation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        target = try LocalServer()
    }

    override func tearDownWithError() throws {
        for controller in session?.openControllers ?? [] { controller.window.close() }
        session = nil
        target.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private var base: String { "http://127.0.0.1:\(target.port)" }

    @discardableResult
    private func spin(_ timeout: TimeInterval = 10, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return condition()
    }

    private func evaluate(_ script: String, in webView: WKWebView) -> Any? {
        var result: Any?
        var done = false
        webView.evaluateJavaScript(script) { value, _ in result = value; done = true }
        spin { done }
        return result
    }

    /// `proxy`：环境代理（HTTP CONNECT），用来让「公网」网址经代理得到指向本地的重定向。
    private func makeSession(allowsLocalNetwork: Bool = false, proxy: LocalServer? = nil, userScripts: Bool = false) throws -> BrowserSession {
        _ = NSApplication.shared
        let rules = try LocalNetworkGuard.loadBlocking(from: try XCTUnwrap(WKContentRuleListStore(url: root)))
        let settings = proxy.map { ProxySettings(name: "probe", kind: .httpConnect, host: "127.0.0.1", port: Int($0.port)) }
        let profile = Profile(name: "guard", mode: .ephemeral, proxyID: settings?.id, allowsLocalNetworkAccess: allowsLocalNetwork)
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("workspace", isDirectory: true))
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil,
                                                     extensionWorkspace: userScripts ? workspace : nil, localNetworkRules: rules)
            .make(profile: profile, proxy: settings, processLanguages: [])
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: workspace)
        self.session = session
        return session
    }

    private func publicPage(in session: BrowserSession) -> BrowserWindowController {
        let tab = session.openWindow(url: nil)
        tab.webView.loadHTMLString("<!doctype html><title>public</title>", baseURL: URL(string: "https://public.example.invalid/"))
        XCTAssertTrue(spin { tab.webView.url?.host == "public.example.invalid" && !tab.webView.isLoading })
        return tab
    }

    /// 等一会儿再断言没有连接：被放行的导航在这段时间里一定连得上本机。
    private func assertNoConnection(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        spin(1.5) { false }
        XCTAssertEqual(target.accepted, 0, "\(message): \(target.paths)", file: file, line: line)
    }

    func testPageCannotNavigateItselfToLocalAddress() throws {
        let tab = publicPage(in: try makeSession())
        _ = evaluate("location.href = '\(base)/self'; 1", in: tab.webView)
        assertNoConnection("page navigated itself to a local address")
        XCTAssertEqual(tab.webView.url?.host, "public.example.invalid")
    }

    func testPagePopupsCannotOpenLocalAddresses() throws {
        let session = try makeSession()
        let tab = publicPage(in: session)
        // window.open 直接打开本地地址：WebKit 按拦截规则（popup 类型）就不建窗口，createWebViewWith 里还有一道检查。
        XCTAssertEqual(evaluate("window.open('\(base)/popup') === null", in: tab.webView) as? Bool, true)
        XCTAssertEqual(session.openControllers.count, 1)
        _ = evaluate("(() => { const w = window.open('about:blank'); w.location = '\(base)/blank-popup'; return 1; })()", in: tab.webView)
        XCTAssertTrue(spin { session.openControllers.count == 2 }, "an about:blank popup still opens")
        assertNoConnection("popup reached a local address")
    }

    func testExtensionLoadsNeverConnect() throws {
        let session = try makeSession()
        let tab = publicPage(in: session)
        XCTAssertFalse(tab.load(URL(string: "\(base)/extension-update"), initiator: .content(source: nil)))
        let opened = session.openTab(in: tab, url: URL(string: "\(base)/extension-create"), background: true, initiator: .content(source: nil))
        assertNoConnection("extension load reached a local address")
        XCTAssertNil(opened.webView.url)
        XCTAssertEqual(tab.webView.url?.host, "public.example.invalid")
    }

    /// A refused extension load leaves a restored background tab as it was: it still knows the address it has to load.
    func testRefusedExtensionLoadKeepsDeferredAddress() throws {
        let tab = publicPage(in: try makeSession())
        let restored = try XCTUnwrap(URL(string: "https://restored.example.invalid/"))
        tab.prepareDeferredLoad(restored)
        XCTAssertFalse(tab.load(URL(string: "\(base)/extension-update"), initiator: .content(source: nil)))
        XCTAssertEqual(tab.deferredURL, restored)
        assertNoConnection("extension load reached a local address")
    }

    /// The check in `createWebViewWith` by itself: whether it hands WebKit a view depends on the page that asks. For
    /// `window.open` from a public page WebKit's own rules answer first (`testPagePopupsCannotOpenLocalAddresses`).
    func testCreateWebViewAnswersBySourcePage() throws {
        let session = try makeSession()
        let tab = publicPage(in: session)
        let local = try XCTUnwrap(URL(string: "\(base)/blank-target"))
        func newView(from source: String) throws -> WKWebView? {
            let frame = StubFrame(url: try XCTUnwrap(URL(string: source)), webView: tab.webView)
            return tab.webView(tab.webView, createWebViewWith: session.configuration,
                               for: StubLinkClick(url: local, frame: frame, opensNewView: true), windowFeatures: StubWindowFeatures())
        }
        XCTAssertNil(try newView(from: "https://public.example.invalid/"))
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertNotNil(try newView(from: "\(base)/router"), "a local page may open another local page")
        XCTAssertEqual(session.openControllers.count, 2)
    }

    /// The other half with real pages: a local page opens another local page with `window.open`, and it loads.
    func testLocalPageOpensLocalPopup() throws {
        let session = try makeSession()
        let tab = session.openWindow(url: URL(string: "\(base)/router"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/router" && !tab.webView.isLoading })
        XCTAssertEqual(evaluate("window.open('\(base)/local-popup') !== null", in: tab.webView) as? Bool, true)
        XCTAssertTrue(spin { self.target.paths.contains("/local-popup") }, "\(target.paths)")
        XCTAssertEqual(session.openControllers.count, 2)
    }

    /// `GM_openInTab` acts for the page the userscript runs in: a public page gets no local address this way.
    func testUserScriptTabsFollowTheirPage() throws {
        let session = try makeSession(userScripts: true)
        _ = publicPage(in: session)
        let open = try XCTUnwrap(session.userScriptRuntime?.onOpenTab)
        let local = try XCTUnwrap(URL(string: "\(base)/userscript"))
        open(local, false, try XCTUnwrap(URL(string: "https://public.example.invalid/")))
        assertNoConnection("a userscript on a public page opened a local address")
        open(local, false, try XCTUnwrap(URL(string: "\(base)/router")))
        XCTAssertTrue(spin { self.target.paths.contains("/userscript") }, "a userscript on a local page keeps working")
    }

    /// The error page for a local address that is down is the browser's own page, so the guard must not cancel it;
    /// retrying from that page is a browser load again.
    func testUnreachableLocalAddressShowsErrorPageAndRetries() throws {
        let closed = try LocalServer()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(closed.port)/down"))
        closed.stop()
        let tab = publicPage(in: try makeSession())
        tab.openURL(url)
        XCTAssertTrue(spin { tab.failedURL == url && tab.webView.title == "无法打开页面" && !tab.webView.isLoading }, "\(String(describing: tab.webView.title))")
        tab.reloadPage(nil)
        XCTAssertNil(tab.failedURL)
        XCTAssertTrue(spin { tab.failedURL == url && tab.webView.title == "无法打开页面" && !tab.webView.isLoading }, "the retry reached the network again")
    }

    /// 公网网页（经代理）重定向到本地地址：网页自己跳过去、⌘点按开新标签、用户在地址栏打开同一个网址都拦。
    func testPublicRedirectToLocalFollowsInitiator() throws {
        let proxy = try LocalServer(redirectTarget: "\(base)/from-public-redirect")
        defer { proxy.stop() }
        let session = try makeSession(proxy: proxy)
        let tab = session.openWindow(url: URL(string: "http://public.example.invalid/start"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/start" && !tab.webView.isLoading }, "\(proxy.paths)")

        _ = evaluate("location.href = 'http://public.example.invalid/to-local'; 1", in: tab.webView)
        XCTAssertTrue(spin { proxy.paths.contains("/to-local") })
        assertNoConnection("page-initiated redirect reached a local address")
        XCTAssertEqual(tab.webView.url?.path, "/start")

        // ⌘点按网页里的链接：走导航代理里真实的点按分流开后台新标签，新标签仍算网页发起的。
        let redirector = try XCTUnwrap(URL(string: "http://public.example.invalid/to-local"))
        let frame = StubFrame(url: try XCTUnwrap(tab.webView.url), webView: tab.webView)
        var policy: WKNavigationActionPolicy?
        tab.webView(tab.webView, decidePolicyFor: StubLinkClick(url: redirector, frame: frame, flags: .command)) { policy = $0 }
        XCTAssertEqual(policy, .cancel, "the click opens a new tab instead of navigating this one")
        XCTAssertTrue(spin { session.openControllers.count == 2 })
        XCTAssertTrue(spin { proxy.paths.filter { $0 == "/to-local" }.count == 2 }, "the new tab loads the public link")
        assertNoConnection("a link opened in a new tab followed a redirect to a local address")
        let viaClick = try XCTUnwrap(session.openControllers.first { $0 !== tab })
        XCTAssertNotEqual(viaClick.webView.url?.host, "127.0.0.1")

        // 浏览器发起的载入只在同一地址内跟随重定向：公网网址跳到本地地址同样拦下。
        tab.openURL(redirector)
        XCTAssertTrue(spin { proxy.paths.filter { $0 == "/to-local" }.count == 3 })
        assertNoConnection("a typed public address followed a redirect to a local address")
    }

    /// 公网网页用脚本刷新、刷新时被重定向到本地地址：不能借重定向拿到本地访问。
    func testPublicReloadRedirectToLocalIsBlocked() throws {
        let proxy = try LocalServer(redirectTarget: "\(base)/from-reload")
        defer { proxy.stop() }
        let session = try makeSession(proxy: proxy)
        let tab = session.openWindow(url: URL(string: "http://public.example.invalid/flip"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/flip" && !tab.webView.isLoading }, "\(proxy.paths)")
        _ = evaluate("location.reload(); 1", in: tab.webView)
        XCTAssertTrue(spin { proxy.paths.filter { $0 == "/flip" }.count == 2 })
        assertNoConnection("a reload followed a redirect to a local address")
    }

    /// 本地网页用 history.replaceState 改了网址（不触发 didCommit）之后，浏览器的刷新按钮能刷新改过的网址。
    func testBrowserReloadAfterReplaceState() throws {
        let tab = try localPageRenamed(to: "/renamed")
        tab.reloadPage(nil)
        XCTAssertTrue(spin { self.target.paths.contains("/renamed") && !tab.webView.isLoading }, "\(target.paths)")
        XCTAssertEqual(tab.webView.url?.path, "/renamed")
    }

    /// 同上，由网页自己的 location.reload() 刷新。
    func testScriptReloadAfterReplaceState() throws {
        let tab = try localPageRenamed(to: "/renamed-by-script")
        _ = evaluate("location.reload(); 1", in: tab.webView)
        XCTAssertTrue(spin { self.target.paths.contains("/renamed-by-script") && !tab.webView.isLoading }, "\(target.paths)")
        XCTAssertEqual(tab.webView.url?.path, "/renamed-by-script")
    }

    /// 本地网页里 ⌘点按一个公网链接：新标签的来源是本地页，但公网网址重定向到另一个本地地址时不能沿用这个来源。
    func testLinkFromLocalPageCannotRedirectToOtherLocalAddress() throws {
        let other = try LocalServer()
        defer { other.stop() }
        let proxy = try LocalServer(redirectTarget: "http://127.0.0.1:\(other.port)/via-click")
        defer { proxy.stop() }
        let session = try makeSession(proxy: proxy)
        let tab = session.openWindow(url: URL(string: "\(base)/router"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/router" && !tab.webView.isLoading })
        let frame = StubFrame(url: try XCTUnwrap(tab.webView.url), webView: tab.webView)
        let link = try XCTUnwrap(URL(string: "http://public.example.invalid/to-local"))
        var policy: WKNavigationActionPolicy?
        tab.webView(tab.webView, decidePolicyFor: StubLinkClick(url: link, frame: frame, flags: .command)) { policy = $0 }
        XCTAssertEqual(policy, .cancel)
        XCTAssertTrue(spin { proxy.paths.contains("/to-local") }, "the new tab loads the public link")
        spin(1.5) { false }
        XCTAssertEqual(other.accepted, 0, "a link from a local page followed a public redirect to a local address: \(other.paths)")
    }

    /// 网页进程退出后自动重新载入当前的本地页（浏览器自己的恢复，不是网页发起的）。WebKit 交来的刷新动作没有来源帧，
    /// 恢复如果直接调 webView.reload()，这次刷新会被当成来源不明拦下（已用这个改动验证本用例会失败）。
    func testCrashRecoveryReloadsLocalPage() throws {
        let tab = try localPageRenamed(to: "/before-crash")
        tab.webViewWebContentProcessDidTerminate(tab.webView)
        XCTAssertTrue(spin { self.target.paths.contains("/before-crash") && !tab.webView.isLoading }, "\(target.paths)")
    }

    private func localPageRenamed(to path: String) throws -> BrowserWindowController {
        let tab = publicPage(in: try makeSession())
        tab.openURL(try XCTUnwrap(URL(string: "\(base)/page")))
        XCTAssertTrue(spin { tab.webView.url?.path == "/page" && !tab.webView.isLoading })
        _ = evaluate("history.replaceState(null, '', '\(path)'); 1", in: tab.webView)
        XCTAssertTrue(spin { tab.webView.url?.path == path })
        XCTAssertFalse(target.paths.contains(path))
        return tab
    }

    /// 扩展在本地标签里载入公网网址，公网网址重定向到另一个本地地址：不能借当前本地页面的来源放行。
    func testExtensionLoadFromLocalTabCannotRedirectToLocal() throws {
        let other = try LocalServer()
        defer { other.stop() }
        let proxy = try LocalServer(redirectTarget: "http://127.0.0.1:\(other.port)/via-extension")
        defer { proxy.stop() }
        let session = try makeSession(proxy: proxy)
        let tab = session.openWindow(url: URL(string: "\(base)/router"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/router" && !tab.webView.isLoading })
        XCTAssertTrue(tab.load(URL(string: "http://public.example.invalid/to-local"), initiator: .content(source: nil)))
        XCTAssertTrue(spin { proxy.paths.contains("/to-local") })
        spin(1.5) { false }
        XCTAssertEqual(other.accepted, 0, "extension reached a local address through a public redirect: \(other.paths)")
    }

    /// ⌘Z 恢复的整窗里，后台标签切过去才载入：这仍是浏览器自己的操作，本地页面照常打开。
    func testRestoredBackgroundLocalTabLoads() throws {
        let session = try makeSession()
        session.confirmsBeforeClose = false
        let first = session.openWindow(url: URL(string: "\(base)/restored"))
        let second = session.openTab(in: first, url: URL(string: "\(base)/selected"))
        XCTAssertTrue(spin { [first, second].allSatisfy { $0.webView.url != nil && !$0.webView.isLoading } }, "\(target.paths)")
        second.closeWindow(nil)
        spin(0.3) { false }
        let loads = target.paths.count
        try XCTUnwrap(session.reopenLastClosed(in: nil))
        let deferred = try XCTUnwrap(session.openControllers.first { $0.deferredURL != nil })
        deferred.reloadPage(nil)
        XCTAssertTrue(spin { self.target.paths.dropFirst(loads).contains("/restored") }, "\(target.paths)")
    }

    func testBrowserOpenLocalLinksAndHistoryWork() throws {
        let tab = publicPage(in: try makeSession())
        tab.openURL(try XCTUnwrap(URL(string: "\(base)/redirect")))
        XCTAssertTrue(spin { tab.webView.url?.path == "/after" && !tab.webView.isLoading }, "\(target.paths)")
        _ = evaluate("location.href = '\(base)/from-local'; 1", in: tab.webView)
        XCTAssertTrue(spin { tab.webView.url?.path == "/from-local" && !tab.webView.isLoading })
        tab.webView.goBack()
        XCTAssertTrue(spin { tab.webView.url?.path == "/after" && !tab.webView.isLoading })
        let requests = target.paths.count
        tab.reloadPage(nil)
        XCTAssertTrue(spin { target.paths.count > requests && !tab.webView.isLoading && tab.webView.url?.path == "/after" },
                      "\(target.paths) \(String(describing: tab.webView.url)) loading \(tab.webView.isLoading)")
    }

    /// 用户正在打开一个本地地址（还没提交）时网页抢着跳到另一个本地端口：浏览器发起方只沿用到同一地址，网页这次被拦；
    /// 原来那次载入不受影响，之后同一地址内的重定向照常跟随。
    func testPageNavigationDuringBrowserLoadDoesNotInheritTrust() throws {
        let slow = try LocalServer(delay: 1.5)
        defer { slow.stop() }
        let tab = publicPage(in: try makeSession())
        tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(slow.port)/typed")))
        // A connection alone is not enough: WebKit opens it before it asks for a decision, and a page that navigates then
        // cancels the user's load.
        XCTAssertTrue(spin { slow.paths == ["/typed"] }, "the typed local address is being loaded: \(slow.paths)")
        _ = evaluate("location.href = '\(base)/sneak'; 1", in: tab.webView)
        XCTAssertTrue(spin { tab.webView.url?.path == "/landing" && !tab.webView.isLoading }, "\(slow.paths) \(String(describing: tab.webView.url))")
        XCTAssertEqual(slow.paths, ["/typed", "/landing"])
        XCTAssertEqual(target.accepted, 0, "a page navigation inherited the browser's trust: \(target.paths)")
    }

    /// The user's load is over without a new page, and the public page is still in the tab: it must not be able to use the
    /// trust of that load for the same address.
    private func assertPageGetsNoTrust(_ tab: BrowserWindowController, on server: LocalServer, after event: String, file: StaticString = #filePath, line: UInt = #line) {
        // WebKit opens a connection for an address the user opens before it asks for a decision: let that one arrive first.
        spin(0.5) { false }
        let before = server.accepted
        _ = evaluate("location.href = 'http://127.0.0.1:\(server.port)/steal'; 1", in: tab.webView)
        spin(1.5) { false }
        XCTAssertEqual(server.accepted, before, "after \(event) the page reached the address: \(server.paths)", file: file, line: line)
        XCTAssertFalse(server.paths.contains("/steal"), "after \(event)", file: file, line: line)
        XCTAssertEqual(tab.displayURL?.host, "public.example.invalid", "after \(event)", file: file, line: line)
    }

    /// Stopped before the new page has started, WebKit reports the address that was never reached for good. The tab must
    /// show the page that is still there, and nothing may take the stopped address for it.
    func testStoppedLoadLeavesTheAddressOfThePageThatIsThere() throws {
        let proxy = try LocalServer(delay: 8)
        defer { proxy.stop() }
        let tab = try makeSession(proxy: proxy).openWindow(url: URL(string: "http://public.example.invalid/one"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/one" && !tab.webView.isLoading }, "\(proxy.paths)")
        _ = evaluate("history.pushState({}, '', '/moved'); 1", in: tab.webView)
        XCTAssertTrue(spin { tab.webView.backForwardList.currentItem?.url.path == "/moved" })

        var stuck = 0
        for milliseconds in [2, 10, 25, 50] {
            tab.openURL(try XCTUnwrap(URL(string: "http://other.example.invalid/typed")))
            XCTAssertEqual(tab.displayURL?.host, "other.example.invalid", "a load under way shows where it goes")
            RunLoop.main.run(until: Date().addingTimeInterval(Double(milliseconds) / 1000))
            tab.stopLoading(nil)
            for wait in [0, 0.5] {
                spin(wait) { false }
                XCTAssertEqual(tab.displayURL?.absoluteString, "http://public.example.invalid/moved", "\(milliseconds) ms, +\(wait) s")
                XCTAssertFalse(tab.isPageLoading, "\(milliseconds) ms, +\(wait) s")
            }
            if tab.webView.url?.host == "other.example.invalid" { stuck += 1 }
        }
        // Zero everywhere means that WebKit takes such loads back now, and `stoppedLoad` is no longer needed.
        print("[stop-test] WebKit kept the stopped address in \(stuck) of 4 stops")

        // What the page does next is shown again.
        _ = evaluate("history.pushState({}, '', '/later'); 1", in: tab.webView)
        XCTAssertTrue(spin { tab.displayURL?.path == "/later" }, "\(String(describing: tab.displayURL))")
        tab.openURL(try XCTUnwrap(URL(string: "http://other.example.invalid/two")))
        XCTAssertTrue(spin { tab.webView.url?.path == "/two" && !tab.webView.isLoading }, "\(proxy.paths)")
        XCTAssertEqual(tab.displayURL?.absoluteString, "http://other.example.invalid/two")
    }

    /// Reloading after such a stop is a reload of the page in the tab: the page gets no trust for the stopped address.
    func testReloadAfterAStoppedLoadDoesNotTrustTheStoppedAddress() throws {
        let proxy = try LocalServer()
        defer { proxy.stop() }
        let tab = try makeSession(proxy: proxy).openWindow(url: URL(string: "http://public.example.invalid/one"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/one" && !tab.webView.isLoading }, "\(proxy.paths)")
        for milliseconds in [30, 60, 90] {
            let slow = try LocalServer(delay: 8)
            defer { slow.stop() }
            tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(slow.port)/typed")))
            RunLoop.main.run(until: Date().addingTimeInterval(Double(milliseconds) / 1000))
            tab.stopLoading(nil)
            spin(0.5) { false }
            let before = slow.accepted
            tab.reloadPage(nil)
            _ = evaluate("location.href = 'http://127.0.0.1:\(slow.port)/steal'; 1", in: tab.webView)
            spin(1.5) { false }
            XCTAssertEqual(slow.accepted, before, "\(milliseconds) ms: \(slow.paths)")
            XCTAssertTrue(spin { tab.displayURL?.path == "/one" && !tab.isPageLoading }, "\(String(describing: tab.displayURL))")
        }
    }

    /// WebKit gives up a load that has not started when the page navigates at that moment, and tells nobody. The page must not
    /// use the trust of that load, and the tab must show the page that is there. A load that does start still arrives.
    func testPageGetsNoTrustFromALoadItReplaced() throws {
        let session = try makeSession()
        var replaced = 0
        for _ in 0..<8 where replaced < 2 {
            let server = try LocalServer(delay: 0.2)
            defer { server.stop() }
            let tab = publicPage(in: session)
            defer { tab.window.close() }
            tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/typed")))
            _ = evaluate("location.href = '\(base)/sneak'; 1", in: tab.webView)
            if spin(5, until: { tab.webView.url?.path == "/landing" }) { continue }
            replaced += 1
            assertPageGetsNoTrust(tab, on: server, after: "its own navigation")
            XCTAssertFalse(tab.isPageLoading, "\(String(describing: tab.displayURL))")
        }
        XCTAssertGreaterThan(replaced, 0, "the page never replaced the load")
        XCTAssertEqual(target.accepted, 0, "\(target.paths)")
    }

    func testTabStopsLoadingWhenThePageReplacesAReload() throws {
        let proxy = try LocalServer()
        defer { proxy.stop() }
        let tab = try makeSession(proxy: proxy).openWindow(url: URL(string: "http://public.example.invalid/one"))
        XCTAssertTrue(spin { tab.webView.url?.path == "/one" && !tab.webView.isLoading }, "\(proxy.paths)")
        for round in 1...20 {
            tab.reloadPage(nil)
            _ = evaluate("location.href = '\(base)/sneak'; 1", in: tab.webView)
            XCTAssertTrue(spin(5) { tab.displayURL?.path == "/one" && !tab.isPageLoading }, "round \(round): \(String(describing: tab.displayURL))")
        }
        XCTAssertEqual(target.accepted, 0, "\(target.paths)")
    }

    func testPageGetsNoTrustFromADownload() throws {
        let session = try makeSession()
        let tab = publicPage(in: session)
        tab.openURL(try XCTUnwrap(URL(string: "\(base)/attachment")))
        XCTAssertTrue(spin { !session.downloads.items.isEmpty }, "the response becomes a download: \(target.paths)")
        defer {
            for item in session.downloads.items {
                item.download.cancel { _ in }
                if let file = item.destination { try? FileManager.default.removeItem(at: file) }
            }
        }
        assertPageGetsNoTrust(tab, on: target, after: "a download")
    }

    func testPageGetsNoTrustFromAStoppedLoad() throws {
        let tab = publicPage(in: try makeSession())
        let button = try XCTUnwrap(tab.addressBar.onStop)
        for (name, stop) in [("the menu command", { tab.stopLoading(nil) }), ("the address bar button", button)] {
            let slow = try LocalServer(delay: 8)
            defer { slow.stop() }
            let typed = try XCTUnwrap(URL(string: "http://127.0.0.1:\(slow.port)/typed"))
            // Stopped before WebKit has asked for a decision: it sends no callback for such a load.
            tab.openURL(typed)
            stop()
            assertPageGetsNoTrust(tab, on: slow, after: "\(name), at once")
            // Stopped while the server is thinking.
            tab.openURL(typed)
            XCTAssertTrue(spin { slow.paths.contains("/typed") }, name)
            stop()
            assertPageGetsNoTrust(tab, on: slow, after: "\(name), during a slow load")
        }
    }

    /// Back and forward only give up the user's load when there is an entry to go to; otherwise the key does nothing and the
    /// load goes on. Each case starts from a page it has just opened, so that the entry is really there.
    func testPageGetsNoTrustFromALoadLeftWithBackOrForward() throws {
        let proxy = try LocalServer()
        defer { proxy.stop() }
        let tab = try makeSession(proxy: proxy).openWindow(url: nil)
        func open(_ path: String) throws {
            tab.openURL(try XCTUnwrap(URL(string: "http://public.example.invalid\(path)")))
            XCTAssertTrue(spin { tab.webView.url?.path == path && !tab.webView.isLoading }, "\(path) \(proxy.paths)")
        }
        func openSlow(_ server: LocalServer) throws {
            tab.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/typed")))
        }
        try open("/one")

        // Left before WebKit has asked for a decision.
        try open("/two")
        let first = try LocalServer(delay: 8)
        defer { first.stop() }
        XCTAssertTrue(tab.webView.canGoBack)
        try openSlow(first)
        tab.goBack(nil)
        spin(1) { false }
        XCTAssertTrue(spin { !tab.webView.isLoading })
        assertPageGetsNoTrust(tab, on: first, after: "going back at once")

        // Left while the server is thinking.
        try open("/three")
        let second = try LocalServer(delay: 8)
        defer { second.stop() }
        XCTAssertTrue(tab.webView.canGoBack)
        try openSlow(second)
        XCTAssertTrue(spin { second.paths.contains("/typed") })
        tab.goBack(nil)
        XCTAssertTrue(spin { tab.webView.url?.path != "/three" && !tab.webView.isLoading })
        assertPageGetsNoTrust(tab, on: second, after: "going back during a slow load")

        try open("/four")
        tab.goBack(nil)
        XCTAssertTrue(spin { tab.webView.url?.path != "/four" && !tab.webView.isLoading })
        let third = try LocalServer(delay: 8)
        defer { third.stop() }
        XCTAssertTrue(tab.webView.canGoForward)
        try openSlow(third)
        XCTAssertTrue(spin { third.paths.contains("/typed") })
        tab.goForward(nil)
        XCTAssertTrue(spin { tab.webView.url?.path == "/four" && !tab.webView.isLoading })
        assertPageGetsNoTrust(tab, on: third, after: "going forward during a slow load")
    }

    /// 拦截日志写进环境日志文件：不能带网址（本机应用的授权回调里有授权码）。
    func testBlockedNavigationLogOmitsURL() throws {
        let tab = publicPage(in: try makeSession())
        let logURL = root.appendingPathComponent("stderr.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: logURL)
        let saved = dup(STDERR_FILENO)
        dup2(handle.fileDescriptor, STDERR_FILENO)
        _ = evaluate("location.href = '\(base)/callback?code=SECRET-4242'; 1", in: tab.webView)
        let logged = spin(5) { (try? String(contentsOf: logURL, encoding: .utf8))?.contains("[local-network]") == true }
        dup2(saved, STDERR_FILENO)
        close(saved)
        try handle.close()
        let log = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logged, log)
        XCTAssertFalse(log.contains("SECRET-4242"))
        XCTAssertFalse(log.contains(String(target.port)))
        XCTAssertEqual(target.accepted, 0)
    }

    func testEnvironmentCanAllowLocalNavigation() throws {
        let tab = publicPage(in: try makeSession(allowsLocalNetwork: true))
        _ = evaluate("location.href = '\(base)/self'; 1", in: tab.webView)
        XCTAssertTrue(spin { self.target.paths.contains("/self") })
    }
}

/// HTTP 服务（只听 127.0.0.1），记下 TCP 接入次数和请求路径。`/redirect` 302 到 `/after`。
/// 给了 `redirectTarget` 时还充当 HTTP CONNECT 代理：隧道里的 `/to-local`、第二次起的 `/flip` 302 到这个地址，其它路径回一个网页。
private final class LocalServer: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalServer")
    private let redirectTarget: String?
    private var recordedPaths: [String] = []
    private var acceptedCount = 0
    private var flipped = false
    /// 回应前等这么久，让一次载入停在未提交状态；这时 `/typed` 302 到 `/landing`。
    private let delay: TimeInterval?

    init(redirectTarget: String? = nil, delay: TimeInterval? = nil) throws {
        self.redirectTarget = redirectTarget
        self.delay = delay
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            self.acceptedCount += 1
            connection.start(queue: self.queue)
            self.read(connection)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else { throw POSIXError(.EADDRNOTAVAIL) }
        self.port = port
    }

    var paths: [String] { queue.sync { recordedPaths } }
    var accepted: Int { queue.sync { acceptedCount } }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data, let line = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").first else {
                return connection.cancel()
            }
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 2 else { return connection.cancel() }
            if parts[0] == "CONNECT" {
                connection.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in
                    self?.read(connection)
                })
                return
            }
            let path = URLComponents(string: parts[1])?.path ?? parts[1]
            self.recordedPaths.append(path)
            let response: String
            if path == "/redirect" || (path == "/typed" && self.delay != nil) {
                let location = path == "/typed" ? "/landing" : "/after"
                response = "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else if let redirectTarget = self.redirectTarget, path == "/to-local" || (path == "/flip" && self.flipped) {
                response = "HTTP/1.1 302 Found\r\nLocation: \(redirectTarget)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else if path == "/attachment" {
                response = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"safarier-guard-test.bin\"\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndata"
            } else {
                // `/flip` 第一次回网页，之后（刷新）重定向到 `redirectTarget`。
                if path == "/flip" { self.flipped = true }
                response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 13\r\nConnection: close\r\n\r\n<p>local</p>\n"
            }
            let send = { connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() }) }
            if let delay = self.delay, path == "/typed" { self.queue.asyncAfter(deadline: .now() + delay, execute: send) } else { send() }
        }
    }
}

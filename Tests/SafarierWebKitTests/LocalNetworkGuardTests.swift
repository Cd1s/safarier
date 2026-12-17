import XCTest
import WebKit
import SafarierCore
@testable import SafarierWebKit

@MainActor
final class LocalNetworkGuardTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("local-network-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testPatternsMatchLocalHostsOnly() throws {
        let local = [
            "http://127.0.0.1:8080/x", "https://127.1.2.3/", "wss://127.0.0.1:3389/", "http://user:pw@127.0.0.1/",
            "http://0.0.0.0/", "http://10.0.0.1/", "http://172.16.0.1/", "http://172.24.1.1/", "http://172.31.255.255/",
            "http://192.168.1.1/", "http://169.254.169.254/latest/meta-data", "http://100.64.0.1/", "http://100.103.214.113/",
            "http://100.127.255.255/", "http://[::1]:8080/", "http://[::]/", "http://[::ffff:7f00:1]/", "http://[fe80::1]/",
            "http://[fd12:3456::1]/", "http://[fc00::1]/", "http://localhost:3000/", "http://localhost./", "http://api.localhost/",
            "https://printer.local/", "http://nas.home.arpa/", "HTTP://LOCALHOST/",
        ]
        let remote = [
            "https://example.com/", "https://127.0.0.1.nip.io/", "https://172.15.0.1/", "https://172.32.0.1/", "https://100.63.0.1/",
            "https://100.128.0.1/", "https://192.169.0.1/", "https://11.0.0.1/", "https://110.0.0.1/", "https://localhost.example.com/",
            "https://notlocalhost/", "https://example.com/?u=http://127.0.0.1/", "https://example.com/127.0.0.1/",
            "https://[2001:db8::1]/", "https://[fc::1]/", "https://example.local.com/", "https://u@example.com/?a=@127.0.0.1/",
        ]
        let patterns = try LocalNetworkGuard.urlPatterns.map { try NSRegularExpression(pattern: $0, options: .caseInsensitive) }
        func matches(_ url: String) -> Bool {
            patterns.contains { $0.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil }
        }
        for url in local { XCTAssertTrue(matches(url), url) }
        for url in remote { XCTAssertFalse(matches(url), url) }
        XCTAssertTrue(LocalNetworkGuard.trustedTopURLPatterns.contains("^file:"))
    }

    func testTopLevelNavigationNeedsBrowserOrLocalSource() throws {
        let local = try XCTUnwrap(URL(string: "http://192.168.1.1/"))
        let remote = try XCTUnwrap(URL(string: "https://example.com/"))
        let router = try XCTUnwrap(URL(string: "http://192.168.1.1/status"))
        let file = URL(fileURLWithPath: "/tmp/page.html")
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: remote, from: remote, browserInitiated: false, revisitsHistory: false))
        XCTAssertFalse(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: remote, browserInitiated: false, revisitsHistory: false))
        XCTAssertFalse(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: nil, browserInitiated: false, revisitsHistory: false))
        XCTAssertFalse(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: URL(string: "about:blank"), browserInitiated: false, revisitsHistory: false))
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: remote, browserInitiated: true, revisitsHistory: false))
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: remote, browserInitiated: false, revisitsHistory: true))
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: router, browserInitiated: false, revisitsHistory: false))
        XCTAssertTrue(LocalNetworkGuard.allowsTopLevelNavigation(to: local, from: file, browserInitiated: false, revisitsHistory: false))

        func continues(_ loading: String, _ target: String) throws -> Bool {
            LocalNetworkGuard.continues(loading: try XCTUnwrap(URL(string: loading)), at: try XCTUnwrap(URL(string: target)))
        }
        XCTAssertTrue(try continues("http://192.168.1.1", "http://192.168.1.1/"))
        XCTAssertTrue(try continues("HTTP://LocalHost:80/a", "http://localhost/b"))
        XCTAssertFalse(try continues("http://localhost:3000/", "http://localhost:3001/"))
        XCTAssertTrue(try continues("http://192.168.1.1/", "https://192.168.1.1/login"), "http → https upgrade on default ports")
        XCTAssertFalse(try continues("https://192.168.1.1/setup", "http://192.168.1.1/login"), "no downgrade")
        XCTAssertFalse(try continues("http://192.168.1.1/", "https://192.168.1.1:8443/"))
        XCTAssertFalse(try continues("http://192.168.1.1:8080/", "https://192.168.1.1/"))
        XCTAssertFalse(try continues("ws://192.168.1.1/", "wss://192.168.1.1/"))
        XCTAssertFalse(try continues("http://192.168.1.1/", "https://192.168.1.2/"))
        XCTAssertFalse(try continues("file:///tmp/a", "file:///tmp/b"))
        XCTAssertFalse(try continues("ftp://192.168.1.1/a", "ftp://192.168.1.1/b"), "only web schemes")
    }

    /// https:// and wss:// fail only after the TCP connection opens (TLS handshake), which is what makes port scanning
    /// by timing possible. With the guard the connection must never be opened at all. Each scheme has its own listener
    /// and its own control run.
    func testSecureSchemesNeverOpenALocalConnection() async throws {
        let rules = try await LocalNetworkGuard.load(from: try XCTUnwrap(WKContentRuleListStore(url: root)))
        let probes = [
            ("https", "await fetch(`https://127.0.0.1:${port}/tls`, { mode: 'no-cors' }).catch(() => {}); return 1;"),
            ("wss", "await new Promise(resolve => { const socket = new WebSocket(`wss://127.0.0.1:${port}/tls`); socket.onerror = resolve; socket.onopen = resolve; setTimeout(resolve, 3000); }); return 1;"),
        ]
        for (scheme, script) in probes {
            for guarded in [false, true] {
                let recorder = try SocketRecorder(host: "127.0.0.1")
                defer { recorder.stop() }
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = .nonPersistent()
                if guarded { configuration.userContentController.add(rules) }
                let webView = WKWebView(frame: .zero, configuration: configuration)
                try await load(webView, html: "<p>public</p>", baseURL: "http://public.safarier.test/")
                _ = try await webView.callAsyncJavaScript(script, arguments: ["port": Int(recorder.port)], contentWorld: .page)
                try await Task.sleep(nanoseconds: 500_000_000)
                if guarded {
                    XCTAssertEqual(recorder.acceptedCount, 0, "guarded \(scheme) opened a TCP connection to a local port")
                } else {
                    XCTAssertGreaterThan(recorder.acceptedCount, 0, "control \(scheme) run must connect")
                }
            }
        }
    }

    func testRulesCompileOnceAndAreLookedUpAfterwards() async throws {
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        let compiled = try await LocalNetworkGuard.load(from: store)
        XCTAssertEqual(compiled.identifier, LocalNetworkGuard.identifier)
        let identifiers = await store.availableIdentifiers()
        XCTAssertEqual(identifiers, [LocalNetworkGuard.identifier])
        let cached = try await LocalNetworkGuard.load(from: store)
        XCTAssertEqual(cached.identifier, LocalNetworkGuard.identifier)
    }

    /// The Runner loads the rules synchronously from top-level startup code, before its run loop starts.
    func testBlockingLoadFromSynchronousStartup() throws {
        let store = try XCTUnwrap(WKContentRuleListStore(url: root))
        XCTAssertEqual(try LocalNetworkGuard.loadBlocking(from: store).identifier, LocalNetworkGuard.identifier)
        XCTAssertEqual(try LocalNetworkGuard.loadBlocking(from: store).identifier, LocalNetworkGuard.identifier)
    }

    func testFactoryReportsGuardState() async throws {
        let rules = try await LocalNetworkGuard.load(from: try XCTUnwrap(WKContentRuleListStore(url: root)))
        let guarded = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, localNetworkRules: rules)
        let blocked = Profile(name: "blocked", mode: .ephemeral)
        XCTAssertEqual(try guarded.make(profile: blocked, proxy: nil, processLanguages: []).report[.localNetworkGuard].name, "active")
        let allowed = Profile(name: "allowed", mode: .ephemeral, allowsLocalNetworkAccess: true)
        XCTAssertEqual(try guarded.make(profile: allowed, proxy: nil, processLanguages: []).report[.localNetworkGuard], .notRequested)
        let missing = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil)
        XCTAssertEqual(try missing.make(profile: blocked, proxy: nil, processLanguages: []).report[.localNetworkGuard].name, "unavailable")
    }

    /// A public page behind the environment proxy: with the guard, fetch, WebSocket, image, iframe and worker requests to
    /// local addresses never leave WebKit, while public requests still go through the proxy (itself on 127.0.0.1).
    /// Without the guard the same requests reach the local server directly.
    func testPublicPageCannotReachLocalAddresses() async throws {
        let server = try RecordingServer()
        let port = try await server.start()
        defer { server.stop() }
        let rules = try await LocalNetworkGuard.load(from: try XCTUnwrap(WKContentRuleListStore(url: root)))
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, localNetworkRules: rules)
        let proxy = ProxySettings(name: "probe", kind: .httpConnect, host: "127.0.0.1", port: Int(port))

        for (tag, allowed) in [("open", true), ("guarded", false)] {
            let profile = Profile(name: tag, mode: .ephemeral, proxyID: proxy.id, allowsLocalNetworkAccess: allowed)
            let webView = WKWebView(frame: .zero, configuration: try factory.make(profile: profile, proxy: proxy, processLanguages: []).configuration)
            try await load(webView, html: "<p>public</p>", baseURL: "http://public.safarier.test/")
            let result = try await probe(webView, port: port, tag: tag)
            try await server.waitForRequest(timeout: 10) { $0.via == "proxy" && $0.query["tag"] == tag && $0.query["kind"] == "public" }
            try await Task.sleep(nanoseconds: 500_000_000)
            let reached = Set(server.requests.filter { $0.via == "direct" && $0.query["tag"] == tag }.compactMap { $0.query["kind"] })
            if allowed {
                XCTAssertTrue(reached.isSuperset(of: ["fetch", "ws", "img", "frame", "worker"]), "control run must reach the server: \(reached) \(result)")
            } else {
                XCTAssertEqual(reached, [], "guarded page reached the local server: \(result)")
                XCTAssertEqual(result["fetch"], "blocked")
                XCTAssertEqual(result["worker"], "blocked")
            }
        }
    }

    /// Opening a local address directly (router page, local development server) keeps working, including its own
    /// requests to local addresses.
    func testLocalPageOpenedDirectlyStillWorks() async throws {
        let server = try RecordingServer()
        let port = try await server.start()
        defer { server.stop() }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(try await LocalNetworkGuard.load(from: try XCTUnwrap(WKContentRuleListStore(url: root))))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/top?tag=top&kind=page"))))
        try await server.waitForRequest(timeout: 10) { $0.query["kind"] == "page" }
        try await waitUntilLoaded(webView)
        let result = try await probe(webView, port: port, tag: "local")
        XCTAssertEqual(result["fetch"], "ok")
        try await server.waitForRequest(timeout: 5) { $0.query["tag"] == "local" && $0.query["kind"] == "worker" }
    }

    func testExtensionBackgroundCannotReachLocalAddresses() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let server = try RecordingServer()
        let port = try await server.start()
        defer { server.stop() }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "ext", mode: .ephemeral)
        let source = root.appendingPathComponent("extension", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Scanner","version":"1","host_permissions":["<all_urls>"],"background":{"service_worker":"background.js"}}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data("""
        (async () => {
          await fetch('http://127.0.0.1:\(port)/probe?tag=ext&kind=fetch').catch(() => {});
          await fetch('http://public.safarier.test/probe?tag=ext&kind=public').catch(() => {});
        })();
        """.utf8).write(to: source.appendingPathComponent("background.js"))
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))

        let store = WKWebsiteDataStore.nonPersistent()
        try ProxyConfigurationBuilder.apply(ProxySettings(name: "probe", kind: .httpConnect, host: "127.0.0.1", port: Int(port)), password: nil, to: store)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.userContentController.add(try await LocalNetworkGuard.load(from: try XCTUnwrap(WKContentRuleListStore(url: root))))
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        await (mount.runtime as? WebExtensionRuntime)?.waitUntilSettled()
        try await server.waitForRequest(timeout: 20) { $0.via == "proxy" && $0.query["tag"] == "ext" }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(server.requests.contains { $0.via == "direct" && $0.query["tag"] == "ext" }, "extension background reached the local server")
    }

    // MARK: - Helpers

    private func load(_ webView: WKWebView, html: String, baseURL: String) async throws {
        webView.loadHTMLString(html, baseURL: URL(string: baseURL))
        try await waitUntilLoaded(webView)
    }

    private func waitUntilLoaded(_ webView: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if !webView.isLoading, (try? await webView.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("page did not finish loading")
    }

    /// Sends one request of each kind to the local server, then a public request through the proxy as the end marker.
    private func probe(_ webView: WKWebView, port: UInt16, tag: String) async throws -> [String: String] {
        let script = """
        const base = `http://127.0.0.1:${port}/probe?tag=${tag}&kind=`;
        const out = {};
        const settle = (start) => new Promise(resolve => { start(resolve); setTimeout(() => resolve('timeout'), 3000); });
        try { await fetch(base + 'fetch', { mode: 'no-cors' }); out.fetch = 'ok'; } catch (e) { out.fetch = 'blocked'; }
        out.ws = await settle(resolve => { const socket = new WebSocket(`ws://127.0.0.1:${port}/probe?tag=${tag}&kind=ws`); socket.onopen = () => resolve('open'); socket.onerror = () => resolve('error'); });
        out.img = await settle(resolve => { const image = new Image(); image.onload = () => resolve('ok'); image.onerror = () => resolve('error'); image.src = base + 'img'; });
        out.frame = await settle(resolve => { const frame = document.createElement('iframe'); frame.onload = () => resolve('load'); frame.src = base + 'frame'; document.body.appendChild(frame); });
        const worker = `fetch('${base}worker', { mode: 'no-cors' }).then(() => postMessage('ok'), () => postMessage('blocked'))`;
        out.worker = await settle(resolve => { const w = new Worker(URL.createObjectURL(new Blob([worker]))); w.onmessage = (event) => resolve(event.data); });
        await fetch(`http://public.safarier.test/probe?tag=${tag}&kind=public`, { mode: 'no-cors' }).catch(() => {});
        return out;
        """
        let value = try await webView.callAsyncJavaScript(script, arguments: ["port": Int(port), "tag": tag], contentWorld: .page)
        return (value as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
    }
}

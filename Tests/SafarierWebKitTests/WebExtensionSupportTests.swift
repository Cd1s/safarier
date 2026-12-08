import XCTest
import Network
import WebKit
import SafarierCore
@testable import SafarierWebKit

@MainActor
final class WebExtensionSupportTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("webextension-\(UUID().uuidString)", isDirectory: true)
        workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testAttachLoadsEnabledManifestOnSupportedRuntime() async throws {
        let profile = Profile(name: "extensions", mode: .ephemeral)
        let record = try install(
            #"{"manifest_version":3,"name":"Runtime Test","version":"1.0","permissions":["storage","declarativeNetRequest"],"host_permissions":["https://api.example.org/*"],"externally_connectable":{"matches":["https://bank.example/*"]},"content_scripts":[{"matches":["https://example.com/*"],"js":["content.js"]}]}"#,
            enabledFor: [profile.id]
        )
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        guard #available(macOS 15.4, *) else {
            XCTAssertNil(mount.runtime)
            XCTAssertEqual(mount.state.name, "unavailable")
            return
        }
        let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
        XCTAssertNotNil(configuration.webExtensionController)
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[record.id], .loaded, "native extension loading failed: \(String(describing: runtime.states[record.id]))")
        let context = try XCTUnwrap(runtime.contexts[record.id])
        // Ephemeral environment: a fresh identity every launch, never the derived per-environment one.
        XCTAssertNotEqual(context.uniqueIdentifier, WebExtensionSupport.contextIdentifier(recordID: record.id, profileID: profile.id))
        XCTAssertTrue(context.hasAccessToPrivateData)
        XCTAssertTrue(context.hasPermission(.storage))
        // Rules would be compiled into a file in the system temporary directory.
        XCTAssertFalse(context.hasPermission(.declarativeNetRequest))
        XCTAssertTrue(context.hasAccess(to: URL(string: "https://example.com/page")!))
        XCTAssertTrue(context.hasAccess(to: URL(string: "https://api.example.org/v1")!))
        // Sites that may only send messages get no host access: the user was not asked about them.
        XCTAssertFalse(context.hasAccess(to: URL(string: "https://bank.example/account")!))
        XCTAssertFalse(context.hasAccess(to: URL(string: "https://other.example.net/")!))
    }

    func testPersistentEnvironmentKeepsDeclarativeNetRequest() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let record = try install(#"{"manifest_version":3,"name":"Rules","version":"1","permissions":["declarativeNetRequest"]}"#, enabledFor: [])
        let summary = try workspace.extensionPermissions(for: record)
        let extensionObject = try await WKWebExtension(resourceBaseURL: workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString))
        let context = WKWebExtensionContext(for: extensionObject)
        WebExtensionSupport.configure(context, summary: summary, identifier: "stable", ephemeral: false)
        XCTAssertTrue(context.hasPermission(.declarativeNetRequest))
        XCTAssertEqual(context.uniqueIdentifier, "stable")
    }

    /// Records enabled by an earlier version, without a recorded consent, are not loaded.
    func testUnconfirmedRecordsAreNotLoaded() throws {
        let profile = Profile(name: "legacy", mode: .ephemeral)
        var record = try install(#"{"manifest_version":3,"name":"Legacy","version":"1","permissions":["cookies"]}"#, enabledFor: [])
        record.enabledProfileIDs = [profile.id]
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([record])
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        XCTAssertNil(mount.runtime)
        XCTAssertEqual(mount.state.name, "notRequested")
    }

    /// Disabling an extension while WebKit is still parsing it must not attach it afterwards.
    func testUnloadDuringLoadDoesNotAttachContext() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "race", mode: .ephemeral)
        let record = try install(#"{"manifest_version":3,"name":"Race","version":"1"}"#, enabledFor: [profile.id])
        let runtime = makeRuntime(profile)
        // Hold the load while WebKit is parsing, disable it, then let parsing finish.
        let gate = Gate()
        runtime.parseExtension = { url in
            await gate.wait()
            return try await WKWebExtension(resourceBaseURL: url)
        }
        let loading = Task { await runtime.load(record) }
        await gate.reached()
        XCTAssertEqual(runtime.states[record.id], .pending)
        runtime.unload(record)
        gate.open()
        await loading.value
        XCTAssertNil(runtime.contexts[record.id])
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)
    }

    /// The runtime reads the current record: a copy taken before the user confirmed still loads, and an extension
    /// disabled while queued does not.
    func testLoadUsesCurrentRecordNotCallersCopy() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "current", mode: .ephemeral)
        let stale = try install(#"{"manifest_version":3,"name":"Current","version":"1","permissions":["storage"]}"#, enabledFor: [])
        let runtime = makeRuntime(profile)

        try workspace.enableExtension(stale.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: stale))
        await runtime.load(stale)
        XCTAssertEqual(runtime.states[stale.id], .loaded, "confirmed after the copy was taken")

        runtime.unload(stale)
        let queued = try workspace.extensionRecord(matching: stale.id.uuidString)
        try workspace.disableExtension(stale.id, for: profile.id)
        await runtime.load(queued)
        XCTAssertNil(runtime.contexts[stale.id], "disabled while it was queued")
    }

    /// Disable and re-enable while the first load is still parsing: exactly one context ends up attached.
    func testReloadAfterUnloadAttachesOnce() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "again", mode: .ephemeral)
        let record = try install(#"{"manifest_version":3,"name":"Again","version":"1"}"#, enabledFor: [profile.id])
        let runtime = makeRuntime(profile)
        let gate = Gate()
        var calls = 0
        runtime.parseExtension = { url in
            calls += 1
            if calls == 1 { await gate.wait() }
            return try await WKWebExtension(resourceBaseURL: url)
        }
        let first = Task { await runtime.load(record) }
        await gate.reached()
        runtime.unload(record)
        await runtime.load(record)
        gate.open()
        await first.value
        XCTAssertEqual(runtime.controller.extensionContexts.count, 1)
        XCTAssertEqual(runtime.states[record.id], .loaded)
    }

    /// A background script that WebKit fails to start is reported, not shown as loaded; a stale callback does not
    /// overwrite the state after the extension was disabled.
    func testBackgroundLoadFailureIsReported() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "background", mode: .ephemeral)
        let record = try install(
            #"{"manifest_version":3,"name":"Broken","version":"1","background":{"service_worker":"background.js"}}"#,
            enabledFor: [profile.id], files: ["background.js": "void 0;"]
        )
        let runtime = makeRuntime(profile)
        runtime.loadBackgroundContent = { _ in NSError(domain: "test", code: 7) }
        await runtime.load(record)
        XCTAssertEqual(runtime.states[record.id], .failed("background: error test code 7"))

        runtime.unload(record)
        let gate = Gate()
        runtime.loadBackgroundContent = { _ in
            await gate.wait()
            return NSError(domain: "test", code: 8)
        }
        let loading = Task { await runtime.load(record) }
        await gate.reached()
        runtime.unload(record)
        gate.open()
        await loading.value
        XCTAssertEqual(runtime.states[record.id], .pending, "the stale background callback must not overwrite the unload")
    }

    /// Extension web views are built from the controller's copy of the environment configuration:
    /// same data store (cookies, proxy), process pool and user agent, and no reference back to the controller.
    func testControllerInheritsEnvironmentConfiguration() throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        // Persistent profile on a non-persistent store still keeps extension storage in memory.
        let profile = Profile(name: "inherit", mode: .persistent)
        try install(#"{"manifest_version":3,"name":"Inherit","version":"1.0"}"#, enabledFor: [profile.id])
        let store = WKWebsiteDataStore.nonPersistent()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.applicationNameForUserAgent = "Version/18.6 Safari/605.1.15"
        let pool = configuration.processPool

        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        XCTAssertEqual(mount.state.name, "active")
        let controller = try XCTUnwrap(configuration.webExtensionController)
        let extensionConfiguration = controller.configuration
        XCTAssertFalse(extensionConfiguration.isPersistent)
        XCTAssertTrue(extensionConfiguration.defaultWebsiteDataStore === store)
        let base = try XCTUnwrap(extensionConfiguration.webViewConfiguration)
        XCTAssertTrue(base.websiteDataStore === store)
        XCTAssertTrue(base.processPool === pool)
        XCTAssertEqual(base.applicationNameForUserAgent, "Version/18.6 Safari/605.1.15")
        XCTAssertNil(base.webExtensionController)
    }

    func testAttachWithoutEnabledRecordsLeavesConfigurationUntouched() throws {
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: Profile(name: "empty", mode: .ephemeral), workspace: workspace, to: configuration)
        XCTAssertNil(mount.runtime)
        XCTAssertEqual(mount.state.name, "notRequested")
        if #available(macOS 15.4, *) { XCTAssertNil(configuration.webExtensionController) }
    }

    func testContextIdentifierIsStablePerEnvironmentAndUnlinkableAcrossEnvironments() {
        let record = UUID(), first = UUID(), second = UUID()
        let a = WebExtensionSupport.contextIdentifier(recordID: record, profileID: first)
        XCTAssertEqual(a, WebExtensionSupport.contextIdentifier(recordID: record, profileID: first))
        XCTAssertNotEqual(a, WebExtensionSupport.contextIdentifier(recordID: record, profileID: second))
        XCTAssertNotEqual(a, WebExtensionSupport.contextIdentifier(recordID: UUID(), profileID: first))
        XCTAssertNotNil(UUID(uuidString: a))
        XCTAssertNotEqual(a, record.uuidString)
        XCTAssertNotEqual(a, first.uuidString)
    }

    /// End to end: the same extension in two environments. Each background script reports, from inside WebKit, its
    /// runtime ID, what `storage.local` held and which cookies it can read. The report travels through the
    /// environment's own network stack, so the recording server also sees its route (proxy or direct) and user agent.
    func testSameExtensionIsIsolatedBetweenEnvironments() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let server = try RecordingServer()
        let port = try await server.start()
        defer { server.stop() }
        let first = Profile(name: "first", mode: .ephemeral)
        let second = Profile(name: "second", mode: .ephemeral)
        let background = """
        const api = globalThis.browser ?? globalThis.chrome;
        (async () => {
          const prev = (await api.storage.local.get('mark')).mark ?? 'none';
          await api.storage.local.set({ mark: api.runtime.id });
          const cookies = (await api.cookies.getAll({})).map(c => c.name + '=' + c.value).join(';');
          const query = 'id=' + encodeURIComponent(api.runtime.id) + '&prev=' + encodeURIComponent(prev) + '&cookies=' + encodeURIComponent(cookies);
          fetch('http://proxied.safarier.test/report?' + query).catch(() => {});
          fetch('http://127.0.0.1:\(port)/report?' + query).catch(() => {});
        })();
        """
        try install(
            #"{"manifest_version":3,"name":"Isolation","version":"1","permissions":["storage","cookies"],"host_permissions":["<all_urls>"],"background":{"service_worker":"background.js"}}"#,
            enabledFor: [first.id, second.id],
            files: ["background.js": background]
        )

        // First environment: behind an HTTP CONNECT proxy (the production configuration, failover disabled),
        // with its own cookie and user agent.
        let firstStore = WKWebsiteDataStore.nonPersistent()
        try ProxyConfigurationBuilder.apply(ProxySettings(name: "probe", kind: .httpConnect, host: "127.0.0.1", port: Int(port)), password: nil, to: firstStore)
        XCTAssertEqual(firstStore.proxyConfigurations.first?.allowFailover, false)
        await firstStore.httpCookieStore.setCookie(try Self.cookie("first"))
        let firstMount = WebExtensionSupport.attach(profile: first, workspace: workspace, to: Self.configuration(firstStore, userAgent: "EnvFirst/1"))
        await (firstMount.runtime as? WebExtensionRuntime)?.waitUntilSettled()
        let firstReport = try await server.waitForRequest(timeout: 20) { $0.path == "/report" && $0.via == "direct" }

        // Second environment: direct, loaded after the first one has written its storage.
        let secondStore = WKWebsiteDataStore.nonPersistent()
        await secondStore.httpCookieStore.setCookie(try Self.cookie("second"))
        let secondMount = WebExtensionSupport.attach(profile: second, workspace: workspace, to: Self.configuration(secondStore, userAgent: "EnvSecond/1"))
        await (secondMount.runtime as? WebExtensionRuntime)?.waitUntilSettled()
        let secondReport = try await server.waitForRequest(timeout: 20) {
            $0.path == "/report" && $0.via == "direct" && $0.query["id"] != firstReport.query["id"]
        }

        XCTAssertNotEqual(firstReport.query["id"], secondReport.query["id"], "runtime.id must differ between environments")
        XCTAssertEqual(firstReport.query["prev"], "none")
        XCTAssertEqual(secondReport.query["prev"], "none", "storage.local must not carry over from another environment")
        XCTAssertEqual(firstReport.query["cookies"], "envmark=first")
        XCTAssertEqual(secondReport.query["cookies"], "envmark=second")
        XCTAssertTrue(firstReport.headers["user-agent"]?.hasSuffix("EnvFirst/1") ?? false, String(describing: firstReport.headers["user-agent"]))
        XCTAssertTrue(secondReport.headers["user-agent"]?.hasSuffix("EnvSecond/1") ?? false, String(describing: secondReport.headers["user-agent"]))

        // The first environment's background request left through its proxy; the second one has no proxy and must not.
        let proxied = try await server.waitForRequest(timeout: 10) { $0.via == "proxy" && $0.path == "/report" }
        XCTAssertEqual(proxied.target, "proxied.safarier.test:80")
        XCTAssertEqual(proxied.query["id"], firstReport.query["id"])
        XCTAssertTrue(proxied.headers["user-agent"]?.hasSuffix("EnvFirst/1") ?? false)
        XCTAssertFalse(server.requests.contains { $0.via == "proxy" && $0.query["id"] == secondReport.query["id"] })
    }

    /// Restarting the same environment: a persistent one keeps its extension identity and storage, an ephemeral one
    /// starts over. Deleting the persistent environment's data also deletes its extension storage.
    func testRestartKeepsPersistentIdentityAndRenewsEphemeral() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let server = try RecordingServer()
        let port = try await server.start()
        defer { server.stop() }
        let persistent = Profile(name: "keep", mode: .persistent)
        let ephemeral = Profile(name: "fresh", mode: .ephemeral)
        let background = """
        const api = globalThis.browser ?? globalThis.chrome;
        (async () => {
          const prev = (await api.storage.local.get('mark')).mark ?? 'none';
          await api.storage.local.set({ mark: api.runtime.id });
          fetch('http://127.0.0.1:\(port)/report?id=' + encodeURIComponent(api.runtime.id) + '&prev=' + encodeURIComponent(prev)).catch(() => {});
        })();
        """
        let record = try install(
            #"{"manifest_version":3,"name":"Restart","version":"1","permissions":["storage"],"host_permissions":["http://127.0.0.1/*"],"background":{"service_worker":"background.js"}}"#,
            enabledFor: [persistent.id, ephemeral.id],
            files: ["background.js": background]
        )

        func launch(_ profile: Profile, store: WKWebsiteDataStore, after seen: Int) async throws -> RecordingServer.Request {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = store
            let runtime = try XCTUnwrap(WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration).runtime as? WebExtensionRuntime)
            await runtime.waitUntilSettled()
            let report = try await server.waitForRequest(timeout: 20, after: seen) { $0.path == "/report" }
            runtime.unload(record)
            return report
        }

        let keptFirst = try await launch(persistent, store: WKWebsiteDataStore(forIdentifier: persistent.id), after: 0)
        let keptSecond = try await launch(persistent, store: WKWebsiteDataStore(forIdentifier: persistent.id), after: 1)
        XCTAssertEqual(keptFirst.query["id"], WebExtensionSupport.contextIdentifier(recordID: record.id, profileID: persistent.id))
        XCTAssertEqual(keptSecond.query["id"], keptFirst.query["id"], "a persistent environment keeps its extension identity")
        XCTAssertEqual(keptFirst.query["prev"], "none")
        XCTAssertEqual(keptSecond.query["prev"], keptFirst.query["id"], "and its storage.local")

        let freshFirst = try await launch(ephemeral, store: .nonPersistent(), after: 2)
        let freshSecond = try await launch(ephemeral, store: .nonPersistent(), after: 3)
        XCTAssertNotEqual(freshFirst.query["id"], freshSecond.query["id"], "an ephemeral environment gets a new identity every launch")
        XCTAssertEqual(freshSecond.query["prev"], "none", "and empty storage")
        XCTAssertNotEqual(freshFirst.query["id"], keptFirst.query["id"])

        let storage = DataStoreManager.extensionStorageDirectory(for: persistent.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.path), storage.path)
        let manager = DataStoreManager()
        for attempt in 0..<20 {
            do { try await manager.removePersistentData(for: persistent.id); break } catch {
                if attempt == 19 { throw error }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.path), "purging the environment removes its extension storage")
    }

    /// Proxy outage. The target is a server on a local address that is neither loopback nor private (those skip
    /// proxies for pages too), so a request that reaches it went around the environment's proxy.
    /// Control: without a proxy, a page and an extension reach the target. Then two environments go through the same
    /// steps, one allowing failover and one with the production configuration: proxy up (requests go through it, none
    /// reach the target), proxy stopped, then one new request from each side with a fresh marker. The failover one
    /// must reach the target (so the check can see a fallback); the production one must fail and never reach it.
    func testProxyOutageDoesNotFallBackToDirect() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        guard let address = Self.publicLikeInterfaceAddress() else { throw XCTSkip("no non-private interface address to use as a direct target") }
        let target = try SocketRecorder(host: address)
        defer { target.stop() }
        guard Self.rawGet(address, port: target.port, path: "/hit?from=check"), target.wait(timeout: 3, for: "check") else {
            throw XCTSkip("\(address) is not directly reachable from this machine")
        }
        // Loopback side channel: hands out the next marker to extensions and collects failures.
        let channel = try RecordingServer()
        var markers: [String: String] = [:]
        let markerLock = NSLock()
        channel.reply = { request in
            guard request.path == "/next", let tag = request.query["env"] else { return "" }
            markerLock.lock(); defer { markerLock.unlock() }
            return markers.removeValue(forKey: tag) ?? ""
        }
        let channelPort = try await channel.start()
        defer { channel.stop() }

        func environment(_ tag: String, proxy: ProxyConfiguration?) async throws -> (page: WKWebView, keep: [AnyObject]) {
            let root = self.root.appendingPathComponent(tag, isDirectory: true)
            let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
            let source = root.appendingPathComponent("source", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let background = """
            setInterval(async () => {
              const marker = await fetch('http://127.0.0.1:\(channelPort)/next?env=\(tag)').then(r => r.text()).catch(() => '');
              if (!marker) return;
              fetch('http://\(address):\(target.port)/hit?from=\(tag)-ext-' + marker)
                .catch(() => fetch('http://127.0.0.1:\(channelPort)/failed?from=\(tag)-ext-' + marker).catch(() => {}));
            }, 100);
            """
            try Data(#"{"manifest_version":3,"name":"Outage","version":"1","host_permissions":["<all_urls>"],"background":{"service_worker":"background.js"}}"#.utf8)
                .write(to: source.appendingPathComponent("manifest.json"))
            try Data(background.utf8).write(to: source.appendingPathComponent("background.js"))
            let profile = Profile(name: tag, mode: .ephemeral)
            let record = try workspace.importExtension(from: source)
            try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
            let store = WKWebsiteDataStore.nonPersistent()
            store.proxyConfigurations = proxy.map { [$0] } ?? []
            let configuration = Self.configuration(store, userAgent: "Env\(tag)/1")
            let runtime = try XCTUnwrap(WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration).runtime as? WebExtensionRuntime)
            await runtime.waitUntilSettled()
            let page = WKWebView(frame: .zero, configuration: configuration)
            page.loadHTMLString("<p>outage</p>", baseURL: URL(string: "http://outage.safarier.invalid/"))
            // Ready when the document has loaded and runs scripts.
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                let state = page.isLoading ? nil : (try? await page.evaluateJavaScript("document.readyState")) as? String
                if state == "complete" { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            return (page, [runtime, page])
        }
        func fire(_ tag: String, _ marker: String, page: WKWebView) async throws {
            markerLock.withLock { markers[tag] = marker }
            _ = try await page.callAsyncJavaScript(
                "fetch('http://\(address):\(target.port)/hit?from=\(tag)-page-\(marker)', { mode: 'no-cors' })"
                + ".catch(() => fetch('http://127.0.0.1:\(channelPort)/failed?from=\(tag)-page-\(marker)', { mode: 'no-cors' }).catch(() => {})); return true",
                arguments: [:], in: nil, contentWorld: .page)
        }
        func failed(_ from: String) async -> Bool {
            (try? await channel.waitForRequest(timeout: 10) { $0.path == "/failed" && $0.query["from"] == from }) != nil
        }

        var keep: [AnyObject] = []
        let control = try await environment("control", proxy: nil)
        keep += control.keep
        try await fire("control", "1", page: control.page)
        guard target.wait(timeout: 10, for: "control-page-1"), target.wait(timeout: 10, for: "control-ext-1") else {
            throw XCTSkip("WebKit cannot reach \(address) directly here")
        }

        for (tag, failover) in [("failover", true), ("guarded", false)] {
            let proxy = try RecordingServer()
            let proxyPort = try await proxy.start()
            var configuration = try ProxyConfigurationBuilder.makeConfiguration(
                for: ProxySettings(name: tag, kind: .httpConnect, host: "127.0.0.1", port: Int(proxyPort)), password: nil)
            XCTAssertFalse(configuration.allowFailover, "production configuration")
            configuration.allowFailover = failover
            let environment = try await environment(tag, proxy: configuration)
            keep += environment.keep

            try await fire(tag, "up", page: environment.page)
            try await proxy.waitForRequest(timeout: 10) { $0.via == "proxy" && $0.query["from"] == "\(tag)-page-up" }
            try await proxy.waitForRequest(timeout: 10) { $0.via == "proxy" && $0.query["from"] == "\(tag)-ext-up" }
            XCTAssertFalse(target.received(from: "\(tag)-page-up") || target.received(from: "\(tag)-ext-up"))

            await proxy.shutDown()                                   // listener cancelled and every connection closed
            try await fire(tag, "down", page: environment.page)
            if failover {
                guard target.wait(timeout: 10, for: "\(tag)-page-down"), target.wait(timeout: 10, for: "\(tag)-ext-down") else {
                    throw XCTSkip("WebKit does not fall back here even when allowed, so a fallback could not be observed")
                }
            } else {
                let pageFailed = await failed("\(tag)-page-down")
                let extensionFailed = await failed("\(tag)-ext-down")
                XCTAssertTrue(pageFailed, "the page's request after the outage was not attempted")
                XCTAssertTrue(extensionFailed, "the extension's request after the outage was not attempted")
                XCTAssertFalse(target.received(from: "\(tag)-page-down"), "the page fell back to a direct connection")
                XCTAssertFalse(target.received(from: "\(tag)-ext-down"), "the extension fell back to a direct connection")
            }
        }
        _ = keep
    }

    /// Sends one HTTP request over a plain BSD socket: no proxy settings, VPN proxies or ATS involved.
    nonisolated private static func rawGet(_ address: String, port: UInt16, path: String) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var target = sockaddr_in()
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &target.sin_addr) == 1 else { return false }
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return false }
        let request = "GET \(path) HTTP/1.1\r\nHost: \(address)\r\nConnection: close\r\n\r\n"
        return request.withCString { send(fd, $0, strlen($0), 0) } > 0
    }

    /// An IPv4 address of an up interface that is not loopback, link-local or RFC 1918 private.
    private static func publicLikeInterfaceAddress() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let raw = entry.pointee.ifa_addr, raw.pointee.sa_family == UInt8(AF_INET),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var address = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN))
            let text = String(cString: buffer)
            let octets = text.split(separator: ".").compactMap { Int($0) }
            guard octets.count == 4 else { continue }
            let isPrivate = octets[0] == 10 || octets[0] == 127 || (octets[0] == 169 && octets[1] == 254)
                || (octets[0] == 172 && (16...31).contains(octets[1])) || (octets[0] == 192 && octets[1] == 168)
            if !isPrivate { return text }
        }
        return nil
    }

    // MARK: - Helpers

    @available(macOS 15.4, *)
    private func makeRuntime(_ profile: Profile) -> WebExtensionRuntime {
        WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace, profileID: profile.id, stableIdentity: false, records: []
        )
    }

    @discardableResult
    private func install(_ manifest: String, enabledFor profiles: [UUID], files: [String: String] = [:]) throws -> SafarierExtensionRecord {
        let source = root.appendingPathComponent("source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: source.appendingPathComponent("manifest.json"))
        try Data("void 0;".utf8).write(to: source.appendingPathComponent("content.js"))
        for (name, contents) in files { try Data(contents.utf8).write(to: source.appendingPathComponent(name)) }
        let record = try workspace.importExtension(from: source)
        let summary = try workspace.extensionPermissions(for: record)
        for profile in profiles { try workspace.enableExtension(record.id, for: profile, consentedTo: summary) }
        return try workspace.extensionRecord(matching: record.id.uuidString)
    }

    private static func configuration(_ store: WKWebsiteDataStore, userAgent: String) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.applicationNameForUserAgent = userAgent
        return configuration
    }

    private static func cookie(_ value: String) throws -> HTTPCookie {
        try XCTUnwrap(HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "envmark", .value: value]))
    }
}

/// Lets a test pause an async step: `wait()` suspends until `open()`; `reached()` returns once something waits.
@MainActor
private final class Gate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var arrived: CheckedContinuation<Void, Never>?
    private var isWaiting = false

    func wait() async {
        isWaiting = true
        arrived?.resume()
        arrived = nil
        await withCheckedContinuation { waiter = $0 }
    }

    func reached() async {
        guard !isWaiting else { return }
        await withCheckedContinuation { arrived = $0 }
    }

    func open() {
        waiter?.resume()
        waiter = nil
    }
}

/// Minimal HTTP server and HTTP CONNECT proxy on 127.0.0.1 that records every request it receives.
private final class RecordingServer: @unchecked Sendable {
    struct Request: Sendable {
        /// "proxy" when the request arrived inside a CONNECT tunnel.
        let via: String
        let target: String?
        let path: String
        let query: [String: String]
        let headers: [String: String]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "RecordingServer")
    private var recorded: [Request] = []
    /// Response body for a request (default `{}`), called on the server's queue.
    var reply: (Request) -> String = { _ in "{}" }

    /// `host: nil` listens on every interface (used for a target reached through a non-loopback address).
    init(host: String? = "127.0.0.1") throws {
        let parameters = NWParameters.tcp
        if let host { parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any) }
        listener = try NWListener(using: parameters)
    }

    var requests: [Request] { queue.sync { recorded } }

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

    func stop() { listener.cancel() }

    /// Stops listening and closes every accepted connection, returning once the listener reports it is cancelled.
    func shutDown() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                for connection in connections { connection.cancel() }
                connections.removeAll()
                listener.stateUpdateHandler = { state in
                    if case .cancelled = state { continuation.resume() }
                }
                listener.cancel()
            }
        }
    }

    /// The first matching request among those after the first `after` recorded ones.
    @discardableResult
    func waitForRequest(timeout: TimeInterval, after: Int = 0, where matches: @escaping (Request) -> Bool) async throws -> Request {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = requests.dropFirst(after).first(where: matches) { return found }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let seen = requests.map { "\($0.via) \($0.target ?? "-") \($0.path)" }
        throw NSError(domain: "RecordingServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "no matching request within \(timeout)s; received: \(seen)"])
    }

    private var connections: [NWConnection] = []

    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        readHead(connection, buffer: Data(), tunnel: nil)
    }

    private func readHead(_ connection: NWConnection, buffer: Data, tunnel: String?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil { connection.cancel() } else { self.readHead(connection, buffer: buffer, tunnel: tunnel) }
                return
            }
            self.handle(String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection, tunnel: tunnel)
        }
    }

    private func handle(_ head: String, on connection: NWConnection, tunnel: String?) {
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ").map(String.init)
        guard requestLine.count >= 2 else { return connection.cancel() }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if requestLine[0] == "CONNECT" {
            connection.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in
                self?.readHead(connection, buffer: Data(), tunnel: requestLine[1])
            })
            return
        }
        let components = URLComponents(string: requestLine[1].hasPrefix("/") ? "http://local" + requestLine[1] : requestLine[1])
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let request = Request(via: tunnel == nil ? "direct" : "proxy", target: tunnel, path: components?.path ?? requestLine[1], query: query, headers: headers)
        recorded.append(request)
        let body = Data(reply(request).utf8)
        let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(response.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// HTTP request recorder on plain BSD sockets, for an address Network.framework listeners do not accept on.
private final class SocketRecorder: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var paths: [String] = []

    init(host: String) throws {
        let listening = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        guard listening >= 0, inet_pton(AF_INET, host, &address.sin_addr) == 1 else { throw POSIXError(.EINVAL) }
        var reuse: Int32 = 1
        setsockopt(listening, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listening, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(listening, 16) == 0 else { close(listening); throw POSIXError(.EADDRNOTAVAIL) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listening, $0, &length) } }
        fd = listening
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.start()
    }

    func stop() { close(fd) }

    func received(from tag: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return paths.contains { $0.contains("from=\(tag)") }
    }

    func wait(timeout: TimeInterval, for tag: String) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if received(from: tag) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return false
    }

    private func acceptLoop() {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = recv(client, &buffer, buffer.count, 0)
            if count > 0, let line = String(decoding: buffer[0..<count], as: UTF8.self).split(separator: "\r\n").first {
                let parts = line.split(separator: " ")
                if parts.count >= 2 {
                    lock.lock(); paths.append(String(parts[1])); lock.unlock()
                }
            }
            let response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
            _ = response.withCString { send(client, $0, strlen($0), 0) }
            close(client)
        }
    }
}

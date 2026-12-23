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
        XCTAssertEqual(mount.state.name, "active")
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
    func testUnconfirmedRecordsAreNotLoaded() async throws {
        let profile = Profile(name: "legacy", mode: .ephemeral)
        var record = try install(#"{"manifest_version":3,"name":"Legacy","version":"1","permissions":["cookies"]}"#, enabledFor: [])
        record.enabledProfileIDs = [profile.id]
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([record])
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        guard #available(macOS 15.4, *) else { return XCTAssertNil(mount.runtime) }
        XCTAssertEqual(mount.state.name, "notRequested")
        let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()
        XCTAssertTrue(runtime.states.isEmpty)
        // Asking for it directly, as a stale window or an Agent could, is refused as well.
        let loaded = await runtime.load(record)
        XCTAssertEqual(loaded, .failed("not confirmed for this environment"))
        _ = await runtime.syncExtensions([record])
        XCTAssertTrue(runtime.contexts.isEmpty)
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)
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
        _ = await loading.value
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
        // Loads run one at a time, so the second one waits for the first; let it queue up before parsing finishes.
        let second = Task { await runtime.load(record) }
        for _ in 0..<20 { await Task.yield() }
        gate.open()
        _ = await first.value
        let state = await second.value
        XCTAssertEqual(state, .loaded)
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
        guard case .failed(let reason) = runtime.states[record.id] else { return XCTFail("reported as \(String(describing: runtime.states[record.id]))") }
        XCTAssertTrue(reason.hasPrefix("background: error test code 7"), reason)

        // A sync that has nothing to change must not turn the failure into "loaded"; enabling it again tries once more.
        _ = await runtime.syncExtensions([record])
        XCTAssertEqual(runtime.states[record.id], .failed(reason))
        runtime.loadBackgroundContent = { _ in nil }
        let retried = await runtime.load(record)
        XCTAssertEqual(retried, .loaded)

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
        _ = await loading.value
        XCTAssertNil(runtime.states[record.id], "the stale background callback must not overwrite the unload")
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

    /// An environment without extensions still gets a controller (see `testAttachWithoutEnabledRecordsKeepsControllerReadyForLaterInstall`),
    /// but nothing else: no extension, no storage folder, and the same data store and page scripts.
    func testAttachWithoutEnabledRecordsLeavesConfigurationUntouched() async throws {
        let profile = Profile(name: "empty", mode: .persistent)
        let configuration = WKWebViewConfiguration()
        let store = configuration.websiteDataStore
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        XCTAssertTrue(configuration.websiteDataStore === store)
        XCTAssertTrue(configuration.userContentController.userScripts.isEmpty)
        guard #available(macOS 15.4, *) else { return XCTAssertNil(mount.runtime) }
        XCTAssertEqual(mount.state.name, "notRequested")
        await mount.runtime?.waitUntilSettled()
        XCTAssertEqual(configuration.webExtensionController?.extensionContexts.isEmpty, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: DataStoreManager.extensionStorageDirectory(for: profile.id).path))
    }

    /// 删掉的扩展在环境里存的数据，环境下次启动（挂控制器之前）清除；装着但没启用的、不是扩展目录的都不动。
    func testAttachDeletesStorageOfUninstalledExtensionsOnly() throws {
        let profile = Profile(name: "cleanup", mode: .persistent)
        let kept = try install(#"{"manifest_version":3,"name":"Kept","version":"1"}"#, enabledFor: [])
        let storage = DataStoreManager.extensionStorageDirectory(for: profile.id)
        defer { try? FileManager.default.removeItem(at: storage) }
        let keptFolder = storage.appendingPathComponent(WebExtensionSupport.contextIdentifier(recordID: kept.id, profileID: profile.id))
        let removedFolder = storage.appendingPathComponent(WebExtensionSupport.contextIdentifier(recordID: UUID(), profileID: profile.id))
        let other = storage.appendingPathComponent("WebKitOwned", isDirectory: true)
        for folder in [keptFolder, removedFolder, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let uuidFile = storage.appendingPathComponent(UUID().uuidString)
        try Data().write(to: uuidFile)
        let uuidLink = storage.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: uuidLink, withDestinationURL: other)

        // 清单读不出来，或者暂时不在（读取时会当成空列表），一个都不删。
        let store = workspace.extensionsStoreURL
        let saved = try Data(contentsOf: store)
        try Data("{".utf8).write(to: store)
        _ = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: WKWebViewConfiguration())
        XCTAssertTrue(FileManager.default.fileExists(atPath: removedFolder.path))
        try FileManager.default.removeItem(at: store)
        _ = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: WKWebViewConfiguration())
        XCTAssertTrue(FileManager.default.fileExists(atPath: removedFolder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptFolder.path))

        try saved.write(to: store)
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: WKWebViewConfiguration())
        if #available(macOS 15.4, *) { XCTAssertEqual(mount.state.name, "notRequested", "也清理没有启用扩展的环境") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: removedFolder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptFolder.path), "装着但没在这里启用的扩展保留数据")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: uuidFile.path), "按 UUID 命名的普通文件不删")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: uuidLink.path), "符号链接不删")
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
    /// A background page, not a service worker: WebKit sometimes starts a worker with its default user agent. That is a
    /// known gap with its own test (`testServiceWorkerUsesTheEnvironmentsUserAgent`), not a leak between environments.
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
            #"{"manifest_version":3,"name":"Isolation","version":"1","permissions":["storage","cookies"],"host_permissions":["<all_urls>"],"background":{"scripts":["background.js"]}}"#,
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

        var baseURLs: [URL] = []
        func launch(_ profile: Profile, store: WKWebsiteDataStore, after seen: Int) async throws -> RecordingServer.Request {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = store
            let runtime = try XCTUnwrap(WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration).runtime as? WebExtensionRuntime)
            await runtime.waitUntilSettled()
            let report = try await server.waitForRequest(timeout: 20, after: seen) { $0.path == "/report" }
            baseURLs.append(try XCTUnwrap(runtime.contexts[record.id]?.baseURL))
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

        XCTAssertEqual(Set(baseURLs).count, 4, "the base URL is random on every launch: \(baseURLs)")
        for url in baseURLs {
            let host = try XCTUnwrap(url.host)
            XCTAssertNotEqual(host.uppercased(), keptFirst.query["id"], "and does not give away the stable identity")
        }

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

    /// Proxy outage. The target is a server on this Mac that requests normally reach through the proxy: under a name
    /// only this Mac resolves (CI adds it to /etc/hosts), or on an address that is neither loopback nor private, which
    /// skip proxies for pages too. So a request that reaches it went around the environment's proxy.
    /// Control: without a proxy, a page and an extension reach the target. Then two environments go through the same
    /// steps, one allowing failover and one with the production configuration: proxy up (requests go through it, none
    /// reach the target), proxy stopped, then one new request from each side with a fresh marker. The failover one
    /// must reach the target (so the check can see a fallback); the production one must fail and never reach it.
    func testProxyOutageDoesNotFallBackToDirect() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        guard let (host, address) = Self.directTarget() else { throw XCTSkip("no name or address to use as a direct target") }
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
              fetch('http://\(host):\(target.port)/hit?from=\(tag)-ext-' + marker)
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
                "fetch('http://\(host):\(target.port)/hit?from=\(tag)-page-\(marker)', { mode: 'no-cors' })"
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
            throw XCTSkip("WebKit cannot reach \(host) directly here")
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
            for side in ["page", "ext"] {
                let proxied = try? await proxy.waitForRequest(timeout: 10) { $0.via == "proxy" && $0.query["from"] == "\(tag)-\(side)-up" }
                XCTAssertNotNil(proxied, "\(tag): the \(side) request did not go through the proxy")
                XCTAssertFalse(target.received(from: "\(tag)-\(side)-up"), "\(tag): the \(side) request went around a working proxy")
            }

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

    /// The host to put in URLs and the address to listen on.
    private static func directTarget() -> (host: String, address: String)? {
        let name = "direct.safarier.test"
        var hints = addrinfo(), result: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        if getaddrinfo(name, nil, &hints, &result) == 0, let first = result {
            defer { freeaddrinfo(first) }
            let resolved = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if UInt32(bigEndian: resolved) == INADDR_LOOPBACK { return (name, "127.0.0.1") }
        }
        return publicLikeInterfaceAddress().map { ($0, $0) }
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
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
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
            XCTAssertTrue(context.hasAccessToPrivateData)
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
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        if #available(macOS 15.4, *) {
            let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
            await runtime.waitUntilSettled()
            XCTAssertEqual(runtime.states[record.id], .loaded)
            let first = try XCTUnwrap(runtime.context(for: record.id))

            // New files with the permissions the user already confirmed: picked up without asking again.
            try Data("void 1;".utf8).write(to: source.appendingPathComponent("added.js"))
            try workspace.importExtension(from: source, replaceExisting: true)
            let reloadReport = await runtime.syncExtensions([record])
            XCTAssertFalse(reloadReport.hasFailures)
            XCTAssertTrue(reloadReport.unloadedIDs.contains(record.id))
            XCTAssertEqual(reloadReport.states[record.id], .loaded)
            let second = try XCTUnwrap(runtime.context(for: record.id))
            XCTAssertFalse(second === first)
            XCTAssertEqual(second.uniqueIdentifier, first.uniqueIdentifier, "a hot reload is the same launch, so the same identity")
            XCTAssertNotEqual(second.baseURL, first.baseURL)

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
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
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

    /// Running extensions follow the stored consent: new files that ask for more stop the extension until the user
    /// confirms, and then exactly the confirmed list is granted.
    func testChangedPermissionsStopARunningExtension() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "changed", mode: .ephemeral)
        let record = try install(#"{"manifest_version":3,"name":"Grow","version":"1","permissions":["storage"]}"#, enabledFor: [profile.id])
        let runtime = makeRuntime(profile)
        let state = await runtime.load(record)
        XCTAssertEqual(state, .loaded)

        let update = root.appendingPathComponent("update", isDirectory: true)
        try FileManager.default.createDirectory(at: update, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Grow","version":"1","permissions":["storage","cookies"],"optional_permissions":["tabs"]}"#.utf8)
            .write(to: update.appendingPathComponent("manifest.json"))
        try workspace.importExtension(from: update, replaceExisting: true)
        let refused = await runtime.load(record)
        XCTAssertEqual(refused, .failed("not confirmed for this environment"))
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty, "the running copy is detached")

        try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
        let confirmed = await runtime.load(record)
        XCTAssertEqual(confirmed, .loaded)
        let granted = try XCTUnwrap(runtime.contexts[record.id]).grantedPermissions.keys.map(\.rawValue)
        XCTAssertEqual(Set(granted), ["storage", "cookies"], "optional permissions are asked for separately")
    }

    /// Turning one extension off takes effect while another one's background script is still starting.
    func testRevokingDoesNotWaitForAnotherExtensionsBackground() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "revoke", mode: .ephemeral)
        let slow = try install(#"{"manifest_version":3,"name":"Slow","version":"1","background":{"service_worker":"background.js"}}"#,
                               enabledFor: [profile.id], files: ["background.js": "void 0;"])
        let other = try install(#"{"manifest_version":3,"name":"Other","version":"1"}"#, enabledFor: [profile.id])
        let runtime = makeRuntime(profile)
        _ = await runtime.load(other)
        let gate = Gate()
        runtime.loadBackgroundContent = { _ in await gate.wait(); return nil }
        let loading = Task { await runtime.load(slow) }
        await gate.reached()

        try workspace.disableExtension(other.id, for: profile.id)
        let syncing = Task { await runtime.syncExtensions([slow]) }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(runtime.contexts[other.id])
        XCTAssertEqual(runtime.controller.extensionContexts.count, 1, "only the slow one is left")
        // Unloading the slow one ends its wait even though the background script never reported back.
        runtime.unload(slow)
        _ = await loading.value
        let report = await syncing.value
        XCTAssertEqual(report.unloadedIDs, [other.id])
        gate.open()
    }

    /// Off and on again while the background script is still starting, then off once more: the first load's wait ends
    /// before the second load creates its own, so the second wait is still there to be ended. If the first load dropped
    /// it, the last unload could not end it and the second load would hold the operation lock for good.
    func testReloadWhileBackgroundStartsKeepsItsOwnWait() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "waits", mode: .ephemeral)
        let record = try install(#"{"manifest_version":3,"name":"Waits","version":"1","background":{"service_worker":"background.js"}}"#,
                                 enabledFor: [profile.id], files: ["background.js": "void 0;"])
        let runtime = makeRuntime(profile)
        let gates = [Gate(), Gate()]        // neither background ever reports back
        var starts = 0
        runtime.loadBackgroundContent = { _ in
            starts += 1
            if starts <= gates.count { await gates[starts - 1].wait() }
            return nil
        }
        var settled: [Int] = []
        let first = Task { _ = await runtime.load(record); settled.append(1) }
        await gates[0].reached()
        runtime.unload(record)
        let second = Task { _ = await runtime.load(record); settled.append(2) }
        await gates[1].reached()
        XCTAssertEqual(settled, [1], "the first load is over before the second one starts its background")
        XCTAssertEqual(runtime.states[record.id], .pending)

        runtime.unload(record)
        for _ in 0..<100 where settled.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(settled, [1, 2], "the second load did not settle")
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)
        guard settled.count == 2 else { return }
        // The lock is free: the next load, whose background does start, goes through.
        let state = await runtime.load(record)
        XCTAssertEqual(state, .loaded)
        gates.forEach { $0.open() }
        _ = await (first.value, second.value)
    }

    /// A permission allowed while the environment runs ends with it, and never reaches another environment.
    func testOptionalPermissionsEndWithTheLaunchAndStayInTheEnvironment() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let first = Profile(name: "asked", mode: .persistent), second = Profile(name: "other", mode: .persistent)
        let record = try install(#"{"manifest_version":3,"name":"Optional","version":"1","permissions":["storage"],"optional_permissions":["cookies"],"optional_host_permissions":["https://example.com/*"]}"#,
                                 enabledFor: [first.id, second.id])
        let site = try XCTUnwrap(URL(string: "https://example.com/"))
        func launch(_ profile: Profile) async throws -> (WebExtensionRuntime, WKWebExtensionContext) {
            let runtime = makeRuntime(profile, stableIdentity: true)
            _ = await runtime.load(record)
            return (runtime, try XCTUnwrap(runtime.contexts[record.id]))
        }
        let (runtime, context) = try await launch(first)
        XCTAssertFalse(context.hasPermission(.cookies))
        XCTAssertFalse(context.hasAccess(to: site))
        context.setPermissionStatus(.grantedExplicitly, for: .cookies)
        context.setPermissionStatus(.grantedExplicitly, for: site)
        XCTAssertTrue(context.hasPermission(.cookies))

        let (otherRuntime, other) = try await launch(second)
        XCTAssertFalse(other.hasPermission(.cookies))
        XCTAssertFalse(other.hasAccess(to: site))
        runtime.unload(record)
        let (restartedRuntime, restarted) = try await launch(first)
        XCTAssertFalse(restarted.hasPermission(.cookies))
        XCTAssertFalse(restarted.hasAccess(to: site))
        _ = (otherRuntime, restartedRuntime)
    }

    /// Enabling an extension in a Temporary Private environment is enough for its content scripts to run there, on the
    /// sites the user confirmed and no others.
    func testContentScriptRunsOnConfirmedSitesOfAnEphemeralEnvironment() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("WebExtension engine requires macOS 15.4") }
        let profile = Profile(name: "scripts", mode: .ephemeral)
        try install(#"{"manifest_version":3,"name":"Mark","version":"1","content_scripts":[{"matches":["https://example.com/*"],"js":["mark.js"]}]}"#,
                    enabledFor: [profile.id], files: ["mark.js": "document.documentElement.dataset.marked = 'yes';"])
        let configuration = Self.configuration(.nonPersistent(), userAgent: "Scripts/1")
        let runtime = try XCTUnwrap(WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration).runtime)
        await runtime.waitUntilSettled()
        func mark(_ base: String) async throws -> String {
            let page = WKWebView(frame: .zero, configuration: configuration)
            let waiter = NavigationWaiter()
            page.navigationDelegate = waiter
            page.loadHTMLString("<p>content</p>", baseURL: URL(string: base))
            await waiter.waitForFinish()
            return try await page.evaluateJavaScript("document.documentElement.dataset.marked ?? 'no'") as? String ?? ""
        }
        let confirmed = try await mark("https://example.com/page")
        let elsewhere = try await mark("https://other.example.net/page")
        XCTAssertEqual(confirmed, "yes")
        XCTAssertEqual(elsewhere, "no")
    }

    // MARK: - Helpers

    @available(macOS 15.4, *)
    private func makeRuntime(_ profile: Profile, stableIdentity: Bool = false) -> WebExtensionRuntime {
        WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace, profileID: profile.id, stableIdentity: stableIdentity, records: []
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

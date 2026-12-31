import XCTest
import Network
import WebKit
import SafarierCore
@testable import SafarierWebKit

@MainActor
final class WebExtensionSupportTests: XCTestCase {
    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExtensionSource(
        at directory: URL,
        manifest: String,
        files: [String: String] = [:]
    ) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("manifest.json"))
        for (name, content) in files {
            let fileURL = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: fileURL)
        }
    }

    func testAttachLoadsEnabledManifestOnSupportedRuntime() async throws {
        let root = try makeTempDirectory("webextension-runtime")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: #"{"manifest_version":3,"name":"Runtime Test","version":"1.0","content_scripts":[{"matches":["https://example.com/*"],"js":["content.js"]}]}"#,
            files: ["content.js": "void 0;"]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "extensions", mode: .ephemeral)
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: try workspace.extensionPermissions(for: record))
        let configuration = WKWebViewConfiguration()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        if #available(macOS 15.4, *) {
            let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
            XCTAssertNotNil(configuration.webExtensionController)
            XCTAssertEqual(mount.state, .active("1 extension context(s) scheduled for native loading"))
            XCTAssertFalse(mount.state.summary.contains("(records.count)"))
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
        let root = try makeTempDirectory("webextension-empty")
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
        if #available(macOS 15.4, *) {
            XCTAssertNotNil(configuration.webExtensionController)
        }
    }

    func testControllerIsolationAndProxyBindingAcrossPersistentAndEphemeralProfiles() throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-isolation")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)

        let credentials = InMemoryCredentialStore()
        let proxy = ProxySettings(name: "socks", kind: .socks5, host: "127.0.0.1", port: 21080, username: "user")
        try credentials.setPassword("pass", forKey: proxy.credentialKey)

        let safariUA = "Version/27.0 Safari/605.1.15"
        let factory = WebViewConfigurationFactory(
            credentials: credentials,
            safariApplicationName: safariUA,
            extensionWorkspace: workspace
        )

        // 1. 持久环境 + 代理绑定
        let persistentProfile = Profile(name: "persistent", mode: .persistent, proxyID: proxy.id)
        let persistentOutput = try factory.make(profile: persistentProfile, proxy: proxy, processLanguages: [])
        let persistentStore = persistentOutput.configuration.websiteDataStore
        let persistentController = try XCTUnwrap(persistentOutput.configuration.webExtensionController)
        let persistentConfig = persistentController.configuration

        XCTAssertTrue(persistentConfig.isPersistent)
        XCTAssertEqual(persistentConfig.identifier, persistentProfile.id)
        XCTAssertTrue(persistentConfig.defaultWebsiteDataStore === persistentStore)
        XCTAssertTrue(persistentConfig.webViewConfiguration.websiteDataStore === persistentStore)
        XCTAssertNil(persistentConfig.webViewConfiguration.webExtensionController)
        XCTAssertEqual(persistentConfig.defaultWebsiteDataStore.proxyConfigurations.count, 1)
        XCTAssertEqual(persistentConfig.webViewConfiguration.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertEqual(persistentConfig.webViewConfiguration.applicationNameForUserAgent, safariUA)
        XCTAssertTrue(persistentConfig.webViewConfiguration.preferences.isElementFullscreenEnabled)
        XCTAssertEqual(persistentConfig.webViewConfiguration.mediaTypesRequiringUserActionForPlayback, .audio)
        XCTAssertTrue(persistentConfig.webViewConfiguration.upgradeKnownHostsToHTTPS)

        // 2. 临时环境 + 代理绑定
        let ephemeralProfile = Profile(name: "ephemeral", mode: .ephemeral, proxyID: proxy.id)
        let ephemeralOutput = try factory.make(profile: ephemeralProfile, proxy: proxy, processLanguages: [])
        let ephemeralStore = ephemeralOutput.configuration.websiteDataStore
        let ephemeralController = try XCTUnwrap(ephemeralOutput.configuration.webExtensionController)
        let ephemeralConfig = ephemeralController.configuration

        XCTAssertFalse(ephemeralConfig.isPersistent)
        XCTAssertNil(ephemeralConfig.identifier)
        XCTAssertFalse(ephemeralStore.isPersistent)
        XCTAssertTrue(ephemeralConfig.defaultWebsiteDataStore === ephemeralStore)
        XCTAssertTrue(ephemeralConfig.webViewConfiguration.websiteDataStore === ephemeralStore)
        XCTAssertNil(ephemeralConfig.webViewConfiguration.webExtensionController)
        XCTAssertEqual(ephemeralConfig.defaultWebsiteDataStore.proxyConfigurations.count, 1)
        XCTAssertEqual(ephemeralConfig.webViewConfiguration.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertFalse(ephemeralStore === WKWebsiteDataStore.default())

        // 3. 代理缺失时必须 Fail-Closed 抛错，避免扩展回退直连
        XCTAssertThrowsError(try factory.make(profile: ephemeralProfile, proxy: nil, processLanguages: [])) { error in
            XCTAssertEqual(error as? WebViewConfigurationError, .proxyNotFound(proxy.id))
        }
    }

    func testStableIdentifierPrivateAccessAndDefaultPermissionGrants() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-permissions")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Permission Test",
              "version": "1.2.3",
              "permissions": ["storage", "tabs"],
              "host_permissions": ["https://api.example.com/*"],
              "optional_host_permissions": ["https://optional.example.net/*"],
              "action": { "default_title": "Test Action" },
              "options_page": "options.html",
              "content_scripts": [
                {
                  "matches": ["https://example.com/*"],
                  "js": ["content.js"]
                }
              ]
            }
            """,
            files: [
                "content.js": "void 0;",
                "options.html": "<!doctype html><html><body>Options</body></html>"
            ]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)

        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace
        )

        // 临时环境验证：hasAccessToPrivateData == true + 3A 随机派生标识 + recordID(for:) 准确反查 + 权限与匹配规则授予
        let ephemeralProfile = Profile(name: "ephemeral-perm", mode: .ephemeral)
        try workspace.enableExtension(record.id, for: ephemeralProfile.id)
        let ephemeralOutput = try factory.make(profile: ephemeralProfile, proxy: nil, processLanguages: [])
        let runtime = try XCTUnwrap(ephemeralOutput.extensionRuntime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()

        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertEqual(runtime.loadedRecordIDs(), [record.id])
        XCTAssertEqual(runtime.orderedLoadedContexts.map(\.id), [record.id])

        let context = try XCTUnwrap(runtime.context(for: record.id))
        XCTAssertEqual(runtime.identityPolicy, .ephemeralRandom)
        XCTAssertEqual(runtime.recordID(for: context), record.id)
        XCTAssertEqual(runtime.recordID(forUniqueIdentifier: context.uniqueIdentifier), record.id)
        XCTAssertNotNil(UUID(uuidString: context.uniqueIdentifier))
        XCTAssertNotEqual(context.uniqueIdentifier, record.id.uuidString, "临时无痕环境应使用随机派生 uniqueIdentifier")
        XCTAssertTrue(context.hasAccessToPrivateData)

        let ext = context.webExtension
        XCTAssertFalse(ext.requestedPermissions.isEmpty)
        for permission in ext.requestedPermissions {
            XCTAssertEqual(context.permissionStatus(for: permission), .grantedExplicitly)
        }
        XCTAssertFalse(ext.requestedPermissionMatchPatterns.isEmpty)
        for pattern in ext.requestedPermissionMatchPatterns {
            XCTAssertEqual(context.permissionStatus(for: pattern), .grantedExplicitly)
        }
        XCTAssertTrue(context.hasAccess(to: try XCTUnwrap(URL(string: "https://api.example.com/v1"))))
        XCTAssertTrue(context.hasAccess(to: try XCTUnwrap(URL(string: "https://example.com/page"))))

        // 纯可选 host 权限不应被自动显式授予
        for optionalPattern in ext.optionalPermissionMatchPatterns {
            XCTAssertNotEqual(context.permissionStatus(for: optionalPattern), .grantedExplicitly)
        }

        // 快照字段校验
        let snapshot = try XCTUnwrap(runtime.snapshots().first)
        XCTAssertEqual(snapshot.id, record.id)
        XCTAssertEqual(snapshot.name, "Permission Test")
        XCTAssertEqual(snapshot.displayName, "Permission Test")
        XCTAssertEqual(snapshot.version, "1.2.3")
        XCTAssertEqual(snapshot.manifestVersion, 3)
        XCTAssertEqual(snapshot.state, .loaded)
        XCTAssertTrue(snapshot.hasOptionsPage)
        XCTAssertTrue(snapshot.hasAction)

        // 持久环境验证：hasAccessToPrivateData 默认为 false
        let persistentProfile = Profile(name: "persistent-perm", mode: .persistent)
        try workspace.enableExtension(record.id, for: persistentProfile.id)
        let persistentOutput = try factory.make(profile: persistentProfile, proxy: nil, processLanguages: [])
        let persistentRuntime = try XCTUnwrap(persistentOutput.extensionRuntime as? WebExtensionRuntime)
        await persistentRuntime.waitUntilSettled()
        let persistentContext = try XCTUnwrap(persistentRuntime.context(for: record.id))
        XCTAssertEqual(persistentContext.uniqueIdentifier, record.id.uuidString)
        XCTAssertFalse(persistentContext.hasAccessToPrivateData)
    }

    func testUnloadSetInspectableStateChangeAndConcurrencyGuards() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceA = root.appendingPathComponent("extA", isDirectory: true)
        let sourceB = root.appendingPathComponent("extB", isDirectory: true)
        try writeExtensionSource(
            at: sourceA,
            manifest: #"{"manifest_version":3,"name":"Ext A","version":"1.0"}"#
        )
        try writeExtensionSource(
            at: sourceB,
            manifest: #"{"manifest_version":3,"name":"Ext B","version":"2.0"}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let recordA = try workspace.importExtension(from: sourceA)
        let recordB = try workspace.importExtension(from: sourceB)
        let profile = Profile(name: "lifecycle", mode: .ephemeral)
        try workspace.enableExtension(recordA.id, for: profile.id)

        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: nil,
            extensionWorkspace: workspace
        )
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        var stateChangeCount = 0
        runtime.onStateChange = { stateChangeCount += 1 }

        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[recordA.id], .loaded)
        XCTAssertGreaterThan(stateChangeCount, 0)

        // setInspectable 应更新已加载上下文，且对后续新加载扩展自动生效
        let contextA = try XCTUnwrap(runtime.context(for: recordA.id))
        XCTAssertFalse(contextA.isInspectable)
        runtime.setInspectable(true)
        XCTAssertTrue(contextA.isInspectable)

        await runtime.load(recordB)
        let contextB = try XCTUnwrap(runtime.context(for: recordB.id))
        XCTAssertTrue(contextB.isInspectable)
        XCTAssertEqual(runtime.loadedRecordIDs(), [recordA.id, recordB.id])

        runtime.setInspectable(false)
        XCTAssertFalse(contextA.isInspectable)
        XCTAssertFalse(contextB.isInspectable)

        // 连续并发 load 同一条记录不应残留重复上下文
        async let firstReload: Void = runtime.load(recordA)
        async let secondReload: Void = runtime.load(recordA)
        _ = await (firstReload, secondReload)
        XCTAssertEqual(runtime.states[recordA.id], .loaded)
        XCTAssertEqual(runtime.controller.extensionContexts.count, 2)

        // 先发起异步 load 再立即 unload，旧的 load 完成后不得复活脏状态
        runtime.unload(recordB.id)
        XCTAssertNil(runtime.context(for: recordB.id))
        XCTAssertNil(runtime.states[recordB.id])
        XCTAssertEqual(runtime.loadedRecordIDs(), [recordA.id])
        XCTAssertEqual(runtime.controller.extensionContexts.count, 1)

        // 在 load 进入 .pending 并挂起等待 WKWebExtension 解析期间触发 unload，旧的 load 完成后不得复活脏状态
        var scheduledMidLoadUnload = false
        var midLoadUnloadTask: Task<Void, Never>?
        runtime.onStateChange = { [weak runtime] in
            guard let runtime, !scheduledMidLoadUnload, runtime.states[recordB.id] == .pending else { return }
            scheduledMidLoadUnload = true
            midLoadUnloadTask = Task { @MainActor in
                runtime.unload(recordB.id)
            }
        }
        await runtime.load(recordB)
        await midLoadUnloadTask?.value
        runtime.onStateChange = nil
        XCTAssertTrue(scheduledMidLoadUnload)
        XCTAssertNil(runtime.context(for: recordB.id))
        XCTAssertNil(runtime.states[recordB.id])
        XCTAssertEqual(runtime.controller.extensionContexts.count, 1)

        // 卸载全部扩展
        runtime.unload(recordA.id)
        XCTAssertTrue(runtime.loadedRecordIDs().isEmpty)
        XCTAssertTrue(runtime.orderedLoadedContexts.isEmpty)
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)

        // 验证 delegate 绑定接口
        final class DummyDelegate: NSObject, WKWebExtensionControllerDelegate {}
        let delegate = DummyDelegate()
        runtime.setDelegate(delegate)
        XCTAssertTrue(runtime.controller.delegate === delegate)
        runtime.setDelegate(nil)
        XCTAssertNil(runtime.controller.delegate)
    }

    func testErrorDescriptionRedactsSensitiveLocalPaths() {
        guard #available(macOS 15.4, *) else { return }

        let posixError = NSError(
            domain: "TestDomain",
            code: 42,
            userInfo: [
                NSLocalizedDescriptionKey: "Failed to read /Users/alice/Library/Application Support/Safarier/extensions/manifest.json"
            ]
        )
        let posixSummary = WebExtensionRuntime.describe(posixError)
        XCTAssertTrue(posixSummary.contains("Failed to read"))
        XCTAssertTrue(posixSummary.contains("<path>"))
        XCTAssertFalse(posixSummary.contains("/Users/alice"))
        XCTAssertTrue(posixSummary.contains("TestDomain:42"))

        let fileURLError = NSError(
            domain: "TestDomain",
            code: 43,
            userInfo: [
                NSLocalizedDescriptionKey: "Invalid archive at file:///private/var/folders/xx/ext.zip"
            ]
        )
        let fileURLSummary = WebExtensionRuntime.describe(fileURLError)
        XCTAssertTrue(fileURLSummary.contains("Invalid archive at"))
        XCTAssertTrue(fileURLSummary.contains("<path>"))
        XCTAssertFalse(fileURLSummary.contains("file:///private"))
    }

    func testContentScriptInjectsAndMutatesRealWKWebViewDOM() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-dom-inject")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "DOM Injector",
              "version": "1.0",
              "content_scripts": [
                {
                  "matches": ["https://example.com/*"],
                  "js": ["content.js"],
                  "run_at": "document_end"
                }
              ]
            }
            """,
            files: [
                "content.js": """
                document.documentElement.setAttribute('data-safarier-ext', 'injected-ok');
                const badge = document.createElement('div');
                badge.id = 'safarier-ext-marker';
                badge.textContent = 'extension-active';
                (document.body || document.documentElement).appendChild(badge);
                document.title = 'EXT_DOM_READY';
                """
            ]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "dom-test", mode: .ephemeral)
        let record = try workspace.importExtension(from: source)
        try workspace.enableExtension(record.id, for: profile.id)

        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace
        )
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[record.id], .loaded)

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: output.configuration)
        let navDelegate = NavigationWaiter()
        webView.navigationDelegate = navDelegate

        webView.loadHTMLString(
            "<!doctype html><html><head><title>Initial</title></head><body><p>Origin</p></body></html>",
            baseURL: URL(string: "https://example.com/")!
        )
        try await navDelegate.waitForFinish(timeoutSeconds: 10)

        // 轮询等待 content_script 执行完成（document_end 可能紧随 didFinish 后一帧落地）
        var markerValue: String?
        var markerText: String?
        var pageTitle: String?
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            markerValue = try await webView.evaluateJavaScript("document.documentElement.getAttribute('data-safarier-ext')") as? String
            markerText = try await webView.evaluateJavaScript("document.getElementById('safarier-ext-marker')?.textContent ?? ''") as? String
            pageTitle = try await webView.evaluateJavaScript("document.title") as? String
            if markerValue == "injected-ok", markerText == "extension-active", pageTitle == "EXT_DOM_READY" {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(markerValue, "injected-ok", "content_script 未注入或未修改根节点属性")
        XCTAssertEqual(markerText, "extension-active", "content_script 未写入预期 DOM 节点")
        XCTAssertEqual(pageTitle, "EXT_DOM_READY", "content_script 未更新页面标题")
    }

    func testStartCleansUpStalePendingRecordsWhenDisabledBeforeStart() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-stale-pending")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceA = root.appendingPathComponent("extA", isDirectory: true)
        let sourceB = root.appendingPathComponent("extB", isDirectory: true)
        try writeExtensionSource(at: sourceA, manifest: #"{"manifest_version":3,"name":"Keep Ext","version":"1.0"}"#)
        try writeExtensionSource(at: sourceB, manifest: #"{"manifest_version":3,"name":"Disabled Ext","version":"1.0"}"#)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let recordA = try workspace.importExtension(from: sourceA)
        let recordB = try workspace.importExtension(from: sourceB)
        let profile = Profile(name: "stale-pending", mode: .ephemeral)
        try workspace.enableExtension(recordA.id, for: profile.id)
        try workspace.enableExtension(recordB.id, for: profile.id)

        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: [recordA, recordB]
        )
        XCTAssertEqual(runtime.states[recordA.id], .pending)
        XCTAssertEqual(runtime.states[recordB.id], .pending)

        // 在 start() 执行前禁用 recordB，模拟初始列表漂移场景。
        try workspace.disableExtension(recordB.id, for: profile.id)
        runtime.start()
        await runtime.waitUntilSettled()

        XCTAssertEqual(runtime.states[recordA.id], .loaded)
        XCTAssertNil(runtime.states[recordB.id], "启动前已禁用的扩展不应永久滞留在 .pending")
        XCTAssertNil(runtime.snapshot(for: recordB.id))
        XCTAssertEqual(runtime.snapshots().map(\.id), [recordA.id])
    }

    func testUnloadFailurePreservesRecordForErrorDisplay() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-unload-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtensionSource(at: source, manifest: #"{"manifest_version":3,"name":"Unload Fail Ext","version":"1.0"}"#)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profile = Profile(name: "unload-fail", mode: .ephemeral)
        try workspace.enableExtension(record.id, for: profile.id)

        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: []
        )
        await runtime.load(record)
        let context = try XCTUnwrap(runtime.context(for: record.id))

        // 先直接从底层控制器卸掉上下文，令随后的 runtime.unload(record.id) 触发真实的 controller.unload 抛错。
        try controller.unload(context)
        runtime.unload(record.id)

        guard case .failed(let reason)? = runtime.states[record.id] else {
            return XCTFail("卸载失败应将状态置为 .failed，实际：\(String(describing: runtime.states[record.id]))")
        }
        XCTAssertFalse(reason.isEmpty)
        let snapshot = try XCTUnwrap(runtime.snapshot(for: record.id), "卸载失败时必须保留记录可见以供 UI 展示错误")
        XCTAssertEqual(snapshot.state, .failed(reason))
        XCTAssertEqual(runtime.snapshots().map(\.id), [record.id])

        // 再次卸载清理该错误条目后应彻底移除。
        runtime.unload(record.id)
        XCTAssertNil(runtime.states[record.id])
        XCTAssertNil(runtime.snapshot(for: record.id))
    }

    func testWaitUntilSettledWaitsForStandaloneLoadTasks() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-wait-single-load")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtensionSource(at: source, manifest: #"{"manifest_version":3,"name":"Single Load Ext","version":"1.0"}"#)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profile = Profile(name: "single-load", mode: .ephemeral)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: []
        )

        var enteredPending = false
        var settledTask: Task<Void, Never>?
        runtime.onStateChange = { [weak runtime] in
            guard let runtime, !enteredPending, runtime.states[record.id] == .pending else { return }
            enteredPending = true
            settledTask = Task { @MainActor in
                await runtime.waitUntilSettled()
                XCTAssertEqual(runtime.states[record.id], .loaded, "waitUntilSettled 返回时进行中的单扩展 load 必须已完成")
            }
        }
        await runtime.load(record)
        await settledTask?.value
        runtime.onStateChange = nil
        XCTAssertTrue(enteredPending)
        XCTAssertEqual(runtime.states[record.id], .loaded)
    }

    func testGrantRequiredPermissionsPreservesContentScriptsOverlappingOptionalHostPermissions() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-overlap-perm")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Overlap Content Script Ext",
              "version": "1.0.0",
              "optional_host_permissions": [
                "https://overlap.example.com/*",
                "https://optional-only.example.net/*"
              ],
              "content_scripts": [
                {
                  "matches": ["https://overlap.example.com/*"],
                  "js": ["content.js"]
                }
              ]
            }
            """,
            files: ["content.js": "void 0;"]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profile = Profile(name: "overlap-perm", mode: .ephemeral)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: []
        )

        await runtime.load(record)
        XCTAssertEqual(runtime.states[record.id], .loaded)

        let context = try XCTUnwrap(runtime.context(for: record.id))
        let overlapPattern = try WKWebExtension.MatchPattern(string: "https://overlap.example.com/*")
        let optionalOnlyPattern = try WKWebExtension.MatchPattern(string: "https://optional-only.example.net/*")

        let computedRequired = WebExtensionRuntime.requiredMatchPatterns(for: context.webExtension)
        XCTAssertTrue(computedRequired.contains(overlapPattern), "同时出现在 content_scripts.matches 与 optional_host_permissions 的规则不得被误删")
        XCTAssertFalse(computedRequired.contains(optionalOnlyPattern), "纯可选宿主权限不应被自动纳入必需规则")

        XCTAssertEqual(context.permissionStatus(for: overlapPattern), .grantedExplicitly)
        XCTAssertTrue(context.hasAccess(to: try XCTUnwrap(URL(string: "https://overlap.example.com/app"))))
        XCTAssertNotEqual(context.permissionStatus(for: optionalOnlyPattern), .grantedExplicitly)
        XCTAssertFalse(context.hasAccess(to: try XCTUnwrap(URL(string: "https://optional-only.example.net/api"))))
    }

    func testUnsupportedChromeAPIsAreDeclaredOnLoadedContext() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-unsupported-apis")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: #"{"manifest_version":3,"name":"API Probe","version":"1.0"}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: UUID(),
            profileMode: .ephemeral,
            records: []
        )

        await runtime.load(record)
        let context = try XCTUnwrap(runtime.context(for: record.id))
        let expectedAPIs = [
            "sidePanel", "offscreen", "downloads", "identity", "proxy",
            "bookmarks", "history", "notifications", "tabGroups", "debugger",
            "devtools", "browsingData", "sessions", "management",
            "pageCapture", "tabCapture", "desktopCapture",
        ]
        for api in expectedAPIs {
            XCTAssertTrue(context.unsupportedAPIs.contains(api), "缺少未实现 API 声明：\(api)")
            XCTAssertTrue(context.unsupportedAPIs.contains("browser.\(api)"), "缺少 browser 命名空间声明：browser.\(api)")
            XCTAssertTrue(context.unsupportedAPIs.contains("chrome.\(api)"), "缺少 chrome 命名空间声明：chrome.\(api)")
        }
    }

    func testErrorsNotificationTriggersStateChangeAndRemovesObserversOnUnloadAndDeinit() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-error-observer")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: #"{"manifest_version":3,"name":"Observer Ext","version":"1.0"}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let controller = WKWebExtensionController(configuration: .nonPersistent())

        var heldContext: WKWebExtensionContext?
        var callbackCount = 0
        do {
            let runtime = WebExtensionRuntime(
                controller: controller,
                workspace: workspace,
                profileID: UUID(),
                profileMode: .ephemeral,
                records: []
            )
            await runtime.load(record)
            let context = try XCTUnwrap(runtime.context(for: record.id))
            heldContext = context

            runtime.onStateChange = { callbackCount += 1 }
            NotificationCenter.default.post(
                name: WKWebExtensionContext.errorsDidUpdateNotification,
                object: context
            )
            XCTAssertEqual(callbackCount, 1, "报错更新通知应触发 onStateChange")

            // 卸载后观察者必须被移除，不再触发回调。
            runtime.unload(record.id)
            let countAfterUnload = callbackCount
            NotificationCenter.default.post(
                name: WKWebExtensionContext.errorsDidUpdateNotification,
                object: context
            )
            XCTAssertEqual(callbackCount, countAfterUnload, "卸载后不应继续响应旧上下文的报错通知")

            // 再次加载后让 runtime 自然释放，验证 deinit 正确移除观察者。
            await runtime.load(record)
            heldContext = try XCTUnwrap(runtime.context(for: record.id))
            callbackCount = 0
        }

        if let context = heldContext {
            NotificationCenter.default.post(
                name: WKWebExtensionContext.errorsDidUpdateNotification,
                object: context
            )
        }
        XCTAssertEqual(callbackCount, 0, "runtime 释放后不应再收到通知回调")
    }

    func testBackgroundLoadFailureRecordsRuntimeErrorWithoutOverwritingLoadedState() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-bg-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        // 声明指向缺失文件的后台脚本，使解析或后台启动阶段产生真实诊断告警。
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Broken Background Ext",
              "version": "1.0",
              "background": {
                "service_worker": "missing-worker.js"
              }
            }
            """
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: UUID(),
            profileMode: .ephemeral,
            records: []
        )

        await runtime.load(record)
        XCTAssertEqual(runtime.states[record.id], .loaded, "后台脚本启动失败不应覆盖 .loaded 主状态")

        let errors = runtime.runtimeErrors(for: record.id)
        XCTAssertFalse(errors.isEmpty, "应收集到后台脚本加载失败或解析期诊断错误")
        for message in errors {
            XCTAssertFalse(message.contains(root.path), "运行期错误必须脱敏本机路径：\(message)")
        }

        let snapshot = try XCTUnwrap(runtime.snapshot(for: record.id))
        XCTAssertEqual(snapshot.state, .loaded)
        XCTAssertEqual(snapshot.runtimeErrors, errors)
    }

    func testReloadVersionedResourceSubdirectoryAndRemoveExtensionData() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-reload-data")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: #"{"manifest_version":3,"name":"Reloadable Ext","version":"1.0.0","permissions":["storage"]}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: UUID(),
            profileMode: .ephemeral,
            records: []
        )

        await runtime.load(record)
        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertEqual(runtime.snapshot(for: record.id)?.displayName, "Reloadable Ext")

        // 模拟版本化子目录布局（清理旧资源并写入 rev-1 与 rev-2），验证按 revision 精准解析、兜底选最新与 reload。
        let extRoot = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
        if let children = try? FileManager.default.contentsOfDirectory(at: extRoot, includingPropertiesForKeys: nil) {
            for child in children {
                try FileManager.default.removeItem(at: child)
            }
        }
        try writeExtensionSource(
            at: extRoot.appendingPathComponent("rev-1", isDirectory: true),
            manifest: #"{"manifest_version":3,"name":"Reloadable v1","version":"1.0.1","permissions":["storage"]}"#
        )
        try writeExtensionSource(
            at: extRoot.appendingPathComponent("rev-2", isDirectory: true),
            manifest: #"{"manifest_version":3,"name":"Reloadable v2","version":"2.0.0","permissions":["storage"]}"#
        )

        var legacyRecordWithoutRevision = record
        legacyRecordWithoutRevision.revision = nil
        XCTAssertEqual(runtime.resolveResourceBaseURL(for: legacyRecordWithoutRevision).lastPathComponent, "rev-2")

        var updatedRecord = record
        updatedRecord.version = "2.0.0"
        updatedRecord.revision = "rev-2"
        XCTAssertEqual(runtime.resolveResourceBaseURL(for: updatedRecord).lastPathComponent, "rev-2")
        await runtime.reload(updatedRecord)
        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertEqual(runtime.snapshot(for: record.id)?.displayName, "Reloadable v2")
        XCTAssertEqual(runtime.snapshot(for: record.id)?.version, "2.0.0")

        // 加载态与卸载态调用 removeExtensionData 均应安全完成。
        await runtime.removeExtensionData(for: record.id)
        runtime.unload(record.id)
        await runtime.removeExtensionData(for: record.id)
        XCTAssertTrue(runtime.loadedRecordIDs().isEmpty)
    }

    func testAttachInheritsProcessPoolAfterPrivacyApplyAndExposesEffectiveOutboundProxy() throws {
        guard #available(macOS 15.4, *) else { return }

        final class ProcessPoolReplacingPrivacyAdapter: PrivacyProtectionAdapter {
            let identifier = "test-pool-replacer"
            let replacementPool: AnyObject
            var applied = false

            init() throws {
                self.replacementPool = try SPIRuntimeBridge.newInstance(
                    className: SPIPrivacyAdapter.Symbols.webKit.processPoolClass
                ).get()
            }

            func apply(to configuration: WKWebViewConfiguration, for profile: Profile, report: inout PrivacyCapabilityReport) {
                applied = true
                _ = SPIRuntimeBridge.setObject(
                    replacementPool,
                    SPIPrivacyAdapter.Symbols.webKit.processPoolSetter,
                    on: configuration
                )
            }
        }

        let root = try makeTempDirectory("webextension-pool-and-proxy")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let credentials = InMemoryCredentialStore()
        let proxy = ProxySettings(name: "socks", kind: .socks5, host: "127.0.0.1", port: 21080, username: "alice")
        try credentials.setPassword("s3cr3t", forKey: proxy.credentialKey)

        let poolAdapter = try ProcessPoolReplacingPrivacyAdapter()
        let factory = WebViewConfigurationFactory(
            credentials: credentials,
            privacy: poolAdapter,
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace
        )

        // 有代理时：验证 effectiveOutboundProxy 与扩展配置继承进程池及弹窗权限。
        let proxiedProfile = Profile(name: "proxied", mode: .ephemeral, proxyID: proxy.id)
        let proxiedOutput = try factory.make(profile: proxiedProfile, proxy: proxy, processLanguages: [])
        XCTAssertTrue(poolAdapter.applied)
        XCTAssertEqual(
            proxiedOutput.effectiveOutboundProxy,
            WebViewConfigurationFactory.Output.EffectiveOutboundProxy(proxy: proxy, password: "s3cr3t")
        )

        let controller = try XCTUnwrap(proxiedOutput.configuration.webExtensionController)
        let extWebConfig = try XCTUnwrap(controller.configuration.webViewConfiguration)
        XCTAssertTrue(extWebConfig.preferences.javaScriptCanOpenWindowsAutomatically)

        let pagePool = try SPIRuntimeBridge.getObject(
            SPIPrivacyAdapter.Symbols.webKit.processPoolGetter,
            on: proxiedOutput.configuration
        ).get()
        let extPool = try SPIRuntimeBridge.getObject(
            SPIPrivacyAdapter.Symbols.webKit.processPoolGetter,
            on: extWebConfig
        ).get()
        XCTAssertTrue(pagePool === poolAdapter.replacementPool)
        XCTAssertTrue(extPool === pagePool, "扩展 WebView 配置必须继承 privacy.apply 之后的同一进程池")

        // 无代理时：effectiveOutboundProxy 必须为 nil。
        let directProfile = Profile(name: "direct", mode: .ephemeral)
        let directOutput = try factory.make(profile: directProfile, proxy: nil, processLanguages: [])
        XCTAssertNil(directOutput.effectiveOutboundProxy)

        // 兼容旧初始化签名：WebExtensionSnapshot.runtimeErrors 默认为空数组。
        let legacySnapshot = WebExtensionSnapshot(
            id: UUID(),
            name: "Legacy",
            displayName: "Legacy",
            version: "1.0",
            manifestVersion: 3,
            state: .loaded,
            hasOptionsPage: false,
            hasAction: false
        )
        XCTAssertTrue(legacySnapshot.runtimeErrors.isEmpty)
    }

    func testWaitUntilSettledRespondsToTaskCancellationPromptly() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-wait-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: #"{"manifest_version":3,"name":"Cancel Wait Ext","version":"1.0"}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profile = Profile(name: "cancel-wait", mode: .ephemeral)
        try workspace.enableExtension(record.id, for: profile.id)

        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: [record]
        )

        // 1. 启动阶段（isStartTaskRunning == true）：取消 waitUntilSettled 任务必须立刻唤醒返回，不得阻塞在不可取消的 task.value 上。
        runtime.start()
        let startWaiter = Task { @MainActor in
            await runtime.waitUntilSettled()
        }
        startWaiter.cancel()
        let cancelStart = Date()
        await startWaiter.value
        let cancelElapsed = Date().timeIntervalSince(cancelStart)
        XCTAssertLessThan(cancelElapsed, 0.4, "启动等待任务被取消后应立即返回，实际耗时：\(cancelElapsed)s")

        // 取消单个等待者后，后续正常的 waitUntilSettled 仍应完整等待启动收敛到 .loaded。
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[record.id], .loaded)

        // 2. 单扩展 load 挂起期间：取消 waiter 后立刻返回且不破坏正常加载结果。
        var didSpawnCancelledWaiter = false
        var midLoadCancelledWaiter: Task<Void, Never>?
        runtime.onStateChange = { [weak runtime] in
            guard let runtime, !didSpawnCancelledWaiter, runtime.states[record.id] == .pending else { return }
            didSpawnCancelledWaiter = true
            let task = Task { @MainActor in
                await runtime.waitUntilSettled()
            }
            task.cancel()
            midLoadCancelledWaiter = task
        }
        await runtime.load(record)
        let midCancelStart = Date()
        await midLoadCancelledWaiter?.value
        XCTAssertLessThan(Date().timeIntervalSince(midCancelStart), 0.4)
        runtime.onStateChange = nil
        XCTAssertTrue(didSpawnCancelledWaiter)
        XCTAssertEqual(runtime.states[record.id], .loaded)
    }

    func testDefaultUnsupportedAPIsReuseCoreAuthoritativeSourceAndUnloadFailurePreservesErrorObserver() async throws {
        guard #available(macOS 15.4, *) else { return }

        // 1. 验证 WebKit 层未实现 API 清单直接复用 Core 单一权威真源，杜绝双份漂移。
        XCTAssertEqual(WebExtensionRuntime.defaultUnsupportedChromeAPIs, WebExtensionUnsupportedAPI.runtimeAPINames)
        XCTAssertEqual(WebExtensionRuntime.defaultUnsupportedAPIs, WebExtensionUnsupportedAPI.runtimeUnsupportedAPIIdentifiers)

        // 2. 验证缺陷 #11c：controller.unload 失败且上下文仍驻留控制器时，必须保留错误观察者继续接收报错更新。
        let root = try makeTempDirectory("webextension-unload-observer-keep")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: #"{"manifest_version":3,"name":"Keep Observer Ext","version":"1.0"}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        let runtime = WebExtensionRuntime(
            controller: controller,
            workspace: workspace,
            profileID: UUID(),
            profileMode: .ephemeral,
            records: []
        )
        await runtime.load(record)
        let context = try XCTUnwrap(runtime.context(for: record.id))

        var stateChangeCount = 0
        runtime.onStateChange = { stateChangeCount += 1 }
        runtime.unloadContextHook = { _ in
            throw NSError(domain: "TestUnload", code: 99, userInfo: [NSLocalizedDescriptionKey: "simulated unload failure"])
        }

        runtime.unload(record.id)
        if case .failed(let reason)? = runtime.states[record.id] {
            XCTAssertTrue(reason.contains("simulated unload failure"))
        } else {
            XCTFail("卸载失败应置为 .failed")
        }
        XCTAssertTrue(runtime.context(for: record.id) === context, "上下文仍驻留控制器时不得清空 contexts 映射")

        let countAfterFailedUnload = stateChangeCount
        NotificationCenter.default.post(
            name: WKWebExtensionContext.errorsDidUpdateNotification,
            object: context
        )
        XCTAssertEqual(
            stateChangeCount,
            countAfterFailedUnload + 1,
            "卸载失败且上下文仍驻留控制器时必须保留错误观察者，不能提前摘除"
        )

        // 恢复真实卸载后，观察者必须被可靠移除。
        runtime.unloadContextHook = nil
        runtime.unload(record.id)
        XCTAssertNil(runtime.context(for: record.id))
        let countAfterCleanUnload = stateChangeCount
        NotificationCenter.default.post(
            name: WKWebExtensionContext.errorsDidUpdateNotification,
            object: context
        )
        XCTAssertEqual(stateChangeCount, countAfterCleanUnload, "真正卸载成功后应移除错误观察者")
    }

    func testExternallyConnectableExcludedFromRequiredMatchPatterns() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-least-priv")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Least Privilege Ext",
              "version": "1.0.0",
              "permissions": ["storage"],
              "host_permissions": ["https://allowed.example.com/*"],
              "externally_connectable": {
                "matches": ["https://external-site.example.org/*"]
              }
            }
            """
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profile = Profile(name: "persistent-least-priv", mode: .persistent)
        try workspace.enableExtension(record.id, for: profile.id)

        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: "Version/27.0 Safari/605.1.15",
            extensionWorkspace: workspace
        )
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        await runtime.waitUntilSettled()

        XCTAssertEqual(runtime.states[record.id], .loaded)
        let context = try XCTUnwrap(runtime.context(for: record.id))
        XCTAssertFalse(context.hasAccessToPrivateData)

        let allowedPattern = try WKWebExtension.MatchPattern(string: "https://allowed.example.com/*")
        let externalPattern = try WKWebExtension.MatchPattern(string: "https://external-site.example.org/*")
        let computedRequired = WebExtensionRuntime.requiredMatchPatterns(for: context.webExtension)
        XCTAssertTrue(computedRequired.contains(allowedPattern))
        XCTAssertFalse(
            computedRequired.contains(externalPattern),
            "externally_connectable.matches 不得混入默认显式授予的必需宿主规则"
        )
        XCTAssertEqual(context.permissionStatus(for: allowedPattern), .grantedExplicitly)
        XCTAssertNotEqual(context.permissionStatus(for: externalPattern), .grantedExplicitly)
    }

    // MARK: - 3A 渐进派生 uniqueIdentifier 与 recordID(for:) 跨轨道契约

    func testProgressiveUniqueIdentifierDerivationAndRecordIDLookupAcrossAllThreeModes() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-3a-identity")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: #"{"manifest_version":3,"name":"Identity Probe","version":"1.0.0","permissions":["storage"]}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)

        let legacyPersistent = Profile(name: "legacy-persistent", mode: .persistent)
        let derivedPersistentA = Profile(name: "derived-persistent-a", mode: .persistent)
        let derivedPersistentB = Profile(name: "derived-persistent-b", mode: .persistent)
        let ephemeralProfile = Profile(name: "ephemeral", mode: .ephemeral)

        try workspace.markPersistentProfileForDerivedExtensionIdentity(derivedPersistentA.id)
        try workspace.markPersistentProfileForDerivedExtensionIdentity(derivedPersistentB.id)
        try workspace.setExtension(
            record.id,
            enabled: true,
            for: [legacyPersistent.id, derivedPersistentA.id, derivedPersistentB.id, ephemeralProfile.id]
        )

        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: nil,
            extensionWorkspace: workspace
        )

        // 1. 存量老持久环境（未标记）：必须继续沿用原 record.id.uuidString，防止清空老用户 storage.local
        let legacyOutput = try factory.make(profile: legacyPersistent, proxy: nil, processLanguages: [])
        let legacyRuntime = try XCTUnwrap(legacyOutput.extensionRuntime as? WebExtensionRuntime)
        await legacyRuntime.waitUntilSettled()
        let legacyContext = try XCTUnwrap(legacyRuntime.context(for: record.id))
        XCTAssertEqual(legacyRuntime.identityPolicy, .legacyRecordID)
        XCTAssertEqual(legacyContext.uniqueIdentifier, record.id.uuidString)
        XCTAssertEqual(legacyRuntime.recordID(for: legacyContext), record.id)

        // 2. 新建持久环境 A/B（已标记）：确定性 SHA256 UUID 派生，跨启动稳定、跨环境互异，且 recordID(for:) 准确反查
        let derivedOutputA1 = try factory.make(profile: derivedPersistentA, proxy: nil, processLanguages: [])
        let derivedRuntimeA1 = try XCTUnwrap(derivedOutputA1.extensionRuntime as? WebExtensionRuntime)
        await derivedRuntimeA1.waitUntilSettled()
        let derivedContextA1 = try XCTUnwrap(derivedRuntimeA1.context(for: record.id))

        let derivedOutputA2 = try factory.make(profile: derivedPersistentA, proxy: nil, processLanguages: [])
        let derivedRuntimeA2 = try XCTUnwrap(derivedOutputA2.extensionRuntime as? WebExtensionRuntime)
        await derivedRuntimeA2.waitUntilSettled()
        let derivedContextA2 = try XCTUnwrap(derivedRuntimeA2.context(for: record.id))

        let derivedOutputB = try factory.make(profile: derivedPersistentB, proxy: nil, processLanguages: [])
        let derivedRuntimeB = try XCTUnwrap(derivedOutputB.extensionRuntime as? WebExtensionRuntime)
        await derivedRuntimeB.waitUntilSettled()
        let derivedContextB = try XCTUnwrap(derivedRuntimeB.context(for: record.id))

        let expectedA = WebExtensionSupport.contextIdentifier(recordID: record.id, profileID: derivedPersistentA.id)
        let expectedB = WebExtensionSupport.contextIdentifier(recordID: record.id, profileID: derivedPersistentB.id)
        XCTAssertEqual(derivedRuntimeA1.identityPolicy, .derivedPerProfile)
        XCTAssertEqual(derivedContextA1.uniqueIdentifier, expectedA)
        XCTAssertEqual(derivedContextA2.uniqueIdentifier, expectedA, "同一新建持久环境跨启动 uniqueIdentifier 必须稳定")
        XCTAssertEqual(derivedContextB.uniqueIdentifier, expectedB)
        XCTAssertNotEqual(expectedA, expectedB, "不同持久环境必须派生不同 uniqueIdentifier 防止跨环境关联")
        XCTAssertNotEqual(expectedA, record.id.uuidString)
        XCTAssertEqual(derivedRuntimeA1.recordID(for: derivedContextA1), record.id)
        XCTAssertEqual(derivedRuntimeB.recordID(for: derivedContextB), record.id)
        XCTAssertEqual(derivedRuntimeA1.recordID(forUniqueIdentifier: expectedA), record.id)

        // 3. 临时无痕环境：每次启动均派生不同的随机 UUID，且 recordID(for:) 均能反查出真实 record.id
        let ephemeralOutput1 = try factory.make(profile: ephemeralProfile, proxy: nil, processLanguages: [])
        let ephemeralRuntime1 = try XCTUnwrap(ephemeralOutput1.extensionRuntime as? WebExtensionRuntime)
        await ephemeralRuntime1.waitUntilSettled()
        let ephemeralContext1 = try XCTUnwrap(ephemeralRuntime1.context(for: record.id))

        let ephemeralOutput2 = try factory.make(profile: ephemeralProfile, proxy: nil, processLanguages: [])
        let ephemeralRuntime2 = try XCTUnwrap(ephemeralOutput2.extensionRuntime as? WebExtensionRuntime)
        await ephemeralRuntime2.waitUntilSettled()
        let ephemeralContext2 = try XCTUnwrap(ephemeralRuntime2.context(for: record.id))

        XCTAssertEqual(ephemeralRuntime1.identityPolicy, .ephemeralRandom)
        XCTAssertNotEqual(ephemeralContext1.uniqueIdentifier, record.id.uuidString)
        XCTAssertNotEqual(ephemeralContext1.uniqueIdentifier, ephemeralContext2.uniqueIdentifier, "临时环境每次启动应分配全新随机标识")
        XCTAssertEqual(ephemeralRuntime1.recordID(for: ephemeralContext1), record.id)
        XCTAssertEqual(ephemeralRuntime2.recordID(for: ephemeralContext2), record.id)
    }

    // MARK: - 组③-B：临时无痕禁授 DNR、已卸载存储清理、BackgroundWait

    func testEphemeralProfileDeniesDeclarativeNetRequestWhilePersistentGrantsIt() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-ephemeral-dnr")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "DNR Filter Ext",
              "version": "1.0.0",
              "permissions": [
                "storage",
                "declarativeNetRequest",
                "declarativeNetRequestWithHostAccess",
                "declarativeNetRequestFeedback"
              ]
            }
            """
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)

        let ephemeralRuntime = WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace,
            profileID: UUID(),
            profileMode: .ephemeral,
            records: []
        )
        await ephemeralRuntime.load(record)
        let ephemeralContext = try XCTUnwrap(ephemeralRuntime.context(for: record.id))
        XCTAssertEqual(
            ephemeralContext.permissionStatus(for: WKWebExtension.Permission(rawValue: "storage")),
            .grantedExplicitly
        )
        for dnr in ExtensionPermissionSummary.declarativeNetRequestPermissions {
            XCTAssertNotEqual(
                ephemeralContext.permissionStatus(for: WKWebExtension.Permission(rawValue: dnr)),
                .grantedExplicitly,
                "临时无痕环境严禁授予 \(dnr)"
            )
        }

        let persistentRuntime = WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace,
            profileID: UUID(),
            profileMode: .persistent,
            records: []
        )
        await persistentRuntime.load(record)
        let persistentContext = try XCTUnwrap(persistentRuntime.context(for: record.id))
        XCTAssertEqual(
            persistentContext.permissionStatus(for: WKWebExtension.Permission(rawValue: "declarativeNetRequest")),
            .grantedExplicitly,
            "持久环境应正常授予 declarativeNetRequest"
        )
    }

    func testRemoveStorageOfUninstalledExtensionsKeepsInstalledAndSkipsFilesAndSymlinks() throws {
        let root = try makeTempDirectory("webextension-storage-prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let storageDir = root.appendingPathComponent("WebExtensionsStorage", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)

        let profileID = UUID()
        let keptRecord = SafarierExtensionRecord(name: "Kept", version: "1.0", manifestVersion: 3)
        let uninstalledID = UUID()
        let derivedKeptID = WebExtensionSupport.contextIdentifier(recordID: keptRecord.id, profileID: profileID)
        let derivedUninstalledID = WebExtensionSupport.contextIdentifier(recordID: uninstalledID, profileID: profileID)

        let keptDir = storageDir.appendingPathComponent(derivedKeptID, isDirectory: true)
        let uninstalledDir = storageDir.appendingPathComponent(derivedUninstalledID, isDirectory: true)
        let plainFile = storageDir.appendingPathComponent(UUID().uuidString)
        let externalTarget = root.appendingPathComponent("external-target", isDirectory: true)
        let symlinkDir = storageDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let nonUUIDDir = storageDir.appendingPathComponent("not-a-uuid", isDirectory: true)

        try FileManager.default.createDirectory(at: keptDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: uninstalledDir, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: plainFile)
        try FileManager.default.createDirectory(at: externalTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: externalTarget)
        try FileManager.default.createDirectory(at: nonUUIDDir, withIntermediateDirectories: true)

        WebExtensionSupport.removeStorageOfUninstalledExtensions(
            in: storageDir,
            profileID: profileID,
            installed: [keptRecord],
            identityPolicy: .derivedPerProfile
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: keptDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: uninstalledDir.path), "已卸载扩展的存储目录必须被删除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plainFile.path), "普通文件不应被误删")
        XCTAssertTrue(FileManager.default.fileExists(atPath: symlinkDir.path), "符号链接不应被删除或跟随")
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalTarget.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nonUUIDDir.path))
    }

    func testBackgroundWaitUnblocksOnUnloadAndWaitUntilBackgroundReadyRespectsTimeout() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-bg-wait")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Slow Background Ext",
              "version": "1.0.0",
              "background": { "service_worker": "bg.js" }
            }
            """,
            files: ["bg.js": "console.log('ready');"]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let runtime = WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace,
            profileID: UUID(),
            profileMode: .ephemeral,
            records: []
        )

        // 模拟后台脚本迟迟不回调，验证超时返回 false 以及卸载后 BackgroundWait 立即唤醒 load 完成。
        var releaseBackground: CheckedContinuation<(any Error)?, Never>?
        runtime.loadBackgroundContentHook = { _ in
            await withCheckedContinuation { cont in
                releaseBackground = cont
            }
        }

        let loadTask = Task { @MainActor in
            await runtime.load(record)
        }

        // 等待进入 loadBackgroundContentHook
        let waitDeadline = Date().addingTimeInterval(3)
        while releaseBackground == nil && Date() < waitDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(releaseBackground, "应已进入后台加载等待")

        // 1. 后台未就绪时，waitUntilBackgroundReady(timeout:) 应在超时后返回 false 而不永久阻塞
        let readyBeforeUnload = await runtime.waitUntilBackgroundReady(timeout: 0.1)
        XCTAssertFalse(readyBeforeUnload)

        // 2. 卸载扩展必须立即通过 BackgroundWait 唤醒挂起中的 loadTask
        runtime.unload(record.id)
        let unloadStart = Date()
        await loadTask.value
        XCTAssertLessThan(Date().timeIntervalSince(unloadStart), 0.5, "卸载上下文应立即结束 BackgroundWait")

        // 释放悬挂的测试 continuation，避免泄漏告警
        releaseBackground?.resume(returning: nil)

        // 3. 空闲状态下 waitUntilBackgroundReady 应立即返回 true
        let readyWhenIdle = await runtime.waitUntilBackgroundReady(timeout: 1.0)
        XCTAssertTrue(readyWhenIdle)
    }

    func testRuntimeBlocksUpgradedExtensionWhenConsentedPermissionsExpand() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-2a-runtime")
        defer { try? FileManager.default.removeItem(at: root) }
        let v1Dir = root.appendingPathComponent("ext-v1", isDirectory: true)
        let v2Dir = root.appendingPathComponent("ext-v2", isDirectory: true)
        try writeExtensionSource(
            at: v1Dir,
            manifest: #"{"manifest_version":3,"name":"Guarded Ext","version":"1.0.0","permissions":["storage"]}"#
        )
        try writeExtensionSource(
            at: v2Dir,
            manifest: #"{"manifest_version":3,"name":"Guarded Ext","version":"2.0.0","permissions":["storage","cookies"]}"#
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "consent-runtime", mode: .persistent)
        let v1Record = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "com.test.guarded").record
        let v1Summary = try workspace.extensionPermissions(for: v1Record)
        try workspace.enableExtension(v1Record.id, for: profile.id, consentedTo: v1Summary)

        let v2Record = try workspace.importOrUpgradeExtension(from: v2Dir, logicalID: "com.test.guarded").record
        let runtime = WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: []
        )

        // 权限扩张未重新确认前，运行时必须拒绝静默加载
        await runtime.load(v2Record)
        guard case .failed = runtime.states[v2Record.id] else {
            return XCTFail("权限扩张未重新确认时应拒绝加载，实际：\(String(describing: runtime.states[v2Record.id]))")
        }
        XCTAssertNil(runtime.context(for: v2Record.id))

        // 重新确认新权限后再次重载，应正常加载成功
        let v2Summary = try workspace.extensionPermissions(for: v2Record)
        try workspace.recordProfileExtensionConsent(v2Record.id, for: profile.id, summary: v2Summary)
        await runtime.reload(v2Record)
        XCTAssertEqual(runtime.states[v2Record.id], .loaded)
        XCTAssertNotNil(runtime.context(for: v2Record.id))
    }

    // MARK: - R1-T2 回归：高 7 双保留防误删、中 1 旁路合并与预连接、中 2 并发启动、中 3 取消唤醒

    func testRemoveStorageOfUninstalledExtensionsAlwaysPreservesLegacyAndDerivedOnPolicyFallback() throws {
        let root = try makeTempDirectory("webextension-storage-fallback")
        defer { try? FileManager.default.removeItem(at: root) }
        let storageDir = root.appendingPathComponent("WebExtensionsStorage", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)

        let profileID = UUID()
        let installedRecord = SafarierExtensionRecord(name: "Installed Ext", version: "1.0", manifestVersion: 3)
        let uninstalledID = UUID()
        let installedDerivedID = WebExtensionSupport.contextIdentifier(recordID: installedRecord.id, profileID: profileID)
        let uninstalledDerivedID = WebExtensionSupport.contextIdentifier(recordID: uninstalledID, profileID: profileID)

        let installedLegacyDir = storageDir.appendingPathComponent(installedRecord.id.uuidString, isDirectory: true)
        let installedDerivedDir = storageDir.appendingPathComponent(installedDerivedID, isDirectory: true)
        let uninstalledLegacyDir = storageDir.appendingPathComponent(uninstalledID.uuidString, isDirectory: true)
        let uninstalledDerivedDir = storageDir.appendingPathComponent(uninstalledDerivedID, isDirectory: true)

        for dir in [installedLegacyDir, installedDerivedDir, uninstalledLegacyDir, uninstalledDerivedDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // 模拟身份注册表损坏导致 identityPolicy 回退为 .legacyRecordID：绝不可误删新建持久环境的 derived 存储目录。
        WebExtensionSupport.removeStorageOfUninstalledExtensions(
            in: storageDir,
            profileID: profileID,
            installed: [installedRecord],
            identityPolicy: .legacyRecordID
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedLegacyDir.path), "已安装扩展 legacy 目录必须保留")
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedDerivedDir.path), "策略回退 legacyRecordID 时绝不得误删已安装扩展 derived 目录")
        XCTAssertFalse(FileManager.default.fileExists(atPath: uninstalledLegacyDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: uninstalledDerivedDir.path))

        // 反过来切换到 .derivedPerProfile 时同样同时保留 legacy 与 derived 目录。
        let anotherUninstalledDir = storageDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: anotherUninstalledDir, withIntermediateDirectories: true)
        WebExtensionSupport.removeStorageOfUninstalledExtensions(
            in: storageDir,
            profileID: profileID,
            installed: [installedRecord],
            identityPolicy: .derivedPerProfile
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedLegacyDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedDerivedDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: anotherUninstalledDir.path))
    }

    func testAttachMergesProxyBypassGuardIntoReportAndDisablesSpeculativePreconnect() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-bypass-preconnect")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let profile = Profile(name: "ext-bypass-test", mode: .ephemeral)
        let proxy = ProxySettings(name: "socks", kind: .socks5, host: "127.0.0.1", port: 22080)
        let rules = try await LocalNetworkGuard.load()

        // 1. 正常代理 + 本地网络规则：report[.proxyBypassGuard] 保持 .active，且扩展配置已关闭链接预连接特性
        let okStore = WKWebsiteDataStore.nonPersistent()
        try ProxyConfigurationBuilder.apply(proxy, password: nil, to: okStore)
        let okConfig = WKWebViewConfiguration()
        okConfig.websiteDataStore = okStore

        var okReport = PrivacyCapabilityReport()
        okReport.set(.active("socks5 127.0.0.1:22080"), for: .proxy)
        okReport.set(.active("main ok"), for: .proxyBypassGuard)
        okReport.set(.active("off"), for: .webRTCDisabled)

        let okMount = WebExtensionSupport.attach(
            profile: profile,
            workspace: workspace,
            store: okStore,
            localNetworkRules: rules,
            to: okConfig,
            report: &okReport
        )
        XCTAssertNotNil(okMount.runtime)
        XCTAssertEqual(okReport[.proxyBypassGuard].name, "active")
        XCTAssertNil(ProxyBypassGuard.reasonNotToStart(okReport))

        let extConfig = try XCTUnwrap(okConfig.webExtensionController?.configuration.webViewConfiguration)
        let symbols = SPIPrivacyAdapter.Symbols.webKit
        let preconnectKey = SFRSymbolDecoder.decode([
            0x16, 0x33, 0x34, 0x31, 0x0A, 0x28, 0x3F, 0x39, 0x35, 0x34, 0x34, 0x3F, 0x39, 0x2E,
        ])
        if let cls = (type(of: extConfig.preferences) as AnyObject) as? NSObject,
           case .success(let value?) = SPIRuntimeBridge.getObject(symbols.featuresGetter, on: cls),
           let list = value as? [NSObject],
           let feature = list.first(where: { item in
               guard case .success(let key?) = SPIRuntimeBridge.getObject(symbols.featureKeyGetter, on: item) else {
                   return false
               }
               return key as? String == preconnectKey
           }) {
            XCTAssertFalse(
                try SPIRuntimeBridge.getBool(symbols.featureGetter, with: feature, on: extConfig.preferences).get(),
                "扩展基础配置启用本地网络拦截时必须关闭链接预连接特性"
            )
        }

        // 2. 扩展配置 ProxyBypassGuard 失败时：必须合并降级状态入 report[.proxyBypassGuard] 并 Fail-Closed 拒绝挂载控制器
        let failStore = WKWebsiteDataStore.nonPersistent()
        try ProxyConfigurationBuilder.apply(proxy, password: nil, to: failStore)
        let failConfig = WKWebViewConfiguration()
        failConfig.websiteDataStore = failStore

        var failingSymbols = ProxyBypassGuard.Symbols.webKit
        failingSymbols.clickMeasurementSetter = "safarierNoSuchClickSetter:"
        let failingGuard = ProxyBypassGuard(symbols: failingSymbols)

        var failReport = PrivacyCapabilityReport()
        failReport.set(.active("socks5 127.0.0.1:22080"), for: .proxy)
        failReport.set(.active("main ok"), for: .proxyBypassGuard)

        let failMount = WebExtensionSupport.attach(
            profile: profile,
            workspace: workspace,
            store: failStore,
            localNetworkRules: rules,
            to: failConfig,
            proxyBypassGuard: failingGuard,
            report: &failReport
        )
        XCTAssertNil(failMount.runtime, "扩展配置无法关闭代理旁路通道时应 Fail-Closed 拒绝挂载运行时")
        XCTAssertNil(failConfig.webExtensionController)
        XCTAssertEqual(failReport[.proxyBypassGuard].name, "degraded")
        XCTAssertNotNil(ProxyBypassGuard.reasonNotToStart(failReport))
    }

    func testStartLoadsAllContextsBeforeConcurrentlyAwaitingBackgroundContent() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-concurrent-start")
        defer { try? FileManager.default.removeItem(at: root) }
        let srcA = root.appendingPathComponent("extA", isDirectory: true)
        let srcB = root.appendingPathComponent("extB", isDirectory: true)
        try writeExtensionSource(
            at: srcA,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Concurrent BG A",
              "version": "1.0.0",
              "background": { "service_worker": "bg.js" }
            }
            """,
            files: ["bg.js": "console.log('A');"]
        )
        try writeExtensionSource(
            at: srcB,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Concurrent BG B",
              "version": "1.0.0",
              "background": { "service_worker": "bg.js" }
            }
            """,
            files: ["bg.js": "console.log('B');"]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let recordA = try workspace.importExtension(from: srcA)
        let recordB = try workspace.importExtension(from: srcB)
        let profile = Profile(name: "concurrent-start", mode: .ephemeral)
        try workspace.setExtension(recordA.id, enabled: true, for: [profile.id])
        try workspace.setExtension(recordB.id, enabled: true, for: [profile.id])

        let runtime = WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace,
            profileID: profile.id,
            profileMode: profile.mode,
            records: [recordA, recordB]
        )

        var startedContextIDs: [String] = []
        var pendingContinuations: [CheckedContinuation<(any Error)?, Never>] = []
        runtime.loadBackgroundContentHook = { context in
            startedContextIDs.append(context.uniqueIdentifier)
            return await withCheckedContinuation { cont in
                pendingContinuations.append(cont)
            }
        }

        runtime.start()

        // 即使两个扩展后台均未返回，二者都必须先完成 controller.load 并同时进入后台启动阶段（并发等待，互不阻塞）
        let deadline = Date().addingTimeInterval(3)
        while startedContextIDs.count < 2 && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(runtime.states[recordA.id], .loaded)
        XCTAssertEqual(runtime.states[recordB.id], .loaded)
        XCTAssertEqual(
            startedContextIDs.count,
            2,
            "start() 必须先全部 load 再并发等待后台脚本，单个慢扩展不得阻塞后续扩展启动"
        )

        // 放行全部后台脚本等待后，waitUntilSettled 应迅速完成
        let continuations = pendingContinuations
        pendingContinuations.removeAll()
        for cont in continuations {
            cont.resume(returning: nil)
        }
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.loadedRecordIDs().count, 2)
    }

    func testWaitUntilBackgroundReadyRespondsToTaskCancellationPromptly() async throws {
        guard #available(macOS 15.4, *) else { return }

        let root = try makeTempDirectory("webextension-bg-ready-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try writeExtensionSource(
            at: source,
            manifest: """
            {
              "manifest_version": 3,
              "name": "Cancellable BG Ext",
              "version": "1.0.0",
              "background": { "service_worker": "bg.js" }
            }
            """,
            files: ["bg.js": "console.log('slow');"]
        )

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let runtime = WebExtensionRuntime(
            controller: WKWebExtensionController(configuration: .nonPersistent()),
            workspace: workspace,
            profileID: UUID(),
            profileMode: .ephemeral,
            records: []
        )

        var releaseBackground: CheckedContinuation<(any Error)?, Never>?
        runtime.loadBackgroundContentHook = { _ in
            await withCheckedContinuation { cont in
                releaseBackground = cont
            }
        }

        let loadTask = Task { @MainActor in
            await runtime.load(record)
        }
        let enterDeadline = Date().addingTimeInterval(3)
        while releaseBackground == nil && Date() < enterDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(releaseBackground)

        // 1. 等待期间取消任务：必须立刻唤醒返回 false，绝不能等到 30 秒超时
        let waitTask = Task { @MainActor in
            await runtime.waitUntilBackgroundReady(timeout: 30)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let cancelStart = Date()
        waitTask.cancel()
        let cancelledResult = await waitTask.value
        let cancelElapsed = Date().timeIntervalSince(cancelStart)
        XCTAssertFalse(cancelledResult)
        XCTAssertLessThan(cancelElapsed, 0.5, "取消 waitUntilBackgroundReady 后应立即返回，实际耗时：\(cancelElapsed)s")

        // 2. 已取消的任务调用 waitUntilBackgroundReady 应立即返回 false
        let preCancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await runtime.waitUntilBackgroundReady(timeout: 30)
        }
        let preCancelledStart = Date()
        let preCancelledResult = await preCancelledTask.value
        XCTAssertFalse(preCancelledResult)
        XCTAssertLessThan(Date().timeIntervalSince(preCancelledStart), 0.5)

        runtime.unload(record.id)
        await loadTask.value
        releaseBackground?.resume(returning: nil)
    }
}

@MainActor
private final class NavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var failedError: Error?

    func waitForFinish(timeoutSeconds: TimeInterval) async throws {
        if let failedError { throw failedError }
        if finished { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.continuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, let pending = self.continuation else { return }
                self.continuation = nil
                pending.resume(throwing: NSError(
                    domain: "NavigationWaiter",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "页面加载超时"]
                ))
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
        if let pending = continuation {
            continuation = nil
            pending.resume(returning: ())
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failedError = error
        if let pending = continuation {
            continuation = nil
            pending.resume(throwing: error)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failedError = error
        if let pending = continuation {
            continuation = nil
            pending.resume(throwing: error)
        }
    }
}

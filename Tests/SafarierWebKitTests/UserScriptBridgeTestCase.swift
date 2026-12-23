import XCTest
import WebKit
import SafarierCore
@testable import SafarierWebKit

/// A page with one userscript, and a server that is also the proxy for every public name.
@MainActor
class UserScriptBridgeTestCase: XCTestCase {
    var root: URL!
    var server: RecordingServer!
    var port: UInt16 = 0

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-request-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        server = try RecordingServer()
        port = try await server.start()
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    static let applicationName = "Version/26.1 Safari/605.1.15"

    final class PublishedVersion: @unchecked Sendable {
        var value = "1.9"
    }

    func wait(_ what: String, until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)", file: file, line: line) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @MainActor
    struct Page {
        let webView: WKWebView
        let runtime: UserScriptRuntime
        let world: WKContentWorld
        let scriptID: UUID

        func openAnotherTab() async throws -> Page {
            let tab = WKWebView(frame: .zero, configuration: webView.configuration)
            tab.loadHTMLString("<!doctype html><title>next</title>", baseURL: webView.url)
            let page = Page(webView: tab, runtime: runtime, world: world, scriptID: scriptID)
            try await page.waitUntilReady()
            return page
        }

        /// The userscript has run in the page that is loading.
        func waitUntilReady() async throws {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                let ready = try? await webView.callAsyncJavaScript("return typeof window.__run;", arguments: [:], in: nil, contentWorld: world) as? String
                if ready == "function" { return }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTFail("the userscript did not run")
        }

        /// Runs `body` inside the script, where its `GM_*` functions are in scope.
        func call(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            let names = arguments.keys.sorted()
            return try await webView.callAsyncJavaScript(
                "return await window.__run(names, values, body);",
                arguments: ["names": names, "values": names.map { arguments[$0]! }, "body": body],
                in: nil,
                contentWorld: world
            )
        }

        /// Sends one `GM_xmlhttpRequest` and returns the event that ended it.
        func request(_ address: String, _ details: [String: Any] = [:]) async throws -> [String: Any] {
            let answer = try await call("""
            return await new Promise(resolve => {
              const done = event => e => resolve({
                event, status: e.status || 0, text: e.responseText || '', error: String(e.error || ''), finalUrl: String(e.finalUrl || '')
              });
              GM_xmlhttpRequest(Object.assign({ url: address, onload: done('load'), onerror: done('error'), ontimeout: done('timeout') }, details));
            });
            """, ["address": address, "details": details])
            return try XCTUnwrap(answer as? [String: Any])
        }
    }

    /// A public page with one userscript. Requests for public names go through a proxy, which is the recording server.
    func openPage(
        address: String = "http://public.safarier.test/",
        match: String = "*://*/*",
        header: [String] = [],
        grants: Bool = true,
        body: String = "",
        html: String = "<!doctype html><title>public</title>",
        expectsScript: Bool = true,
        allowsLocalNetwork: Bool = false,
        usesProxy: Bool = true,
        proxyPort: UInt16? = nil,
        mode: ProfileMode = .ephemeral
    ) async throws -> Page {
        let source = root.appendingPathComponent("probe.user.js")
        let lines = (grants ? ["@grant GM_xmlhttpRequest", "@grant GM_openInTab"] : []) + header
        let extra = lines.map { "// \($0)" }.joined(separator: "\n")
        try Data("""
        // ==UserScript==
        // @name         Probe
        // @version      1.0.0
        // @match        \(match)
        \(extra)
        // ==/UserScript==
        \(body)
        window.__run = (names, values, body) => {
          const make = eval('(async function(' + names.join(',') + ') {' + body + '\\n})');
          return make(...values);
        };
        """.utf8).write(to: source)
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store-\(UUID().uuidString)", isDirectory: true))
        let profile = Profile(name: "probe", mode: mode, allowsLocalNetworkAccess: allowsLocalNetwork)
        let record = try workspace.importUserScript(from: source)
        try workspace.enableUserScript(record.id, for: profile.id)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.applicationNameForUserAgent = Self.applicationName
        let proxy = ProxySettings(name: "probe", kind: .httpConnect, host: "127.0.0.1", port: Int(proxyPort ?? port))
        try ProxyConfigurationBuilder.apply(usesProxy ? proxy : nil, password: nil, to: configuration.websiteDataStore)
        let runtime = try XCTUnwrap(try UserScriptSupport.attach(profile: profile, workspace: workspace, to: configuration, proxy: usesProxy ? proxy : nil).runtime)
        if expectsScript { try await wait("the script's files are there") { runtime.loadedScripts.count == 1 } }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString(html, baseURL: URL(string: address))
        let page = Page(webView: webView, runtime: runtime, world: UserScriptRuntime.contentWorld(for: record.id), scriptID: record.id)
        if expectsScript { try await page.waitUntilReady() } else { while webView.isLoading { try await Task.sleep(nanoseconds: 50_000_000) } }
        return page
    }
}

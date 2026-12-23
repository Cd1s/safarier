import XCTest
import WebKit
import SafarierCore
@testable import SafarierWebKit

/// What an installed userscript can reach through the native `GM_*` bridge.
@MainActor
final class UserScriptRequestTests: XCTestCase {
    private var root: URL!
    private var server: RecordingServer!
    private var port: UInt16 = 0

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

    /// `GM_xmlhttpRequest` runs in `URLSession`, which serves `file://` as well: a script must not read this Mac's files.
    func testScriptsCannotReadLocalFiles() async throws {
        let secret = root.appendingPathComponent("secret.txt")
        try Data("top secret".utf8).write(to: secret)
        let page = try await openPage()
        for address in [secret.absoluteString, "FILE://" + secret.path, "file://localhost" + secret.path, "data:text/plain,inline", "ftp://public.safarier.test/x"] {
            let answer = try await page.request(address)
            XCTAssertEqual(answer["event"] as? String, "error", "\(address): \(answer)")
            XCTAssertEqual(answer["text"] as? String, "", "\(address): \(answer)")
        }
        let control = try await page.request("http://public.safarier.test/ok")
        XCTAssertEqual(control["event"] as? String, "load", "\(control)")
        XCTAssertEqual(control["text"] as? String, "{}")
    }

    func testRedirectsCannotLeaveTheWeb() async throws {
        let secret = root.appendingPathComponent("secret.txt")
        try Data("top secret".utf8).write(to: secret)
        let location = secret.absoluteString
        server.head = { request in
            switch request.path {
            case "/to-file": return ("302 Found", ["Location: \(location)"])
            case "/to-page": return ("302 Found", ["Location: http://public.safarier.test/landing"])
            default: return ("200 OK", [])
            }
        }
        let page = try await openPage()
        let blocked = try await page.request("http://public.safarier.test/to-file")
        XCTAssertEqual(blocked["event"] as? String, "error", "\(blocked)")
        XCTAssertFalse((blocked["text"] as? String ?? "").contains("secret"))
        let followed = try await page.request("http://public.safarier.test/to-page")
        XCTAssertEqual(followed["event"] as? String, "load", "\(followed)")
        XCTAssertEqual(followed["finalUrl"] as? String, "http://public.safarier.test/landing")
    }

    /// A file opened in a tab is a page the script may also match, so this would be the same leak in two steps.
    func testScriptsCannotOpenLocalFilesInTabs() async throws {
        let page = try await openPage()
        var opened: [String] = []
        page.runtime.onOpenTab = { url, _, _ in opened.append(url.absoluteString) }
        for address in ["file:///etc/hosts", "FILE:///etc/hosts", "javascript:alert(1)", "data:text/html,x", "https://public.safarier.test/next"] {
            _ = try await page.call("GM_openInTab(address); return 1;", ["address": address])
        }
        let deadline = Date().addingTimeInterval(5)
        while opened.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(opened, ["https://public.safarier.test/next"])
    }

    // MARK: - Helpers

    @MainActor
    private struct Page {
        let webView: WKWebView
        let runtime: UserScriptRuntime
        let world: WKContentWorld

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
    private func openPage(address: String = "http://public.safarier.test/") async throws -> Page {
        let source = root.appendingPathComponent("probe.user.js")
        try Data("""
        // ==UserScript==
        // @name         Probe
        // @version      1.0.0
        // @match        *://*/*
        // @grant        GM_xmlhttpRequest
        // @grant        GM_openInTab
        // ==/UserScript==
        window.__run = (names, values, body) => {
          const make = eval('(async function(' + names.join(',') + ') {' + body + '\\n})');
          return make(...values);
        };
        """.utf8).write(to: source)
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profile = Profile(name: "probe", mode: .ephemeral)
        let record = try workspace.importUserScript(from: source)
        try workspace.enableUserScript(record.id, for: profile.id)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let proxy = ProxySettings(name: "probe", kind: .httpConnect, host: "127.0.0.1", port: Int(port))
        let runtime = try XCTUnwrap(try UserScriptSupport.attach(profile: profile, workspace: workspace, to: configuration, proxy: proxy).runtime)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString("<!doctype html><title>public</title>", baseURL: URL(string: address))
        let page = Page(webView: webView, runtime: runtime, world: UserScriptRuntime.contentWorld(for: record.id))
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let ready = try? await webView.callAsyncJavaScript("return typeof window.__run;", arguments: [:], in: nil, contentWorld: page.world) as? String
            if ready == "function" { return page }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("the userscript did not run")
        return page
    }
}

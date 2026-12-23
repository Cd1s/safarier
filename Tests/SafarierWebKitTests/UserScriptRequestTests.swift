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

    // MARK: - Local network

    /// These requests do not pass WebKit's content rules, so the script bridge has to refuse local addresses itself,
    /// however they are written.
    func testScriptsCannotReachTheLocalNetwork() async throws {
        let page = try await openPage(header: ["@connect *"])
        var asked: [String] = []
        page.runtime.onConnectRequest = { request, answer in asked.append(request.host); answer(.allowAllHosts) }
        for host in ["127.0.0.1", "127.1", "0x7f000001", "2130706433", "LOCALHOST", "localhost.", "[::1]", "[::ffff:127.0.0.1]", "192.168.1.1", "printer.local"] {
            let answer = try await page.request("http://\(host):\(port)/scan")
            XCTAssertEqual(answer["event"] as? String, "error", "\(host): \(answer)")
        }
        XCTAssertEqual(asked, [], "`@connect *` does not name a local address, so there is nothing to ask")
        XCTAssertFalse(server.requests.contains { $0.via == "direct" }, "\(server.requests)")
        XCTAssertNotNil(page.runtime.refusedHosts[page.scriptID], "the panel can say what was refused")
    }

    func testRedirectsCannotReachTheLocalNetwork() async throws {
        let location = "http://127.0.0.1:\(port)/secret"
        server.head = { $0.path == "/to-local" ? ("302 Found", ["Location: \(location)"]) : ("200 OK", []) }
        let page = try await openPage()
        let answer = try await page.request("http://public.safarier.test/to-local")
        XCTAssertEqual(answer["event"] as? String, "error", "\(answer)")
        XCTAssertFalse(server.requests.contains { $0.via == "direct" }, "\(server.requests)")
    }

    /// Scripts for aria2 and similar tools name the address in `@connect`; the user then decides, once.
    func testNamedLocalAddressNeedsApproval() async throws {
        let page = try await openPage(header: ["@connect 127.0.0.1"])
        let address = "http://127.0.0.1:\(port)/jsonrpc"
        let withoutUI = try await page.request(address)
        XCTAssertEqual(withoutUI["event"] as? String, "error", "nobody to ask means no")

        var answers: [UserScriptConnectAnswer] = [.dismissed, .allowOnce, .deny]
        var questions: [UserScriptConnectRequest] = []
        page.runtime.onConnectRequest = { request, answer in questions.append(request); answer(answers.removeFirst()) }
        var events: [String] = []
        for _ in 0..<4 { events.append(try await page.request(address)["event"] as? String ?? "") }
        XCTAssertEqual(events, ["error", "load", "error", "error"])
        XCTAssertEqual(questions.map(\.host), Array(repeating: "http://127.0.0.1:\(port)", count: 3), "a denial is remembered")
        XCTAssertTrue(questions.allSatisfy { $0.isLocal && !$0.offersAllHosts })

        try page.runtime.connectStore.set(nil, host: "http://127.0.0.1:\(port)", profileID: page.runtime.profileID, scriptID: page.scriptID)
        answers = [.allowAlways]
        for _ in 0..<2 {
            let answer = try await page.request(address)
            XCTAssertEqual(answer["event"] as? String, "load", "\(answer)")
        }
        XCTAssertEqual(questions.count, 4, "after revoking it asks once more")
    }

    /// Allowing a download tool on one port must not open the other programs on this Mac.
    func testLocalApprovalCoversOnePort() async throws {
        let other = try RecordingServer()
        let otherPort = try await other.start()
        defer { other.stop() }
        let tool = "http://127.0.0.1:\(port)/jsonrpc", neighbor = "http://127.0.0.1:\(otherPort)/x"
        for approval in [UserScriptConnectAnswer.allowAlways, .allowOnce] {
            let page = try await openPage(header: ["@connect 127.0.0.1"])
            let store = page.runtime.connectStore
            // What a development build stored: an approval without a port.
            try store.set(.allow, host: "127.0.0.1", profileID: page.runtime.profileID, scriptID: page.scriptID)
            var asked: [String] = []
            var held: [@MainActor (UserScriptConnectAnswer) -> Void] = []
            page.runtime.onConnectRequest = { request, answer in asked.append(request.host); held.append(answer) }
            _ = try await page.call("""
            window.__results = {};
            for (const url of [tool, neighbor]) {
              const done = result => () => { window.__results[url] = result; };
              GM_xmlhttpRequest({ url, onload: done('load'), onerror: done('error') });
            }
            return 1;
            """, ["tool": tool, "neighbor": neighbor])
            try await wait("each port has its own question") { held.count == 2 }
            XCTAssertEqual(asked, ["http://127.0.0.1:\(port)", "http://127.0.0.1:\(otherPort)"], "\(approval)")
            held[0](approval)
            held[1](.dismissed)
            try await wait("both ended") { page.runtime.activeRequestCount == 0 }
            let results = try await page.call("return [window.__results[tool], window.__results[neighbor]];", ["tool": tool, "neighbor": neighbor]) as? [String]
            XCTAssertEqual(results, ["load", "error"], "\(approval)")

            page.runtime.onConnectRequest = { request, answer in asked.append(request.host); answer(.dismissed) }
            let again = try await page.request(neighbor)
            XCTAssertEqual(again["event"] as? String, "error", "\(again)")
            let secure = try await page.request("https://127.0.0.1:\(port)/jsonrpc")
            XCTAssertEqual(secure["event"] as? String, "error", "\(secure)")
            XCTAssertEqual(asked.suffix(2), ["http://127.0.0.1:\(otherPort)", "https://127.0.0.1:\(port)"], "another port and another scheme are asked about")
            let repeated = try await page.request(tool)
            XCTAssertEqual(repeated["event"] as? String, approval == .allowAlways ? "load" : "error", "\(approval)")
        }
        XCTAssertEqual(other.requests.count, 0)
    }

    func testEnvironmentThatAllowsLocalAccessNeedsNoApproval() async throws {
        let page = try await openPage(header: ["@connect 127.0.0.1"], allowsLocalNetwork: true)
        let answer = try await page.request("http://127.0.0.1:\(port)/jsonrpc")
        XCTAssertEqual(answer["event"] as? String, "load", "\(answer)")
    }

    /// Without a proxy this Mac resolves the name, so a public name can lead to a local address.
    func testNamesThatResolveToLocalAddressesAreLocal() async throws {
        let page = try await openPage(header: ["@connect other.example"], usesProxy: false)
        page.runtime.resolveHost = { $0.hasSuffix("tricky.example") ? ["203.0.113.7", "fe80::1%en0"] : ["203.0.113.7"] }
        var questions: [UserScriptConnectRequest] = []
        page.runtime.onConnectRequest = { request, answer in questions.append(request); answer(.deny) }
        let unnamed = try await page.request("http://tricky.example:\(port)/")
        XCTAssertTrue((unnamed["error"] as? String ?? "").contains("local network"), "\(unnamed)")
        XCTAssertEqual(questions.count, 0)

        let named = try await openPage(header: ["@connect tricky.example"], usesProxy: false)
        named.runtime.resolveHost = page.runtime.resolveHost
        named.runtime.onConnectRequest = page.runtime.onConnectRequest
        _ = try await named.request("http://api.tricky.example:\(port)/")
        XCTAssertEqual(questions.map(\.isLocal), [true])
    }

    /// The name can point somewhere else by the time the connection is made: then the answer is withheld.
    func testAnswerFromALocalAddressIsWithheld() async throws {
        let name = "127.0.0.1.nip.io"
        let addresses = await UserScriptRequestPolicy.resolve(name)
        try XCTSkipUnless(addresses == ["127.0.0.1"], "needs a public name for 127.0.0.1")
        let page = try await openPage(header: ["@connect nip.io"], usesProxy: false)
        page.runtime.resolveHost = { _ in ["203.0.113.7"] }
        let answer = try await page.request("http://\(name):\(port)/rebound")
        XCTAssertTrue(server.requests.contains { $0.path == "/rebound" }, "the test has to reach the server")
        XCTAssertTrue((answer["error"] as? String ?? "").contains("local network"), "\(answer)")
        XCTAssertEqual(answer["text"] as? String, "")
    }

    /// Behind another port of the same machine is another program: only the page's own origin is free.
    func testLocalPageOnlyReachesItsOwnPort() async throws {
        let other = try RecordingServer()
        let otherPort = try await other.start()
        defer { other.stop() }
        let page = try await openPage(address: "http://127.0.0.1:\(port)/app", usesProxy: false)
        let own = try await page.request("http://127.0.0.1:\(port)/api")
        XCTAssertEqual(own["event"] as? String, "load", "\(own)")
        for address in ["http://127.0.0.1:\(otherPort)/x", "https://127.0.0.1:\(port)/x", "http://127.0.0.1/x"] {
            let answer = try await page.request(address)
            XCTAssertTrue((answer["error"] as? String ?? "").contains("local network"), "\(address): \(answer)")
        }
        XCTAssertEqual(other.requests.count, 0)
    }

    /// The same for a public name that leads to a local address, also when that only shows at the connection.
    func testPageOnALocalNameOnlyReachesItsOwnPort() async throws {
        let name = "127.0.0.1.nip.io"
        let addresses = await UserScriptRequestPolicy.resolve(name)
        try XCTSkipUnless(addresses == ["127.0.0.1"], "needs a public name for 127.0.0.1")
        let other = try RecordingServer()
        let otherPort = try await other.start()
        defer { other.stop() }
        let page = try await openPage(address: "http://\(name):\(port)/app", usesProxy: false)
        let own = try await page.request("http://\(name):\(port)/api")
        XCTAssertEqual(own["event"] as? String, "load", "\(own)")
        let refused = try await page.request("http://\(name):\(otherPort)/x")
        XCTAssertTrue((refused["error"] as? String ?? "").contains("local network"), "\(refused)")
        XCTAssertEqual(other.requests.count, 0)

        page.runtime.resolveHost = { _ in ["203.0.113.7"] }
        let withheld = try await page.request("http://\(name):\(otherPort)/x")
        XCTAssertTrue((withheld["error"] as? String ?? "").contains("local network"), "\(withheld)")
    }

    // MARK: - @connect

    func testConnectListDecidesWhoIsAsked() async throws {
        let page = try await openPage(header: ["@connect listed.safarier.test", "@connect *"])
        var questions: [UserScriptConnectRequest] = []
        var next: UserScriptConnectAnswer = .deny
        page.runtime.onConnectRequest = { request, answer in questions.append(request); answer(next) }
        func event(_ address: String) async throws -> String { try await page.request(address)["event"] as? String ?? "" }

        for address in ["http://public.safarier.test/own", "http://listed.safarier.test/", "http://api.listed.safarier.test/"] {
            let result = try await event(address)
            XCTAssertEqual(result, "load", address)
        }
        XCTAssertEqual(questions.count, 0)
        let denied = try await event("http://notlisted.safarier.test/")
        XCTAssertEqual(denied, "error")
        XCTAssertEqual(questions.map(\.host), ["notlisted.safarier.test"])
        XCTAssertEqual(questions.first?.pageHost, "public.safarier.test")
        XCTAssertEqual(questions.first?.offersAllHosts, true)
        XCTAssertFalse(server.requests.contains { $0.target?.hasPrefix("notlisted") == true })

        next = .allowAllHosts
        let allowed = try await event("http://third.safarier.test/")
        let fourth = try await event("http://fourth.safarier.test/")
        let stillDenied = try await event("http://notlisted.safarier.test/")
        XCTAssertEqual([allowed, fourth, stillDenied], ["load", "load", "error"], "a denial is stronger than allowing all")
        XCTAssertEqual(questions.count, 2)
    }

    func testRedirectToUnlistedHostAsks() async throws {
        server.head = { $0.path == "/away" ? ("302 Found", ["Location: http://elsewhere.safarier.test/landing"]) : ("200 OK", []) }
        let page = try await openPage()
        var hosts: [String] = []
        page.runtime.onConnectRequest = { request, answer in hosts.append(request.host); answer(hosts.count == 1 ? .deny : .allowOnce) }
        let denied = try await page.request("http://public.safarier.test/away")
        XCTAssertEqual(denied["event"] as? String, "error", "\(denied)")
        XCTAssertFalse(server.requests.contains { $0.path == "/landing" })
        try page.runtime.connectStore.set(nil, host: "elsewhere.safarier.test", profileID: page.runtime.profileID, scriptID: page.scriptID)
        let allowed = try await page.request("http://public.safarier.test/away", ["headers": ["Authorization": "Bearer x", "X-Kept": "1"]])
        XCTAssertEqual(allowed["finalUrl"] as? String, "http://elsewhere.safarier.test/landing")
        let landing = try XCTUnwrap(server.requests.last { $0.path == "/landing" })
        XCTAssertNil(landing.headers["authorization"], "credentials stay with the first origin")
        XCTAssertEqual(landing.headers["x-kept"], "1")
    }

    func testOneQuestionForRequestsSentTogether() async throws {
        let page = try await openPage()
        var pending: [@MainActor (UserScriptConnectAnswer) -> Void] = []
        page.runtime.onConnectRequest = { _, answer in pending.append(answer) }
        _ = try await page.call("""
        window.__done = 0;
        for (let i = 0; i < 3; i++) GM_xmlhttpRequest({ url: 'http://slow.safarier.test/' + i, onload: () => window.__done++ });
        return 1;
        """)
        try await wait("three requests wait") { page.runtime.activeRequestCount == 3 && !pending.isEmpty }
        XCTAssertEqual(pending.count, 1)
        pending.first?(.allowOnce)
        try await wait("all three are sent") { page.runtime.activeRequestCount == 0 }
        let done = try await page.call("return window.__done;") as? Int
        XCTAssertEqual(done, 3)
    }

    // MARK: - Limits

    func testResponsesHaveASizeLimit() async throws {
        server.reply = { $0.path == "/big" ? String(repeating: "x", count: 5000) : "{}" }
        let page = try await openPage()
        page.runtime.maximumResponseBytes = 1000
        let big = try await page.request("http://public.safarier.test/big")
        XCTAssertEqual(big["event"] as? String, "error", "\(big)")
        XCTAssertTrue((big["error"] as? String ?? "").contains("larger"))
        let small = try await page.request("http://public.safarier.test/small")
        XCTAssertEqual(small["event"] as? String, "load")
    }

    /// Without a stated length (chunked or compressed answers) the received bytes count.
    func testSizeLimitCountsReceivedBytes() throws {
        let task = URLSession.shared.dataTask(with: try XCTUnwrap(URL(string: "http://public.safarier.test/")))
        var result: Result<UserScriptTransfer.Answer, any Error>?
        let transfer = UserScriptTransfer(limit: 10, accepts: { _, _ in true }, redirect: { _, next in .success(next) }, completion: { result = $0 })
        transfer.receive(Data(count: 8), task: task)
        transfer.receive(Data(count: 8), task: task)
        transfer.finish(nil)
        guard case .failure(let error)? = result else { return XCTFail("the transfer has to fail") }
        XCTAssertEqual(error as? UserScriptRequestPolicy.Refusal, .tooLarge(10))
    }

    func testRequestsWaitForAFreeSlot() async throws {
        server.holds = { $0.path.hasPrefix("/hold") }
        let page = try await openPage()
        let running = UserScriptRuntime.maximumRunningRequests, most = UserScriptRuntime.maximumWaitingRequests
        _ = try await page.call("""
        window.__errors = [];
        window.__requests = [];
        for (let i = 0; i < count; i++) window.__requests.push(GM_xmlhttpRequest({ url: '/hold-' + i, onerror: e => window.__errors.push(e.error) }));
        return 1;
        """, ["count": most + 5])
        try await wait("the limit is reached") { self.server.requests.count >= 1 && page.runtime.activeRequestCount == most }
        try await Task.sleep(nanoseconds: 500_000_000)
        // The connection limit per host is lower than ours, so the server sees at most that many.
        XCTAssertLessThanOrEqual(server.requests.count, running)
        let errors = try await page.call("return window.__errors.length;") as? Int
        XCTAssertEqual(errors, 5, "requests over the limit fail at once")

        // Ending the running ones and those before it lets the last one through.
        server.holds = { _ in false }
        _ = try await page.call("window.__requests.slice(0, last).forEach(r => r.abort()); return 1;", ["last": most - 1])
        try await wait("the waiting request runs") { page.runtime.activeRequestCount == 0 }
        XCTAssertTrue(server.requests.contains { $0.path == "/hold-\(most - 1)" })
        let after = try await page.request("http://public.safarier.test/after")
        XCTAssertEqual(after["event"] as? String, "load", "no slot is lost")
    }

    func testRequestsEndWithTheirPage() async throws {
        server.holds = { $0.path.hasPrefix("/hold") }
        let page = try await openPage()
        let start = "GM_xmlhttpRequest({ url: address }); return 1;"
        _ = try await page.call(start, ["address": "http://public.safarier.test/hold-1"])
        try await wait("the request runs") { page.runtime.activeRequestCount == 1 }
        page.webView.loadHTMLString("<title>next</title>", baseURL: URL(string: "http://next.safarier.test/"))
        try await wait("leaving the page ends its request") { page.runtime.activeRequestCount == 0 }

        let other = try await openPage()
        _ = try await other.call(start, ["address": "http://public.safarier.test/hold-2"])
        try await wait("the request runs") { other.runtime.activeRequestCount == 1 }
        other.runtime.cancelRequests(in: WKWebView())
        XCTAssertEqual(other.runtime.activeRequestCount, 1, "another tab closed")
        other.runtime.cancelRequests(in: other.webView)
        try await wait("closing the tab ends its request") { other.runtime.activeRequestCount == 0 }
    }

    func testAbortEndsTheRequest() async throws {
        server.holds = { $0.path == "/hold" }
        let page = try await openPage()
        _ = try await page.call("""
        window.__events = [];
        const note = name => () => window.__events.push(name);
        window.__request = GM_xmlhttpRequest({ url: '/hold', onabort: note('abort'), onerror: note('error'), onloadend: note('loadend') });
        return 1;
        """)
        try await server.waitForRequest(timeout: 10) { $0.path == "/hold" }
        _ = try await page.call("window.__request.abort(); return 1;")
        try await wait("the transfer stopped") { page.runtime.activeRequestCount == 0 }
        let events = try await page.call("return window.__events.join();") as? String
        XCTAssertEqual(events, "abort,loadend")
    }

    // MARK: - Bridge

    /// Scripts pass page data to `GM_notification`; it must not be able to turn the call into another one.
    func testCallDataCannotReplaceTheAction() async throws {
        let page = try await openPage(header: ["@grant GM_notification"])
        var opened = 0
        page.runtime.onOpenTab = { _, _, _ in opened += 1 }
        _ = try await page.call("GM_notification({ text: 'hi', action: 'openInTab', url: 'https://public.safarier.test/' }); return 1;")
        _ = try await page.request("http://public.safarier.test/after")
        XCTAssertEqual(opened, 0)
    }

    /// A single-page site changes its address without a new document; its scripts keep their bridge.
    func testBridgeSurvivesPushState() async throws {
        let page = try await openPage(address: "http://public.safarier.test/app/start", match: "*://public.safarier.test/app/*")
        _ = try await page.webView.evaluateJavaScript("history.pushState(null, '', '/elsewhere'); 1")
        let answer = try await page.request("http://public.safarier.test/api")
        XCTAssertEqual(answer["event"] as? String, "load", "\(answer)")
    }

    /// A value can come from a page. Read back, it must be plain data and not change what an object inherits.
    func testStoredValuesCannotSetPrototypes() async throws {
        let page = try await openPage(header: ["@grant GM_setValue", "@grant GM_getValue"])
        _ = try await page.call("""
        await GM.setValue('data', JSON.parse('{"__proto__": {"admin": true}, "name": "\\u2028</script>"}'));
        await GM.setValue('__proto__', { admin: true });
        return 1;
        """)
        page.runtime.refreshStoredValues()
        let next = try await page.openAnotherTab()
        let seen = try await next.call("""
        const data = GM_getValue('data');
        return [String(data.admin), data.name, String(GM_getValue('admin')), String(GM_getValues(['__proto__']).admin)].join('|');
        """) as? String
        XCTAssertEqual(seen, "undefined|\u{2028}</script>|undefined|undefined")
    }

    /// `@grant none` scripts share the page's world. On a page they do not match, the page must not notice them.
    func testUnmatchedPagesCannotNoticeAScript() async throws {
        let html = """
        <!doctype html><script>
        window.calls = [];
        const watch = (owner, name) => { const real = owner[name]; owner[name] = function () { window.calls.push(name); return real.apply(this, arguments); }; };
        for (const name of ['trim', 'slice', 'indexOf', 'split', 'replace', 'startsWith', 'endsWith', 'toLowerCase', 'substring', 'includes']) watch(String.prototype, name);
        for (const name of ['test', 'exec']) watch(RegExp.prototype, name);
        for (const name of ['map', 'some', 'indexOf', 'includes', 'forEach', 'push']) { if (name !== 'push') watch(Array.prototype, name); }
        watch(JSON, 'parse'); watch(JSON, 'stringify'); watch(Object, 'assign'); watch(window, 'URL');
        </script>
        """
        let page = try await openPage(match: "*://elsewhere.safarier.test/*", header: ["@grant none"], grants: false, html: html, expectsScript: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        let calls = try await page.webView.evaluateJavaScript("window.calls.join()") as? String
        XCTAssertEqual(calls, "")
        let ran = try await page.webView.evaluateJavaScript("typeof window.__run") as? String
        XCTAssertEqual(ran, "undefined")
    }

    /// Userscripts are written for sloppy mode unless they opt in, for example with undeclared variables.
    func testScriptsAreNotForcedIntoStrictMode() async throws {
        let page = try await openPage(body: "undeclared = 'ok'; window.__sloppy = undeclared;")
        let value = try await page.webView.callAsyncJavaScript("return window.__sloppy;", arguments: [:], in: nil, contentWorld: page.world) as? String
        XCTAssertEqual(value, "ok")
    }

    func testLogTextHidesQueriesAndStaysOnOneLine() {
        let text = UserScriptRuntime.sanitizedTextForLog("got https://user:pw@example.com/a?token=1#x then\n[userscript] fake wss://example.com/?k=2")
        XCTAssertEqual(text, "got https://example.com/a then [userscript] fake wss://example.com/")
    }

    // MARK: - Like the browser's own requests

    func testRequestsLookLikeTheEnvironment() async throws {
        let page = try await openPage(header: ["@connect other.safarier.test"])
        _ = try await page.webView.callAsyncJavaScript("await fetch('/from-page'); return 1;", arguments: [:], in: nil, contentWorld: .page)
        _ = try await page.request("http://public.safarier.test/from-script")
        let own = try XCTUnwrap(server.requests.first { $0.path == "/from-page" }?.headers)
        let script = try XCTUnwrap(server.requests.first { $0.path == "/from-script" }?.headers)
        XCTAssertTrue(own["user-agent"]?.hasSuffix(Self.applicationName) == true, "\(own)")
        for name in ["user-agent", "accept-language"] { XCTAssertEqual(script[name], own[name], name) }
        _ = try await page.request("http://public.safarier.test/custom", ["headers": ["User-Agent": "Mine/1"]])
        XCTAssertEqual(server.requests.first { $0.path == "/custom" }?.headers["user-agent"], "Mine/1")
    }

    func testRequestsShareTheEnvironmentsCookies() async throws {
        server.head = { request in
            switch request.path {
            case "/login": return ("302 Found", ["Location: http://other.safarier.test/next", "Set-Cookie: sid=fresh; Path=/; HttpOnly"])
            case "/bad": return ("200 OK", ["Set-Cookie: wide=1; Domain=test; Path=/"])
            default: return ("200 OK", [])
            }
        }
        let page = try await openPage(header: ["@connect other.safarier.test"])
        let store = page.webView.configuration.websiteDataStore.httpCookieStore
        func cookie(_ name: String, _ domain: String, path: String = "/", secure: Bool = false) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: domain, .path: path]
            if secure { properties[.secure] = "TRUE" }
            return try XCTUnwrap(HTTPCookie(properties: properties))
        }
        for item in [
            try cookie("own", "public.safarier.test"), try cookie("parent", ".safarier.test"), try cookie("deep", "public.safarier.test", path: "/deep"),
            try cookie("tls", "public.safarier.test", secure: true), try cookie("foreign", "other.safarier.test"),
        ] { await store.setCookie(item) }
        func sent(_ path: String) -> Set<String> {
            Set(server.requests.last { $0.path == path }?.headers["cookie"]?.components(separatedBy: "; ") ?? [])
        }

        _ = try await page.request("http://public.safarier.test/deep/x", ["cookie": "extra=2; own=mine"])
        XCTAssertEqual(sent("/deep/x"), ["deep=1", "parent=1", "extra=2", "own=mine"])
        // Tampermonkey: `anonymous` sends no cookies, `cookie` adds one to those that are sent.
        _ = try await page.request("http://public.safarier.test/anonymous", ["anonymous": true, "cookie": "extra=2", "headers": ["Cookie": "header=3"]])
        XCTAssertEqual(sent("/anonymous"), [])

        // Every hop gets its own cookies, and what it answers is stored for the pages.
        let answer = try await page.request("http://public.safarier.test/login", ["cookie": "extra=2"])
        XCTAssertEqual(answer["finalUrl"] as? String, "http://other.safarier.test/next")
        XCTAssertEqual(sent("/next"), ["foreign=1", "parent=1"])
        _ = try await page.request("http://public.safarier.test/bad")
        let stored = await store.allCookies()
        XCTAssertEqual(stored.first { $0.name == "sid" }?.value, "fresh")
        XCTAssertEqual(stored.first { $0.name == "sid" }?.isHTTPOnly, true)
        XCTAssertNil(stored.first { $0.name == "wide" }, "a site cannot set a cookie for a whole top-level domain")
        let headers = try await page.call("""
        return await new Promise(resolve => GM_xmlhttpRequest({ url: '/bad', onload: e => resolve(e.responseHeaders), onerror: () => resolve('error') }));
        """) as? String
        XCTAssertEqual(headers?.lowercased().contains("content-type"), true)
        XCTAssertEqual(headers?.lowercased().contains("set-cookie"), false)
    }

    func testCookieRules() throws {
        let http = try XCTUnwrap(URL(string: "http://a.example.co.uk/x")), https = try XCTUnwrap(URL(string: "https://a.example.co.uk/x"))
        func accepts(_ header: String, _ url: URL) -> Bool {
            HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url).contains { UserScriptCookies.accepts($0, from: url) }
        }
        for good in ["a=1", "a=1; Domain=example.co.uk", "a=1; Domain=a.example.co.uk", "a=1; Secure", "__Host-a=1; Secure; Path=/"] { XCTAssertTrue(accepts(good, https), good) }
        for bad in ["a=1; Domain=co.uk", "a=1; Domain=uk", "a=1; Domain=evil.test", "a=1; Domain=b.example.co.uk", "__Secure-a=1", "__Host-a=1; Secure; Path=/; Domain=example.co.uk"] {
            XCTAssertFalse(accepts(bad, https), bad)
        }
        XCTAssertFalse(accepts("a=1; Secure", http))
    }

    func testBodiesAndEncodings() async throws {
        let page = try await openPage()
        _ = try await page.call("""
        const send = (path, data, headers) => new Promise(resolve => GM_xmlhttpRequest({ method: 'POST', url: path, data, headers, onloadend: resolve }));
        await send('/text', 'a=1');
        await send('/blob', new Blob([new Uint8Array([0, 255, 13])], { type: 'image/png' }));
        await send('/form', new URLSearchParams({ q: 'x y' }));
        await send('/named', '{}', { 'content-type': 'application/json' });
        return 1;
        """)
        let sent = Dictionary(server.requests.map { ($0.path, [$0.headers["content-type"] ?? "", $0.headers["content-length"] ?? ""]) }, uniquingKeysWith: { $1 })
        XCTAssertEqual(sent["/text"], ["text/plain;charset=UTF-8", "3"])
        XCTAssertEqual(sent["/blob"], ["image/png", "3"])
        XCTAssertEqual(sent["/form"], ["application/x-www-form-urlencoded;charset=UTF-8", "5"])
        XCTAssertEqual(sent["/named"], ["application/json", "2"])

        let url = try XCTUnwrap(URL(string: "http://public.safarier.test/"))
        func text(_ type: String, override: String? = nil) throws -> String {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type]))
            return UserScriptRequestPolicy.text(Data([0xC4, 0xE3, 0xBA, 0xC3]), response: response, overrideMimeType: override)
        }
        XCTAssertEqual(try text("text/html; charset=gbk"), "你好")
        XCTAssertEqual(try text("text/html", override: "text/html; charset=GB18030"), "你好")
    }

    // MARK: - Values, libraries, updates

    /// `GM_getValue` answers from what the page was opened with, so the next page needs the values stored meanwhile.
    func testNextPageStartsWithStoredValues() async throws {
        let page = try await openPage(header: ["@grant GM_setValue", "@grant GM_getValue"])
        _ = try await page.call("await GM.setValue('count', 7); return 1;")
        page.runtime.refreshStoredValues()
        let next = try await page.openAnotherTab()
        let value = try await next.call("return GM_getValue('count', 0);") as? Int
        XCTAssertEqual(value, 7)
        let first = try await page.request("http://public.safarier.test/still-connected")
        XCTAssertEqual(first["event"] as? String, "load", "open pages keep their bridge")
    }

    func testLibrariesAndResources() async throws {
        server.reply = { ["/lib.js": "var libValue = 'hello' // no line break", "/data.txt": "données"][$0.path] ?? "{}" }
        let page = try await openPage(
            header: ["@require http://cdn.safarier.test/lib.js", "@resource note http://cdn.safarier.test/data.txt", "@grant GM_getResourceText", "@grant GM_getResourceURL"],
            body: "window.__lib = libValue;"
        )
        let seen = try await page.call("return [window.__lib, GM_getResourceText('note'), GM_getResourceURL('note'), String(GM_getResourceText('missing'))].join('|');") as? String
        XCTAssertEqual(seen, "hello|données|data:application/json;base64,\(Data("données".utf8).base64EncodedString())|undefined")
        let download = try XCTUnwrap(server.requests.first { $0.path == "/lib.js" })
        XCTAssertEqual(download.via, "proxy", "downloads use the environment's connection")
        XCTAssertTrue(download.headers["user-agent"]?.hasSuffix(Self.applicationName) == true)

        page.runtime.reload()
        XCTAssertEqual(page.runtime.loadedScripts.count, 1, "the files are cached")
        XCTAssertEqual(server.requests.filter { $0.path == "/lib.js" }.count, 1)
    }

    /// An environment's proxy that is down must stop the download, not send it around the proxy.
    func testLibrariesNeverBypassTheProxy() async throws {
        let name = "127.0.0.1.nip.io"
        let addresses = await UserScriptRequestPolicy.resolve(name)
        try XCTSkipUnless(addresses == ["127.0.0.1"], "needs a name this Mac could reach directly")
        let closed = try RecordingServer()
        let closedPort = try await closed.start()
        await closed.shutDown()
        let page = try await openPage(
            header: ["@require http://\(name):\(port)/lib.js"], expectsScript: false, allowsLocalNetwork: true, proxyPort: closedPort
        )
        try await wait("the download fails") { page.runtime.dependencyStates[page.scriptID] != .downloading }
        XCTAssertEqual(page.runtime.loadedScripts.count, 0)
        XCTAssertFalse(server.requests.contains { $0.path == "/lib.js" }, "\(server.requests)")
    }

    func testWrongChecksumKeepsTheScriptOff() async throws {
        server.reply = { $0.path == "/lib.js" ? "var libValue = 1;" : "{}" }
        let page = try await openPage(header: ["@require http://cdn.safarier.test/lib.js#md5=5d41402abc4b2a76b9719d911017c592"], expectsScript: false)
        try await wait("the download is refused") { page.runtime.dependencyStates[page.scriptID] != .downloading }
        guard case .failed(let reason)? = page.runtime.dependencyStates[page.scriptID] else { return XCTFail("the script must not run") }
        XCTAssertTrue(reason.contains("checksum"), reason)
        XCTAssertEqual(page.runtime.loadedScripts.count, 0)
    }

    /// A library from a local address would be a way around the local network rules.
    func testLibrariesCannotComeFromTheLocalNetwork() async throws {
        let page = try await openPage(header: ["@require http://127.0.0.1:\(port)/lib.js"], expectsScript: false)
        try await wait("the download is refused") { page.runtime.dependencyStates[page.scriptID] != .downloading }
        XCTAssertFalse(server.requests.contains { $0.path == "/lib.js" })
    }

    func testUpdatesAreFoundByVersion() async throws {
        let script = { (version: String) in
            "// ==UserScript==\n// @name Tool\n// @version \(version)\n// @match *://*/*\n// @updateURL http://scripts.safarier.test/tool.meta.js\n// @downloadURL http://scripts.safarier.test/tool.user.js\n// ==/UserScript=="
        }
        let published = PublishedVersion()
        server.reply = { $0.path.hasPrefix("/tool.") ? script(published.value) : "{}" }
        let page = try await openPage()
        let record = try page.runtime.workspace.importUserScript(code: script("1.9")).record
        for (next, isUpdate) in [("1.9", false), ("1.8", false), ("1.10", true)] {
            published.value = next
            let update = try await page.runtime.availableUpdate(for: record)
            XCTAssertEqual(update?.metadata.version, isUpdate ? next : nil)
            XCTAssertEqual(update?.replaces?.id, isUpdate ? record.id : nil)
        }
        let fetched = try await page.runtime.fetchUserScript(from: try XCTUnwrap(URL(string: "http://scripts.safarier.test/tool.user.js")))
        XCTAssertEqual(fetched.replaces?.id, record.id, "the same name and namespace is the same script")
    }

    func testOnlyScriptFilesAreOffered() throws {
        func offered(_ address: String, type: String = "text/javascript", status: Int = 200) throws -> Bool {
            UserScriptRuntime.isUserScript(try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(URL(string: address)), statusCode: status, httpVersion: nil, headerFields: ["Content-Type": type])))
        }
        XCTAssertTrue(try offered("https://example.com/a.user.js"))
        XCTAssertTrue(try offered("https://example.com/a.USER.js?v=1#x", type: "text/plain; charset=utf-8"))
        XCTAssertFalse(try offered("https://example.com/a.user.js", type: "text/html"), "a page about a script")
        XCTAssertFalse(try offered("https://example.com/a.user.js", status: 404))
        XCTAssertFalse(try offered("https://example.com/a.js"))
        XCTAssertFalse(try offered("https://example.com/?a.user.js"))
        XCTAssertFalse(UserScriptRuntime.isUserScript(URLResponse(url: URL(fileURLWithPath: "/tmp/a.user.js"), mimeType: "text/javascript", expectedContentLength: 1, textEncodingName: nil)))
    }

    // MARK: - Helpers

    private static let applicationName = "Version/26.1 Safari/605.1.15"

    private final class PublishedVersion: @unchecked Sendable {
        var value = "1.9"
    }

    private func wait(_ what: String, until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)", file: file, line: line) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @MainActor
    private struct Page {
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
    private func openPage(
        address: String = "http://public.safarier.test/",
        match: String = "*://*/*",
        header: [String] = [],
        grants: Bool = true,
        body: String = "",
        html: String = "<!doctype html><title>public</title>",
        expectsScript: Bool = true,
        allowsLocalNetwork: Bool = false,
        usesProxy: Bool = true,
        proxyPort: UInt16? = nil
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
        let profile = Profile(name: "probe", mode: .ephemeral, allowsLocalNetworkAccess: allowsLocalNetwork)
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

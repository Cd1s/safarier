import XCTest
import AppKit
import Network
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

@MainActor
final class AgentBridgeTests: XCTestCase {
    private var tempRoot: URL!
    private var workspace: SafarierWorkspace!
    private var session: BrowserSession!
    private var profile: Profile!

    override func setUp() async throws {
        _ = NSApplication.shared
        tempRoot = URL(fileURLWithPath: "/tmp/safarier-agent-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        workspace = SafarierWorkspace(root: tempRoot)
        profile = Profile(name: "AI-Space", mode: .ephemeral)
        try workspace.profiles.insert(profile)

        let choice = SafarierWebKitInfo.userAgentSafariVersion(
            loadedWebKit: "20621.3.11.11.3",
            installedSafari: "27.0",
            safariStagedWebKit: "20625.1.29.18.28"
        )
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), userAgentVersion: choice)
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        session = BrowserSession(
            profile: profile,
            output: output,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace
        )
        session.start(url: nil, background: true)
    }

    override func tearDown() async throws {
        session?.stopAgentBridge()
        for controller in session?.openControllers ?? [] {
            controller.window.close()
        }
        session = nil
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func spin(_ seconds: TimeInterval = 0.15) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testRunnerLaunchSpecBackgroundFlagRoundTrip() throws {
        let id = UUID()
        let spec = RunnerLaunchSpec(profileID: id, startURL: URL(string: "https://example.com"), background: true)
        XCTAssertTrue(spec.arguments().contains("--background"))
        let parsed = try RunnerLaunchSpec.parse(spec.arguments())
        XCTAssertEqual(parsed, spec)
        XCTAssertTrue(parsed.background)
    }

    func testSkillGuideContainsEndMarker() {
        XCTAssertTrue(AgentSkillGuide.markdown.contains("[safarier:skill] end of guide"))
        XCTAssertTrue(AgentSkillGuide.markdown.contains("safarier.snapshot()"))
    }

    func testSnapshotFillClickEvalScreenshotAndTabsInIsolatedWorld() throws {
        let socketURL = workspace.agentSocketURL(for: profile.id)
        let status = try AgentIPCClient.waitUntilReady(socketURL: socketURL, timeout: 5)
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.profileName, "AI-Space")

        let controller = try XCTUnwrap(session.openControllers.first)
        let html = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"><title>Agent Test Page</title></head>
        <body>
          <h1 id="heading">Welcome</h1>
          <input id="email" type="email" placeholder="Email" value="">
          <button id="submit" onclick="document.getElementById('status').textContent = 'Submitted: ' + document.getElementById('email').value">Sign in</button>
          <p id="status">Idle</p>
        </body>
        </html>
        """
        controller.webView.loadHTMLString(html, baseURL: URL(string: "https://agent.safarier.invalid/"))
        let deadline = Date().addingTimeInterval(8)
        while (controller.webView.isLoading || controller.webView.title != "Agent Test Page") && Date() < deadline {
            spin(0.05)
        }

        // 1. snapshot: returns e1 (input) and e2 (button)
        let snapResponse = try AgentIPCClient.send(AgentRequest(action: .snapshot), to: socketURL)
        XCTAssertTrue(snapResponse.ok)
        let snapshot = try XCTUnwrap(snapResponse.snapshot)
        XCTAssertEqual(snapshot.title, "Agent Test Page")
        XCTAssertEqual(snapshot.elements.count, 2)
        XCTAssertEqual(snapshot.elements[0].ref, "e1")
        XCTAssertEqual(snapshot.elements[0].tag, "input")
        XCTAssertEqual(snapshot.elements[1].ref, "e2")
        XCTAssertEqual(snapshot.elements[1].tag, "button")
        XCTAssertTrue(snapshot.formatted.contains("[e1] <input"))
        XCTAssertTrue(snapshot.formatted.contains("[e2] <button> \"Sign in\""))

        // 2. fill e1 + click e2 via CLI/IPC primitives
        let fillResponse = try AgentIPCClient.send(
            AgentRequest(action: .fill, target: "e1", value: "alice@example.com"),
            to: socketURL
        )
        XCTAssertTrue(fillResponse.ok)

        let clickResponse = try AgentIPCClient.send(
            AgentRequest(action: .click, target: "e2"),
            to: socketURL
        )
        XCTAssertTrue(clickResponse.ok)

        // 3. eval: code-based multi-step execution in .defaultClient
        let evalScript = """
        const before = safarier.text('#status');
        safarier.fill('e1', 'bob@example.com');
        safarier.click('e2');
        await safarier.wait(20);
        const after = safarier.text('#status');
        return { before, after };
        """
        let evalResponse = try AgentIPCClient.send(
            AgentRequest(action: .eval, script: evalScript),
            to: socketURL
        )
        XCTAssertTrue(evalResponse.ok)
        let evalJSON = try XCTUnwrap(evalResponse.evalResultJSON?.data(using: .utf8))
        let evalDict = try XCTUnwrap(JSONSerialization.jsonObject(with: evalJSON) as? [String: String])
        XCTAssertEqual(evalDict["before"], "Submitted: alice@example.com")
        XCTAssertEqual(evalDict["after"], "Submitted: bob@example.com")

        // 4. Verify page's own JavaScript world (.page) is NOT polluted by __safarierRefs or window.safarier
        var pageRefsType: String?
        let checkExp = expectation(description: "page world isolation check")
        controller.webView.evaluateJavaScript("typeof window.__safarierRefs + ':' + typeof window.safarier") { value, _ in
            pageRefsType = value as? String
            checkExp.fulfill()
        }
        wait(for: [checkExp], timeout: 5)
        XCTAssertEqual(pageRefsType, "undefined:undefined", ".defaultClient 隔离世界不得污染页面自身的 window 对象")

        // 5. screenshot: writes a valid PNG file even in background mode
        let pngURL = tempRoot.appendingPathComponent("shot.png")
        let shotResponse = try AgentIPCClient.send(
            AgentRequest(action: .screenshot, outputPath: pngURL.path),
            to: socketURL
        )
        XCTAssertTrue(shotResponse.ok)
        let pngData = try Data(contentsOf: pngURL)
        XCTAssertGreaterThan(pngData.count, 100)
        XCTAssertEqual(Array(pngData.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], "PNG magic header")

        // 6. tabNew / tabs / tabClose
        let tabNewResponse = try AgentIPCClient.send(AgentRequest(action: .tabNew), to: socketURL)
        XCTAssertTrue(tabNewResponse.ok)
        XCTAssertEqual(tabNewResponse.tabs?.count, 2)

        let tabCloseResponse = try AgentIPCClient.send(AgentRequest(action: .tabClose, tab: 2), to: socketURL)
        XCTAssertTrue(tabCloseResponse.ok)
        XCTAssertEqual(tabCloseResponse.tabs?.count, 1)
    }

    private func loadFixture(_ body: String) throws -> WKWebView {
        let view = try XCTUnwrap(session.openControllers.first?.webView)
        view.loadHTMLString("<!doctype html><title>Agent Fixture</title>" + body, baseURL: URL(string: "https://agent.safarier.invalid/"))
        let deadline = Date().addingTimeInterval(8)
        while (view.isLoading || view.title != "Agent Fixture") && Date() < deadline { spin(0.05) }
        XCTAssertEqual(view.title, "Agent Fixture")
        return view
    }

    private func send(_ request: AgentRequest) throws -> AgentResponse {
        let response = try AgentIPCClient.send(request, to: workspace.agentSocketURL(for: profile.id))
        XCTAssertTrue(response.ok, response.error ?? "Agent request failed")
        return response
    }

    private func evaluate(_ script: String) throws -> [String: Any] {
        let response = try send(AgentRequest(action: .eval, script: script))
        let data = try XCTUnwrap(response.evalResultJSON?.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testEvalPageReadsPageGlobalsWithoutInstallingAgentHelpers() throws {
        _ = try loadFixture("<script>window.__exampleUserScript = { version: '1.9.2' };</script>")
        let script = """
        return [window.__exampleUserScript?.version ?? null, typeof safarier];
        """
        let isolated = try send(AgentRequest(action: .eval, script: script))
        XCTAssertEqual(isolated.evalResultJSON, #"[null,"object"]"#)

        let page = try send(AgentRequest(action: .evalPage, script: script))
        XCTAssertEqual(page.evalResultJSON, #"["1.9.2","undefined"]"#)
    }

    func testControlledFormNativeSetterEditableAndCancellation() throws {
        _ = try loadFixture("""
        <input id="controlled"><textarea id="area"></textarea><select id="choice"><option>a</option><option>b</option></select>
        <div id="editor" contenteditable="true">Old</div><input id="blocked" value="unchanged">
        <output id="model"></output><output id="events"></output>
        <script>
        const input = document.querySelector('#controlled');
        const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
        let tracked = '';
        Object.defineProperty(input, 'value', {
          get() { return Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').get.call(this); },
          set(v) { tracked = String(v); setter.call(this, v); }
        });
        input.addEventListener('input', () => {
          if (input.value !== tracked) document.querySelector('#model').textContent = input.value;
        });
        for (const type of ['beforeinput','input','change']) input.addEventListener(type, e => {
          document.querySelector('#events').textContent += e.type + ':' + input.value + ';';
        });
        document.querySelector('#blocked').addEventListener('beforeinput', e => e.preventDefault());
        </script>
        """)
        _ = try send(AgentRequest(action: .fill, target: "#controlled", value: "hello@example.com"))
        _ = try send(AgentRequest(action: .fill, target: "#area", value: "Multiline\ntext"))
        _ = try send(AgentRequest(action: .fill, target: "#choice", value: "b"))
        _ = try send(AgentRequest(action: .fill, target: "#editor", value: "Editable text"))
        let result = try evaluate("return {model: safarier.text('#model'), events: safarier.text('#events'), area: document.querySelector('#area').value, choice: document.querySelector('#choice').value, editor: safarier.text('#editor')};")
        XCTAssertEqual(result["model"] as? String, "hello@example.com")
        XCTAssertEqual(result["events"] as? String, "beforeinput:;input:hello@example.com;change:hello@example.com;")
        XCTAssertEqual(result["area"] as? String, "Multiline\ntext")
        XCTAssertEqual(result["choice"] as? String, "b")
        XCTAssertEqual(result["editor"] as? String, "Editable text")
        let cancelled = try AgentIPCClient.send(AgentRequest(action: .fill, target: "#blocked", value: "wrong"), to: workspace.agentSocketURL(for: profile.id))
        XCTAssertFalse(cancelled.ok)
        XCTAssertEqual(try evaluate("return {value: document.querySelector('#blocked').value};")["value"] as? String, "unchanged")
    }

    func testTypeFollowsOTPAutoAdvanceAndReplacesSingleCharacter() throws {
        _ = try loadFixture("""
        <div id="otp"></div><p id="events"></p>
        <script>
        for (let i = 0; i < 6; i++) {
          const input = document.createElement('input');
          input.id = 'otp' + i; input.maxLength = 1; input.value = '0';
          input.addEventListener('input', () => input.nextElementSibling?.focus());
          for (const type of ['keydown', 'keypress', 'input', 'keyup']) input.addEventListener(type, () => {
            document.querySelector('#events').textContent += type + ',';
          });
          document.querySelector('#otp').append(input);
        }
        </script>
        """)
        _ = try send(AgentRequest(action: .type, target: "#otp0", value: "839201", delayMs: 5))
        let result = try evaluate("return {otp: Array.from(document.querySelectorAll('input')).map(el => el.value).join(''), events: safarier.text('#events')};")
        XCTAssertEqual(result["otp"] as? String, "839201")
        XCTAssertEqual(result["events"] as? String, String(repeating: "keydown,keypress,input,keyup,", count: 6))
    }

    func testWaitForSelectorTextReferenceAndTimeout() throws {
        _ = try loadFixture("<button id='go'>Continue</button>")
        _ = try evaluate("setTimeout(() => { const el = document.createElement('p'); el.id = 'ready'; el.textContent = 'Ready to proceed'; document.body.append(el); }, 150); return {};")
        _ = try send(AgentRequest(action: .wait, target: "#ready", timeoutMs: 3000))
        _ = try send(AgentRequest(action: .wait, target: "Ready to proceed", timeoutMs: 100))
        _ = try send(AgentRequest(action: .snapshot))
        _ = try send(AgentRequest(action: .wait, target: "[ref=e1]", timeoutMs: 100))
        let timedOut = try AgentIPCClient.send(AgentRequest(action: .wait, target: "#never", timeoutMs: 100), to: workspace.agentSocketURL(for: profile.id))
        XCTAssertFalse(timedOut.ok)
        _ = try evaluate("document.querySelector('#go').remove(); return {};")
        let stale = try AgentIPCClient.send(AgentRequest(action: .click, target: "e1"), to: workspace.agentSocketURL(for: profile.id))
        XCTAssertFalse(stale.ok)
    }

    func testSnapshotCoordinatesStateAndPasswordRedaction() throws {
        _ = try loadFixture("""
        <input type="password" value="secret-not-for-snapshots">
        <input type="checkbox" checked disabled><div role="tab">Tab</div>
        <iframe title="Embedded content" srcdoc="<button>Frame</button>"></iframe>
        <div contenteditable="true">Edit</div><input type="hidden" value="hidden">
        """)
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertEqual(snapshot.elements.filter { $0.frame == nil }.count, 5)
        XCTAssertEqual(snapshot.elements.first { $0.frame != nil }?.label, "Frame")
        XCTAssertEqual(snapshot.elements.first?.value, "[redacted]")
        XCTAssertFalse(snapshot.formatted.contains("secret-not-for-snapshots"))
        XCTAssertEqual(snapshot.elements[1].checked, true)
        XCTAssertEqual(snapshot.elements[1].disabled, true)
        XCTAssertTrue(snapshot.elements.contains { $0.tag == "iframe" })
        XCTAssertTrue(snapshot.formatted.contains("@("))
        for element in snapshot.elements {
            XCTAssertGreaterThan(try XCTUnwrap(element.width), 0)
            XCTAssertGreaterThan(try XCTUnwrap(element.height), 0)
            XCTAssertNotNil(element.x)
            XCTAssertNotNil(element.y)
        }
    }

    func testNativeCoordinateClickDispatchesTrustedDOMEvent() throws {
        let webView = try loadFixture("""
        <button style="position:absolute;left:80px;top:100px;width:150px;height:50px" id="native">Native</button>
        <output id="result">none</output>
        <script>document.querySelector('#native').addEventListener('click', e => {
          document.querySelector('#result').textContent = String(e.isTrusted);
        });</script>
        """)
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        let button = try XCTUnwrap(snapshot.elements.first { $0.tag == "button" })
        _ = try send(AgentRequest(action: .clickXY, x: try XCTUnwrap(button.x), y: try XCTUnwrap(button.y)))
        _ = try send(AgentRequest(action: .wait, target: "true", timeoutMs: 3000))
        XCTAssertEqual(try evaluate("return {trusted: safarier.text('#result')};")["trusted"] as? String, "true")
        webView.pageZoom = 1.5
        defer { webView.pageZoom = 1 }
        spin(0.1)
        _ = try evaluate("document.querySelector('#result').textContent = 'none'; return {};")
        let zoomed = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot?.elements.first { $0.tag == "button" })
        _ = try send(AgentRequest(action: .clickXY, x: zoomed.x, y: zoomed.y))
        _ = try send(AgentRequest(action: .wait, target: "true", timeoutMs: 3000))
        XCTAssertEqual(try evaluate("return {trusted: safarier.text('#result')};")["trusted"] as? String, "true")
        let invalid = try AgentIPCClient.send(AgentRequest(action: .clickXY, x: -1, y: 20), to: workspace.agentSocketURL(for: profile.id))
        XCTAssertFalse(invalid.ok)
    }

    func testNativeCoordinateClickHoldsThenReleasesMouse() throws {
        _ = try loadFixture("""
        <button id="hold" style="position:absolute;left:80px;top:100px;width:180px;height:60px">Hold control</button>
        <output id="hold-result"></output>
        <script>
        const button = document.querySelector('#hold');
        let pressed = false, sampledWhilePressed = false, downTime = 0, downTrusted = false;
        button.addEventListener('mousedown', event => {
          pressed = true; downTime = event.timeStamp; downTrusted = event.isTrusted;
          setTimeout(() => { sampledWhilePressed = pressed; }, 75);
        });
        button.addEventListener('mouseup', event => {
          pressed = false;
          const result = document.querySelector('#hold-result');
          result.textContent = JSON.stringify({duration: event.timeStamp - downTime, sampledWhilePressed, pressed, downTrusted, upTrusted: event.isTrusted});
          result.dataset.done = 'true';
        });
        </script>
        """)
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        let button = try XCTUnwrap(snapshot.elements.first { $0.tag == "button" })
        let start = ProcessInfo.processInfo.systemUptime
        _ = try send(AgentRequest(action: .clickXY, x: button.x, y: button.y, delayMs: 300))
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 0.28)
        _ = try send(AgentRequest(action: .wait, target: "#hold-result[data-done=true]", timeoutMs: 3000))
        let state = try evaluate("return JSON.parse(safarier.text('#hold-result'));")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(state["duration"] as? Double), 250)
        XCTAssertEqual(state["sampledWhilePressed"] as? Bool, true, "The page timer must run while the button is held")
        XCTAssertEqual(state["pressed"] as? Bool, false, "Mouse must be released before reporting completion")
        XCTAssertEqual(state["downTrusted"] as? Bool, true)
        XCTAssertEqual(state["upTrusted"] as? Bool, true)
        for invalid in [-1.0, 15001.0] {
            let response = try AgentIPCClient.send(AgentRequest(action: .clickXY, x: button.x, y: button.y, delayMs: invalid), to: workspace.agentSocketURL(for: profile.id))
            XCTAssertFalse(response.ok, "Invalid hold duration must be rejected before pressing")
        }
    }

    func testSkillInstallationIsIdempotentAndUsesAllThreeDirectories() throws {
        let home = tempRoot.appendingPathComponent("skill-home")
        let installed = try AgentSkillGuide.install(homeDirectory: home)
        XCTAssertEqual(installed.count, 3)
        for target in installed {
            XCTAssertEqual(try String(contentsOf: target), AgentSkillGuide.markdown)
        }
        let originalDate = try installed[0].resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        _ = try AgentSkillGuide.install(homeDirectory: home)
        XCTAssertEqual(try installed[0].resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, originalDate)
        XCTAssertTrue(AgentSkillGuide.markdown.contains("/Applications/Safarier.app/Contents/MacOS/Safarier"))
        XCTAssertTrue(AgentSkillGuide.markdown.contains("agent focus"))
    }


    func testNativeCoordinateClickReachesOpaqueOriginFrame() throws {
        _ = try loadFixture("""
        <iframe sandbox="allow-scripts" style="position:absolute;left:80px;top:100px;width:200px;height:80px;border:0"
          srcdoc="<button style='width:160px;height:60px' onclick='parent.postMessage(String(event.isTrusted), &quot;*&quot;)'>Frame button</button>"></iframe>
        <output id="result">none</output>
        <script>addEventListener('message', e => { document.querySelector('#result').textContent = e.origin + ':' + e.data; });</script>
        """)
        spin(0.2)
        _ = try send(AgentRequest(action: .clickXY, x: 130, y: 130))
        _ = try send(AgentRequest(action: .wait, target: "null:true", timeoutMs: 3000))
        XCTAssertEqual(try evaluate("return {value: safarier.text('#result')};")["value"] as? String, "null:true")
    }

    func testSocketBurstAndLargeBatchResponse() throws {
        _ = try loadFixture("<p>Transport fixture</p>")
        for _ in 0..<50 { _ = try send(AgentRequest(action: .status)) }
        let response = try send(AgentRequest(action: .eval, script: "return 'x'.repeat(256 * 1024);"))
        let data = try XCTUnwrap(response.evalResultJSON?.data(using: .utf8))
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: data).count, 256 * 1024)
        let overLimit = AgentRequest(action: .eval, script: String(repeating: " ", count: AgentWireIO.maximumMessageBytes))
        XCTAssertThrowsError(try AgentIPCClient.send(overLimit, to: workspace.agentSocketURL(for: profile.id))) { error in
            XCTAssertEqual(error as? AgentIPCError, .messageTooLarge)
        }
    }

    func testSnapshotLoadsDeferredBackgroundTabAutomatically() throws {
        let host = try XCTUnwrap(session.openControllers.first)
        let deferredTab = session.openTab(in: host, url: nil, background: true)
        let deferredURL = try XCTUnwrap(
            URL(string: "data:text/html;charset=utf-8,%3C!doctype%20html%3E%3Ctitle%3EDeferred%20Ready%3C%2Ftitle%3E%3Cbutton%20id%3D%22wake%22%3EWake%3C%2Fbutton%3E")
        )
        deferredTab.prepareDeferredLoad(deferredURL)
        XCTAssertEqual(deferredTab.deferredURL, deferredURL)
        XCTAssertNil(deferredTab.webView.url, "惰性后台标签在访问前不应发起加载")

        let response = try send(AgentRequest(action: .snapshot, tab: 2))
        XCTAssertNil(deferredTab.deferredURL, "Agent 访问后应自动触发加载并清空待加载标记")
        let snapshot = try XCTUnwrap(response.snapshot)
        XCTAssertEqual(snapshot.title, "Deferred Ready")
        XCTAssertTrue(snapshot.elements.contains { $0.tag == "button" && $0.label == "Wake" })
    }

    // MARK: - Frames

    /// A page inside a page. `sandbox` gives it an origin of its own, so the page around it cannot touch its document.
    private func frame(_ html: String, id: String = "", style: String) -> String {
        let content = html.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
        return "<iframe id='\(id)' sandbox='allow-scripts' style='\(style)' srcdoc=\"<!doctype html>\(content)\"></iframe>"
    }

    private func failure(_ request: AgentRequest) throws -> String {
        let response = try AgentIPCClient.send(request, to: workspace.agentSocketURL(for: profile.id))
        XCTAssertFalse(response.ok, "must fail")
        return response.error ?? ""
    }

    func testNestedCrossOriginFramesAreReadAndOperated() throws {
        let inner = """
        <style>body{margin:0}</style>
        <button id="deep" style="position:absolute;left:10px;top:15px;width:80px;height:30px" onclick="this.textContent='trusted '+event.isTrusted">Deep</button>
        """
        let outer = """
        <style>body{margin:0;height:2000px}</style><title>Outer</title>
        <input id="name" placeholder="Name" style="position:absolute;top:310px"><p id="echo"></p>
        \(frame(inner, style: "position:absolute;left:30px;top:400px;width:200px;height:100px"))
        <script>document.querySelector('#name').oninput = e => { document.querySelector('#echo').textContent = 'Hello ' + e.target.value; }; scrollTo(0, 300);</script>
        """
        _ = try loadFixture("<button>Main</button>" + frame(outer, style: "position:absolute;left:60px;top:80px;width:300px;height:250px;border:3px solid;padding:4px"))
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertEqual(snapshot.elements.map(\.ref), ["e1", "e2", "f1e1", "f1e2", "f2e1"], snapshot.formatted)
        XCTAssertEqual(snapshot.frames?.map(\.name), ["f1", "f2"])
        XCTAssertEqual(snapshot.frames?.map(\.element), ["e2", "f1e2"])
        XCTAssertEqual(snapshot.frames?.first?.title, "Outer")
        XCTAssertTrue(snapshot.formatted.contains("Frame f1 in [e2]"), snapshot.formatted)

        // Border and padding of the outer frame, its scroll position, and the default border of the inner one.
        let deep = try XCTUnwrap(snapshot.elements.last)
        XCTAssertEqual(deep.frame, "f2")
        XCTAssertEqual(deep.inViewport, true)
        XCTAssertEqual(try XCTUnwrap(deep.x), 60 + 3 + 4 + 30 + 2 + 50, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(deep.y), 80 + 3 + 4 + 100 + 2 + 30, accuracy: 1)
        _ = try send(AgentRequest(action: .clickXY, x: deep.x, y: deep.y))
        _ = try send(AgentRequest(action: .wait, target: "trusted true", timeoutMs: 3000))
        _ = try send(AgentRequest(action: .click, target: "f2e1"))
        _ = try send(AgentRequest(action: .wait, target: "trusted false", timeoutMs: 3000, frame: "f2"))

        XCTAssertEqual(try send(AgentRequest(action: .fill, target: "f1e1", value: "A")).message, "filled f1e1")
        _ = try send(AgentRequest(action: .type, target: "#name", value: "da", delayMs: 0))
        _ = try send(AgentRequest(action: .wait, target: "Hello Ada", timeoutMs: 3000))
        let evaluated = try send(AgentRequest(action: .eval, script: "return [safarier.text('#echo'), typeof document.querySelector('#deep')?.id];", frame: "f1"))
        XCTAssertEqual(evaluated.evalResultJSON, #"["Hello Ada","undefined"]"#)
        XCTAssertEqual(try send(AgentRequest(action: .evalPage, script: "return typeof safarier;", frame: "f1")).evalResultJSON, #""undefined""#)
    }

    func testReferenceIntoAReplacedOrRemovedFrameFailsClearly() throws {
        _ = try loadFixture(frame("<button>One</button>", id: "a", style: "width:200px;height:80px") + frame("<button>Two</button>", id: "b", style: "width:200px;height:80px"))
        _ = try send(AgentRequest(action: .snapshot))
        _ = try send(AgentRequest(action: .click, target: "f1e1"))
        _ = try evaluate("document.querySelector('#a').srcdoc = '<button>Replaced</button>'; document.querySelector('#b').remove(); return {};")
        _ = try send(AgentRequest(action: .wait, target: "Replaced", timeoutMs: 3000))
        let replaced = try failure(AgentRequest(action: .click, target: "f1e1"))
        XCTAssertTrue(replaced.contains("replaced after the snapshot"), replaced)
        let removed = try failure(AgentRequest(action: .click, target: "f2e1"))
        XCTAssertTrue(removed.contains("Frame f2 is no longer in the page"), removed)
        // The frame that is still there keeps its name.
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertEqual(snapshot.elements.last?.ref, "f1e1")
        XCTAssertEqual(snapshot.elements.last?.label, "Replaced")
    }

    func testSelectorInFramesIsNeverAGuess() throws {
        _ = try loadFixture(
            frame("<button class='x'>A</button><i id='only'>only</i>", style: "width:200px;height:80px") + frame("<button class='x'>B</button>", style: "width:200px;height:80px")
        )
        let ambiguous = try failure(AgentRequest(action: .click, target: ".x"))
        XCTAssertTrue(ambiguous.contains("f1, f2"), ambiguous)
        XCTAssertEqual(try send(AgentRequest(action: .click, target: ".x", frame: "f2")).message, "clicked .x in frame f2")
        XCTAssertEqual(try send(AgentRequest(action: .click, target: "#only")).message, "clicked #only in frame f1")
        let main = try failure(AgentRequest(action: .click, target: ".x", frame: "main"))
        XCTAssertEqual(main, "Element not found: .x")
        XCTAssertTrue(try failure(AgentRequest(action: .click, target: "f1e1", frame: "f2")).contains("not in frame f2"))
    }

    func testHiddenFramesAreLeftOutAndFramesInShadowTreesAreFound() throws {
        _ = try loadFixture("""
        \(frame("<button>Hidden</button>", style: "display:none"))
        <div id="host" style="position:absolute;left:50px;top:40px"></div>
        <script>
        const inner = document.createElement('iframe');
        inner.srcdoc = "<style>body{margin:0}</style><button style='width:60px;height:20px'>Shadow</button>";
        inner.style = 'width:180px;height:70px;border:0';
        document.querySelector('#host').attachShadow({mode: 'open'}).append(inner);
        </script>
        """)
        spin(0.3)
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertFalse(snapshot.formatted.contains("Hidden"), snapshot.formatted)
        let button = try XCTUnwrap(snapshot.elements.first { $0.label == "Shadow" }, snapshot.formatted)
        XCTAssertNotNil(button.frame)
        XCTAssertEqual(try XCTUnwrap(button.x, snapshot.formatted), 50 + 30, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(button.y), 40 + 10, accuracy: 1)
        XCTAssertEqual(try send(AgentRequest(action: .click, target: button.ref)).message, "clicked \(button.ref)")
    }

    func testRequestsForNewerAppsAreRecognized() throws {
        XCTAssertEqual(AgentRequest(action: .click, target: "e1").requiredProtocol, 1)
        XCTAssertEqual(AgentRequest(action: .click, target: "e1", frame: "f1").requiredProtocol, 2, "an older app would click in the main frame")
        XCTAssertEqual(try send(AgentRequest(action: .status)).protocolVersion, AgentRequest.currentProtocol)
        XCTAssertNoThrow(try AgentIPCClient.checkSupport(for: AgentRequest(action: .click, frame: "f1"), at: workspace.agentSocketURL(for: profile.id)))
        XCTAssertEqual(AgentRequest.unknownAction(in: Data(#"{"action":"fromTheFuture"}"#.utf8)), "fromTheFuture")
        XCTAssertNil(AgentRequest.unknownAction(in: Data(#"{"action":"click"}"#.utf8)))
        // What an app of version 1.7.0 answers.
        let old = try JSONDecoder().decode(AgentResponse.self, from: Data(#"{"ok":true,"tabs":[{"index":1,"title":"T","url":"about:blank","isActive":true}]}"#.utf8))
        XCTAssertNil(old.protocolVersion)
    }

    func testActionsNeverTouchWhatIsHidden() throws {
        let trap = "<button id='delete' onclick='document.title=\"hit\"'>Delete all</button>"
        _ = try loadFixture("""
        <button id="off" style="display:none" onclick="document.title='hit'">Off</button>
        <button class="two" style="display:none">First</button><button class="two" onclick="this.textContent='Clicked'">Second</button>
        \(frame(trap, style: "display:none"))\(frame(trap, style: "visibility:hidden"))\(frame(trap, style: "width:0;height:0;border:0"))
        \(frame(frame(trap, style: "width:90px;height:50px"), style: "visibility:hidden;width:200px;height:90px"))
        """)
        let inFrames = try failure(AgentRequest(action: .click, target: "#delete"))
        XCTAssertTrue(inFrames.contains("matches only what is hidden") && inFrames.contains("<button id=\"delete\"> \"Delete all\" in frame f1"), inFrames)
        for name in ["f1", "f2", "f3", "f5"] {
            let explicit = try failure(AgentRequest(action: .click, target: "#delete", frame: name))
            XCTAssertTrue(explicit.contains("Frame \(name) is hidden"), explicit)
            XCTAssertEqual(try send(AgentRequest(action: .eval, script: "return document.title;", frame: name)).evalResultJSON, "\"\"")
        }
        for frame in [nil, "main"] {
            let inMain = try failure(AgentRequest(action: .click, target: "#off", frame: frame))
            XCTAssertTrue(inMain.contains("hidden") && inMain.contains("<button id=\"off\"> \"Off\""), inMain)
        }
        XCTAssertFalse(try AgentIPCClient.send(AgentRequest(action: .eval, script: "safarier.click('#off');"), to: workspace.agentSocketURL(for: profile.id)).ok)
        XCTAssertEqual(try evaluate("return {title: document.title};")["title"] as? String, "Agent Fixture")
        _ = try failure(AgentRequest(action: .wait, target: "#delete", timeoutMs: 100))
        _ = try send(AgentRequest(action: .wait, target: "#delete", timeoutMs: 1000, condition: "gone"))

        _ = try send(AgentRequest(action: .click, target: ".two"))
        _ = try send(AgentRequest(action: .wait, target: "Clicked", timeoutMs: 1000))
    }

    func testFrameThatRunsNoScriptsDoesNotStopTheOthers() throws {
        _ = try loadFixture("<iframe sandbox srcdoc='<p>Static</p>' style='width:200px;height:60px'></iframe>" + frame("<button>Works</button>", style: "width:200px;height:60px"))
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertTrue(snapshot.elements.contains { $0.label == "Works" }, snapshot.formatted)
        _ = try send(AgentRequest(action: .wait, target: "Works", timeoutMs: 2000))
        _ = try send(AgentRequest(action: .wait, target: "#nowhere", timeoutMs: 2000, condition: "gone"))
    }

    func testCommandLine() throws {
        session.downloads.directory = tempRoot
        _ = try loadFixture("<input type='file'><button>Go</button>" + frame("<button>In frame</button>", style: "width:200px;height:60px"))
        setenv("SAFARIER_HOME", tempRoot.path, 1)
        defer { unsetenv("SAFARIER_HOME") }
        func agent(_ arguments: String...) -> Int32 { ManagerCLI.run(["agent", arguments[0], "AI-Space"] + arguments.dropFirst()) }
        XCTAssertEqual(agent("status"), 0)
        XCTAssertEqual(agent("snapshot", "--max-chars", "5000"), 0)
        XCTAssertEqual(agent("snapshot", "--max-chars", "5"), 64)
        XCTAssertEqual(agent("click", "button", "--frame", "f1"), 0)
        XCTAssertEqual(agent("click", "button", "--frame", "f7"), 64)
        XCTAssertEqual(agent("upload", "input", try file("cli.txt", "x")), 0)
        XCTAssertEqual(agent("upload", "input"), 64)
        XCTAssertEqual(try evaluate("return {n: document.querySelector('input').files[0]?.name};")["n"] as? String, "cli.txt")
        XCTAssertEqual(agent("wait", "Go"), 0)
        XCTAssertEqual(agent("wait", "Go", "--enabled"), 0)
        XCTAssertEqual(agent("wait", "--load"), 0)
        XCTAssertEqual(agent("wait", "--url", "agent.safarier.invalid"), 0)
        XCTAssertEqual(agent("wait", "--load", "--network-idle"), 64)
        XCTAssertEqual(agent("wait", "Go", "--load"), 64)
        XCTAssertEqual(agent("downloads"), 0)
        XCTAssertEqual(agent("downloads", "7"), 64)
        XCTAssertEqual(agent("dialog"), 0)
        XCTAssertEqual(agent("dialog", "accept"), 64)
    }

    // MARK: - Names and state

    func testAccessibleNames() throws {
        _ = try loadFixture("""
        <label for="a">Email <b>address</b><span hidden>secret</span></label><input id="a" name="mail" placeholder="ph">
        <label>Quantity <input type="number" value="3"> items</label>
        <button id="del" aria-label="Delete" aria-labelledby="del file">x</button><span id="file" style="display:none">report.pdf</span>
        <button><img alt="Search"></button><button><svg width="9" height="9"><title>Close</title></svg></button>
        <button title="Tip"></button><a href="#">Read<span> more</span></a><input type="submit">
        <input placeholder="Only placeholder"><input name="fallback"><iframe title="Payment"></iframe>
        <button aria-label="Wins">Text</button><input type="password" value="hunter2" aria-label="Password">
        """)
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertEqual(snapshot.elements.map(\.label), [
            "Email address", "Quantity items", "Delete report.pdf", "Search", "Close", "Tip", "Read more", "Submit",
            "Only placeholder", "fallback", "Payment", "Wins", "Password",
        ])
        XCTAssertFalse(snapshot.formatted.contains("hunter2"))
    }

    func testStatesAreReported() throws {
        _ = try loadFixture("""
        <input id="mixed" type="checkbox"><input type="radio" checked><div role="tab" aria-selected="true">Tab</div>
        <button aria-expanded="false">Menu</button><button aria-pressed="true">Bold</button><details open><summary>More</summary>x</details>
        <input required aria-invalid="true" readonly><fieldset disabled><button>Off</button></fieldset><div inert><button>Inert</button></div><input>
        <script>document.querySelector('#mixed').indeterminate = true;</script>
        """)
        let elements = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot).elements
        XCTAssertEqual(elements.count, 10)
        XCTAssertEqual(elements[0].mixed, true)
        XCTAssertNil(elements[0].checked)
        XCTAssertEqual(elements[1].checked, true)
        XCTAssertEqual(elements[2].selected, true)
        XCTAssertEqual(elements[2].role, "tab")
        XCTAssertEqual(elements[3].expanded, false)
        XCTAssertEqual(elements[4].pressed, true)
        XCTAssertEqual(elements[5].expanded, true)
        XCTAssertEqual([elements[6].required, elements[6].invalid, elements[6].readonly], [true, true, true])
        XCTAssertEqual(elements.map(\.disabled), [false, false, false, false, false, false, false, true, true, false])
        XCTAssertNil(elements[9].checked, "a text field has no such state")
        XCTAssertNil(elements[9].required)
    }

    func testShadowTreesAreReadAndOperated() throws {
        _ = try loadFixture("""
        <my-form><b slot="caption">Send</b></my-form>
        <script>
        const root = document.querySelector('my-form').attachShadow({mode: 'open'});
        root.innerHTML = '<input id="field" aria-label="Inner"><button id="send"><slot name="caption"></slot></button><p id="out"></p>';
        root.querySelector('#send').onclick = () => { root.querySelector('#out').textContent = 'Sent ' + root.querySelector('#field').value; };
        </script>
        """)
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertEqual(snapshot.elements.map(\.label), ["Inner", "Send"])
        _ = try send(AgentRequest(action: .fill, target: "e1", value: "a"))
        _ = try send(AgentRequest(action: .type, target: "#field", value: "bc", delayMs: 0))
        _ = try send(AgentRequest(action: .click, target: "#send"))
        _ = try send(AgentRequest(action: .wait, target: "Sent abc", timeoutMs: 3000))
    }

    func testSelectTakesTheVisibleTextAndRefusesUnknownOptions() throws {
        _ = try loadFixture("<select><option value='1'>One</option><option value='2'>Two words</option></select>")
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertEqual(snapshot.elements.first?.options, ["One", "Two words"])
        _ = try send(AgentRequest(action: .fill, target: "e1", value: "two words"))
        XCTAssertEqual(try evaluate("return {v: document.querySelector('select').value};")["v"] as? String, "2")
        let unknown = try failure(AgentRequest(action: .fill, target: "e1", value: "Three"))
        XCTAssertTrue(unknown.contains("One, Two words"), unknown)
        XCTAssertEqual(try evaluate("return {v: document.querySelector('select').value};")["v"] as? String, "2", "the choice stays")
    }

    func testSnapshotLimitKeepsElementsInView() throws {
        let far = (0..<400).map { "<button style='display:block'>Far button number \($0) with a long name</button>" }.joined()
        _ = try loadFixture("<button>First</button><p>\(String(repeating: "word ", count: 2000))</p>\(far)\(frame("<button>Pay</button>", style: "position:fixed;left:0;top:0;width:200px;height:60px"))")
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot, limit: 4000)).snapshot)
        XCTAssertLessThan(snapshot.formatted.count, 7000)
        XCTAssertTrue(snapshot.elements.contains { $0.label == "First" })
        XCTAssertTrue(snapshot.elements.contains { $0.label == "Pay" }, "a small frame is not lost to a big page")
        XCTAssertTrue(snapshot.formatted.contains("more elements are not listed"), snapshot.formatted)
        XCTAssertFalse(snapshot.elements.contains { $0.label.hasPrefix("Far button number 399") })
        XCTAssertGreaterThan(try XCTUnwrap(try send(AgentRequest(action: .snapshot, limit: 200_000)).snapshot).elements.count, 400)
        XCTAssertTrue(try failure(AgentRequest(action: .snapshot, limit: 10)).contains("size limit"))
    }

    // MARK: - Dialogs

    func testAlertOpenedByAClickIsReportedAndAnswered() throws {
        _ = try loadFixture("<button onclick=\"alert('Saved & done'); document.body.dataset.after = 'yes'\">Save</button>")
        _ = try send(AgentRequest(action: .snapshot))
        let clicked = try send(AgentRequest(action: .click, target: "e1"))
        XCTAssertEqual(clicked.dialog?.kind, "alert")
        XCTAssertEqual(clicked.dialog?.message, "Saved & done")
        XCTAssertTrue(clicked.message?.hasPrefix("clicked e1") == true, clicked.message ?? "")
        let controller = try XCTUnwrap(session.openControllers.first)
        XCTAssertNotNil(controller.pageDialog, "a person sees the normal sheet")

        XCTAssertEqual(try send(AgentRequest(action: .status)).tabs?.first?.dialog?.kind, "alert")
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertTrue(snapshot.formatted.contains("Saved & done"), snapshot.formatted)
        XCTAssertEqual(snapshot.title, "Agent Fixture")
        let blocked = try AgentIPCClient.send(AgentRequest(action: .click, target: "e1"), to: workspace.agentSocketURL(for: profile.id))
        XCTAssertFalse(blocked.ok, "nothing was clicked")
        XCTAssertEqual(blocked.dialog?.kind, "alert")

        XCTAssertEqual(try send(AgentRequest(action: .dialog, answer: "accept")).message, "accepted alert")
        XCTAssertNil(controller.pageDialog)
        XCTAssertEqual(try evaluate("return {after: document.body.dataset.after};")["after"] as? String, "yes")
        XCTAssertTrue(try failure(AgentRequest(action: .dialog, answer: "accept")).contains("No dialog is open"))
    }

    func testConfirmAndPromptAnswersReachThePage() throws {
        _ = try loadFixture("""
        <button id="c" onclick="this.dataset.r = confirm('Delete?')">C</button><button id="p" onclick="this.dataset.r = prompt('Name?', 'Bob')">P</button>
        """)
        func result(_ target: String) throws -> String? {
            try evaluate("return {r: document.querySelector('\(target)').dataset.r};")["r"] as? String
        }
        for (answer, expected) in [("dismiss", "false"), ("accept", "true")] {
            XCTAssertEqual(try send(AgentRequest(action: .click, target: "#c")).dialog?.kind, "confirm")
            _ = try send(AgentRequest(action: .dialog, answer: answer))
            XCTAssertEqual(try result("#c"), expected)
        }
        for (answer, text, expected) in [("accept", "Ann", "Ann"), ("accept", nil, "Bob"), ("dismiss", nil, "null")] as [(String, String?, String)] {
            let dialog = try XCTUnwrap(try send(AgentRequest(action: .click, target: "#p")).dialog)
            XCTAssertEqual(dialog.defaultText, "Bob")
            _ = try send(AgentRequest(action: .dialog, value: text, answer: answer))
            XCTAssertEqual(try result("#p"), expected)
        }
        // A person who answers in the window needs no agent.
        _ = try send(AgentRequest(action: .click, target: "#c"))
        XCTAssertTrue(try failure(AgentRequest(action: .dialog, value: "text", answer: "accept")).contains("only be given to accept a prompt"))
        try XCTUnwrap(session.openControllers.first?.pageDialog).buttons[0].performClick(nil)
        spin(0.3)
        XCTAssertNil(try send(AgentRequest(action: .status)).tabs?.first?.dialog)
        XCTAssertEqual(try result("#c"), "true")
    }

    func testDialogEndsAScriptAndAWait() throws {
        _ = try loadFixture("<p>Page</p>")
        let evaluated = try AgentIPCClient.send(AgentRequest(action: .eval, script: "setTimeout(() => confirm('Later'), 100); await safarier.wait(400); return 1;"), to: workspace.agentSocketURL(for: profile.id))
        XCTAssertFalse(evaluated.ok)
        XCTAssertEqual(evaluated.dialog?.message, "Later")
        let waited = try failure(AgentRequest(action: .wait, target: "#never", timeoutMs: 5000))
        XCTAssertTrue(waited.contains("Later"), waited)
        _ = try send(AgentRequest(action: .dialog, answer: "dismiss"))
        XCTAssertEqual(try send(AgentRequest(action: .eval, script: "return 2;")).evalResultJSON, "2")
    }

    func testAScriptThatNeverEndsIsGivenUp() throws {
        _ = try loadFixture("<p>Page</p>")
        let bridge = try XCTUnwrap(session.agentBridge)
        let endless = "await new Promise(() => {});"
        let given = try failure(AgentRequest(action: .eval, script: endless, timeoutMs: 300))
        XCTAssertTrue(given.contains("did not end within 0.3 seconds"), given)
        XCTAssertEqual(bridge.openRequests, 0)

        // The client gives up long before the time limit of its request, as an interrupted command does.
        XCTAssertThrowsError(try AgentIPCClient.send(
            AgentRequest(action: .eval, script: endless, timeoutMs: 60000), to: workspace.agentSocketURL(for: profile.id), timeout: 0.7
        ))
        let deadline = Date().addingTimeInterval(5)
        while bridge.openRequests > 0 && Date() < deadline { spin(0.05) }
        XCTAssertEqual(bridge.openRequests, 0, "the app must notice that nobody waits")
        XCTAssertEqual(try send(AgentRequest(action: .eval, script: "await safarier.wait(600); return 3;")).evalResultJSON, "3", "a waiting client is not taken for a lost one")
    }

    func testTimeLimitsFollowTheRequest() {
        XCTAssertEqual(AgentRequest(action: .eval, script: "").timeLimit, 15)
        XCTAssertEqual(AgentRequest(action: .eval, script: "", timeoutMs: 40000).timeLimit, 40)
        XCTAssertEqual(AgentRequest(action: .type, value: String(repeating: "a", count: 100), delayMs: 1000).timeLimit, 115)
        XCTAssertEqual(AgentRequest(action: .clickXY, delayMs: 15000).timeLimit, 30)
        XCTAssertEqual(AgentRequest(action: .wait, timeoutMs: 60000).timeLimit, 70)
        XCTAssertNil(AgentRequest(action: .status).timeLimit)
    }

    func testDialogOfABackgroundTabIsFoundWithoutItsNumber() throws {
        let front = try XCTUnwrap(session.openControllers.first)
        let back = session.openTab(in: front, url: nil, background: true)
        back.webView.loadHTMLString("<title>Back</title><script>setTimeout(() => { document.title = 'answer ' + confirm('From behind'); }, 50)</script>", baseURL: nil)
        let deadline = Date().addingTimeInterval(8)
        while back.pageQuestions.isEmpty && Date() < deadline { spin(0.05) }
        XCTAssertEqual(try send(AgentRequest(action: .status)).tabs?.map { $0.dialog?.message }, [nil, "From behind"])
        _ = try send(AgentRequest(action: .dialog, answer: "accept"))
        spin(0.3)
        XCTAssertEqual(back.webView.title, "answer true")
    }

    func testLeavingAPageWithUnsavedInputAsks() throws {
        let view = try loadFixture("<input id='i'><script>addEventListener('beforeunload', e => { e.preventDefault(); e.returnValue = 'x'; });</script>")
        _ = try send(AgentRequest(action: .click, target: "#i"))
        let next = "data:text/html,%3Ctitle%3ENext%3C%2Ftitle%3E"
        let opened = try send(AgentRequest(action: .open, url: next))
        XCTAssertEqual(opened.dialog?.kind, "beforeunload", opened.message ?? "")
        _ = try send(AgentRequest(action: .dialog, answer: "dismiss"))
        spin(0.3)
        XCTAssertEqual(view.title, "Agent Fixture")
        XCTAssertNil(session.openControllers.first?.pendingNavigationURL)
        XCTAssertEqual(try send(AgentRequest(action: .open, url: next)).dialog?.kind, "beforeunload")
        _ = try send(AgentRequest(action: .dialog, answer: "accept"))
        let deadline = Date().addingTimeInterval(8)
        while view.title != "Next" && Date() < deadline { spin(0.05) }
        XCTAssertEqual(view.title, "Next")
    }

    func testOnlyThePersonCanGrantPermissions() throws {
        let controller = try XCTUnwrap(session.openControllers.first)
        var decision: WKPermissionDecision?
        controller.webView(
            controller.webView, requestMediaCapturePermissionFor: StubSecurityOrigin.make(host: "page.example.invalid"),
            initiatedByFrame: StubOriginFrame(host: "page.example.invalid", isMainFrame: true), type: .camera
        ) { decision = $0 }
        let dialog = try XCTUnwrap(try send(AgentRequest(action: .dialog)).dialog)
        XCTAssertEqual(dialog.kind, "permission")
        XCTAssertTrue(dialog.needsPerson)
        XCTAssertTrue(try failure(AgentRequest(action: .dialog, answer: "accept")).contains("Only the person"))
        XCTAssertNil(decision)
        _ = try send(AgentRequest(action: .dialog, answer: "dismiss"))
        XCTAssertEqual(decision, .deny)
    }

    // MARK: - Uploads

    private func file(_ name: String, _ content: String) throws -> String {
        let url = tempRoot.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        return url.path
    }

    func testUploadGivesThePageExactlyTheNamedFiles() throws {
        let one = try file("one.txt", "first"), two = try file("two.txt", "second")
        let inFrame = frame("<input type='file'><script>document.querySelector('input').onchange = async e => { document.title = await e.target.files[0].text(); };</script>", style: "width:300px;height:60px")
        _ = try loadFixture("""
        <input type="file" id="single" style="display:none"><button id="pick" onclick="document.querySelector('#single').click()">Choose</button>
        <input type="file" id="many" multiple><button id="none">Nothing</button><output></output>\(inFrame)
        <script>for (const input of document.querySelectorAll('input')) input.onchange = async () => {
          const texts = await Promise.all(Array.from(input.files, async f => f.name + '=' + await f.text()));
          document.querySelector('output').textContent = input.id + ':' + texts.join(',');
        };</script>
        """)
        let snapshot = try XCTUnwrap(try send(AgentRequest(action: .snapshot)).snapshot)
        XCTAssertTrue(snapshot.formatted.contains("[e1] <input type=\"file\">"), "the hidden input can be named: \(snapshot.formatted)")
        XCTAssertNil(snapshot.elements.first?.x)

        XCTAssertEqual(try send(AgentRequest(action: .upload, target: "e1", files: [one])).message, "gave one.txt to e1")
        _ = try send(AgentRequest(action: .wait, target: "single:one.txt=first", timeoutMs: 3000))
        _ = try send(AgentRequest(action: .upload, target: "#pick", files: [two]))
        _ = try send(AgentRequest(action: .wait, target: "single:two.txt=second", timeoutMs: 3000))
        _ = try send(AgentRequest(action: .upload, target: "#many", files: [one, two]))
        _ = try send(AgentRequest(action: .wait, target: "many:one.txt=first,two.txt=second", timeoutMs: 3000))
        _ = try send(AgentRequest(action: .upload, target: "input", frame: "f1", files: [one]))
        spin(0.3)
        XCTAssertEqual(try send(AgentRequest(action: .eval, script: "return document.title;", frame: "f1")).evalResultJSON, "\"first\"")

        XCTAssertTrue(try failure(AgentRequest(action: .upload, target: "#single", files: [one, two])).contains("only one file"))
        XCTAssertTrue(try failure(AgentRequest(action: .upload, target: "#single", files: [tempRoot.path])).contains("not folders"))
        XCTAssertTrue(try failure(AgentRequest(action: .upload, target: "#single", files: [one + ".missing"])).contains("File not found"))
        XCTAssertTrue(try failure(AgentRequest(action: .upload, target: "#none", files: [one])).contains("did not open a file chooser"))
        XCTAssertNil(session.openControllers.first?.agentUpload, "a later chooser is the person's again")
    }

    func testFileChooserWithoutUploadStaysWithThePersonAndIsReported() throws {
        _ = try loadFixture("<input type='file'>")
        _ = try send(AgentRequest(action: .click, target: "input"))
        let controller = try XCTUnwrap(session.openControllers.first)
        let deadline = Date().addingTimeInterval(8)
        while controller.pageQuestions.isEmpty && Date() < deadline { spin(0.05) }
        XCTAssertEqual(try send(AgentRequest(action: .status)).tabs?.first?.dialog?.kind, "file")
        _ = try send(AgentRequest(action: .dialog, answer: "dismiss"))
        XCTAssertEqual(try evaluate("return {n: document.querySelector('input').files.length};")["n"] as? Int, 0)
    }

    // MARK: - Downloads

    func testDownloadsAreListedAndWaitedFor() throws {
        session.downloads.directory = tempRoot
        _ = try loadFixture("""
        <a id="a" download="a.txt" href="data:application/octet-stream,first">A</a> <a id="b" download="b.txt" href="data:application/octet-stream,second">B</a>
        """)
        XCTAssertEqual(try send(AgentRequest(action: .downloads)).downloads, [])
        XCTAssertTrue(try failure(AgentRequest(action: .downloads, timeoutMs: 100, waits: true)).contains("None is running"))

        for (number, name, content) in [(1, "a", "first"), (2, "b", "second")] {
            _ = try send(AgentRequest(action: .click, target: "#\(name)"))
            let download = try XCTUnwrap(try send(AgentRequest(action: .downloads, timeoutMs: 8000, waits: true)).downloads?.first)
            XCTAssertEqual(download.number, number)
            XCTAssertEqual(download.state, .finished)
            XCTAssertEqual(download.path, tempRoot.appendingPathComponent("\(name).txt").path)
            XCTAssertEqual(try String(contentsOfFile: try XCTUnwrap(download.path), encoding: .utf8), content)
        }
        XCTAssertEqual(try send(AgentRequest(action: .downloads)).downloads?.map(\.number), [1, 2])
        XCTAssertEqual(try send(AgentRequest(action: .downloads, waits: true, download: 1)).downloads?.map(\.number), [1], "by number it can be asked again")
        XCTAssertTrue(try failure(AgentRequest(action: .downloads, download: 9)).contains("no download 9"))

        let last = try XCTUnwrap(session.downloads.items.first)
        session.downloads.download(last.download, didFailWithError: URLError(.networkConnectionLost), resumeData: nil)
        let failed = try AgentIPCClient.send(AgentRequest(action: .downloads, waits: true, download: 2), to: workspace.agentSocketURL(for: profile.id))
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.downloads?.first?.state, .failed)
        XCTAssertTrue(failed.error?.contains("b.txt") == true, failed.error ?? "")
    }

    func testDownloadsCanBeLimitedToATab() throws {
        session.downloads.directory = tempRoot
        let link = { (name: String) in "<a id='a' download='\(name).txt' href='data:application/octet-stream,\(name)'>Get</a>" }
        _ = try loadFixture(link("one"))
        let second = session.openTab(in: try XCTUnwrap(session.openControllers.first), url: nil, background: true)
        second.webView.loadHTMLString("<title>Second</title>" + link("two"), baseURL: URL(string: "https://agent.safarier.invalid/"))
        let deadline = Date().addingTimeInterval(8)
        while second.webView.title != "Second" && Date() < deadline { spin(0.05) }

        _ = try send(AgentRequest(action: .click, tab: 2, target: "#a"))
        while session.downloads.items.first?.finished != true && Date() < deadline { spin(0.05) }
        let other = try failure(AgentRequest(action: .downloads, tab: 1, timeoutMs: 300, waits: true))
        XCTAssertTrue(other.contains("in tab 1"), other)
        XCTAssertEqual(try send(AgentRequest(action: .downloads, tab: 1)).downloads, [])
        XCTAssertTrue(try failure(AgentRequest(action: .downloads, tab: 1, download: 1)).contains("no download 1 in tab 1"))

        _ = try send(AgentRequest(action: .click, tab: 1, target: "#a"))
        let mine = try XCTUnwrap(try send(AgentRequest(action: .downloads, tab: 1, timeoutMs: 8000, waits: true)).downloads?.first)
        XCTAssertEqual(mine.name, "one.txt")
        XCTAssertEqual(mine.tab, 1)
        XCTAssertTrue(mine.summary.contains("tab 1"), mine.summary)
        let any = try XCTUnwrap(try send(AgentRequest(action: .downloads, timeoutMs: 8000, waits: true)).downloads?.first)
        XCTAssertEqual(any.name, "two.txt", "without a tab the whole environment counts")
        XCTAssertEqual(any.tab, 2)

        second.window.close()
        XCTAssertEqual(try send(AgentRequest(action: .downloads)).downloads?.map(\.tab), [nil, 1])
    }

    // MARK: - Waiting

    func testWaitForGoneEnabledAndAddress() throws {
        _ = try loadFixture("""
        <div class="spinner" style="display:none">Old</div><div class="spinner">Loading</div><button id="go" disabled>Go</button><fieldset disabled><input id="never"></fieldset>
        \(frame("<p id='inside'>Inside</p><script>setTimeout(() => document.querySelector('#inside').remove(), 300)</script>", style: "width:200px;height:60px"))
        """)
        _ = try send(AgentRequest(action: .wait, target: ".spinner", timeoutMs: 100))
        let still = try failure(AgentRequest(action: .wait, target: ".spinner", timeoutMs: 200, condition: "gone"))
        XCTAssertTrue(still.contains("still there"), still)
        XCTAssertTrue(still.contains("\"Agent Fixture\" https://agent.safarier.invalid/") && still.contains("text: Loading"), "says what the page looked like: \(still)")

        _ = try evaluate("setTimeout(() => { document.querySelectorAll('.spinner').forEach(e => e.remove()); document.querySelector('#go').disabled = false; location.hash = 'step-2'; }, 200); return {};")
        _ = try send(AgentRequest(action: .wait, target: ".spinner", timeoutMs: 3000, condition: "gone"))
        _ = try send(AgentRequest(action: .wait, target: "#go", timeoutMs: 3000, condition: "enabled"))
        _ = try send(AgentRequest(action: .wait, target: "https://*#step-2", timeoutMs: 3000, condition: "url"))
        _ = try send(AgentRequest(action: .wait, target: "#inside", timeoutMs: 3000, condition: "gone"))
        XCTAssertTrue(try failure(AgentRequest(action: .wait, target: "#never", timeoutMs: 100, condition: "enabled")).contains("it is disabled"))
        XCTAssertTrue(try failure(AgentRequest(action: .wait, target: "elsewhere", timeoutMs: 100, condition: "url")).contains("the address is https://agent.safarier.invalid/#step-2"))
        XCTAssertTrue(try failure(AgentRequest(action: .wait, condition: "gone")).contains("Missing target"))
        XCTAssertTrue(try failure(AgentRequest(action: .wait, target: "x", condition: "moon")).contains("Unknown condition"))

        // A reference to something that went away.
        _ = try send(AgentRequest(action: .snapshot))
        _ = try evaluate("document.querySelector('#go').remove(); return {};")
        _ = try send(AgentRequest(action: .wait, target: "e1", timeoutMs: 1000, condition: "gone"))
        XCTAssertTrue(try failure(AgentRequest(action: .wait, target: "e1", timeoutMs: 100)).contains("Stale"))
    }

    func testAddressPatterns() {
        XCTAssertTrue(AgentPage.matches("https://a.example/x?y=1", pattern: "example/x?"))
        XCTAssertTrue(AgentPage.matches("https://a.example/x?y=1", pattern: "https://*.example/*"))
        XCTAssertFalse(AgentPage.matches("https://a.example/x", pattern: "*/y*"))
        XCTAssertFalse(AgentPage.matches("https://aXexample/x", pattern: "https://a.example/*"), "a dot is a dot")
    }

    func testWaitForLoadAndQuietNetworkSeesRequestsOfScripts() throws {
        // The server answers /slow only when the test says so.
        let server = try HeldHTTPServer(page: "<title>Net</title><script>onload = () => setTimeout(() => fetch('/slow').then(r => r.text()).then(t => { document.title = t; }), 300);</script>")
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(8)
        while server.port == nil && Date() < deadline { spin(0.02) }
        _ = try send(AgentRequest(action: .snapshot))
        _ = try send(AgentRequest(action: .open, url: "http://127.0.0.1:\(try XCTUnwrap(server.port))/"))
        let loaded = try send(AgentRequest(action: .wait, timeoutMs: 8000, condition: "load"))
        XCTAssertTrue(loaded.evalResultJSON?.contains("127.0.0.1") == true, loaded.evalResultJSON ?? "")
        while !server.isHolding && Date() < deadline { spin(0.02) }
        let busy = try failure(AgentRequest(action: .wait, timeoutMs: 700, condition: "network-idle"))
        XCTAssertTrue(busy.contains("requests are still running") && busy.contains("/slow"), busy)
        server.release(body: "Answered")
        _ = try send(AgentRequest(action: .wait, timeoutMs: 8000, condition: "network-idle"))
        XCTAssertEqual(try send(AgentRequest(action: .eval, script: "return document.title;")).evalResultJSON, "\"Answered\"")
    }

}

/// Serves one page, and holds every request for `/slow` until it is released.
private final class HeldHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "safarier.test.held-http")
    private let lock = NSLock()
    private var held: [NWConnection] = []
    private var boundPort: UInt16?

    var port: UInt16? { lock.withLock { boundPort } }
    var isHolding: Bool { lock.withLock { !held.isEmpty } }

    init(page: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            let port = self.listener.port?.rawValue
            self.lock.withLock { self.boundPort = port }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                if request.hasPrefix("GET /slow ") {
                    self.lock.withLock { self.held.append(connection) }
                } else {
                    Self.answer(connection, request.hasPrefix("GET / ") ? page : "")
                }
            }
        }
        listener.start(queue: queue)
    }

    func release(body: String) {
        let connections = lock.withLock { () -> [NWConnection] in
            defer { held = [] }
            return held
        }
        for connection in connections { Self.answer(connection, body) }
    }

    func stop() { listener.cancel() }

    private static func answer(_ connection: NWConnection, _ body: String) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}

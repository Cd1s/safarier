import XCTest
import AppKit
import Network
import WebKit
import SafarierCore
@testable import SafarierWebKit
@testable import Safarier

@MainActor
final class UserScriptPromptTests: XCTestCase {
    private func alert(isLocal: Bool = false, offersAllHosts: Bool = false) -> (NSAlert, [UserScriptConnectAnswer]) {
        let request = UserScriptConnectRequest(
            scriptID: UUID(), scriptName: "Helper@1.0", host: "api.example.com", pageHost: "example.com",
            isLocal: isLocal, offersAllHosts: offersAllHosts, webView: nil
        )
        return UserScriptPrompts.connectAlert(request, profileName: "Work")
    }

    func testConnectQuestionNamesScriptHostAndPage() {
        let (question, answers) = alert()
        for text in ["Helper@1.0", "api.example.com"] { XCTAssertTrue(question.messageText.contains(text), question.messageText) }
        for text in ["Work", "example.com"] { XCTAssertTrue(question.informativeText.contains(text), question.informativeText) }
        XCTAssertEqual(answers, [.allowOnce, .allowAlways, .deny])
        XCTAssertEqual(question.buttons.count, answers.count)
        XCTAssertNotEqual(alert(isLocal: true).0.informativeText, question.informativeText)
        XCTAssertEqual(alert(offersAllHosts: true).1, [.allowOnce, .allowAlways, .allowAllHosts, .deny])
    }

    /// The question can appear while the user types into the page.
    func testReturnKeyGrantsNothing() {
        let (question, answers) = alert(offersAllHosts: true)
        for (button, answer) in zip(question.buttons, answers) {
            XCTAssertEqual(button.keyEquivalent, answer == .deny ? "\u{1b}" : "")
        }
    }

    private func candidate(replaces: SafarierUserScriptRecord? = nil) throws -> UserScriptCandidate {
        let code = """
        // ==UserScript==
        // @name Tool
        // @version 2.0
        // @match https://pages.example/*
        // @grant GM_xmlhttpRequest
        // @connect api.example
        // @require https://cdn.example/lib.js
        // @resource icon https://files.example:8443/icon.png
        // @resource page /help.html
        // ==/UserScript==
        """
        return UserScriptCandidate(
            code: code, metadata: try UserScriptParser.parse(code),
            url: try XCTUnwrap(URL(string: "https://scripts.example/tool.user.js?token=secret")), replaces: replaces
        )
    }

    func testInstallQuestionShowsWhatTheScriptMayDo() throws {
        let (question, answers) = UserScriptPrompts.installAlert(try candidate(), profileName: "Work", enabledCount: 0)
        XCTAssertTrue(question.messageText.contains("Tool") && question.messageText.contains("2.0"))
        for text in ["https://pages.example/*", "GM_xmlhttpRequest", "api.example", "https://cdn.example/lib.js", "https://scripts.example/tool.user.js", "cdn.example, files.example:8443, scripts.example"] {
            XCTAssertTrue(question.informativeText.contains(text), text)
        }
        XCTAssertFalse(question.informativeText.contains("secret"))
        XCTAssertEqual(answers, [.thisEnvironment, .allEnvironments, .cancel])
        XCTAssertEqual(question.buttons.map(\.keyEquivalent), ["", "", "\u{1b}"])
    }

    func testUpdateQuestionShowsWhatChanges() throws {
        let old = SafarierUserScriptRecord(metadata: UserScriptMetadata(name: "Tool", version: "1.0", matches: ["https://pages.example/*"], connects: ["old.example"]))
        let text = UserScriptPrompts.updateAlert(try candidate(replaces: old)).informativeText
        for part in ["1.0 → 2.0", "+ GM_xmlhttpRequest", "+ api.example", "− old.example", "+ https://cdn.example/lib.js", "+ https://files.example:8443/icon.png", "cdn.example, files.example:8443"] { XCTAssertTrue(text.contains(part), "\(part) in \(text)") }
        XCTAssertFalse(text.contains("pages.example"), "unchanged parts are not listed")
    }

    // MARK: - Installing from a link

    private func spin(_ timeout: TimeInterval = 10, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return condition()
    }

    func testScriptLinkOffersInstallation() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = "// ==UserScript==\n// @name Linked\n// @version 1\n// @match *://*/*\n// ==/UserScript=="
        let server = try ScriptServer(pages: [
            "/linked.user.js": ("text/javascript", script),
            "/frame": ("text/html", "<!doctype html><title>frame</title><iframe src='/linked.user.js'></iframe>"),
        ])
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("workspace", isDirectory: true))
        let profile = Profile(name: "install", mode: .ephemeral)
        let rules = try LocalNetworkGuard.loadBlocking(from: try XCTUnwrap(WKContentRuleListStore(url: root)))
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, extensionWorkspace: workspace, localNetworkRules: rules)
            .make(profile: profile, proxy: nil, processLanguages: [])
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: workspace)
        defer {
            for controller in session.openControllers { controller.window.close() }
            server.stop()
            try? FileManager.default.removeItem(at: root)
        }

        let link = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/linked.user.js"))
        let tab = session.openWindow(url: URL(string: "http://127.0.0.1:\(server.port)/frame"))
        XCTAssertTrue(spin { tab.webView.title == "frame" && !tab.webView.isLoading })
        XCTAssertFalse(spin(1) { tab.window.attachedSheet != nil }, "a frame must not offer a script")

        tab.openURL(link)
        XCTAssertTrue(spin { tab.window.attachedSheet != nil }, "the link offers the script")
        // On a busy machine the question appears before WebKit has taken the address back.
        XCTAssertTrue(spin { tab.webView.url != link }, "the source is not shown yet")
        XCTAssertEqual(try workspace.userScriptRecords().count, 0)
        tab.window.endSheet(try XCTUnwrap(tab.window.attachedSheet), returnCode: .alertThirdButtonReturn)
        XCTAssertTrue(spin { tab.webView.url == link && !tab.webView.isLoading }, "declining shows the source")
        XCTAssertFalse(spin(1) { tab.window.attachedSheet != nil })
        XCTAssertEqual(try workspace.userScriptRecords().count, 0)

        tab.openURL(link)
        XCTAssertTrue(spin { tab.window.attachedSheet != nil }, "opening it again asks again")
        tab.window.endSheet(try XCTUnwrap(tab.window.attachedSheet), returnCode: .alertFirstButtonReturn)
        XCTAssertTrue(spin { session.userScriptRuntime?.loadedScripts.count == 1 })
        let record = try XCTUnwrap(try workspace.userScriptRecords().first)
        XCTAssertEqual(record.name, "Linked")
        XCTAssertEqual(record.sourceURL, link.absoluteString)
        XCTAssertTrue(record.isEnabled(for: profile.id))
        XCTAssertFalse(record.enabledForAllProfiles)
        XCTAssertTrue(spin { tab.window.attachedSheet != nil }, "it says that the script is installed")
        if let sheet = tab.window.attachedSheet { tab.window.endSheet(sheet) }
    }
}

/// Fixed answers on 127.0.0.1.
private final class ScriptServer: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ScriptServer")
    private let pages: [String: (type: String, body: String)]

    init(pages: [String: (type: String, body: String)]) throws {
        self.pages = pages
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else { throw POSIXError(.EADDRNOTAVAIL) }
        self.port = port
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [pages] data, _, _, _ in
            let words = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")
            let page = words.count > 1 ? pages[String(words[1])] : nil
            let body = Data((page?.body ?? "").utf8)
            let head = "HTTP/1.1 \(page == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: \(page?.type ?? "text/plain")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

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

    /// A session whose pages come from `server`, with these scripts enabled.
    private func makeSession(root: URL, scripts: [String]) throws -> BrowserSession {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("workspace", isDirectory: true))
        let profile = Profile(name: "pages", mode: .ephemeral)
        for script in scripts { try workspace.enableUserScript(workspace.importUserScript(code: script).record.id, for: profile.id) }
        let rules = try LocalNetworkGuard.loadBlocking(from: try XCTUnwrap(WKContentRuleListStore(url: root)))
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, extensionWorkspace: workspace, localNetworkRules: rules)
            .make(profile: profile, proxy: nil, processLanguages: [])
        return BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: workspace)
    }

    func testCommandsDownloadsAndTabsInTheBrowser() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-pages-\(UUID().uuidString)", isDirectory: true)
        let script = """
        // ==UserScript==
        // @name Pages
        // @version 1
        // @match http://127.0.0.1/start
        // @grant GM_registerMenuCommand
        // @grant GM_download
        // ==/UserScript==
        GM_registerMenuCommand('Save the file', () => GM_download({
          url: '/file.txt', name: '../.saved.txt', onload: () => { document.title = 'saved'; }, onerror: e => { document.title = 'failed ' + e.details; }
        }), { title: 'Tip' });
        """
        let server = try ScriptServer(pages: [
            "/start": ("text/html", "<!doctype html><title>start</title>"), "/other": ("text/html", "<!doctype html><title>other</title>"),
            "/file.txt": ("text/plain", "file content"),
        ])
        let session = try makeSession(root: root, scripts: [script])
        let folder = root.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        session.downloads.directory = folder
        defer {
            for controller in session.openControllers { controller.window.close() }
            server.stop()
            try? FileManager.default.removeItem(at: root)
        }
        let tab = session.openWindow(url: URL(string: "http://127.0.0.1:\(server.port)/start"))
        let runtime = try XCTUnwrap(session.userScriptRuntime)
        XCTAssertTrue(spin { runtime.menuItems(in: tab.webView).count == 1 }, "the command is registered")

        let panel = UserScriptsPopoverController(windowController: tab)
        _ = panel.view
        func buttons(in view: NSView) -> [NSButton] { view.subviews.flatMap { ([$0 as? NSButton].compactMap { $0 }) + buttons(in: $0) } }
        let button = try XCTUnwrap(buttons(in: panel.view).first { $0.title == "Save the file" }, "the panel shows the command")
        XCTAssertEqual(button.toolTip, "Tip")
        // Only the command itself: closing the panel needs the real popover.
        runtime.run(try XCTUnwrap(runtime.menuItems(in: tab.webView).first))
        XCTAssertTrue(spin { tab.webView.title == "saved" }, "\(String(describing: tab.webView.title))")
        let item = try XCTUnwrap(session.downloads.items.first)
        XCTAssertEqual(item.number, 1, "agents can name a script's download")
        XCTAssertTrue(item.finished && item.tab === tab, "and know its tab")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files, ["-.saved.txt"], "no other folder and no hidden file")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("-.saved.txt"), encoding: .utf8), "file content")

        // An agent may refuse for the person. The second button of this question means "always allow".
        var answer: UserScriptConnectAnswer?
        let question = UserScriptConnectRequest(
            scriptID: UUID(), scriptName: "Pages@1", host: "api.example", pageHost: nil, isLocal: false, offersAllHosts: false, webView: tab.webView
        )
        runtime.onConnectRequest?(question) { answer = $0 }
        XCTAssertEqual(tab.pageQuestions.map(\.kind), [.permission])
        tab.pageQuestions.first?.answer(false, nil)
        XCTAssertTrue(spin { answer != nil && tab.pageQuestions.isEmpty })
        XCTAssertEqual(answer, .dismissed)

        // Tabs: where they go, which one is selected, and where closing leads.
        let last = session.openTab(in: tab, url: nil, background: true)
        let other = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/other"))
        let source = try XCTUnwrap(tab.webView.url)
        func open(active: Bool, _ position: UserScriptTabRequest.Position, parent: Bool = false) throws -> BrowserWindowController {
            let view = try XCTUnwrap(session.openTab(for: UserScriptTabRequest(url: other, isActive: active, position: position, returnsToParent: parent, source: source, webView: tab.webView)))
            return try XCTUnwrap(session.openControllers.first { $0.webView === view })
        }
        let atEnd = try open(active: false, .end)
        let next = try open(active: false, .afterCurrent)
        let child = try open(active: true, .index(3), parent: true)
        let group = try XCTUnwrap(tab.window.tabGroup)
        XCTAssertEqual(group.windows.map(ObjectIdentifier.init), [tab, next, last, child, atEnd].map { ObjectIdentifier($0.window) })
        XCTAssertTrue(group.selectedWindow === child.window)
        child.window.close()
        XCTAssertTrue(spin { group.selectedWindow === tab.window }, "closing the child returns to its parent")

        let elsewhere = UserScriptTabRequest(url: other, isActive: true, position: .end, returnsToParent: false, source: try XCTUnwrap(URL(string: "https://public.example/")), webView: tab.webView)
        let count = session.openControllers.count
        XCTAssertNil(session.openTab(for: elsewhere), "a public page cannot open a local address")
        XCTAssertEqual(session.openControllers.count, count, "and leaves no empty tab")
    }

    func testDownloadNames() {
        for (name, expected) in ["a.txt": "a.txt", "dir/a.txt": "dir-a.txt", "../../x": "-..-x", ".hidden": "hidden", "a\u{0}b\nc": "abc", "": nil, "..": nil] as [String: String?] {
            XCTAssertEqual(DownloadsController.fileName(name), expected, name)
        }
    }

    func testNotificationsSayWhoSentThem() {
        let note = UserScriptNotification(id: "x", scriptName: "Tool", title: "Your bank", text: "Hello", isSilent: true)
        let content = UserScriptNotifications.content(note, environmentName: "Work")
        XCTAssertEqual([content.title, content.body], ["Your bank", "Hello"])
        XCTAssertTrue(content.subtitle.contains("Tool") && content.subtitle.contains("Work"), content.subtitle)
        XCTAssertNil(content.sound)
        var event: UserScriptNotificationEvent?
        UserScriptNotifications(environmentName: "Work").post(note) { event = $0 }
        XCTAssertEqual(event, .refused, "without an app bundle there are no notifications, and no crash")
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
        XCTAssertEqual(tab.webView.title, "frame", "the source is not shown yet")
        // WebKit takes the refused address back on its own time, which can be after the question appeared.
        XCTAssertTrue(spin { tab.webView.url != link })
        XCTAssertEqual(try workspace.userScriptRecords().count, 0)
        XCTAssertEqual(tab.pageQuestions.map(\.kind), [.permission], "agents are told, and only a person can agree")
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

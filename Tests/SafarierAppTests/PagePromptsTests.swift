import AppKit
import WebKit
import XCTest
import SafarierCore
@testable import Safarier

/// Pages that keep asking: dialogs, other apps, camera, logins and pop-ups.
@MainActor
final class PagePromptsTests: XCTestCase {
    private typealias Controller = BrowserWindowController

    private var session: BrowserSession!
    private var server: LoopbackHTTPServer?

    override func setUp() async throws {
        _ = NSApplication.shared
        session = try BrowserFixesTests.makeSession(Profile(name: "prompts", mode: .ephemeral))
    }

    override func tearDown() async throws {
        for controller in session.openControllers { controller.window.close() }
        session = nil
        server?.stop()
        server = nil
    }

    // MARK: - Rules

    func testRefusalLastsUntilTheUserActs() {
        var prompts = PagePrompts()
        prompts.refuse(.externalApp)
        XCTAssertTrue(prompts.isRefused(.externalApp))
        XCTAssertFalse(prompts.isRefused(.mediaCapture))
        prompts.pageCommitted()
        XCTAssertTrue(prompts.isRefused(.externalApp), "a page cannot lift the block by navigating")
        prompts.userInteracted()
        XCTAssertFalse(prompts.isRefused(.externalApp))
    }

    func testBlockedDialogsReturnOnlyOnAPageTheUserWentTo() {
        var prompts = PagePrompts()
        prompts.dialogShown()
        XCTAssertFalse(prompts.offersToBlockDialogs)
        prompts.dialogShown()
        XCTAssertTrue(prompts.offersToBlockDialogs)
        prompts.blockDialogs()
        prompts.pageCommitted()
        XCTAssertTrue(prompts.dialogsBlocked, "reloading itself does not help the page")
        prompts.userInteracted()
        XCTAssertTrue(prompts.dialogsBlocked, "a click in the same page does not bring the dialogs back")
        prompts.pageCommitted()
        XCTAssertFalse(prompts.dialogsBlocked)

        prompts.blockDialogs()
        prompts.userLoadedPage()
        XCTAssertFalse(prompts.dialogsBlocked)
    }

    func testInteractionIsRecentForAFewSeconds() {
        var prompts = PagePrompts()
        let now = Date()
        XCTAssertFalse(prompts.hasRecentInteraction(now: now))
        prompts.userInteracted(at: now)
        XCTAssertTrue(prompts.hasRecentInteraction(now: now.addingTimeInterval(1)))
        XCTAssertFalse(prompts.hasRecentInteraction(now: now.addingTimeInterval(PagePrompts.recentInteractionInterval)))
    }

    // MARK: - Text

    func testPromptTextCannotHideWhoIsAsking() throws {
        let long = "accounts.bank.example." + String(repeating: "a", count: 180) + ".evil.example"
        XCTAssertTrue(PromptText.host(long).hasSuffix(".evil.example"))
        XCTAssertLessThanOrEqual(PromptText.host(long).count, 60)
        XCTAssertEqual(PromptText.host("a\u{202E}b\u{200B}\nc.example"), "abc.example")

        XCTAssertEqual(PromptText.message("one\ntwo"), "one\ntwo")
        XCTAssertEqual(PromptText.message(String(repeating: "x\n", count: 500)).split(separator: "\n").count, 20)
        XCTAssertLessThanOrEqual(PromptText.message(String(repeating: "x", count: 100_000)).count, 1001)
        XCTAssertLessThanOrEqual(PromptText.message("x" + String(repeating: "\u{0301}", count: 100_000)).unicodeScalars.count, 1001)
    }

    func testOriginShowsWhatDiffersFromAnOrdinarySite() {
        XCTAssertEqual(PromptText.origin(scheme: "https", host: "a.example", port: 0), "a.example")
        XCTAssertEqual(PromptText.origin(URL(string: "https://a.example:443/x")), "a.example")
        XCTAssertEqual(PromptText.origin(scheme: "https", host: "a.example", port: 8443), "a.example:8443")
        XCTAssertEqual(PromptText.origin(scheme: "http", host: "a.example", port: 80), "http://a.example")
        XCTAssertEqual(PromptText.origin(URL(string: "http://[::1]:8080/")), "http://[::1]:8080")
        XCTAssertEqual(PromptText.origin(URL(string: "about:blank")), "")
        let long = PromptText.origin(scheme: "http", host: String(repeating: "a", count: 200) + ".evil.example", port: 81)
        XCTAssertTrue(long.hasPrefix("http://\u{2026}") && long.hasSuffix(".evil.example:81"), long)
    }

    func testExternalAddressShowsTargetWithoutSecrets() throws {
        func address(_ text: String) throws -> String { PromptText.externalAddress(try XCTUnwrap(URL(string: text))) }
        XCTAssertEqual(try address("claude://user:pw@example.invalid/magic?code=1#2"), "claude://example.invalid/…")
        XCTAssertEqual(try address("mailto:user@example.invalid?subject=hi"), "mailto:user@example.invalid")
        XCTAssertEqual(try address("otherapp:token-123"), "otherapp:…")
        XCTAssertFalse(try address("claude://a%E2%80%AEb.invalid/").unicodeScalars.contains("\u{202E}"))
        let scheme = "call-support-now-" + String(repeating: "a", count: 200)
        XCTAssertLessThanOrEqual(try address(scheme + ":x").count, 40)

        let target = Controller.ExternalAppTarget(appURL: URL(fileURLWithPath: "/Applications/Other.app"), displayName: "Other")
        let url = try XCTUnwrap(URL(string: "otherapp://open.example.invalid/secret"))
        let fromPage = Controller.makeExternalAppAlert(url: url, sourceHost: "page.example.invalid", target: target)
        XCTAssertTrue(fromPage.informativeText.contains("otherapp://open.example.invalid/…"), fromPage.informativeText)
        XCTAssertEqual(fromPage.buttons.first?.keyEquivalent, "", "Return typed into the page must not open the app")
        XCTAssertEqual(Controller.makeExternalAppAlert(url: url, sourceHost: nil, target: target).buttons.first?.keyEquivalent, "\r")
    }

    func testDownloadNamesAreSafe() {
        XCTAssertEqual(DownloadsController.safeName("report 1.pdf"), "report 1.pdf")
        XCTAssertEqual(DownloadsController.safeName("../../.zshrc"), "-..-.zshrc")
        XCTAssertEqual(DownloadsController.safeName(".zshrc"), "zshrc")
        XCTAssertEqual(DownloadsController.safeName("photo\u{202E}gpj.app"), "photogpj.app")
        for empty in ["", "..", " . "] { XCTAssertEqual(DownloadsController.safeName(empty), "download") }
        let long = DownloadsController.safeName(String(repeating: "\u{6587}", count: 300) + ".pdf")
        XCTAssertTrue(long.hasSuffix("\u{6587}.pdf"), long)
        XCTAssertLessThanOrEqual(long.utf8.count, 200)
        XCTAssertLessThanOrEqual(DownloadsController.safeName("a." + String(repeating: "b", count: 500)).utf8.count, 200)
    }

    // MARK: - Dialogs

    func testRepeatedAlertsCanBeStopped() throws {
        let controller = try open("""
        <script>setTimeout(() => { for (let i = 0; i < 6; i++) alert('number ' + i); document.title = 'done ' + confirm('last'); }, 50);</script>
        """)
        let first = try XCTUnwrap(nextDialog(controller, after: nil))
        XCTAssertTrue(first.messageText.contains("127.0.0.1"))
        XCTAssertEqual(first.informativeText, "number 0")
        XCTAssertFalse(first.showsSuppressionButton)
        first.buttons[0].performClick(nil)

        let second = try XCTUnwrap(nextDialog(controller, after: first))
        XCTAssertEqual(second.informativeText, "number 1")
        XCTAssertTrue(second.showsSuppressionButton)
        second.suppressionButton?.state = .on
        second.buttons[0].performClick(nil)

        XCTAssertTrue(spin { controller.webView.title == "done false" }, "the page goes on without the user: \(controller.webView.title ?? "")")
        XCTAssertNil(controller.pageDialog)
        XCTAssertNil(controller.window.attachedSheet)
    }

    func testClosingTheTabAnswersAnOpenQuestion() throws {
        let controller = session.openWindow(url: nil)
        var answer: URLSession.AuthChallengeDisposition?
        controller.webView(controller.webView, didReceive: loginChallenge()) { disposition, _ in answer = disposition }
        XCTAssertNotNil(controller.pageDialog)
        controller.window.close()
        XCTAssertTrue(spin { answer != nil }, "WebKit raises an exception for a question without an answer")
        XCTAssertEqual(answer, .cancelAuthenticationChallenge)
    }

    func testCancelledLoginIsNotAskedAgainByThePage() throws {
        let controller = session.openWindow(url: nil)
        var answers: [URLSession.AuthChallengeDisposition] = []
        func challenge() { controller.webView(controller.webView, didReceive: loginChallenge()) { disposition, _ in answers.append(disposition) } }
        challenge()
        let dialog = try XCTUnwrap(controller.pageDialog)
        XCTAssertLessThan(dialog.informativeText.count, 300, "the realm comes from the server")
        dialog.buttons[1].performClick(nil)
        XCTAssertTrue(spin { answers.count == 1 })
        challenge()
        XCTAssertEqual(answers, [.cancelAuthenticationChallenge, .cancelAuthenticationChallenge])
        XCTAssertNil(controller.pageDialog)
        controller.webView.onUserInteraction?()
        challenge()
        XCTAssertNotNil(controller.pageDialog)
    }

    // MARK: - Camera and microphone

    func testCameraPromptNamesTheFrameAndRemembersARefusal() throws {
        let controller = try open("<title>page</title>")
        var decisions: [WKPermissionDecision] = []
        func ask() {
            controller.webView(
                controller.webView, requestMediaCapturePermissionFor: StubSecurityOrigin.make(host: "page.example.invalid"),
                initiatedByFrame: StubOriginFrame(host: "frame.example.invalid", isMainFrame: false), type: .camera
            ) { decisions.append($0) }
        }
        ask()
        let dialog = try XCTUnwrap(controller.pageDialog)
        XCTAssertTrue(dialog.messageText.contains("frame.example.invalid"), dialog.messageText)
        XCTAssertTrue(dialog.informativeText.contains("127.0.0.1"), "names the page around the frame: \(dialog.informativeText)")
        XCTAssertEqual(dialog.buttons[0].keyEquivalent, "")
        dialog.buttons[1].performClick(nil)
        XCTAssertTrue(spin { decisions.count == 1 })
        ask()
        XCTAssertEqual(decisions, [.deny, .deny])
        XCTAssertNil(controller.pageDialog)
    }

    // MARK: - Other apps

    func testPageCannotAskAgainAfterARefusal() throws {
        let controller = try open("<script>setInterval(() => { location.href = 'otherapp://example.invalid/x'; }, 100);</script>", handlesApps: false)
        XCTAssertTrue(spin { self.asked == 1 })
        spin(1)
        XCTAssertEqual(asked, 1, "every further request of the page is ignored")
        try clickPage(controller)
        XCTAssertTrue(spin { self.asked == 2 }, "after a click the page may ask once more")
        spin(1)
        XCTAssertEqual(asked, 2)
    }

    func testFrameNeedsAUserActionToOpenAnApp() throws {
        let controller = try open(
            "<iframe src='/frame'></iframe>",
            frame: "<script>setInterval(() => { location.href = 'otherapp://example.invalid/x'; }, 100);</script>",
            handlesApps: true
        )
        spin(1.5)
        XCTAssertEqual(asked, 0)
        try clickPage(controller)
        XCTAssertTrue(spin { self.asked > 0 })
    }

    func testBackgroundTabWaitsBeforeAsking() throws {
        let front = session.openWindow(url: nil)
        let back = session.openTab(in: front, url: nil, background: true)
        watch(back, allows: false)
        let url = try XCTUnwrap(URL(string: "otherapp://example.invalid/x"))
        back.handlePageExternalAppURL(url, sourceHost: "example.invalid", isSubframe: false, fromSubframe: false)
        spin(0.3)
        XCTAssertEqual(asked, 0)
        XCTAssertTrue(front.window.tabGroup?.selectedWindow === front.window, "the user stays in the tab they are using")

        back.window.makeKeyAndOrderFront(nil)
        spin(0.3)
        if asked == 0 { back.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: back.window)) }
        XCTAssertEqual(asked, 1)
    }

    func testAddressBarStillOpensAppsAfterARefusal() throws {
        let controller = session.openWindow(url: nil)
        watch(controller, allows: false)
        let url = try XCTUnwrap(URL(string: "otherapp://example.invalid/x"))
        controller.handlePageExternalAppURL(url, sourceHost: "example.invalid", isSubframe: false, fromSubframe: false)
        controller.handlePageExternalAppURL(url, sourceHost: "example.invalid", isSubframe: false, fromSubframe: false)
        XCTAssertEqual(asked, 1)
        controller.openURL(url)
        XCTAssertEqual(asked, 2)
    }

    // MARK: - Pop-ups

    func testPageCannotOpenWindowsWithoutAClick() throws {
        let controller = try open("<script>document.title = String(window.open('about:blank') === null);</script>")
        XCTAssertTrue(spin { controller.webView.title == "true" }, controller.webView.title ?? "")
        XCTAssertEqual(session.openControllers.count, 1)
    }

    // MARK: - Helpers

    private var asked = 0

    private func watch(_ controller: Controller, allows: Bool) {
        controller.externalAppResolver = { _ in .init(appURL: URL(fileURLWithPath: "/Applications/Other.app"), displayName: "Other") }
        controller.externalAppOpener = { _, _ in }
        controller.externalAppConfirmationPresenter = { [weak self] _, _, _, completion in
            self?.asked += 1
            completion(allows)
        }
    }

    private func open(_ body: String, frame: String = "", handlesApps allows: Bool? = nil) throws -> Controller {
        let headers = ["Content-Type": "text/html; charset=utf-8"]
        let server = try LoopbackHTTPServer(routes: [
            "/": .init(status: 200, headers: headers, body: "<!doctype html>" + body),
            "/frame": .init(status: 200, headers: headers, body: "<!doctype html>" + frame),
        ])
        self.server = server
        XCTAssertTrue(spin { server.port != nil })
        let controller = session.openWindow(url: nil)
        if let allows { watch(controller, allows: allows) }
        controller.openURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(server.port))/")))
        XCTAssertTrue(spin { controller.webView.url?.host == "127.0.0.1" && controller.webView.backForwardList.currentItem != nil })
        return controller
    }

    /// Goes through the web view's own event methods, as a real click does.
    private func clickPage(_ controller: Controller) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 300, y: 20), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: controller.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { controller.webView.mouseDown(with: event) } else { controller.webView.mouseUp(with: event) }
        }
    }

    private func nextDialog(_ controller: Controller, after previous: NSAlert?) -> NSAlert? {
        spin { controller.pageDialog != nil && controller.pageDialog !== previous }
        return controller.pageDialog
    }

    private func loginChallenge() -> URLAuthenticationChallenge {
        final class Sender: NSObject, URLAuthenticationChallengeSender {
            func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
            func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
            func cancel(_ challenge: URLAuthenticationChallenge) {}
        }
        let space = URLProtectionSpace(
            host: "login.example.invalid", port: 443, protocol: "https", realm: String(repeating: "r", count: 5000),
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic
        )
        return URLAuthenticationChallenge(
            protectionSpace: space, proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender()
        )
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @discardableResult
    private func spin(timeout: TimeInterval = 10, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { spin(0.05) }
        return condition()
    }
}

import AppKit
import SwiftUI
import XCTest
import SafarierCore
@testable import Safarier

/// Search in the manager and the quick switcher: what is searched, when the index is rebuilt, the keys, and how a
/// browser window reaches the switcher. The matching itself is covered by `ProfileSearchTests`.
@MainActor
final class QuickSwitcherTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("quick-switcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: - What is searched

    func testSearchCoversExitsUpstreamsAndAddresses() throws {
        let node = SubscriptionNode(name: "Tokyo 01", type: .socks, server: "node.example", serverPort: 1080)
        let subscription = Subscription(name: "Airport", url: URL(string: "https://sub.example/x")!, nodes: [node])
        try workspace.subscriptions.insert(subscription)
        let entry = ProxySettings(name: "Entry hop", kind: .socks5, host: "10.0.0.1", port: 1080)
        try workspace.proxies.insert(entry)
        let exit = ProxySettings(name: "Final exit", kind: .socks5, host: "exit.example", port: 1080, username: "secretuser", upstream: .proxy(entry.id))
        try workspace.proxies.insert(exit)

        let proxied = Profile(name: "A", mode: .persistent, proxyID: exit.id)
        let bound = Profile(name: "B", mode: .persistent, startURL: URL(string: "https://seller.example/login")!,
                            subscriptionID: subscription.id, nodeName: "Tokyo 01")
        try workspace.profiles.insert(proxied)
        try workspace.profiles.insert(bound)
        let model = ManagerModel(workspace: workspace)

        for query in ["final", "exit.example", "entry hop"] {
            XCTAssertEqual(model.profiles(matching: query).map(\.id), [proxied.id], query)
        }
        for query in ["tokyo", "airport", "seller.example", "airport 01"] {
            XCTAssertEqual(model.profiles(matching: query).map(\.id), [bound.id], query)
        }
        XCTAssertEqual(model.profiles(matching: "secretuser").count, 0, "user names of proxies are not shown in results")
        XCTAssertEqual(model.searchProfiles("tokyo").first?.match.otherMatches.map(\.field), [.node])
    }

    func testIndexIsRebuiltOnlyWhenDataChanges() throws {
        var proxy = ProxySettings(name: "old exit", kind: .socks5, host: "p.example", port: 1080)
        try workspace.proxies.insert(proxy)
        let profile = Profile(name: "支付宝", mode: .persistent, proxyID: proxy.id)
        try workspace.profiles.insert(profile)
        let model = ManagerModel(workspace: workspace)

        for query in ["z", "zf", "zfb", "zfb", ""] {
            XCTAssertEqual(model.profiles(matching: query).map(\.id), [profile.id], query)
        }
        model.reload()
        _ = model.profiles(matching: "zfb")
        XCTAssertEqual(model.profileSearchCache.buildCount, 1, "typing and reloading unchanged data reuse the index")

        proxy.name = "new exit"
        try workspace.proxies.update(proxy)
        model.reload()
        XCTAssertEqual(model.profiles(matching: "new").map(\.id), [profile.id])
        XCTAssertEqual(model.profiles(matching: "old").map(\.id), [])
        XCTAssertEqual(model.profileSearchCache.buildCount, 2)

        var renamed = profile
        renamed.name = "微信"
        try workspace.profiles.update(renamed)
        model.reload()
        XCTAssertEqual(model.profiles(matching: "zfb").map(\.id), [])
        XCTAssertEqual(model.profiles(matching: "weixin").map(\.id), [profile.id])
    }

    func testOpenEnvironmentsComeFirstInSwitcher() throws {
        for name in ["a", "b", "c", "d"] { try workspace.profiles.insert(Profile(name: name, mode: .persistent)) }
        let hits = ManagerModel(workspace: workspace).searchProfiles("")
        let open = Set([hits[1].id, hits[3].id])
        XCTAssertEqual(ManagerModel.openFirst(hits) { open.contains($0) }.map(\.id), [hits[1].id, hits[3].id, hits[0].id, hits[2].id])
    }

    // MARK: - Keys

    func testArrowKeysStopAtTheEnds() {
        let ids = [UUID(), UUID(), UUID()]
        XCTAssertEqual(ResultNavigation.neighbor(of: ids[0], in: ids, offset: 1), ids[1])
        XCTAssertEqual(ResultNavigation.neighbor(of: ids[2], in: ids, offset: 1), ids[2])
        XCTAssertEqual(ResultNavigation.neighbor(of: ids[0], in: ids, offset: -1), ids[0])
        XCTAssertEqual(ResultNavigation.neighbor(of: nil, in: ids, offset: 1), ids[0])
        XCTAssertEqual(ResultNavigation.neighbor(of: UUID(), in: ids, offset: -1), ids[2])
        XCTAssertNil(ResultNavigation.neighbor(of: ids[0], in: [], offset: 1))
    }

    func testReturnOpensSelectionOrBestMatch() {
        let ids = [UUID(), UUID()]
        XCTAssertEqual(ResultNavigation.target(selected: ids[1], in: ids), ids[1])
        XCTAssertEqual(ResultNavigation.target(selected: UUID(), in: ids), ids[0])
        XCTAssertEqual(ResultNavigation.target(selected: nil, in: ids), ids[0])
        XCTAssertNil(ResultNavigation.target(selected: ids[0], in: []))
    }

    private struct Harness: View {
        final class Record: ObservableObject {
            @Published var text = ""
            @Published var wantsFocus = true
            var commands: [ProfileSearchField.Command] = []
        }

        @ObservedObject var record: Record

        var body: some View {
            ProfileSearchField(text: $record.text, prompt: "p", wantsFocus: record.wantsFocus,
                               onFocused: { record.wantsFocus = false }) {
                record.commands.append($0)
                return $0 != .cancel
            }
        }
    }

    private func firstSearchField(in view: NSView) -> NSSearchField? {
        if let field = view as? NSSearchField { return field }
        return view.subviews.lazy.compactMap { self.firstSearchField(in: $0) }.first
    }

    func testFieldTakesFocusAndForwardsKeys() throws {
        _ = NSApplication.shared
        let record = Harness.Record()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: Harness(record: record))
        window.contentView = host
        window.orderFront(nil)
        spin(until: { !record.wantsFocus })

        let field = try XCTUnwrap(firstSearchField(in: host))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "⌘F has to put the cursor into the field")
        editor.insertText("支付", replacementRange: NSRange(location: NSNotFound, length: 0))
        spin(until: { record.text == "支付" })
        XCTAssertEqual(record.text, "支付")

        let coordinator = try XCTUnwrap(field.delegate as? ProfileSearchField.Coordinator)
        let handled = [#selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertNewline(_:))]
        for selector in handled {
            XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: selector))
        }
        XCTAssertFalse(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))))
        XCTAssertEqual(record.commands, [.next, .previous, .open, .cancel])

        record.text = ""
        spin(until: { field.stringValue.isEmpty })
        XCTAssertEqual(field.stringValue, "", "Esc clears the field through the binding")
    }

    func testHighlightKeepsTextAndMarksRanges() {
        let text = "我的支付宝"
        let range = text.index(text.startIndex, offsetBy: 2)..<text.endIndex
        let attributed = SearchHighlight.attributed(text, ranges: [range])
        XCTAssertEqual(String(attributed.characters), text)
        let marked = attributed.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        XCTAssertEqual(marked.map { String(attributed.characters[$0.range]) }, ["支付宝"])
        XCTAssertEqual(String(SearchHighlight.attributed(text, ranges: []).characters), text)
    }

    /// The hint is longer than the sidebar is wide. Sidebar lists set a limit of one line, as this does.
    func testEmptyResultHintWraps() {
        func height(width: CGFloat) -> CGFloat {
            let view = NoSearchResults(query: "qqq").frame(width: width, alignment: .leading).lineLimit(1)
            return NSHostingView(rootView: view).fittingSize.height
        }
        XCTAssertGreaterThan(height(width: 200), height(width: 2000) + 10)
    }

    // MARK: - From the browser

    private func launcherEnvironment(
        pid: Int32?, woken: @escaping () -> Void, requested: @escaping (String, Int32, Int32) -> Void,
        opened: @escaping ([String: String]) -> Void, isReady: @escaping () -> Bool = { true },
        retryLater: @escaping (@escaping @MainActor () -> Void) -> Void = { _ in XCTFail("nothing to wait for") }
    ) -> ManagerLauncher.Environment {
        ManagerLauncher.Environment(
            managerPID: { pid },
            isProcessAlive: { _ in true },
            postWakeupNotification: { _ in woken() },
            activateProcess: { _ in woken(); return true },
            bundleURL: { URL(fileURLWithPath: "/Applications/Safarier.app") },
            executableURL: { URL(fileURLWithPath: "/tmp/Safarier") },
            // A Runner started by a manager that was itself started for the switcher.
            processEnvironment: { [ManagerLauncher.quickSwitcherEnvironmentKey: "77", "SAFARIER_HOME": "/tmp/home", "TZ": "UTC"] },
            openAppBundle: { _, environment in opened(environment) },
            spawnExecutable: { _, _ in XCTFail("not in an app bundle") },
            requestQuickSwitcher: { requested($0, $1, $2) },
            isManagerReady: { _ in isReady() },
            retryLater: retryLater
        )
    }

    func testBrowserAsksRunningManagerForSwitcherOnly() {
        var requests: [String] = []
        let environment = launcherEnvironment(
            pid: 42, woken: { XCTFail("would bring up the main window") },
            requested: { scope, pid, requester in requests.append("\(pid) \(scope) \(requester)") },
            opened: { _ in XCTFail("already running") }
        )
        XCTAssertEqual(ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher, environment: environment),
                       .wokeRunningManager(pid: 42))
        XCTAssertEqual(requests, ["42 \(workspace.managerWakeupScope) \(getpid())"])
    }

    /// The manager holds its lock long before it listens; a request sent then would be lost.
    func testRequestWaitsForManagerThatIsStarting() {
        var isReady = false
        var requests = 0
        var wakeups = 0
        var retry: (@MainActor () -> Void)?
        let environment = launcherEnvironment(
            pid: 42, woken: { wakeups += 1 }, requested: { _, _, _ in requests += 1 },
            opened: { _ in XCTFail("already running") }, isReady: { isReady }, retryLater: { retry = $0 }
        )
        func request() -> ManagerLauncher.ActionResult {
            ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher, environment: environment)
        }
        XCTAssertEqual(request(), .requestPending)
        retry?()
        XCTAssertEqual(requests, 0)
        isReady = true
        XCTAssertEqual(request(), .requestPending, "a second press must not close the switcher again")
        XCTAssertEqual(requests, 0)
        retry?()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(request(), .wokeRunningManager(pid: 42))
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(wakeups, 0)
    }

    func testRequestFallsBackToMainWindowWhenManagerNeverGetsReady() {
        var wakeups = 0
        var retry: (@MainActor () -> Void)?
        let environment = launcherEnvironment(
            pid: 42, woken: { wakeups += 1 }, requested: { _, _, _ in XCTFail("not ready") },
            opened: { _ in XCTFail("already running") }, isReady: { false }, retryLater: { retry = $0 }
        )
        ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher, environment: environment)
        var rounds = 0
        while let next = retry, rounds < 1000 {
            retry = nil
            rounds += 1
            next()
        }
        XCTAssertLessThan(rounds, 1000)
        XCTAssertEqual(wakeups, 2, "notification and activation, once")
    }

    /// Started for the switcher, but another manager was faster and is itself still starting.
    func testSecondManagerPassesRequestOn() {
        var pauses = 0
        var requesters: [Int32] = []
        let environment = launcherEnvironment(
            pid: 42, woken: { XCTFail("not the main window") }, requested: { _, _, requester in requesters.append(requester) },
            opened: { _ in XCTFail("already running") }, isReady: { pauses == 3 }
        )
        XCTAssertTrue(ManagerLauncher.passOnQuickSwitcherRequest(workspace: workspace, environment: environment, pause: { pauses += 1 }))
        XCTAssertEqual(requesters, [77], "the browser that asked, not this process")
    }

    func testFocusReturnsToTheProcessThatAsked() throws {
        _ = NSApplication.shared
        let other = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier > 0 && $0.processIdentifier != getpid()
                && $0.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier
        })
        let delegate = ManagerAppDelegate()
        delegate.startObservingWakeup(scope: workspace.managerWakeupScope)
        defer { delegate.stopObservingWakeup() }
        delegate.registerModel(ManagerModel(workspace: workspace))
        let switcher = try XCTUnwrap(delegate.quickSwitcher)
        ManagerLauncher.requestQuickSwitcher(scope: workspace.managerWakeupScope, pid: getpid(), requester: other.processIdentifier)
        spin(until: { switcher.isVisible })
        XCTAssertEqual(switcher.previousApplication?.processIdentifier, other.processIdentifier)
        switcher.toggle()

        // The same for a manager that was started for the request.
        let starting = ManagerAppDelegate()
        starting.toggleQuickSwitcher(requester: other.processIdentifier)
        starting.registerModel(ManagerModel(workspace: workspace))
        spin(until: { starting.quickSwitcher?.isVisible == true })
        XCTAssertEqual(starting.quickSwitcher?.previousApplication?.processIdentifier, other.processIdentifier)
        starting.toggleQuickSwitcher()
    }

    func testOnlyProblemsOfTheLaunchOpenTheMainWindow() throws {
        let profile = Profile(name: "a", mode: .persistent)
        try workspace.profiles.insert(profile)
        let model = ManagerModel(workspace: workspace)
        var opened = 0
        let switcher = QuickSwitcherController(model: model) { opened += 1 }
        // Unsaved changes: the model refuses to launch and says why.
        model.editor(for: profile).values.name = "changed"
        switcher.open(profile)
        XCTAssertNotNil(model.message)
        XCTAssertEqual(opened, 1)
        model.message = .init(title: "later", detail: "")
        XCTAssertEqual(opened, 1, "nothing to do with the launch")
    }

    func testBrowserStartsManagerWithRequest() {
        var environments: [[String: String]] = []
        let environment = launcherEnvironment(
            pid: nil, woken: { XCTFail("not running") }, requested: { _, _, _ in XCTFail("not running") }, opened: { environments.append($0) }
        )
        ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher, environment: environment)
        ManagerLauncher.openOrWakeManager(workspace: workspace, environment: environment)
        XCTAssertEqual(environments.map { $0[ManagerLauncher.quickSwitcherEnvironmentKey] }, [String(getpid()), nil],
                       "opening the manager must not inherit an old request")
        XCTAssertEqual(environments.first.map { ManagerLauncher.forwardedEnvironment($0) },
                       [ManagerLauncher.quickSwitcherEnvironmentKey: String(getpid()), "SAFARIER_HOME": "/tmp/home"])
    }

    func testManagerShowsSwitcherOnRequestFromItsWorkspace() throws {
        _ = NSApplication.shared
        try workspace.profiles.insert(Profile(name: "a", mode: .persistent))
        let delegate = ManagerAppDelegate()
        var openedMainWindow = 0
        delegate.registerOpenWindow { openedMainWindow += 1 }
        delegate.registerModel(ManagerModel(workspace: workspace))
        delegate.startObservingWakeup(scope: workspace.managerWakeupScope)
        defer { delegate.stopObservingWakeup() }
        let switcher = try XCTUnwrap(delegate.quickSwitcher)

        func post(_ scope: String) {
            DistributedNotificationCenter.default().postNotificationName(
                ManagerWakeup.quickSwitcherNotificationName, object: scope, userInfo: nil, deliverImmediately: true)
        }
        post(workspace.managerWakeupScope + "-other")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(switcher.isVisible)

        post(workspace.managerWakeupScope)
        spin(until: { switcher.isVisible })
        XCTAssertTrue(switcher.isVisible)
        XCTAssertEqual(openedMainWindow, 0)

        delegate.toggleQuickSwitcher()
        XCTAssertFalse(switcher.isVisible, "the same shortcut closes it")
    }

    func testRequestBeforeModelExistsIsKept() throws {
        _ = NSApplication.shared
        let delegate = ManagerAppDelegate()
        delegate.toggleQuickSwitcher()
        XCTAssertNil(delegate.quickSwitcher)
        delegate.registerModel(ManagerModel(workspace: workspace))
        spin(until: { delegate.quickSwitcher?.isVisible == true })
        XCTAssertEqual(delegate.quickSwitcher?.isVisible, true)
        delegate.toggleQuickSwitcher()
        XCTAssertEqual(delegate.quickSwitcher?.isVisible, false)
    }

    func testBrowserMenuOffersSwitcher() throws {
        _ = NSApplication.shared
        let windowMenu = try XCTUnwrap(BrowserMenu.make().items.first { $0.title == L10n.text("窗口") }?.submenu)
        let item = try XCTUnwrap(windowMenu.items.first { $0.action == #selector(BrowserActions.quickSwitchEnvironment(_:)) })
        XCTAssertEqual(item.keyEquivalent, "k")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .option])
        let session = try BrowserFixesTests.makeSession(Profile(name: "menu", mode: .ephemeral))
        XCTAssertTrue(session.validateMenuItem(item), "also without a browser window")
    }
}

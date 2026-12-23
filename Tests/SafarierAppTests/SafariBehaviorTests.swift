import XCTest
import AppKit
import Network
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 照 Safari 还原的浏览操作：菜单快捷键、⌘N 独立窗口、恢复关闭的标签、⌘1…⌘9、循环显示窗口、右键菜单、地址栏粘贴并前往、
/// 文本缩放、网页检查器、页面原文。
@MainActor
final class SafariBehaviorTests: XCTestCase {
    private var session: BrowserSession!

    override func setUp() async throws {
        _ = NSApplication.shared
        let profile = Profile(name: "test", mode: .ephemeral)
        let choice = SafarierWebKitInfo.userAgentSafariVersion(loadedWebKit: "20621.3.11.11.3", installedSafari: "27.0", safariStagedWebKit: "20625.1.29.18.28")
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), userAgentVersion: choice)
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics())
    }

    override func tearDown() async throws {
        for controller in session.openControllers { controller.window.close() }
        session = nil
    }

    private func spin(_ seconds: TimeInterval = 0.2) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - 菜单栏

    private func allItems(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in [item] + (item.submenu.map(allItems) ?? []) }
    }

    private func item(_ items: [NSMenuItem], _ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem? {
        items.first { $0.action == action && $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }
    }

    func testMenuShortcutsMatchSafari() {
        let items = allItems(BrowserMenu.make())
        let expected: [(Selector, String, NSEvent.ModifierFlags, Bool)] = [
            (#selector(BrowserActions.newWindow(_:)), "n", .command, false),
            (#selector(BrowserActions.newTab(_:)), "t", .command, false),
            (#selector(BrowserActions.reopenClosedTab(_:)), "t", [.command, .shift], false),
            (#selector(BrowserActions.performUndo(_:)), "z", .command, false),
            (#selector(BrowserActions.focusLocation(_:)), "l", .command, false),
            (#selector(BrowserActions.closeTab(_:)), "w", .command, false),
            (#selector(BrowserActions.closeOtherTabs(_:)), "w", [.command, .option], false),
            (#selector(BrowserActions.closeWindow(_:)), "w", [.command, .shift], false),
            (#selector(BrowserActions.savePageAs(_:)), "s", .command, false),
            (#selector(BrowserActions.printPage(_:)), "p", .command, false),
            (#selector(BrowserActions.showFind(_:)), "f", .command, false),
            (#selector(BrowserActions.findNextMatch(_:)), "g", .command, false),
            (#selector(BrowserActions.findPreviousMatch(_:)), "g", [.command, .shift], false),
            (#selector(BrowserActions.useSelectionForFind(_:)), "e", .command, false),
            (#selector(NSWindow.toggleTabOverview(_:)), "\\", [.command, .shift], false),
            (#selector(BrowserActions.stopLoading(_:)), ".", .command, false),
            (#selector(BrowserActions.reloadPage(_:)), "r", .command, false),
            (#selector(BrowserActions.reloadFromOrigin(_:)), "r", [.command, .option], false),
            (#selector(BrowserActions.reloadFromOrigin(_:)), "r", [.command, .shift], true),
            (#selector(BrowserActions.actualSizePage(_:)), "0", .command, false),
            (#selector(BrowserActions.zoomInPage(_:)), "+", .command, false),
            (#selector(BrowserActions.zoomInPage(_:)), "=", .command, true),
            (#selector(BrowserActions.zoomOutPage(_:)), "-", .command, false),
            (#selector(BrowserActions.zoomTextIn(_:)), "+", [.command, .option], false),
            (#selector(BrowserActions.zoomTextIn(_:)), "=", [.command, .option], true),
            (#selector(BrowserActions.zoomTextOut(_:)), "-", [.command, .option], false),
            (#selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control], false),
            (#selector(BrowserActions.goBack(_:)), "[", .command, false),
            (#selector(BrowserActions.goBack(_:)), BrowserMenu.leftArrow, .command, true),
            (#selector(BrowserActions.goForward(_:)), "]", .command, false),
            (#selector(BrowserActions.goForward(_:)), BrowserMenu.rightArrow, .command, true),
            (#selector(BrowserActions.goHome(_:)), "h", [.command, .shift], false),
            (#selector(BrowserActions.showWebInspector(_:)), "i", [.command, .option], false),
            (#selector(BrowserActions.showJavaScriptConsole(_:)), "c", [.command, .option], false),
            (#selector(BrowserActions.showPageSource(_:)), "u", [.command, .option], false),
            (#selector(BrowserActions.copyDiagnostics(_:)), "d", [.command, .option, .shift], false),
            (#selector(NSWindow.performMiniaturize(_:)), "m", .command, false),
            (#selector(BrowserActions.cycleWindowsForward(_:)), "`", .command, false),
            (#selector(BrowserActions.cycleWindowsForward(_:)), "·", .command, true),
            (#selector(BrowserActions.cycleWindowsBackward(_:)), "`", [.command, .shift], true),
            (#selector(BrowserActions.cycleWindowsBackward(_:)), "~", [.command, .shift], true),
            (#selector(BrowserActions.cycleWindowsBackward(_:)), "·", [.command, .shift], true),
            (#selector(NSWindow.selectPreviousTab(_:)), "[", [.command, .shift], false),
            (#selector(NSWindow.selectNextTab(_:)), "]", [.command, .shift], false),
            (#selector(NSWindow.selectNextTab(_:)), "\t", .control, true),
            (#selector(NSWindow.selectPreviousTab(_:)), "\u{19}", [.control, .shift], true),
            (#selector(BrowserActions.toggleDownloads(_:)), "l", [.command, .option], false),
        ]
        for (action, key, modifiers, isHidden) in expected {
            guard let found = item(items, action, key, modifiers) else {
                XCTFail("缺少 \(action) \(modifiers.rawValue) \(key.debugDescription)")
                continue
            }
            XCTAssertEqual(found.isHidden, isHidden, "\(action) \(key.debugDescription)")
            if isHidden { XCTAssertTrue(found.allowsKeyEquivalentWhenHidden, "\(action) 隐藏项的快捷键要生效") }
        }
        for selector in [#selector(BrowserActions.exportPDF(_:)), #selector(BrowserActions.duplicateTab(_:)),
                         #selector(NSWindow.moveTabToNewWindow(_:)), #selector(NSWindow.mergeAllWindows(_:)),
                         #selector(NSWindow.toggleTabBar(_:)), #selector(BrowserActions.toggleInspectable(_:))] {
            XCTAssertTrue(items.contains { $0.action == selector && !$0.isHidden }, "缺少菜单项 \(selector)")
        }
        // ⌘1…⌘8 第 1…8 个标签，⌘9 最后一个。
        for number in 1...9 {
            let entry = item(items, #selector(BrowserActions.selectTabByNumber(_:)), "\(number)")
            XCTAssertEqual(entry?.tag, number)
            XCTAssertEqual(entry?.isHidden, true)
        }
    }

    /// 同一个按键组合只能对应一个动作，否则后面的永远不会触发。
    func testNoConflictingKeyEquivalents() {
        var seen: [String: Selector] = [:]
        for entry in allItems(BrowserMenu.make()) where !entry.keyEquivalent.isEmpty {
            guard let action = entry.action else { continue }
            let key = "\(entry.keyEquivalentModifierMask.rawValue)-\(entry.keyEquivalent)"
            if let existing = seen[key] {
                XCTAssertEqual(existing, action, "快捷键冲突：\(entry.keyEquivalent.debugDescription) 同时给了 \(existing) 和 \(action)")
            }
            seen[key] = action
        }
    }

    // MARK: - 窗口与标签

    /// ⌘N 永远是独立窗口（即使系统设置为总是用标签页打开），之后 tabbingMode 恢复成 automatic，⌘T 照常并进标签。
    func testNewWindowIsIndependentAndTabbingIsRestored() {
        let first = session.openWindow(url: nil)
        let second = session.openWindow(url: nil)
        XCTAssertFalse(first.window.tabbedWindows?.contains(second.window) ?? false)
        XCTAssertEqual(second.window.tabbingMode, .automatic)
        let tab = session.openTab(in: second, url: nil)
        XCTAssertTrue(second.window.tabbedWindows?.contains(tab.window) ?? false)
    }

    func testClosedTabStackKeepsLatestTwenty() {
        for index in 1...25 { session.recordClosedTab(URL(string: "https://example.com/\(index)")) }
        session.recordClosedTab(URL(string: "about:blank"))
        session.recordClosedTab(nil)
        XCTAssertEqual(session.closedTabURLs.count, BrowserSession.closedTabLimit)
        XCTAssertEqual(session.closedTabURLs.first?.path, "/6")
        XCTAssertEqual(session.closedTabURLs.last?.path, "/25")
    }

    /// 关掉一个打开过网页的标签，⇧⌘T 在同一窗口里把它恢复成新标签。
    func testReopenClosedTabRestoresURLInSameWindow() throws {
        let host = session.openWindow(url: nil)
        let url = try XCTUnwrap(URL(string: "https://example.invalid/closed-tab"))
        let tab = session.openTab(in: host, url: url)
        XCTAssertEqual(tab.webView.url, url)
        tab.window.close()
        spin()
        XCTAssertEqual(session.closedTabURLs.last, url)

        let reopened = try XCTUnwrap(session.reopenLastClosed(in: host))
        XCTAssertEqual(reopened.webView.url, url)
        XCTAssertTrue(host.window.tabbedWindows?.contains(reopened.window) ?? false)
        XCTAssertFalse(session.closedTabURLs.contains(url))
        XCTAssertNil(session.reopenLastClosed(in: host), "没有可恢复的标签时什么都不做")
    }

    func testSelectTabByNumber() throws {
        let host = session.openWindow(url: nil)
        let tabs = [host] + (0..<3).map { _ in session.openTab(in: host, url: nil) }
        XCTAssertEqual(host.tabs.count, 4)
        host.selectTab(number: 9)
        XCTAssertTrue(host.window.tabGroup?.selectedWindow === host.tabs.last, "⌘9 是最后一个标签")
        host.selectTab(number: 2)
        XCTAssertTrue(host.window.tabGroup?.selectedWindow === host.tabs[1])
        host.selectTab(number: 7)
        XCTAssertTrue(host.window.tabGroup?.selectedWindow === host.tabs[1], "超出标签数时不切换")
        XCTAssertEqual(tabs.count, 4)

        XCTAssertEqual(BrowserWindowController.tab(number: 1, in: ["a", "b", "c"]), "a")
        XCTAssertEqual(BrowserWindowController.tab(number: 3, in: ["a", "b", "c"]), "c")
        XCTAssertNil(BrowserWindowController.tab(number: 4, in: ["a", "b", "c"]))
        XCTAssertEqual(BrowserWindowController.tab(number: 9, in: ["a", "b"]), "b")
        XCTAssertNil(BrowserWindowController.tab(number: 1, in: [String]()))
    }

    func testCloseOtherTabsKeepsCurrent() {
        let host = session.openWindow(url: nil)
        let current = session.openTab(in: host, url: nil)
        _ = session.openTab(in: host, url: nil)
        current.closeOtherTabs(nil)
        spin()
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertTrue(session.openControllers.first === current)
    }

    func testDuplicateTabOpensSameURL() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/dup"))
        let host = session.openWindow(url: url)
        host.duplicateTab(nil)
        let copy = try XCTUnwrap(session.openControllers.last)
        XCTAssertFalse(copy === host)
        XCTAssertEqual(copy.webView.url, url)
        XCTAssertTrue(host.window.tabbedWindows?.contains(copy.window) ?? false)
    }

    // MARK: - 循环显示窗口

    func testWindowCyclingOrder() {
        let a = NSObject(), b = NSObject(), c = NSObject()
        XCTAssertTrue(WindowCycler.target(in: [a, b, c], forward: true) === c, "向前：最后面的拿到最前")
        XCTAssertTrue(WindowCycler.target(in: [a, b, c], forward: false) === b, "向后：第二个拿到最前")
        XCTAssertNil(WindowCycler.target(in: [a], forward: true))
        XCTAssertNil(WindowCycler.target(in: [NSObject](), forward: false))
    }

    func testNextSafarierProcessWrapsAround() {
        XCTAssertEqual(WindowCycler.nextProcess([10, 30], current: 20, forward: true), 30)
        XCTAssertEqual(WindowCycler.nextProcess([10, 20], current: 30, forward: true), 10, "首尾相接")
        XCTAssertEqual(WindowCycler.nextProcess([20, 30], current: 10, forward: false), 30)
        XCTAssertEqual(WindowCycler.nextProcess([20], current: 10, forward: false), 20)
        XCTAssertNil(WindowCycler.nextProcess([], current: 10, forward: true))
        XCTAssertNil(WindowCycler.nextProcess([10], current: 10, forward: true))
    }

    func testCycleShortcutDirection() throws {
        func key(_ characters: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 50
            ))
        }
        XCTAssertEqual(WindowCycler.direction(for: try key("`", .command)), true)
        XCTAssertEqual(WindowCycler.direction(for: try key("·", .command)), true, "中文输入法下的 ⌘`")
        XCTAssertEqual(WindowCycler.direction(for: try key("~", [.command, .shift])), false)
        XCTAssertEqual(WindowCycler.direction(for: try key("·", [.command, .shift])), false)
        XCTAssertEqual(WindowCycler.direction(for: try key("～", [.command, .shift])), false)
        XCTAssertNil(WindowCycler.direction(for: try key("`", [.command, .option])))
        XCTAssertNil(WindowCycler.direction(for: try key("a", .command)))
        XCTAssertNil(WindowCycler.direction(for: try key("`", [])))
    }

    /// 同一组标签只算一个窗口；⌘` 依次把最后面的窗口拿到最前。
    func testSessionWindowGroupsCollapseTabsAndRotate() {
        let first = session.openWindow(url: nil)
        _ = session.openTab(in: first, url: nil)
        let second = session.openWindow(url: nil)
        spin()
        let groups = session.windowGroups()
        XCTAssertEqual(groups.count, 2, "两个窗口（其中一个有两个标签）")
        XCTAssertTrue(groups.first === second.window, "最新打开的窗口在最前")
        session.cycleWindows(forward: true)
        spin()
        XCTAssertTrue(session.windowGroups().first?.tabGroup === first.window.tabGroup, "⌘` 把后面的窗口拿到最前")
        session.cycleWindows(forward: false)
        spin()
        XCTAssertTrue(session.windowGroups().first === second.window, "⇧⌘` 反过来")
    }

    // MARK: - 右键菜单

    private func menu(_ identifiers: [String], titles: [String: String] = [:]) -> NSMenu {
        let menu = NSMenu()
        for identifier in identifiers {
            if identifier == "-" { menu.addItem(.separator()); continue }
            let entry = NSMenuItem(title: titles[identifier] ?? identifier, action: #selector(ActionRecorder.fire(_:)), keyEquivalent: "")
            entry.identifier = NSUserInterfaceItemIdentifier(identifier)
            menu.addItem(entry)
        }
        return menu
    }

    private typealias ID = BrowserContextMenu.ID

    private func makeWebView() -> BrowserWebView {
        BrowserWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: WKWebViewConfiguration())
    }

    func testLinkMenuOffersNewTabBackgroundTabAndNewWindow() throws {
        let webView = makeWebView()
        let link = menu([ID.openLink, ID.openLinkInNewWindow, ID.downloadLinkedFile, ID.copyLink])
        BrowserContextMenu.customize(link, target: webView)
        XCTAssertEqual(link.items.map(\.title), [ID.openLink, L10n.text("在新标签页中打开链接"), L10n.text("在后台标签页中打开链接"), L10n.text("在新窗口中打开链接"), ID.downloadLinkedFile, ID.copyLink])
        XCTAssertEqual(link.items[2].action, #selector(BrowserWebView.openInBackgroundTab(_:)))
        XCTAssertEqual(link.items[3].action, #selector(BrowserWebView.openInNewWindow(_:)))
        XCTAssertTrue(link.items[2].target === webView)
        XCTAssertTrue(link.items[3].representedObject as? NSMenuItem === link.items[1], "转发的是 WebKit 原来的那一项")
        XCTAssertFalse(link.items.contains { $0.action == #selector(BrowserActions.savePageAs(_:)) }, "链接菜单不加页面级操作")

        BrowserContextMenu.customize(link, target: webView)
        XCTAssertEqual(link.items.count, 6, "重复调用不会再加一遍")

        // 菜单标题来自 Localizable 表，语言跟着进程走；这里只要求同一套键。
        let reopened = menu([ID.openLinkInNewWindow])
        BrowserContextMenu.customize(reopened, target: webView)
        XCTAssertEqual(reopened.items.map(\.title), [L10n.text("在新标签页中打开链接"), L10n.text("在后台标签页中打开链接"), L10n.text("在新窗口中打开链接")])
    }

    func testImageMediaAndFrameMenus() {
        let webView = makeWebView()
        let image = menu([ID.openImageInNewWindow, ID.downloadImage, ID.copyImage])
        BrowserContextMenu.customize(image, target: webView)
        XCTAssertEqual(Array(image.items.prefix(2).map(\.title)), [L10n.text("在新标签页中打开图像"), L10n.text("在新窗口中打开图像")])

        let media = menu([ID.openMediaInNewWindow, ID.downloadMedia])
        BrowserContextMenu.customize(media, target: webView)
        XCTAssertEqual(Array(media.items.prefix(2).map(\.title)), [L10n.text("在新标签页中打开视频"), L10n.text("在新窗口中打开视频")])

        let frame = menu([ID.goBack, ID.goForward, ID.reload, ID.openFrameInNewWindow])
        BrowserContextMenu.customize(frame, target: webView)
        XCTAssertTrue(frame.items.contains { $0.title == L10n.text("在新标签页中打开框架") })
        XCTAssertTrue(frame.items.contains { $0.title == L10n.text("在新窗口中打开框架") && $0.action == #selector(BrowserWebView.openInNewWindow(_:)) })
        XCTAssertTrue(frame.items.contains { $0.action == #selector(BrowserActions.showPageSource(_:)) }, "框架空白处也是页面菜单")
    }

    /// 「用 Google 搜索」不再交给系统默认浏览器（会跳出环境和代理），改成在本环境里搜。
    func testSearchWebStaysInsideSession() throws {
        let webView = makeWebView()
        let selection = menu([ID.copy, ID.searchWeb, ID.lookUp], titles: [ID.searchWeb: "用 Google 搜索“hello world”"])
        BrowserContextMenu.customize(selection, target: webView)
        let search = try XCTUnwrap(selection.items.first { $0.identifier?.rawValue == ID.searchWeb })
        XCTAssertEqual(search.action, #selector(BrowserWebView.searchWebForSelection(_:)))
        XCTAssertTrue(search.target === webView)
        XCTAssertEqual(search.representedObject as? String, "hello world")
        XCTAssertEqual(search.title, "用 Google 搜索“hello world”", "标题保留系统的本地化")
        XCTAssertFalse(selection.items.contains { $0.action == #selector(BrowserActions.copyPageURL(_:)) })

        XCTAssertEqual(BrowserContextMenu.quotedText(in: "Search with Google \"a b\""), "a b")
        XCTAssertNil(BrowserContextMenu.quotedText(in: "Search with Google"))
    }

    func testPageMenuGetsSafariPageActionsBeforeInspectElement() throws {
        let page = menu([ID.goBack, ID.goForward, ID.reload, "-", ID.inspectElement])
        BrowserContextMenu.customize(page, target: makeWebView())
        let actions = page.items.map(\.action)
        XCTAssertEqual(page.items.last?.identifier?.rawValue, ID.inspectElement, "检查元素留在最后")
        let save = try XCTUnwrap(actions.firstIndex(of: #selector(BrowserActions.savePageAs(_:))))
        XCTAssertEqual(page.items[save + 1].action, #selector(BrowserActions.copyPageURL(_:)))
        XCTAssertEqual(page.items[save + 2].action, #selector(BrowserActions.showPageSource(_:)))
        XCTAssertEqual(page.items.filter { $0.action == #selector(BrowserActions.goBack(_:)) }.count, 0, "WebKit 自带后退时不重复加")
        for (lhs, rhs) in zip(page.items, page.items.dropFirst()) {
            XCTAssertFalse(lhs.isSeparatorItem && rhs.isSeparatorItem, "不出现连续两条分隔线")
        }
        XCTAssertEqual(page.items.map(\.title).filter { $0 == L10n.text("存储页面为…") }.count, 1)

        // WebKit 没给导航项时补上后退 / 前进 / 重新载入。
        let bare = menu([ID.inspectElement])
        BrowserContextMenu.customize(bare, target: makeWebView())
        XCTAssertEqual(Array(bare.items.prefix(3).map(\.title)), [L10n.text("后退"), L10n.text("前进"), L10n.text("重新载入页面")])
        XCTAssertEqual(bare.items.last?.identifier?.rawValue, ID.inspectElement)
        BrowserContextMenu.customize(bare, target: makeWebView())
        XCTAssertEqual(bare.items.filter { $0.title == L10n.text("后退") }.count, 1, "重复调用不会再加一遍")
    }

    /// The system share menu loads a bare link by itself to show a preview, so proxied environments do not offer it.
    func testShareIsNotOfferedForLinksInProxiedEnvironments() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.websiteDataStore.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: 1))]
        let proxied = BrowserWebView(frame: .zero, configuration: configuration)
        func offersShare(_ identifiers: [String], in webView: BrowserWebView) -> Bool {
            let entries = self.menu(identifiers + [ID.share])
            BrowserContextMenu.customize(entries, target: webView)
            return entries.items.contains { $0.identifier?.rawValue == ID.share }
        }
        XCTAssertFalse(offersShare([ID.openLink, ID.copyLink], in: proxied))
        XCTAssertFalse(offersShare([ID.downloadMedia, ID.copyMediaLink], in: proxied))
        XCTAssertTrue(offersShare([ID.copy, ID.searchWeb], in: proxied), "selected text loads nothing")
        XCTAssertTrue(offersShare([ID.openLink, ID.copyLink], in: makeWebView()), "no proxy, nothing to protect")
    }

    func testEditableMenuGetsNoPageActions() {
        let editable = menu([ID.copy, ID.paste, ID.spellingMenu])
        BrowserContextMenu.customize(editable, target: makeWebView())
        XCTAssertEqual(editable.items.count, 3)
    }

    /// 「在新窗口 / 后台标签页中打开」先设好打开方式，再执行 WebKit 原来的动作。
    func testForwardedMenuActionSetsOpenMode() throws {
        let webView = makeWebView()
        let recorder = ActionRecorder()
        let link = menu([ID.openLinkInNewWindow])
        link.items[0].target = recorder
        recorder.onFire = { [weak webView] in recorder.states.append((webView?.openNextAsWindow ?? false, webView?.openNextInBackgroundTab ?? false)) }
        BrowserContextMenu.customize(link, target: webView)
        webView.openInNewWindow(link.items[2])
        webView.openInBackgroundTab(link.items[1])
        XCTAssertEqual(recorder.states.count, 2)
        XCTAssertEqual(recorder.states.first?.0, true)
        XCTAssertEqual(recorder.states.last?.1, true)
    }

    // MARK: - 地址栏

    func testPasteAndGoTitle() {
        XCTAssertEqual(AddressTextField.pasteAndGoTitle(for: "https://example.com/a"), "粘贴并前往")
        XCTAssertEqual(AddressTextField.pasteAndGoTitle(for: "  example.com\n"), "粘贴并前往")
        XCTAssertEqual(AddressTextField.pasteAndGoTitle(for: "hello world"), "粘贴并搜索")
        XCTAssertNil(AddressTextField.pasteAndGoTitle(for: "   "))
        XCTAssertNil(AddressTextField.pasteAndGoTitle(for: nil))
    }

    func testPasteAndGoIsInsertedBelowPaste() {
        let field = AddressTextField()
        let menu = NSMenu()
        for selector in [#selector(NSText.cut(_:)), #selector(NSText.copy(_:)), #selector(NSText.paste(_:)), #selector(NSText.selectAll(_:))] {
            menu.addItem(NSMenuItem(title: "\(selector)", action: selector, keyEquivalent: ""))
        }
        AddressTextField.addPasteAndGo(to: menu, clipboard: "example.com", target: field)
        XCTAssertEqual(menu.items[3].title, "粘贴并前往")
        XCTAssertEqual(menu.items[3].action, #selector(AddressTextField.pasteAndGo(_:)))
        XCTAssertTrue(menu.items[3].target === field)
        AddressTextField.addPasteAndGo(to: menu, clipboard: "example.com", target: field)
        XCTAssertEqual(menu.items.count, 5, "不重复加")

        let empty = NSMenu()
        AddressTextField.addPasteAndGo(to: empty, clipboard: nil, target: field)
        XCTAssertTrue(empty.items.isEmpty, "剪贴板没有文字时不加")
    }

    // MARK: - 显示 / 开发

    func testTextZoomStepsAndActualSizeResetsBoth() throws {
        let controller = session.openWindow(url: nil)
        let webView = controller.webView
        try XCTSkipIf(WebViewSPI.textZoomFactor(of: webView) == nil, "本机引擎没有文本缩放能力")
        XCTAssertEqual(WebViewSPI.textZoomFactor(of: webView), 1)
        controller.zoomTextIn(nil)
        XCTAssertEqual(WebViewSPI.textZoomFactor(of: webView) ?? 0, 1.15, accuracy: 0.001)
        controller.zoomTextIn(nil)
        XCTAssertEqual(WebViewSPI.textZoomFactor(of: webView) ?? 0, 1.25, accuracy: 0.001)
        controller.zoomTextOut(nil)
        XCTAssertEqual(WebViewSPI.textZoomFactor(of: webView) ?? 0, 1.15, accuracy: 0.001)
        controller.zoomInPage(nil)
        XCTAssertEqual(webView.pageZoom, 1.15, accuracy: 0.001)
        controller.actualSizePage(nil)
        XCTAssertEqual(webView.pageZoom, 1)
        XCTAssertEqual(WebViewSPI.textZoomFactor(of: webView), 1)
    }

    /// 默认不允许检查网页元素（不向系统登记调试目标）；「开发 → 允许检查网页元素」打开后，
    /// 已开的标签和之后新开的窗口都可检查，再点一次全部关掉。网页检查器接口在本机存在。
    func testInspectableOffByDefaultAndToggleAppliesToAllWindows() {
        let controller = session.openWindow(url: nil)
        XCTAssertFalse(session.inspectable)
        XCTAssertFalse(controller.webView.isInspectable)
        XCTAssertFalse(WebViewSPI.isDeveloperExtrasEnabled(on: controller.webView.configuration.preferences))
        XCTAssertTrue(WebViewSPI.hasInspector(controller.webView))

        let inspectorItem = NSMenuItem(title: "显示网页检查器", action: #selector(BrowserActions.showWebInspector(_:)), keyEquivalent: "i")
        let consoleItem = NSMenuItem(title: "显示 JavaScript 控制台", action: #selector(BrowserActions.showJavaScriptConsole(_:)), keyEquivalent: "c")
        XCTAssertTrue(controller.validateMenuItem(inspectorItem), "起始页也允许打开网页检查器")
        XCTAssertTrue(controller.validateMenuItem(consoleItem), "起始页也允许打开 JavaScript 控制台")

        let toggle = NSMenuItem(title: "允许检查网页元素", action: #selector(BrowserActions.toggleInspectable(_:)), keyEquivalent: "")
        XCTAssertTrue(controller.validateMenuItem(toggle))
        XCTAssertEqual(toggle.state, .off)

        controller.toggleInspectable(toggle)
        XCTAssertTrue(session.inspectable)
        XCTAssertTrue(controller.webView.isInspectable)
        XCTAssertTrue(WebViewSPI.isDeveloperExtrasEnabled(on: controller.webView.configuration.preferences))
        _ = controller.validateMenuItem(toggle)
        XCTAssertEqual(toggle.state, .on)
        let later = session.openWindow(url: nil)
        XCTAssertTrue(later.webView.isInspectable, "之后新开的窗口跟着会话的设置")
        XCTAssertTrue(WebViewSPI.isDeveloperExtrasEnabled(on: later.webView.configuration.preferences))

        controller.toggleInspectable(toggle)
        XCTAssertFalse(controller.webView.isInspectable)
        XCTAssertFalse(later.webView.isInspectable)
        XCTAssertFalse(WebViewSPI.isDeveloperExtrasEnabled(on: controller.webView.configuration.preferences))
        XCTAssertFalse(WebViewSPI.isDeveloperExtrasEnabled(on: later.webView.configuration.preferences))
    }

    /// ⌥⌘I / ⌥⌘C 打开检查器时自动允许检查并收起起始页遮罩：当前窗口的所有标签一起打开，菜单勾选跟着变。
    func testOpeningInspectorEnablesInspectable() {
        let controller = session.openWindow(url: nil)
        let otherTab = session.openTab(in: controller, url: nil)
        XCTAssertFalse(session.inspectable)
        XCTAssertFalse(WebViewSPI.isDeveloperExtrasEnabled(on: controller.webView.configuration.preferences))
        XCTAssertTrue(controller.isShowingStartPage)

        controller.showWebInspector(nil)

        XCTAssertTrue(session.inspectable)
        XCTAssertTrue(controller.webView.isInspectable)
        XCTAssertTrue(otherTab.webView.isInspectable)
        XCTAssertTrue(WebViewSPI.isDeveloperExtrasEnabled(on: controller.webView.configuration.preferences))
        XCTAssertFalse(controller.isShowingStartPage, "打开检查器后隐藏起始页遮罩，避免挡住停靠的检查器")
        let toggle = NSMenuItem(title: "允许检查网页元素", action: #selector(BrowserActions.toggleInspectable(_:)), keyEquivalent: "")
        _ = controller.validateMenuItem(toggle)
        XCTAssertEqual(toggle.state, .on)
    }

    /// 停靠在网页旁边的检查器视图（WebKit 自己的 WKWebView 子类）。
    private func inspectorView(of controller: BrowserWindowController) -> WKWebView? {
        controller.pageArea.subviews.first { $0 is WKWebView && $0 !== controller.webView } as? WKWebView
    }

    private func waitFor(_ timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { spin(0.1) }
        return condition()
    }

    private func evaluate(_ script: String, in webView: WKWebView) -> Any? {
        var result: Any?
        var done = false
        webView.evaluateJavaScript(script) { value, _ in result = value; done = true }
        _ = waitFor(5) { done }
        return result
    }

    /// 停靠的检查器和网页在同一个普通容器里分上下两块（父视图是 NSStackView 时检查器画不出来，窗口里一片空白）；
    /// 检查器界面真的载入了；⌥⌘I 是开关，菜单标题跟着在「显示 / 关闭网页检查器」间切换，关掉后网页铺满。
    func testWebInspectorDocksBesideWebViewAndToggles() throws {
        let controller = session.openWindow(url: nil)
        controller.webView.loadHTMLString("<h1>inspector</h1>", baseURL: URL(string: "https://example.com/"))
        XCTAssertTrue(waitFor { !controller.webView.isLoading && controller.webView.url != nil })
        let pageArea = controller.pageArea
        XCTAssertTrue(controller.webView.superview === pageArea)
        let menuItem = NSMenuItem(title: "显示网页检查器", action: #selector(BrowserActions.showWebInspector(_:)), keyEquivalent: "i")

        controller.showWebInspector(nil)
        XCTAssertTrue(waitFor { WebViewSPI.isInspectorVisible(controller.webView) && self.inspectorView(of: controller) != nil })
        let inspector = try XCTUnwrap(inspectorView(of: controller), "检查器视图停靠在 webView 旁边，不在 NSStackView 里")
        XCTAssertTrue(controller.webView.superview === pageArea)
        XCTAssertFalse(inspector.superview is NSStackView)
        XCTAssertTrue(waitFor { !inspector.isLoading && inspector.url != nil })
        XCTAssertTrue(waitFor { self.evaluate("document.querySelector('.tab-bar .dock-close') !== null", in: inspector) as? Bool == true },
                      "检查器界面（标签栏和关闭按钮）载入了")
        _ = controller.validateMenuItem(menuItem)
        XCTAssertEqual(menuItem.title, "关闭网页检查器")

        func assertTiles(_ message: String) {
            pageArea.layoutSubtreeIfNeeded()
            let page = controller.webView.frame, docked = inspector.frame
            XCTAssertGreaterThan(page.height, 0, message)
            XCTAssertGreaterThan(docked.height, 0, message)
            XCTAssertFalse(page.intersects(docked), message)
            XCTAssertEqual(page.union(docked), pageArea.bounds, message)
        }
        assertTiles("检查器和网页分上下两块，正好铺满")
        controller.window.setContentSize(NSSize(width: 1100, height: 820))
        assertTiles("缩放窗口后检查器和网页跟着铺满")

        controller.showWebInspector(nil)
        XCTAssertTrue(waitFor { !WebViewSPI.isInspectorVisible(controller.webView) && self.inspectorView(of: controller) == nil }, "再按一次 ⌥⌘I 关掉检查器")
        pageArea.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.webView.frame, pageArea.bounds, "关掉后网页铺满")
        _ = controller.validateMenuItem(menuItem)
        XCTAssertEqual(menuItem.title, "显示网页检查器")
    }

    /// 在起始页上打开检查器会收起起始页；用 ⌥⌘I 关掉后起始页回来。
    func testClosingInspectorOpenedFromStartPageRestoresStartPage() {
        let controller = session.openWindow(url: nil)
        XCTAssertTrue(controller.isShowingStartPage)
        controller.showWebInspector(nil)
        XCTAssertFalse(controller.isShowingStartPage)
        XCTAssertTrue(waitFor { WebViewSPI.isInspectorVisible(controller.webView) })

        controller.showWebInspector(nil)
        XCTAssertTrue(waitFor { !WebViewSPI.isInspectorVisible(controller.webView) })
        XCTAssertTrue(controller.isShowingStartPage)
        XCTAssertNil(controller.displayURL)
    }

    /// 「开发」菜单：允许检查网页元素和拷贝环境诊断摘要（⌥⇧⌘D）都在；拷贝的是当前窗口的诊断 JSON。
    func testDevelopMenuHasInspectableToggleAndDiagnosticsCopy() throws {
        let develop = try XCTUnwrap(BrowserMenu.make().items.first { $0.title == "开发" }?.submenu)
        let toggle = try XCTUnwrap(develop.items.first { $0.action == #selector(BrowserActions.toggleInspectable(_:)) })
        XCTAssertEqual(toggle.title, "允许检查网页元素")
        let copy = try XCTUnwrap(develop.items.first { $0.action == #selector(BrowserActions.copyDiagnostics(_:)) })
        XCTAssertEqual(copy.title, "拷贝环境诊断摘要")
        XCTAssertEqual(copy.keyEquivalent, "d")
        XCTAssertEqual(copy.keyEquivalentModifierMask, [.command, .option, .shift])
        XCTAssertFalse(copy.isHidden)

        let controller = session.openWindow(url: nil)
        XCTAssertTrue(controller.validateMenuItem(copy), "起始页上也能拷贝诊断")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("safarier.test.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        controller.diagnosticsPasteboard = pasteboard
        controller.copyDiagnostics(copy)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(copied.utf8)) as? [String: Any])
        XCTAssertNotNil(json["capabilities"])
        XCTAssertEqual((json["window"] as? [String: Any])?["isPopup"] as? Bool, false)
    }

    /// ⇧⌘H：环境没设起始网址时回到起始页。
    func testGoHomeWithoutStartURLShowsStartPage() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/home-test"))
        let controller = session.openWindow(url: url)
        XCTAssertEqual(controller.displayURL, url)
        controller.goHome(nil)
        XCTAssertNil(controller.displayURL)
        XCTAssertEqual(controller.window.title, "起始页面")
        spin(0.5)
        XCTAssertNil(controller.displayURL, "about:blank 载入后仍显示起始页")
        XCTAssertEqual(controller.webView.url?.absoluteString, "about:blank")
    }

    /// 「显示页面源代码」是服务器发来的原文，不是脚本改过的 DOM。
    func testMainResourceDataIsOriginalSourceNotDOM() throws {
        let controller = session.openWindow(url: nil)
        let html = "<!doctype html><!-- original --><p id=x>before</p><script>document.getElementById('x').textContent='after'</script>"
        controller.webView.loadHTMLString(html, baseURL: URL(string: "https://example.invalid/source"))
        // Until the page has loaded WebKit reports an empty main resource, and a busy machine needs more than a fixed pause.
        let deadline = Date().addingTimeInterval(20)
        while controller.webView.isLoading || controller.webView.url?.path != "/source", Date() < deadline { spin(0.05) }
        XCTAssertFalse(controller.webView.isLoading, "the page did not finish loading")
        let fetched = expectation(description: "source")
        var source: String?
        var dom: String?
        let started = WebViewSPI.mainResourceData(of: controller.webView) { data in
            source = data.map(PageSourceWindowController.decode)
            controller.webView.documentHTML { html in
                dom = html
                fetched.fulfill()
            }
        }
        if case .failure(let failure) = started { throw XCTSkip("本机 WebKit 没有页面原文接口：\(failure)") }
        wait(for: [fetched], timeout: 10)
        XCTAssertEqual(source, html, "原文里还是 before")
        XCTAssertTrue(dom?.contains("after") ?? false, dom ?? "")
        XCTAssertFalse(dom?.contains("before") ?? true, "DOM 已经被脚本改成 after")
    }

    func testPageSourceHighlightingAndFileNames() throws {
        let attributed = PageSourceWindowController.highlighted(#"<a href="x">t</a><!-- c -->"#)
        let tagColor = attributed.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor
        XCTAssertEqual(tagColor, .systemPurple)
        let valueColor = attributed.attribute(.foregroundColor, at: 8, effectiveRange: nil) as? NSColor
        XCTAssertEqual(valueColor, .systemBlue)
        let commentColor = attributed.attribute(.foregroundColor, at: (attributed.string as NSString).length - 3, effectiveRange: nil) as? NSColor
        XCTAssertEqual(commentColor, .systemGray)
        XCTAssertEqual(PageSourceWindowController.decode(Data([0x63, 0x61, 0x66, 0xE9])), "café", "不是 UTF-8 时按 Latin-1")

        let url = try XCTUnwrap(URL(string: "https://www.example.com/a"))
        XCTAssertEqual(BrowserWindowController.fileName(title: "a/b:c", url: url, extension: "html"), "a-b-c.html")
        XCTAssertEqual(BrowserWindowController.fileName(title: nil, url: url, extension: "pdf"), "www.example.com.pdf")
    }

    // MARK: - 导航性能与懒加载

    func testStartPageIsLazilyCreatedOnlyWhenNeeded() throws {
        let url = try XCTUnwrap(URL(string: "https://lazy-start.example.invalid/page"))
        let direct = session.openWindow(url: url)
        XCTAssertFalse(direct.hasLoadedStartPageView, "直接打开网址时不构建起始页视图树")
        XCTAssertFalse(direct.isShowingStartPage)

        // ⇧⌘H 回到起始页时才按需构建并展示。
        direct.goHome(nil)
        XCTAssertTrue(direct.hasLoadedStartPageView)
        XCTAssertTrue(direct.isShowingStartPage)

        let blank = session.openWindow(url: nil)
        XCTAssertTrue(blank.hasLoadedStartPageView, "空白新窗口按需创建起始页")
        XCTAssertTrue(blank.isShowingStartPage)
    }

    func testAddressBarProgressUpdatesAndInvalidSubmitRestoresCurrentDomain() throws {
        let page = try XCTUnwrap(URL(string: "https://progress.example.invalid/doc"))
        let controller = session.openWindow(url: page)
        let bar = controller.addressBar
        bar.update(url: page, isLoading: true, progress: 0.2, secure: true)
        XCTAssertEqual(bar.displayedText, "progress.example.invalid")

        for step in stride(from: 0.25, through: 0.95, by: 0.05) {
            bar.update(url: page, isLoading: true, progress: step, secure: true)
        }
        XCTAssertEqual(bar.displayedText, "progress.example.invalid")
        XCTAssertEqual(bar.url, page)

        // 点进地址栏输入无效网址并回车：不能卡在坏文本上，必须自动还原为当前域名。
        controller.window.makeKeyAndOrderFront(nil)
        controller.focusLocation(nil)
        let editor = try XCTUnwrap(controller.window.firstResponder as? NSTextView)
        editor.string = "https://"
        _ = bar.control(
            try XCTUnwrap(editor.delegate as? NSControl),
            textView: editor,
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )
        XCTAssertEqual(bar.displayedText, "progress.example.invalid", "提交无效网址后地址栏应还原当前域名")
    }

    // MARK: - 整窗关闭、单标签独立窗口与惰性恢复

    func testCloseMultiTabWindowRestoresIndependentWindowWithOrderSelectionAndLazyBackgroundTabs() throws {
        session.confirmsBeforeClose = false
        let windowA = session.openWindow(url: try XCTUnwrap(URL(string: "https://keep-a.example.invalid/")))
        let u1 = try XCTUnwrap(URL(string: "https://win-b-1.example.invalid/"))
        let u2 = try XCTUnwrap(URL(string: "https://win-b-2.example.invalid/"))
        let u3 = try XCTUnwrap(URL(string: "https://win-b-3.example.invalid/"))

        let b1 = session.openWindow(url: u1)
        let b2 = session.openTab(in: b1, url: u2)
        let b3 = session.openTab(in: b2, url: u3)
        // 选中第 2 个标签后整窗关闭。
        b1.window.tabGroup?.selectedWindow = b2.window
        b2.window.makeKeyAndOrderFront(nil)
        XCTAssertEqual(b2.tabs.count, 3)

        b2.closeWindow(nil)
        spin()

        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertTrue(session.openControllers.first === windowA)
        XCTAssertEqual(session.closedItems.count, 1, "整窗关闭只压入 1 条整窗记录，不拆散成 3 条")
        guard case .window(let snapshot) = session.lastClosedItem else {
            return XCTFail("栈顶应为整窗记录")
        }
        XCTAssertEqual(snapshot.urls, [u1, u2, u3])
        XCTAssertEqual(snapshot.selectedIndex, 1)
        _ = b3

        // 在窗口 A 上触发恢复：必须恢复为独立窗口，不合并到窗口 A。
        let restoredActive = try XCTUnwrap(session.reopenLastClosed(in: windowA))
        spin()

        XCTAssertFalse(windowA.window.tabbedWindows?.contains(restoredActive.window) ?? false, "必须还原成独立窗口")
        XCTAssertEqual(restoredActive.tabs.count, 3)
        XCTAssertEqual(restoredActive.webView.url, u2, "原选中的第 2 个标签页应立即开始加载")
        XCTAssertNil(restoredActive.deferredURL)
        XCTAssertTrue(restoredActive.window.tabGroup?.selectedWindow === restoredActive.window)

        let restoredControllers = restoredActive.tabs.compactMap { tab in
            session.openControllers.first { $0.window === tab }
        }
        XCTAssertEqual(restoredControllers.count, 3)
        XCTAssertEqual(restoredControllers.map(\.sessionURL), [u1, u2, u3], "标签顺序完整还原，含后台待加载标签")
        XCTAssertEqual(restoredControllers[0].deferredURL, u1, "后台标签暂不抢占加载")
        XCTAssertNil(restoredControllers[0].webView.url)
        XCTAssertFalse(restoredControllers[0].hasLoadedStartPageView, "恢复的后台标签不构建起始页")
        XCTAssertEqual(restoredControllers[2].deferredURL, u3)

        // 切换到第 1 个后台标签页时立即触发加载。
        restoredActive.selectTab(number: 1)
        XCTAssertNil(restoredControllers[0].deferredURL)
        XCTAssertEqual(restoredControllers[0].webView.url, u1, "切换至后台标签页后立刻开始加载")

        // 尚未切换的第 3 个后台标签再次整窗关闭时，仍保留原始网址不丢失。
        restoredActive.closeWindow(nil)
        spin()
        guard case .window(let closedAgain) = session.lastClosedItem else {
            return XCTFail("再次整窗关闭应仍为整窗记录")
        }
        XCTAssertEqual(closedAgain.urls, [u1, u2, u3], "未加载的后台标签再次关闭时不丢网址")
    }

    func testCloseSingleTabIndependentWindowRestoresAsIndependentWindow() throws {
        session.confirmsBeforeClose = false
        let windowA = session.openWindow(url: try XCTUnwrap(URL(string: "https://single-a.example.invalid/")))
        let urlB = try XCTUnwrap(URL(string: "https://single-b.example.invalid/"))
        let windowB = session.openWindow(url: urlB)

        windowB.window.close()
        spin()

        guard case .window(let snapshot) = session.lastClosedItem else {
            return XCTFail("关闭单标签独立窗口应记录为整窗快照")
        }
        XCTAssertEqual(snapshot.urls, [urlB])

        let restored = try XCTUnwrap(session.reopenLastClosed(in: windowA))
        XCTAssertEqual(restored.webView.url, urlB)
        XCTAssertFalse(windowA.window.tabbedWindows?.contains(restored.window) ?? false, "单标签独立窗口应还原为独立窗口，不并入窗口 A")
    }

    func testBlankWindowDoesNotPolluteStackAndHistoryOverlayKeepsUnderlyingURL() throws {
        session.confirmsBeforeClose = false
        let host = session.openWindow(url: try XCTUnwrap(URL(string: "https://keep.example.invalid/")))
        let pageURL = try XCTUnwrap(URL(string: "https://under-history.example.invalid/"))
        let other = session.openWindow(url: pageURL)
        other.displayHistory()
        XCTAssertNil(other.displayURL)
        other.window.close()
        spin()

        guard case .window(let snapshot) = session.lastClosedItem else {
            return XCTFail("历史记录覆盖层关闭时仍应保留底层网址")
        }
        XCTAssertEqual(snapshot.urls, [pageURL])

        let blank = session.openWindow(url: nil)
        blank.window.close()
        spin()
        XCTAssertEqual(session.closedItems.count, 1, "全空白窗口不污染关闭栈")
        _ = host
    }

    func testResolvedRestoredFrameClampsAndFallsBackWhenOffscreen() {
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        // 部分贴边：自动收进可见屏幕。
        let partiallyOff = NSRect(x: 1000, y: 200, width: 800, height: 600)
        let clamped = ClosedItemStack.resolvedRestoredFrame(partiallyOff, visibleFrames: [primary])
        XCTAssertEqual(clamped, NSRect(x: 640, y: 200, width: 800, height: 600))

        // 完全在已断开的外接屏上：返回 nil 交由级联/居中处理。
        let disconnected = NSRect(x: 2000, y: 100, width: 1000, height: 700)
        XCTAssertNil(ClosedItemStack.resolvedRestoredFrame(disconnected, visibleFrames: [primary]))
    }

    func testRestoredWindowFirstTabClosedIndividuallyRecordsAsTab() throws {
        session.confirmsBeforeClose = false
        let u1 = try XCTUnwrap(URL(string: "https://restored-first.example.invalid/"))
        let u2 = try XCTUnwrap(URL(string: "https://restored-second.example.invalid/"))
        let w1 = session.openWindow(url: u1)
        let w2 = session.openTab(in: w1, url: u2)
        w1.window.tabGroup?.selectedWindow = w2.window
        w2.closeWindow(nil)
        spin()

        // 恢复 2 标签窗口（选中第 2 个标签 u2），此时第 1 个标签从未成为 key window。
        let active = try XCTUnwrap(session.reopenLastClosed(in: nil))
        spin()
        let firstRestored = try XCTUnwrap(
            active.tabs.compactMap { tab in session.openControllers.first { $0.window === tab } }.first
        )
        XCTAssertTrue(firstRestored !== active)

        // 直接关闭第 1 个未激活标签：必须记为单标签（.tab），而不是误判为独立窗口（.window）。
        firstRestored.window.close()
        spin()
        XCTAssertEqual(session.lastClosedItem, .tab(u1), "恢复窗口的首个标签应与同组标签正确关联")
    }

    // MARK: - ⌘Z 撤销路由与动态菜单文案

    func testCommandZPrioritizesTextUndoThenRestoresClosedTabAndWindowInLIFOOrder() throws {
        session.confirmsBeforeClose = false
        let keepURL = try XCTUnwrap(URL(string: "https://undo-keep.example.invalid/"))
        let tabURL = try XCTUnwrap(URL(string: "https://undo-tab.example.invalid/"))
        let winURL1 = try XCTUnwrap(URL(string: "https://undo-win-1.example.invalid/"))
        let winURL2 = try XCTUnwrap(URL(string: "https://undo-win-2.example.invalid/"))

        let host = session.openWindow(url: keepURL)
        let extraTab = session.openTab(in: host, url: tabURL)
        let winB = session.openWindow(url: winURL1)
        _ = session.openTab(in: winB, url: winURL2)

        // 先关整个窗口 B，再关窗口 A 里的单个标签页。
        winB.closeWindow(nil)
        spin()
        extraTab.window.close()
        spin()

        XCTAssertEqual(session.closedItems.count, 2)
        let undoItem = NSMenuItem(title: "撤销", action: #selector(BrowserActions.performUndo(_:)), keyEquivalent: "z")
        let reopenItem = NSMenuItem(title: "重新打开上次关闭的标签页", action: #selector(BrowserActions.reopenClosedTab(_:)), keyEquivalent: "t")

        // 1. 地址栏正在编辑且有可撤销文字时，⌘Z 优先撤销输入文字，不消费关闭栈。
        host.window.makeKeyAndOrderFront(nil)
        host.focusLocation(nil)
        let editor = try XCTUnwrap(host.window.firstResponder as? NSTextView)
        editor.insertText("typed-text", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(editor.undoManager?.canUndo ?? false)
        XCTAssertTrue(host.validateMenuItem(undoItem))
        XCTAssertNotEqual(undoItem.title, "撤销关闭标签页", "文本可撤销时不展示关闭标签撤销标题")

        host.performUndo(undoItem)
        XCTAssertEqual(session.closedItems.count, 2, "优先撤销文字输入，关闭栈保持不变")
        XCTAssertNotEqual(editor.string, "typed-text")

        // 2. 切回普通网页焦点（无可撤销文本）：第一次 ⌘Z 恢复单个标签页到 host 窗口。
        host.window.makeFirstResponder(host.webView)
        XCTAssertTrue(host.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, "撤销关闭标签页")
        XCTAssertTrue(host.validateMenuItem(reopenItem))
        XCTAssertEqual(reopenItem.title, "重新打开上次关闭的标签页")

        host.performUndo(undoItem)
        spin()
        XCTAssertEqual(session.closedItems.count, 1)
        XCTAssertEqual(host.tabs.count, 2, "单个标签页恢复回原窗口")

        // 3. 栈顶变为整窗记录：菜单动态切为「撤销关闭窗口 / 重新打开上次关闭的窗口」，第二次 ⌘Z 还原整窗。
        XCTAssertTrue(host.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, "撤销关闭窗口")
        XCTAssertTrue(host.validateMenuItem(reopenItem))
        XCTAssertEqual(reopenItem.title, "重新打开上次关闭的窗口")

        host.performUndo(undoItem)
        spin()
        XCTAssertTrue(session.closedItems.isEmpty)
        XCTAssertEqual(session.openControllers.count, 4, "窗口 A（2 标签）+ 还原出的独立窗口 B（2 标签）")

        // 4. 栈空后菜单恢复默认标题并置灰。
        XCTAssertFalse(host.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, "撤销")
        XCTAssertFalse(host.validateMenuItem(reopenItem))
        XCTAssertEqual(reopenItem.title, "重新打开上次关闭的标签页")
    }

    /// 真实 WKWebView 网页 `<input>` 输入文字后，⌘Z 必须优先撤销网页输入而不误还原关闭窗口；网页无可撤销编辑后再按 ⌘Z 还原窗口。
    func testCommandZInWebPageInputPrioritizesWebUndoOverClosedWindow() throws {
        session.confirmsBeforeClose = false
        let closedURL = try XCTUnwrap(URL(string: "https://closed-for-web-undo.example.invalid/"))
        let closedWin = session.openWindow(url: closedURL)
        let host = session.openWindow(url: nil)
        closedWin.window.close()
        spin()
        XCTAssertEqual(session.closedItems.count, 1)

        let html = "<!doctype html><input id='box' type='text'>"
        host.webView.loadHTMLString(html, baseURL: URL(string: "https://web-undo.example.invalid/"))
        let loaded = expectation(description: "web page loaded")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { loaded.fulfill() }
        wait(for: [loaded], timeout: 5)

        host.window.makeKeyAndOrderFront(nil)
        host.window.makeFirstResponder(host.webView)

        let focused = expectation(description: "input focused")
        host.webView.evaluateJavaScript("const el = document.getElementById('box'); el.focus(); document.execCommand('insertText', false, 'hello'); el.value;") { _, _ in
            focused.fulfill()
        }
        wait(for: [focused], timeout: 5)
        spin(0.3)

        let undoItem = NSMenuItem(title: "撤销", action: #selector(BrowserActions.performUndo(_:)), keyEquivalent: "z")
        if host.validateMenuItem(undoItem), undoItem.title != "撤销关闭窗口" {
            // 当本机 WebKit 为焦点输入提供了原生撤销栈时，首次 ⌘Z 必须只撤网页文字、保留关闭栈。
            host.performUndo(undoItem)
            spin(0.3)
            XCTAssertEqual(session.closedItems.count, 1, "网页输入框有撤销栈时不得消费关闭窗口记录")

            let valueExp = expectation(description: "read input value after undo")
            var currentValue: String?
            host.webView.evaluateJavaScript("document.getElementById('box').value") { result, _ in
                currentValue = result as? String
                valueExp.fulfill()
            }
            wait(for: [valueExp], timeout: 5)
            XCTAssertEqual(currentValue, "", "网页输入框文字应被撤销为空")
        }

        // 网页输入撤销栈清空（或焦点离开输入框）后，再按 ⌘Z 还原刚关掉的窗口。
        let blurExp = expectation(description: "blur input")
        host.webView.evaluateJavaScript("document.getElementById('box').blur();") { _, _ in blurExp.fulfill() }
        wait(for: [blurExp], timeout: 5)
        spin(0.2)

        XCTAssertTrue(host.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, "撤销关闭窗口")
        host.performUndo(undoItem)
        spin()
        XCTAssertTrue(session.closedItems.isEmpty, "无可撤销网页输入后按 ⌘Z 应还原关闭窗口")
        XCTAssertEqual(session.openControllers.count, 2)
    }
}

/// 记录菜单动作被调用时的状态。
@MainActor
final class ActionRecorder: NSObject {
    var states: [(Bool, Bool)] = []
    var onFire: (() -> Void)?

    @objc func fire(_ sender: Any?) { onFire?() }
}

import XCTest
import AppKit
import WebKit
@testable import SafarierCore
import SafarierWebKit
@testable import Safarier

/// Bookmarks in the browser (menu, star, sheet, address bar) and in the bookmarks window.
@MainActor
final class BookmarkTests: XCTestCase {
    private var environment: TestBrowserEnvironment!

    override func setUp() async throws { environment = try TestBrowserEnvironment() }

    override func tearDown() async throws {
        environment.tearDown()
        environment = nil
    }

    private var store: BookmarkStore { environment.workspace.bookmarks }

    private func page(_ title: String) -> BookmarkNode {
        BookmarkNode(title: title, url: URL(string: "https://\(title.lowercased()).example.invalid/")!)
    }

    private func titles(_ collection: BookmarkCollection) throws -> [String] { try store.tree(collection).nodes.map(\.title) }

    private func bookmarksMenu() throws -> NSMenu {
        try XCTUnwrap(BrowserMenu.make().items.compactMap(\.submenu).first { $0.items.contains { $0.action == #selector(BrowserActions.addBookmark(_:)) } })
    }

    // MARK: Browser

    func testShortcutsAreFreeAndStartupTabsKeepCommandD() throws {
        let menu = BrowserMenu.make()
        func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) } }
        func actions(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> [Selector?] {
            all(menu).filter { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }.map(\.action)
        }
        XCTAssertEqual(actions("d", .command), [#selector(BrowserActions.addStartupTab(_:))])
        XCTAssertEqual(actions("d", [.command, .shift]), [#selector(BrowserActions.addBookmark(_:))])
        XCTAssertEqual(actions("b", [.command, .option]), [#selector(BrowserActions.showBookmarks(_:))])
    }

    func testAddingAPageFillsTheStarAndEditingFindsItAgain() throws {
        let session = try environment.makeSession(mode: .persistent)
        let controller = session.openWindow(url: nil)
        XCTAssertNil(controller.addressBar.isBookmarked, "the start page cannot be saved")
        let url = URL(string: "https://page.example.invalid/a")!
        TestBrowserEnvironment.load(controller, url: url, title: "A page")
        XCTAssertEqual(controller.addressBar.isBookmarked, false)

        func openSheet() {
            XCTAssertTrue(TestBrowserEnvironment.wait { controller.window.attachedSheet == nil })
            controller.addBookmark(nil)
        }
        openSheet()
        let sheet = try XCTUnwrap(controller.bookmarkSheet)
        XCTAssertEqual(sheet.nameField.stringValue, "A page")
        XCTAssertEqual(sheet.addressField.stringValue, url.absoluteString)
        XCTAssertEqual(sheet.hostLabel.stringValue, "page.example.invalid")
        XCTAssertEqual(sheet.selectedPlace?.collection, .profile(session.profile.id), "a new bookmark stays in its environment")
        XCTAssertTrue(sheet.removeButton.isHidden)
        sheet.save(nil)
        XCTAssertNil(controller.bookmarkSheet)
        XCTAssertEqual(try titles(.profile(session.profile.id)), ["A page"])
        XCTAssertEqual(try titles(.shared), [])
        XCTAssertEqual(controller.addressBar.isBookmarked, true)

        let item = NSMenuItem(title: "", action: #selector(BrowserActions.addBookmark(_:)), keyEquivalent: "")
        XCTAssertTrue(controller.validateMenuItem(item))
        XCTAssertEqual(item.state, .on)
        XCTAssertEqual(item.title, "编辑此页的书签…")

        openSheet()
        let editing = try XCTUnwrap(controller.bookmarkSheet)
        XCTAssertFalse(editing.removeButton.isHidden)
        editing.nameField.stringValue = "Renamed"
        let shared = try XCTUnwrap(editing.placePopUp.itemArray.first { ($0.representedObject as? BookmarkPlace)?.collection == .shared })
        editing.placePopUp.select(shared)
        editing.save(nil)
        XCTAssertEqual(try titles(.shared), ["Renamed"], "saving with another place moves the bookmark")
        XCTAssertEqual(try titles(.profile(session.profile.id)), [])

        openSheet()
        try XCTUnwrap(controller.bookmarkSheet).remove(nil)
        XCTAssertEqual(try titles(.shared), [])
        XCTAssertEqual(controller.addressBar.isBookmarked, false)
    }

    func testTheSheetShowsTheRealHostAndRefusesOtherAddresses() {
        let node = BookmarkNode(title: "apple.com", url: URL(string: "https://apple.com@evil.example.invalid/apple.com")!)
        let sheet = BookmarkEditorSheet(subject: .existing(.shared, node),
                                        places: [BookmarkPlace(collection: .shared, folder: nil, title: "x", level: 0)], selected: nil)
        XCTAssertEqual(sheet.hostLabel.stringValue, "evil.example.invalid")
        var saved = 0
        sheet.onSave = { _, _, _ in saved += 1 }
        for address in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", ""] {
            sheet.addressField.stringValue = address
            sheet.refresh()
            XCTAssertFalse(sheet.saveButton.isEnabled, address)
            sheet.save(nil)
        }
        XCTAssertEqual(saved, 0)
        sheet.addressField.stringValue = "example.com"
        sheet.refresh()
        sheet.onSave = { _, _, _ in throw BookmarkError.notFound }
        sheet.save(nil)
        XCTAssertFalse(sheet.errorLabel.isHidden, "a failed save says why and keeps the sheet")
    }

    func testTemporaryEnvironmentLeavesNoFileOfItsOwn() throws {
        try store.edit(.shared) { try $0.insert([self.page("Shared")]) }
        let session = try environment.makeSession(mode: .ephemeral)
        XCTAssertEqual(session.bookmarks.collections, [.shared])
        XCTAssertNotNil(session.bookmarks.location(of: page("Shared").url))
        let controller = session.openWindow(url: nil)
        TestBrowserEnvironment.load(controller, url: URL(string: "https://private.example.invalid/")!, title: "Private")
        controller.addBookmark(nil)
        let sheet = try XCTUnwrap(controller.bookmarkSheet)
        XCTAssertEqual(sheet.placePopUp.itemArray.compactMap { ($0.representedObject as? BookmarkPlace)?.collection }, [.shared])
        sheet.cancel(nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: environment.workspace.bookmarksDirectory.path)
        XCTAssertEqual(files.filter { $0.contains(session.profile.id.uuidString) }, [])
    }

    func testMenuListsCollectionsAndFillsFoldersWhenTheyOpen() throws {
        let session = try environment.makeSession(mode: .persistent)
        let folder = BookmarkNode(folder: "Folder", children: [page("Inside"), BookmarkNode(folder: "Empty")])
        try store.edit(.profile(session.profile.id)) { try $0.insert([folder]) }
        try store.edit(.shared) { try $0.insert([self.page("Shared")]) }
        let menu = try bookmarksMenu()
        let fixed = menu.items.count
        session.bookmarks.updateMenu(menu)
        session.bookmarks.updateMenu(menu)
        let added = menu.items.dropFirst(fixed).filter { !$0.isSeparatorItem }
        XCTAssertEqual(added.map(\.title), ["个人收藏", "此环境", "Folder", "所有环境共享", "Shared"], "updating twice adds nothing twice")
        XCTAssertEqual(added.last?.representedObject as? URL, page("Shared").url)
        XCTAssertEqual(added.last?.action, #selector(BrowserActions.openBookmark(_:)))

        let submenu = try XCTUnwrap(added[added.startIndex + 2].submenu as? BookmarkFolderMenu)
        XCTAssertTrue(submenu.items.isEmpty)
        submenu.menuNeedsUpdate(submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Inside", "Empty"])
        let many = (0..<(SessionBookmarks.menuLimit + 5)).map { page("p\($0)") }
        XCTAssertEqual(SessionBookmarks.menuItems(for: many).count, SessionBookmarks.menuLimit + 1)
    }

    /// The favorites of the start page are the "Favorites" folder: no copy that could go its own way.
    func testStartPageFavoritesAppearAsAFolder() throws {
        let startPage = StartPageStore(fileURL: nil)
        let profile = Profile(name: "p", mode: .persistent)
        let bookmarks = SessionBookmarks(profile: profile, workspace: environment.workspace, history: BrowsingHistoryStore(fileURL: nil), startPage: startPage)
        _ = startPage.addFavorite(title: "Mine", address: "https://mine.example.invalid/")
        let menu = NSMenu()
        bookmarks.updateMenu(menu)
        let folder = try XCTUnwrap(menu.items.compactMap { $0.submenu as? BookmarkFolderMenu }.first)
        folder.menuNeedsUpdate(folder)
        XCTAssertEqual(folder.items.count, startPage.favorites.count)
        XCTAssertEqual(folder.items.last?.representedObject as? URL, URL(string: "https://mine.example.invalid/"))
        XCTAssertEqual(bookmarks.suggestions(for: "mine.example").first?.title, "Mine")
        XCTAssertTrue(try store.tree(.shared).isEmpty)
    }

    /// Opened by the user, so a bookmark may lead to an address in the local network that a page may not open.
    func testOpeningABookmarkIsTrustedLikeATypedAddress() throws {
        let server = try LoopbackHTTPServer(routes: [:], disconnectImmediately: true)
        defer { server.stop() }
        XCTAssertTrue(TestBrowserEnvironment.wait { server.port != nil })
        let url = URL(string: "http://127.0.0.1:\(try XCTUnwrap(server.port))/bookmark")!
        // With the real rules: the shared test session has none.
        let rules = try LocalNetworkGuard.loadBlocking(from: try XCTUnwrap(WKContentRuleListStore(url: environment.root)))
        let profile = Profile(name: "guard", mode: .ephemeral)
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, localNetworkRules: rules)
            .make(profile: profile, proxy: nil, processLanguages: [])
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "", diagnostics: SPIDiagnostics(), workspace: environment.workspace)
        XCTAssertTrue(session.blocksLocalNetwork)
        let controller = session.openWindow(url: nil)
        defer { controller.window.close() }
        TestBrowserEnvironment.load(controller, url: URL(string: "https://public.example.invalid/")!, title: "Public")
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.representedObject = url
        controller.openBookmark(item)
        XCTAssertTrue(TestBrowserEnvironment.wait(15) { controller.failedURL == url }, "the server was reached and hung up")
    }

    // MARK: Address bar

    private func type(_ text: String, in controller: BrowserWindowController) throws -> NSTextView {
        controller.window.makeKeyAndOrderFront(nil)
        controller.focusLocation(nil)
        let editor = try XCTUnwrap(controller.window.firstResponder as? NSTextView)
        editor.string = text
        controller.addressBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        return editor
    }

    private func press(_ selector: Selector, _ editor: NSTextView, _ bar: AddressBar) throws -> Bool {
        bar.control(try XCTUnwrap(editor.delegate as? NSControl), textView: editor, doCommandBy: selector)
    }

    func testSuggestionsAreChosenWithTheArrowKeysOnly() throws {
        try store.edit(.shared) { try $0.insert([self.page("Zebra"), self.page("Zebu")]) }
        let session = try environment.makeSession(mode: .persistent)
        let controller = session.openWindow(url: nil)
        let bar = controller.addressBar
        var submitted: [String] = [], opened: [URL] = []
        bar.onSubmit = { submitted.append($0) }
        bar.onOpenSuggestion = { opened.append($0) }

        var editor = try type("zeb", in: controller)
        XCTAssertEqual(bar.suggestionList.items.map(\.title), ["Zebra", "Zebu"])
        XCTAssertTrue(bar.suggestionList.items.allSatisfy(\.isBookmark))
        XCTAssertNil(bar.suggestionList.selected, "Return keeps opening what was typed")
        XCTAssertTrue(try press(#selector(NSResponder.insertNewline(_:)), editor, bar))
        XCTAssertEqual(submitted, ["zeb"])
        XCTAssertFalse(bar.suggestionList.isVisible)

        editor = try type("zeb", in: controller)
        XCTAssertTrue(try press(#selector(NSResponder.moveDown(_:)), editor, bar))
        XCTAssertTrue(try press(#selector(NSResponder.moveDown(_:)), editor, bar))
        XCTAssertEqual(bar.suggestionList.selected?.title, "Zebu")
        XCTAssertTrue(try press(#selector(NSResponder.moveDown(_:)), editor, bar))
        XCTAssertNil(bar.suggestionList.selected, "behind the last one is the typed text again")
        XCTAssertTrue(try press(#selector(NSResponder.moveUp(_:)), editor, bar))
        XCTAssertTrue(try press(#selector(NSResponder.moveUp(_:)), editor, bar))
        XCTAssertTrue(try press(#selector(NSResponder.insertNewline(_:)), editor, bar))
        XCTAssertEqual(opened, [try XCTUnwrap(page("Zebra").url)])
        XCTAssertEqual(submitted, ["zeb"])

        editor = try type("zeb", in: controller)
        XCTAssertTrue(try press(#selector(NSResponder.cancelOperation(_:)), editor, bar))
        XCTAssertFalse(bar.suggestionList.isVisible)
        XCTAssertTrue(controller.window.firstResponder is NSTextView, "the first Esc only closes the list")
        XCTAssertFalse(try press(#selector(NSResponder.moveDown(_:)), editor, bar), "without a list the key belongs to the text field")
        _ = try type("", in: controller)
        XCTAssertFalse(bar.suggestionList.isVisible)
    }

    func testClickingASuggestionOpensIt() throws {
        try store.edit(.shared) { try $0.insert([self.page("Zebra")]) }
        let session = try environment.makeSession(mode: .persistent)
        let controller = session.openWindow(url: nil)
        var opened: [URL] = []
        controller.addressBar.onOpenSuggestion = { opened.append($0) }
        _ = try type("zebra", in: controller)
        let row = try XCTUnwrap(controller.addressBar.suggestionList.rows.first)
        XCTAssertEqual(row.addressLabel.stringValue, "zebra.example.invalid/")
        XCTAssertTrue(row.accessibilityPerformPress())
        XCTAssertEqual(opened, [try XCTUnwrap(page("Zebra").url)])
        XCTAssertFalse(controller.addressBar.suggestionList.isVisible)
    }

    func testSuggestionsFollowHistoryAndBookmarks() throws {
        let session = try environment.makeSession(mode: .persistent)
        XCTAssertEqual(session.bookmarks.suggestions(for: "quokka"), [])
        session.history.recordVisit(URL(string: "https://quokka.example.invalid/")!, title: "Quokka")
        XCTAssertEqual(session.bookmarks.suggestions(for: "quokka").map(\.isBookmark), [false])
        try session.bookmarks.library.perform([{ store in
            try store.edit(.shared) { try $0.insert([BookmarkNode(title: "My quokka", url: URL(string: "https://quokka.example.invalid/")!)]) }
        }])
        XCTAssertEqual(session.bookmarks.suggestions(for: "quokka").map(\.title), ["My quokka"])
    }

    /// An agent works in the page while a person types: only its `focus` command may take the keyboard, and the list goes then.
    func testAgentsLeaveTheAddressBarAloneUntilTheyAskForTheFocus() async throws {
        try store.edit(.shared) { try $0.insert([self.page("Zebra")]) }
        let session = try environment.makeSession(mode: .persistent)
        let controller = session.openWindow(url: nil)
        let bridge = AgentBridgeServer(session: session, socketURL: environment.root.appendingPathComponent("unused.sock"))
        let editor = try type("zeb", in: controller)
        let bar = controller.addressBar
        XCTAssertTrue(bar.suggestionList.isVisible)
        let page = "data:text/html,%3Ctitle%3EAgent%3C%2Ftitle%3E%3Cinput%20id%3D'i'%3E"
        for request in [
            AgentRequest(action: .open, tab: 1, url: page), AgentRequest(action: .snapshot, tab: 1),
            AgentRequest(action: .fill, tab: 1, target: "#i", value: "text"), AgentRequest(action: .click, tab: 1, target: "#i"),
        ] {
            let response = await bridge.handle(request)
            XCTAssertTrue(response.ok, "\(request.action): \(response.error ?? "")")
            XCTAssertTrue(controller.window.firstResponder === editor, "\(request.action) took the keyboard")
            XCTAssertEqual(editor.string, "zeb", "\(request.action)")
        }
        XCTAssertTrue(bar.suggestionList.isVisible)
        let focus = await bridge.handle(AgentRequest(action: .focus, tab: 1))
        XCTAssertTrue(focus.ok, focus.error ?? "")
        XCTAssertFalse(bar.suggestionList.isVisible)
        XCTAssertTrue((controller.window.firstResponder as? NSView)?.isDescendant(of: controller.webView) == true)
    }

    // MARK: Bookmarks window

    private func reference(_ collection: BookmarkCollection, _ node: BookmarkNode?) -> BookmarkItem.Reference { .init(collection: collection, id: node?.id) }

    private func place(_ collection: BookmarkCollection, _ folder: BookmarkNode? = nil) -> BookmarkPlace {
        BookmarkPlace(collection: collection, folder: folder?.id, title: "", level: 0)
    }

    private func makeManager() throws -> (BookmarkManagerWindowController, one: BookmarkCollection, two: BookmarkCollection) {
        let one = Profile(name: "One", mode: .persistent), two = Profile(name: "Two", mode: .persistent)
        for profile in [one, two, Profile(name: "Temporary", mode: .ephemeral)] { try environment.workspace.profiles.insert(profile) }
        return (BookmarkManagerWindowController(library: BookmarkLibrary(workspace: environment.workspace)), .profile(one.id), .profile(two.id))
    }

    func testManagerListsSharedAndPersistentEnvironments() throws {
        let (manager, one, two) = try makeManager()
        XCTAssertEqual(manager.roots.map(\.reference.collection), [.shared, one, two])
        XCTAssertEqual(manager.roots.map(\.title), ["所有环境共享", "One", "Two"])
    }

    func testMovingCopyingAndDeletingCanBeUndone() throws {
        let (manager, one, two) = try makeManager()
        manager.changes.groupsByEvent = false
        func grouped(_ action: () throws -> Void) rethrows {
            manager.changes.beginUndoGrouping()
            defer { manager.changes.endUndoGrouping() }
            try action()
        }
        let a = page("A"), b = page("B"), c = page("C"), d = page("D")
        let folder = BookmarkNode(folder: "Folder", children: [c])
        try store.edit(.shared) { try $0.insert([a, b, folder]) }
        try store.edit(one) { try $0.insert([d]) }
        manager.reload()

        // Dropped in front of the second item, which is one of them.
        try grouped { try manager.transfer([reference(.shared, b), reference(one, d)], to: place(.shared), at: 1, copying: false) }
        XCTAssertEqual(try titles(.shared), ["A", "D", "B", "Folder"])
        XCTAssertEqual(try titles(one), [])
        try grouped { try manager.transfer([reference(.shared, folder)], to: place(two), copying: true) }
        XCTAssertEqual(try titles(two), ["Folder"])

        manager.select([reference(.shared, a), reference(.shared, b)], scrolling: false)
        XCTAssertEqual(manager.selection.map(\.title), ["A", "B"])
        grouped { manager.deleteSelection(nil) }
        XCTAssertEqual(try titles(.shared), ["D", "Folder"])

        manager.changes.undo()
        XCTAssertEqual(try titles(.shared), ["A", "D", "B", "Folder"])
        manager.changes.undo()
        XCTAssertEqual(try titles(two), [])
        manager.changes.undo()
        XCTAssertEqual(try titles(.shared), ["A", "B", "Folder"])
        XCTAssertEqual(try titles(one), ["D"])
        manager.changes.redo()
        XCTAssertEqual(try titles(.shared), ["A", "D", "B", "Folder"])
        XCTAssertEqual(try titles(one), [])
    }

    func testAFailingStepTakesTheOthersBack() throws {
        let (manager, one, _) = try makeManager()
        let a = page("A"), inner = BookmarkNode(folder: "Inner")
        let outer = BookmarkNode(folder: "Outer", children: [inner])
        try store.edit(.shared) { try $0.insert([outer]) }
        try store.edit(one) { try $0.insert([a]) }
        XCTAssertThrowsError(try manager.transfer([reference(one, a), reference(.shared, outer)], to: place(.shared, inner), copying: false)) {
            XCTAssertEqual($0 as? BookmarkError, .intoItself)
        }
        XCTAssertEqual(try titles(one), ["A"])
        XCTAssertEqual(try store.tree(.shared).nodes, [outer])
        XCTAssertFalse(manager.changes.canUndo)
    }

    func testSelectionAndOpenFoldersSurviveAReload() throws {
        let (manager, _, _) = try makeManager()
        let inside = page("Inside")
        let folder = BookmarkNode(folder: "Folder", children: [inside])
        try manager.library.perform([{ store in try store.edit(.shared) { try $0.insert([folder]) } }])
        let item = try XCTUnwrap(manager.roots.first?.children.first)
        manager.outline.expandItem(item)
        manager.select([reference(.shared, inside)])
        XCTAssertEqual(manager.selection.map(\.title), ["Inside"])
        try manager.library.perform([{ store in try store.edit(.shared) { try $0.insert([self.page("First")], at: 0) } }])
        XCTAssertEqual(manager.selection.map(\.title), ["Inside"])
    }

    func testSearchFindsBookmarksInFolders() {
        let tree = BookmarkTree([BookmarkNode(folder: "Work", children: [page("Report"), page("Other")]), page("Reporter")])
        XCTAssertEqual(BookmarkManagerWindowController.found("report", in: tree).map(\.title), ["Report", "Reporter"])
        XCTAssertEqual(BookmarkManagerWindowController.found("work", in: tree).map(\.title), ["Work"])
    }

    func testDraggedRowsNameThemselves() throws {
        let (manager, one, _) = try makeManager()
        let node = page("A")
        let writer = manager.outlineView(manager.outline, pasteboardWriterForItem: BookmarkItem(collection: one, node: node))
        let pasteboard = NSPasteboard(name: .init("safarier-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([try XCTUnwrap(writer)])
        XCTAssertEqual(BookmarkManagerWindowController.references(on: pasteboard), [reference(one, node)])
        XCTAssertEqual(pasteboard.string(forType: .string), node.url?.absoluteString)
        XCTAssertNil(manager.outlineView(manager.outline, pasteboardWriterForItem: manager.roots[0]), "a collection stays where it is")
    }

    func testImportSummaryAndExport() throws {
        let (manager, one, _) = try makeManager()
        try store.edit(one) { try $0.insert([BookmarkNode(title: "Known", url: URL(string: "https://known.example.invalid/")!)]) }
        let html = """
        <DL><DT><A HREF="https://known.example.invalid">Known</A><DT><A HREF="javascript:alert(1)">Bad</A>
        <DT><H3>New</H3><DL><DT><A HREF="https://new.example.invalid/">New page</A></DL></DL>
        """
        let file = try BookmarkImport(data: Data(html.utf8))
        var preview = try store.tree(one)
        let summary = BookmarkManagerWindowController.summary(of: file, result: try preview.merge(file.nodes))
        XCTAssertEqual(summary, """
        将添加 1 个书签和 1 个文件夹。
        1 个书签在同一文件夹里已经有了，不再重复添加。
        有 1 项不是网页地址，不会导入：
        • 脚本（javascript:）1 个
        """)
        XCTAssertEqual(try titles(one), ["Known"], "nothing is saved before the user agrees")
        try manager.add(file, to: place(one))
        XCTAssertEqual(try titles(one), ["Known", "New"])

        let target = environment.root.appendingPathComponent("export.html")
        try manager.export(place(one), to: target)
        XCTAssertEqual(try BookmarkImport(contentsOf: target).nodes.map(\.title), ["Known", "New"])
        try Data("{ broken".utf8).write(to: store.fileURL(for: .shared))
        XCTAssertThrowsError(try manager.export(place(.shared), to: target), "a damaged file is not exported as an empty one")
    }

    func testTheBookmarksWindowClosesWithTheLastBrowserWindow() throws {
        let session = try environment.makeSession(mode: .persistent)
        session.confirmsBeforeClose = false
        let controller = session.openWindow(url: nil)
        session.showBookmarks(nil)
        let window = try XCTUnwrap(session.bookmarkWindow?.window)
        XCTAssertTrue(window.isVisible)
        controller.window.close()
        XCTAssertNil(session.bookmarkWindow)
        XCTAssertFalse(window.isVisible)
    }

    func testDuplicatingAnEnvironmentCopiesItsBookmarks() throws {
        let model = ManagerModel(workspace: environment.workspace, credentials: InMemoryCredentialStore())
        let source = Profile(name: "Source", mode: .persistent)
        try environment.workspace.profiles.insert(source)
        try store.edit(.profile(source.id)) { try $0.insert([self.page("A")]) }
        model.reload()
        let copy = try XCTUnwrap(model.duplicate(source))
        XCTAssertEqual(try titles(.profile(copy.id)), ["A"])
        XCTAssertNotEqual(try store.tree(.profile(copy.id)).nodes[0].id, try store.tree(.profile(source.id)).nodes[0].id)
    }
}

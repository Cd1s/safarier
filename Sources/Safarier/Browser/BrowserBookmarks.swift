import AppKit
import SafarierCore

/// Bookmarks as one environment sees them: its own and the shared ones. A temporary environment has none of its own, so
/// nothing about it stays on disk unless the user adds a page to the shared bookmarks.
@MainActor
final class SessionBookmarks: NSObject {
    struct Location: Equatable {
        let collection: BookmarkCollection
        let node: BookmarkNode
        let folder: UUID?
    }

    let library: BookmarkLibrary
    let collections: [BookmarkCollection]
    /// The favorites of the start page: they stay in `start-page.json` and show up as a folder.
    let startPage: StartPageStore
    var onChange: (() -> Void)?

    private let history: BrowsingHistoryStore
    private var saved: (revision: [String?], places: [String: (BookmarkCollection, UUID)])?
    private var suggestionIndex: AddressSuggestions?
    private var isIndexStale = true

    init(profile: Profile, workspace: SafarierWorkspace, history: BrowsingHistoryStore, startPage: StartPageStore? = nil) {
        library = BookmarkLibrary(workspace: workspace)
        collections = SafarierWorkspace.bookmarkCollections(for: profile)
        self.history = history
        self.startPage = startPage ?? .shared
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(bookmarksChanged(_:)), name: BookmarkLibrary.didChangeNotification, object: library)
        center.addObserver(self, selector: #selector(sourcesChanged(_:)), name: BrowsingHistoryStore.didChangeNotification, object: history)
        center.addObserver(self, selector: #selector(sourcesChanged(_:)), name: StartPageStore.didChangeNotification, object: self.startPage)
    }

    @objc private func sourcesChanged(_ notification: Notification) { isIndexStale = true }

    @objc private func bookmarksChanged(_ notification: Notification) {
        isIndexStale = true
        onChange?()
    }

    /// The bookmark of a page, the environment's own one before a shared one.
    func location(of url: URL?) -> Location? {
        guard let url else { return nil }
        let revision = library.revision(of: collections)
        if saved?.revision != revision {
            var places: [String: (BookmarkCollection, UUID)] = [:]
            for collection in collections {
                for node in library.tree(collection).bookmarks {
                    guard let key = node.url.map(BookmarkAddress.key), places[key] == nil else { continue }
                    places[key] = (collection, node.id)
                }
            }
            saved = (revision, places)
        }
        guard let (collection, id) = saved?.places[BookmarkAddress.key(url)] else { return nil }
        let tree = library.tree(collection)
        guard let node = tree.node(id), let position = tree.position(of: id) else { return nil }
        return Location(collection: collection, node: node, folder: position.parent)
    }

    func suggestions(for query: String) -> [AddressSuggestions.Suggestion] {
        if isIndexStale || suggestionIndex == nil {
            let pages = collections.flatMap { library.tree($0).bookmarks }.compactMap { node in
                node.url.map { AddressSuggestions.Page(title: node.title, url: $0) }
            } + startPage.favorites.map { AddressSuggestions.Page(title: $0.title, url: $0.url) }
            suggestionIndex = AddressSuggestions(bookmarks: pages, history: history.entries, reusing: suggestionIndex)
            isIndexStale = false
        }
        return suggestionIndex?.matches(query) ?? []
    }

    // MARK: Menu

    /// More entries than this do not fit on any screen; the rest is in the bookmarks window.
    static let menuLimit = 300

    /// Fills in everything below the fixed commands of the Bookmarks menu.
    func updateMenu(_ menu: NSMenu) {
        for item in menu.items where item.tag == BrowserMenu.bookmarkTag { menu.removeItem(item) }
        var items: [NSMenuItem] = []
        let favorites = startPage.favorites.map { BookmarkNode(title: $0.title, url: $0.url) }
        if !favorites.isEmpty {
            items.append(.separator())
            items.append(Self.menuItem(for: BookmarkNode(folder: L10n.text("个人收藏"), children: favorites)))
        }
        for collection in collections {
            let nodes = library.tree(collection).nodes
            guard !nodes.isEmpty else { continue }
            items.append(.separator())
            let header = NSMenuItem(title: collection == .shared ? L10n.text("所有环境共享") : L10n.text("此环境"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            items.append(header)
            items += Self.menuItems(for: nodes)
        }
        for item in items {
            item.tag = BrowserMenu.bookmarkTag
            menu.addItem(item)
        }
    }

    static func menuItems(for nodes: [BookmarkNode]) -> [NSMenuItem] {
        var items = nodes.prefix(menuLimit).map(menuItem(for:))
        if nodes.count > menuLimit {
            items.append(NSMenuItem(title: L10n.text("还有 %lld 项…", nodes.count - menuLimit), action: #selector(BrowserActions.showBookmarks(_:)), keyEquivalent: ""))
        }
        return items
    }

    private static func menuItem(for node: BookmarkNode) -> NSMenuItem {
        let title = node.displayTitle.count > 60 ? String(node.displayTitle.prefix(59)) + "…" : node.displayTitle
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let url = node.url {
            item.action = #selector(BrowserActions.openBookmark(_:))
            item.representedObject = url
            item.toolTip = url.absoluteString
        } else {
            item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            item.submenu = BookmarkFolderMenu(title: title, nodes: node.children)
        }
        return item
    }
}

/// The submenu of a folder, filled when it opens: thousands of bookmarks must not slow down every shortcut.
@MainActor
final class BookmarkFolderMenu: NSMenu, NSMenuDelegate {
    private var nodes: [BookmarkNode] = []

    convenience init(title: String, nodes: [BookmarkNode]) {
        self.init(title: title)
        self.nodes = nodes
        delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard items.isEmpty else { return }
        if nodes.isEmpty {
            addItem(NSMenuItem(title: L10n.text("空文件夹"), action: nil, keyEquivalent: ""))
        } else {
            SessionBookmarks.menuItems(for: nodes).forEach(addItem)
        }
    }

    /// Bookmarks have no shortcuts. Saying so keeps AppKit from filling the menu on every key press.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool { false }
}

@MainActor
final class BookmarksMenuDelegate: NSObject, NSMenuDelegate {
    static let shared = BookmarksMenuDelegate()

    func menuNeedsUpdate(_ menu: NSMenu) { (NSApp.delegate as? BrowserSession)?.bookmarks.updateMenu(menu) }
}

// MARK: - Commands

extension BrowserWindowController {
    /// The page the star and ⇧⌘D are about.
    var bookmarkableURL: URL? { initialStartupTabURL }

    func updateBookmarkState() {
        let url = bookmarkableURL
        addressBar.setBookmarked(url.map { session.bookmarks.location(of: $0) != nil })
    }

    /// ⇧⌘D and the star: adds the page, or edits the bookmark it has.
    @objc func addBookmark(_ sender: Any?) {
        guard window.attachedSheet == nil, let url = bookmarkableURL else { return NSSound.beep() }
        let bookmarks = session.bookmarks
        let subject: BookmarkEditorSheet.Subject
        let selected: BookmarkPlace
        let known = bookmarks.location(of: url)
        if let known {
            subject = .existing(known.collection, known.node)
            selected = BookmarkPlace(collection: known.collection, folder: known.folder, title: "", level: 0)
        } else {
            subject = .newBookmark(title: failedURL == nil ? webView.title ?? "" : "", url: url)
            selected = BookmarkPlace(collection: bookmarks.collections[0], folder: nil, title: "", level: 0)
        }
        let sheet = BookmarkEditorSheet(subject: subject, places: bookmarks.library.places(in: bookmarks.collections, profiles: [session.profile]),
                                        selected: selected)
        sheet.onSave = { title, url, place in
            try bookmarks.library.perform(BookmarkLibrary.steps(for: subject, title: title, url: url, place: place, currentFolder: known?.folder))
        }
        sheet.onRemove = {
            guard let known else { return }
            try bookmarks.library.perform([{ store in try store.edit(known.collection) { $0.remove([known.node.id]) } }])
        }
        sheet.onClosed = { [weak self] in self?.bookmarkSheet = nil }
        bookmarkSheet = sheet
        sheet.present(attachedTo: window)
    }

    /// A bookmark is opened by the user, so it is trusted like a typed address. ⌘ opens it in a background tab.
    @objc func openBookmark(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
            session.openTab(in: self, url: url, background: true)
        } else {
            openURL(url)
        }
    }

    func validateBookmarkItem(_ item: NSMenuItem) -> Bool {
        let url = bookmarkableURL
        let isSaved = session.bookmarks.location(of: url) != nil
        item.title = isSaved ? L10n.text("编辑此页的书签…") : L10n.text("添加书签…")
        item.state = isSaved ? .on : .off
        return url != nil && window.attachedSheet == nil
    }
}

extension BrowserSession {
    @objc func showBookmarks(_ sender: Any?) { bookmarkManager().show() }

    @objc func importBookmarks(_ sender: Any?) {
        let manager = bookmarkManager()
        manager.show()
        manager.importBookmarks(sender)
    }

    @objc func exportBookmarks(_ sender: Any?) {
        let manager = bookmarkManager()
        manager.show()
        manager.exportBookmarks(sender)
    }

    /// Without a browser window, or with the bookmarks window in front.
    @objc func openBookmark(_ sender: Any?) {
        if let host = frontmostController { return host.openBookmark(sender) }
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        openWindow(url: url)
    }

    func openBookmarks(_ urls: [URL]) {
        var host = frontmostController
        for url in urls { host = openTab(in: host, url: url) }
    }

    private func bookmarkManager() -> BookmarkManagerWindowController {
        if let bookmarkWindow { return bookmarkWindow }
        let controller = BookmarkManagerWindowController(library: bookmarks.library, current: bookmarks.collections)
        controller.onOpen = { [weak self] in self?.openBookmarks($0) }
        controller.onClose = { [weak self] in self?.bookmarkWindow = nil }
        bookmarkWindow = controller
        return controller
    }
}

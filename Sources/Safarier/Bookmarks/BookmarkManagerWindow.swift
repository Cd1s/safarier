import AppKit
import SafarierCore
import UniformTypeIdentifiers

/// A row: a collection (`node` is nil), a folder or a bookmark.
@MainActor
final class BookmarkItem: NSObject {
    /// What identifies a row across reloads and on the pasteboard.
    struct Reference: Codable, Hashable {
        let collection: BookmarkCollection
        /// nil: the collection itself.
        let id: UUID?
    }

    let reference: Reference
    let node: BookmarkNode?
    let title: String
    let children: [BookmarkItem]

    init(collection: BookmarkCollection, node: BookmarkNode?, title: String, children: [BookmarkItem]) {
        reference = Reference(collection: collection, id: node?.id)
        self.node = node
        self.title = title
        self.children = children
    }

    convenience init(collection: BookmarkCollection, node: BookmarkNode) {
        self.init(collection: collection, node: node, title: node.displayTitle,
                  children: node.children.map { BookmarkItem(collection: collection, node: $0) })
    }

    var isContainer: Bool { node?.isFolder ?? true }
}

/// Shows and edits the bookmarks of all environments. Used by the manager and by every browser window.
@MainActor
final class BookmarkManagerWindowController: NSObject, NSWindowDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate,
    NSMenuDelegate, NSMenuItemValidation, NSSearchFieldDelegate {
    static let pasteboardType = NSPasteboard.PasteboardType("sh.safarier.bookmark-reference")
    /// More tabs than this at once is a slip of the hand rather than a wish.
    static let maximumOpenedAtOnce = 20

    let window: NSWindow
    let library: BookmarkLibrary
    let outline = BookmarkOutlineView()
    let searchField = NSSearchField()
    let changes = UndoManager()
    /// Opens bookmarks in the browser. nil in the manager, which has no page to show them in.
    var onOpen: (([URL]) -> Void)?
    var onClose: (() -> Void)?

    private let currentCollections: [BookmarkCollection]
    private(set) var roots: [BookmarkItem] = []
    private var expanded: Set<BookmarkItem.Reference>
    private var isRestoring = false
    private(set) var editor: BookmarkEditorSheet?
    private(set) var profiles: [Profile] = []

    /// `current`: the collections of the environment the window belongs to. They come first and start open.
    init(library: BookmarkLibrary, current: [BookmarkCollection] = [.shared]) {
        self.library = library
        currentCollections = current
        expanded = Set(current.map { .init(collection: $0, id: nil) })
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = L10n.text("书签")
        window.minSize = NSSize(width: 480, height: 260)
        window.delegate = self
        build()
        reload()
        NotificationCenter.default.addObserver(self, selector: #selector(libraryChanged(_:)), name: BookmarkLibrary.didChangeNotification, object: library)
    }

    private func build() {
        for (identifier, title, width) in [("title", L10n.text("名称"), 320.0), ("address", L10n.text("网址"), 380.0)] {
            let column = NSTableColumn(identifier: .init(identifier))
            column.title = title
            column.width = width
            column.minWidth = 100
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns.first
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.allowsMultipleSelection = true
        outline.usesAlternatingRowBackgroundColors = true
        outline.autoresizesOutlineColumn = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(openOrEdit(_:))
        outline.onDelete = { [weak self] in self?.deleteSelection(nil) }
        outline.registerForDraggedTypes([Self.pasteboardType])
        outline.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setAccessibilityLabel(L10n.text("书签"))
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        searchField.placeholderString = L10n.text("搜索书签")
        searchField.delegate = self
        let folder = button(L10n.text("新建文件夹"), #selector(newFolder(_:)))
        let importing = button(L10n.text("导入…"), #selector(importBookmarks(_:)))
        let exporting = button(L10n.text("导出…"), #selector(exportBookmarks(_:)))
        let bar = NSStackView(views: [searchField, folder, importing, exporting])
        bar.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [bar, scroll])
        stack.orientation = .vertical
        stack.spacing = 0
        for view in [bar, scroll] as [NSView] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        window.contentView = stack
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    func show() {
        if !window.isVisible { window.center() }
        reload()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(outline)
    }

    // MARK: Content

    /// The environment of this window first, then the shared bookmarks, then the other persistent environments.
    var collections: [BookmarkCollection] {
        var out = currentCollections
        if !out.contains(.shared) { out.append(.shared) }
        for profile in profiles where profile.mode == .persistent && !out.contains(.profile(profile.id)) { out.append(.profile(profile.id)) }
        return out
    }

    private var isSearching: Bool { !ProfileSearch.isBlank(searchField.stringValue) }

    @objc private func libraryChanged(_ notification: Notification) { reload() }

    func reload() {
        profiles = (try? library.workspace.profiles.all()) ?? profiles
        let selected = Set(selection.map(\.reference))
        let query = searchField.stringValue
        roots = collections.map { collection in
            var title = BookmarkLibrary.title(of: collection, profiles: profiles)
            if let error = library.error(collection) { title += " — " + L10n.text("无法读取：%@", DisplayText.describe(error)) }
            let tree = library.tree(collection)
            let children = isSearching
                ? Self.found(query, in: tree).map { BookmarkItem(collection: collection, node: $0) }
                : tree.nodes.map { BookmarkItem(collection: collection, node: $0) }
            return BookmarkItem(collection: collection, node: nil, title: title, children: children)
        }
        isRestoring = true
        defer { isRestoring = false }
        outline.reloadData()
        func expand(_ items: [BookmarkItem]) {
            for item in items where item.isContainer && (expanded.contains(item.reference) || (isSearching && item.node == nil)) {
                outline.expandItem(item)
                expand(item.children)
            }
        }
        expand(roots)
        select(selected, scrolling: false)
    }

    /// The bookmarks and folders that match, best first; folders come without their content.
    static func found(_ query: String, in tree: BookmarkTree) -> [BookmarkNode] {
        var nodes: [UUID: BookmarkNode] = [:]
        var items: [ProfileSearch.Item] = []
        tree.forEach { node, _ in
            nodes[node.id] = node
            items.append(.init(id: node.id, values: [.init(.name, node.displayTitle)] + (node.url.map { [.init(.url, $0.absoluteString)] } ?? [])))
        }
        return ProfileSearch(items: items).search(query).compactMap { nodes[$0.id] }
    }

    func select(_ references: Set<BookmarkItem.Reference>, scrolling: Bool = true) {
        let rows = IndexSet((0..<outline.numberOfRows).filter { (outline.item(atRow: $0) as? BookmarkItem).map { references.contains($0.reference) } ?? false })
        outline.selectRowIndexes(rows, byExtendingSelection: false)
        if scrolling, let first = rows.first { outline.scrollRowToVisible(first) }
    }

    var selection: [BookmarkItem] { outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? BookmarkItem } }

    /// The rows an action is for: a right click outside the selection means the clicked row.
    private var targets: [BookmarkItem] {
        let clicked = outline.clickedRow
        guard clicked >= 0, !outline.selectedRowIndexes.contains(clicked), let item = outline.item(atRow: clicked) as? BookmarkItem else { return selection }
        return [item]
    }

    /// Selected bookmarks and folders by collection, in the order of the window.
    private static func grouped(_ references: [BookmarkItem.Reference]) -> [(collection: BookmarkCollection, ids: Set<UUID>)] {
        var out: [(collection: BookmarkCollection, ids: Set<UUID>)] = []
        for reference in references {
            guard let id = reference.id else { continue }
            if let index = out.firstIndex(where: { $0.collection == reference.collection }) {
                out[index].ids.insert(id)
            } else {
                out.append((reference.collection, [id]))
            }
        }
        return out
    }

    private var places: [BookmarkPlace] { library.places(in: collections, profiles: profiles) }

    // MARK: Changes and undo

    /// Returns the error instead of showing it, for the sheets that have their own place for it.
    @discardableResult
    func change(_ name: String, _ steps: [(BookmarkStore) throws -> BookmarkChange]) throws -> BookmarkChange {
        let change = try library.perform(steps)
        if !change.isEmpty { registerUndo(of: change, name) }
        return change
    }

    private func registerUndo(of change: BookmarkChange, _ name: String) {
        changes.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.attempt { try target.change(name, [{ try $0.revert(change) }]) }
            }
        }
        changes.setActionName(name)
    }

    private func attempt(_ action: () throws -> Void) {
        do { try action() } catch { show(error) }
    }

    private func show(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = L10n.text("无法修改书签")
        alert.informativeText = DisplayText.describe(error)
        guard window.isVisible, window.attachedSheet == nil else {
            FileHandle.standardError.write(Data("[bookmarks] \(DisplayText.describe(error))\n".utf8))
            return
        }
        alert.beginSheetModal(for: window)
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { changes }

    /// ⌘Z of the browser menu; the menu of the manager sends `undo:`, which the window handles.
    @objc func performUndo(_ sender: Any?) { (activeUndoManager ?? changes).undo() }

    /// Text that is being typed has its own history.
    private var activeUndoManager: UndoManager? { (window.firstResponder as? NSTextView)?.undoManager }

    @objc func deleteSelection(_ sender: Any?) {
        let groups = Self.grouped(targets.map(\.reference))
        guard !groups.isEmpty else { return NSSound.beep() }
        attempt {
            try change(L10n.text("删除书签"), groups.map { group in { store in try store.edit(group.collection) { $0.remove(group.ids) } } })
        }
    }

    /// Puts items into a folder before `index`, from wherever they are.
    func transfer(_ references: [BookmarkItem.Reference], to place: BookmarkPlace, at index: Int? = nil, copying: Bool) throws {
        let groups = Self.grouped(references)
        guard !groups.isEmpty else { return }
        var position = index
        var steps: [(BookmarkStore) throws -> BookmarkChange] = []
        func add(_ group: (collection: BookmarkCollection, ids: Set<UUID>)) {
            let target = position
            steps.append { store in
                try store.transfer(group.ids, from: group.collection, to: place.collection, into: place.folder, at: target, copying: copying)
            }
        }
        // What comes from other collections first: it only pushes the position down, while a move inside the collection
        // also takes items away in front of it.
        for group in groups where group.collection != place.collection {
            add(group)
            position = position.map { $0 + library.tree(group.collection).topmost(group.ids).count }
        }
        for group in groups where group.collection == place.collection { add(group) }
        expanded.insert(.init(collection: place.collection, id: place.folder))
        try change(copying ? L10n.text("拷贝书签") : L10n.text("移动书签"), steps)
    }

    @objc private func moveToPlace(_ sender: Any?) { transferTargets(sender, copying: false) }
    @objc private func copyToPlace(_ sender: Any?) { transferTargets(sender, copying: true) }

    private func transferTargets(_ sender: Any?, copying: Bool) {
        guard let place = (sender as? NSMenuItem)?.representedObject as? BookmarkPlace else { return }
        attempt { try transfer(targets.map(\.reference), to: place, copying: copying) }
    }

    @objc func openOrEdit(_ sender: Any?) {
        guard let item = targets.first else { return }
        if item.isContainer {
            outline.isItemExpanded(item) ? outline.collapseItem(item) : outline.expandItem(item)
        } else if onOpen != nil {
            openSelection(sender)
        } else {
            editSelection(sender)
        }
    }

    @objc func openSelection(_ sender: Any?) {
        let urls = targets.compactMap { $0.node?.url }
        guard !urls.isEmpty, let onOpen else { return }
        onOpen(Array(urls.prefix(Self.maximumOpenedAtOnce)))
    }

    @objc func editSelection(_ sender: Any?) {
        guard window.attachedSheet == nil, let item = targets.first, let node = item.node,
              let position = library.tree(item.reference.collection).position(of: node.id) else { return NSSound.beep() }
        present(.existing(item.reference.collection, node), in: .init(collection: item.reference.collection, folder: position.parent, title: "", level: 0))
    }

    @objc func newFolder(_ sender: Any?) {
        guard window.attachedSheet == nil else { return NSSound.beep() }
        present(.newFolder, in: selectedPlace)
    }

    /// Where something new goes: into the selected folder, or next to the selected bookmark.
    private var selectedPlace: BookmarkPlace {
        guard let reference = selection.first?.reference else {
            return BookmarkPlace(collection: collections[0], folder: nil, title: "", level: 0)
        }
        let tree = library.tree(reference.collection)
        let folder = reference.id.flatMap { id in tree.node(id)?.isFolder == true ? id : tree.position(of: id)?.parent }
        return BookmarkPlace(collection: reference.collection, folder: folder, title: "", level: 0)
    }

    private func present(_ subject: BookmarkEditorSheet.Subject, in place: BookmarkPlace) {
        let sheet = BookmarkEditorSheet(subject: subject, places: places, selected: place)
        sheet.onSave = { [weak self] title, url, target in
            guard let self else { return }
            let name: String
            if case .newFolder = subject { name = L10n.text("新建文件夹") } else { name = L10n.text("编辑书签") }
            self.expanded.insert(.init(collection: target.collection, id: target.folder))
            try self.change(name, BookmarkLibrary.steps(for: subject, title: title, url: url, place: target, currentFolder: place.folder))
        }
        if case .existing(let collection, let node) = subject {
            sheet.onRemove = { [weak self] in
                try self?.change(L10n.text("删除书签"), [{ store in try store.edit(collection) { $0.remove([node.id]) } }])
            }
        }
        sheet.onClosed = { [weak self] in self?.editor = nil }
        editor = sheet
        sheet.present(attachedTo: window)
    }

    // MARK: Import and export

    @objc func importBookmarks(_ sender: Any?) {
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let panel = NSOpenPanel()
        panel.message = L10n.text("选择书签文件：浏览器导出的 HTML、Chrome 的 Bookmarks，或 Safari 的 Bookmarks.plist。")
        panel.prompt = L10n.text("继续")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // The file of Chrome has no extension, so the content decides and not the name.
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.readImport(from: url)
        }
    }

    private func readImport(from url: URL) {
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try BookmarkImport(contentsOf: url) } }.value
            guard let self else { return }
            switch result {
            case .success(let file): self.confirmImport(file, name: url.lastPathComponent)
            case .failure(let error):
                let alert = NSAlert()
                alert.messageText = L10n.text("无法导入「%@」", url.lastPathComponent)
                alert.informativeText = DisplayText.describe(error)
                alert.beginSheetModal(for: self.window)
            }
        }
    }

    private func confirmImport(_ file: BookmarkImport, name: String) {
        let alert = NSAlert()
        alert.messageText = L10n.text("从「%@」导入书签", name)
        let popUp = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
        BookmarkLibrary.fill(popUp.menu ?? NSMenu(), with: places)
        let wanted = selectedPlace
        if let item = popUp.itemArray.first(where: { ($0.representedObject as? BookmarkPlace)?.isSamePlace(as: wanted) == true }) { popUp.select(item) }
        let importButton = alert.addButton(withTitle: L10n.text("导入"))
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        let update = { [library] in
            let place = popUp.selectedItem?.representedObject as? BookmarkPlace ?? wanted
            var tree = library.tree(place.collection)
            do {
                let result = try tree.merge(file.nodes, into: place.folder)
                alert.informativeText = Self.summary(of: file, result: result)
                importButton.isEnabled = result.bookmarks + result.folders > 0
            } catch {
                alert.informativeText = DisplayText.describe(error)
                importButton.isEnabled = false
            }
        }
        let chooser = PopUpAction(popUp) { update(); alert.layout() }
        alert.accessoryView = popUp
        update()
        alert.beginSheetModal(for: window) { [weak self] response in
            withExtendedLifetime(chooser) {}
            guard response == .alertFirstButtonReturn, let self,
                  let place = popUp.selectedItem?.representedObject as? BookmarkPlace else { return }
            self.attempt { try self.add(file, to: place) }
        }
    }

    func add(_ file: BookmarkImport, to place: BookmarkPlace) throws {
        expanded.insert(.init(collection: place.collection, id: place.folder))
        try change(L10n.text("导入书签"), [{ store in try store.edit(place.collection) { try $0.merge(file.nodes, into: place.folder) } }])
    }

    /// What an import is going to do, in plain words.
    static func summary(of file: BookmarkImport, result: BookmarkTree.MergeResult) -> String {
        var lines = [L10n.text("将添加 %lld 个书签和 %lld 个文件夹。", result.bookmarks, result.folders)]
        if result.duplicates > 0 { lines.append(L10n.text("%lld 个书签在同一文件夹里已经有了，不再重复添加。", result.duplicates)) }
        if file.skippedCount > 0 {
            let reasons = BookmarkImport.Skipped.allCases.compactMap { reason -> String? in
                guard let count = file.skipped[reason] else { return nil }
                switch reason {
                case .script: return L10n.text("脚本（javascript:）%lld 个", count)
                case .data: return L10n.text("内嵌数据（data:）%lld 个", count)
                case .localFile: return L10n.text("本机文件（file:）%lld 个", count)
                case .otherScheme: return L10n.text("其他协议 %lld 个", count)
                case .invalid: return L10n.text("无效网址 %lld 个", count)
                }
            }
            lines.append(L10n.text("有 %lld 项不是网页地址，不会导入：", file.skippedCount))
            lines += reasons.map { "• " + $0 }
        }
        return lines.joined(separator: "\n")
    }

    @objc func exportBookmarks(_ sender: Any?) {
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = L10n.text("书签") + ".html"
        let popUp = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
        BookmarkLibrary.fill(popUp.menu ?? NSMenu(), with: places)
        let wanted = selectedPlace
        if let item = popUp.itemArray.first(where: { ($0.representedObject as? BookmarkPlace)?.isSamePlace(as: wanted) == true }) { popUp.select(item) }
        let accessory = NSStackView(views: [NSTextField(labelWithString: L10n.text("导出：")), popUp])
        accessory.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        panel.accessoryView = accessory
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url, let place = popUp.selectedItem?.representedObject as? BookmarkPlace else { return }
            self.attempt { try self.export(place, to: url) }
        }
    }

    func export(_ place: BookmarkPlace, to url: URL) throws {
        // An unreadable file would look like an empty one.
        if let error = library.error(place.collection) { throw error }
        guard let nodes = library.tree(place.collection).children(of: place.folder) else { throw BookmarkError.notFound }
        try Data(BookmarkHTML.export(nodes, title: place.title).utf8).write(to: url, options: .atomic)
    }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let targets = targets
        let nodes = targets.compactMap(\.node)
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if onOpen != nil, nodes.contains(where: { !$0.isFolder }) { add(L10n.text("打开"), #selector(openSelection(_:))) }
        if nodes.count == 1, targets.count == 1 { add(L10n.text("编辑…"), #selector(editSelection(_:))) }
        add(L10n.text("新建文件夹…"), #selector(newFolder(_:)))
        guard !nodes.isEmpty else { return }
        menu.addItem(.separator())
        let places = places
        for (title, action) in [(L10n.text("移到"), #selector(moveToPlace(_:))), (L10n.text("拷贝到"), #selector(copyToPlace(_:)))] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            BookmarkLibrary.fill(submenu, with: places, action: action, target: self)
            item.submenu = submenu
            menu.addItem(item)
        }
        menu.addItem(.separator())
        add(L10n.text("删除"), #selector(deleteSelection(_:)))
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(performUndo(_:)) {
            let manager = activeUndoManager ?? changes
            item.title = manager.canUndo ? manager.undoMenuItemTitle : L10n.text("撤销")
            return manager.canUndo
        }
        return true
    }

    // The menu bar of the browser sends these to the window in front.
    @objc func closeTab(_ sender: Any?) { window.performClose(sender) }
    @objc func closeWindow(_ sender: Any?) { window.performClose(sender) }
    @objc func showFind(_ sender: Any?) { window.makeFirstResponder(searchField) }

    func windowWillClose(_ notification: Notification) {
        changes.removeAllActions()
        onClose?()
    }

    func controlTextDidChange(_ notification: Notification) { reload() }

    // MARK: Outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? BookmarkItem)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? BookmarkItem)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? BookmarkItem)?.isContainer ?? false }

    func outlineViewItemDidExpand(_ notification: Notification) { remember(notification, true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { remember(notification, false) }

    private func remember(_ notification: Notification, _ isExpanded: Bool) {
        guard !isRestoring, !isSearching, let item = notification.userInfo?["NSObject"] as? BookmarkItem else { return }
        if isExpanded { expanded.insert(item.reference) } else { expanded.remove(item.reference) }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? BookmarkItem, let column else { return nil }
        let cell = outlineView.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView ?? Self.makeCell(column.identifier)
        if column.identifier.rawValue == "title" {
            cell.textField?.stringValue = item.title
            cell.textField?.font = item.node == nil ? .systemFont(ofSize: 13, weight: .semibold) : .systemFont(ofSize: 13)
            let symbol: String
            if item.node == nil {
                symbol = item.reference.collection == .shared ? "books.vertical" : "person.crop.square"
            } else {
                symbol = item.isContainer ? "folder" : "globe"
            }
            cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            cell.toolTip = item.title
        } else {
            cell.textField?.stringValue = item.node?.url?.absoluteString ?? ""
            cell.textField?.textColor = .secondaryLabelColor
            cell.toolTip = item.node?.url?.absoluteString
        }
        return cell
    }

    private static func makeCell(_ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cell.addSubview(text)
        cell.textField = text
        var leading = cell.leadingAnchor
        if identifier.rawValue == "title" {
            let image = NSImageView()
            image.contentTintColor = .secondaryLabelColor
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 18),
            ])
            leading = image.trailingAnchor
        }
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leading, constant: 4),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    // MARK: Drag and drop

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let item = item as? BookmarkItem, let node = item.node, let data = try? JSONEncoder().encode(item.reference) else { return nil }
        let entry = NSPasteboardItem()
        entry.setData(data, forType: Self.pasteboardType)
        if let url = node.url {
            entry.setString(url.absoluteString, forType: .URL)
            entry.setString(url.absoluteString, forType: .string)
        }
        return entry
    }

    static func references(on pasteboard: NSPasteboard) -> [BookmarkItem.Reference] {
        (pasteboard.pasteboardItems ?? []).compactMap { entry in
            entry.data(forType: pasteboardType).flatMap { try? JSONDecoder().decode(BookmarkItem.Reference.self, from: $0) }
        }
    }

    /// ⌥ copies, as in the Finder.
    private static func copies(_ info: NSDraggingInfo) -> Bool { !info.draggingSourceOperationMask.contains(.move) }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        // Search results are in the order of the ranking: there is no place between them.
        guard !isSearching, let target = item as? BookmarkItem, target.isContainer else { return [] }
        let references = Self.references(on: info.draggingPasteboard)
        guard !references.isEmpty else { return [] }
        if Self.copies(info) { return .copy }
        let tree = library.tree(target.reference.collection)
        let isInsideItself = references.contains { reference in
            guard reference.collection == target.reference.collection, let id = reference.id, let folder = target.reference.id,
                  let dragged = tree.node(id) else { return false }
            return BookmarkTree([dragged]).node(folder) != nil
        }
        return isInsideItself ? [] : .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let target = item as? BookmarkItem else { return false }
        let place = BookmarkPlace(collection: target.reference.collection, folder: target.reference.id, title: target.title, level: 0)
        do {
            try transfer(Self.references(on: info.draggingPasteboard), to: place, at: index == NSOutlineViewDropOnItemIndex ? nil : index,
                         copying: Self.copies(info))
            return true
        } catch {
            show(error)
            return false
        }
    }
}

/// Deletes with the backspace key.
final class BookmarkOutlineView: NSOutlineView {
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let isPlain = event.modifierFlags.intersection([.option, .control]).isEmpty
        if isPlain, let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value, key == 0x7F || key == 0xF728 {
            onDelete?()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// Calls a closure when another item is chosen.
@MainActor
private final class PopUpAction: NSObject {
    private let action: () -> Void

    init(_ popUp: NSPopUpButton, action: @escaping () -> Void) {
        self.action = action
        super.init()
        popUp.target = self
        popUp.action = #selector(run(_:))
    }

    @objc private func run(_ sender: Any?) { action() }
}

/// The bookmarks window of the manager.
@MainActor
enum ManagerBookmarks {
    private(set) static var controller: BookmarkManagerWindowController?

    static func show(workspace: SafarierWorkspace, selecting profile: Profile?) {
        let controller = controller ?? BookmarkManagerWindowController(library: BookmarkLibrary(workspace: workspace))
        controller.onClose = { self.controller = nil }
        self.controller = controller
        controller.show()
        if let profile, profile.mode == .persistent { controller.select([.init(collection: .profile(profile.id), id: nil)]) }
    }
}

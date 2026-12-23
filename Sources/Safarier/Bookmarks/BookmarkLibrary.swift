import AppKit
import SafarierCore

/// A folder something can be put into; `folder` is nil for the top level of a collection.
struct BookmarkPlace: Equatable {
    let collection: BookmarkCollection
    let folder: UUID?
    let title: String
    let level: Int

    func isSamePlace(as other: BookmarkPlace) -> Bool { collection == other.collection && folder == other.folder }
}

/// The bookmarks as the windows of one process see them: read once, read again after any process has changed them.
@MainActor
final class BookmarkLibrary: NSObject {
    static let didChangeNotification = Notification.Name("SafarierBookmarksDidChange")
    private static let distributedName = Notification.Name("sh.safarier.bookmarks.changed")
    private static let senderKey = "pid"

    let workspace: SafarierWorkspace
    var store: BookmarkStore { workspace.bookmarks }
    private var cache: [BookmarkCollection: (revision: String?, tree: BookmarkTree, error: Error?)] = [:]
    private var scope: String { ProfilesSyncNotification.workspaceScope(for: workspace.root) }

    init(workspace: SafarierWorkspace) {
        self.workspace = workspace
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(changedElsewhere(_:)), name: Self.distributedName, object: scope, suspensionBehavior: .deliverImmediately
        )
    }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    @objc private func changedElsewhere(_ notification: Notification) {
        guard notification.userInfo?[Self.senderKey] as? Int != Int(getpid()) else { return }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    /// Empty when the file cannot be read; `error(_:)` says why.
    func tree(_ collection: BookmarkCollection) -> BookmarkTree { load(collection).tree }

    func error(_ collection: BookmarkCollection) -> Error? { load(collection).error }

    /// Changes with the content of any of the collections.
    func revision(of collections: [BookmarkCollection]) -> [String?] { collections.map(store.revision(of:)) }

    private func load(_ collection: BookmarkCollection) -> (tree: BookmarkTree, error: Error?) {
        // The revision first: a write in between is noticed the next time instead of never.
        let revision = store.revision(of: collection)
        if let known = cache[collection], known.revision == revision { return (known.tree, known.error) }
        var tree = BookmarkTree(), failure: Error?
        do { tree = try store.tree(collection) } catch { failure = error }
        cache[collection] = (revision, tree, failure)
        return (tree, failure)
    }

    @discardableResult
    func perform(_ steps: [(BookmarkStore) throws -> BookmarkChange]) throws -> BookmarkChange {
        let change = try store.perform(steps)
        guard !change.isEmpty else { return change }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        DistributedNotificationCenter.default().postNotificationName(
            Self.distributedName, object: scope, userInfo: [Self.senderKey: Int(getpid())], deliverImmediately: true
        )
        return change
    }

    static func title(of collection: BookmarkCollection, profiles: [Profile]) -> String {
        switch collection {
        case .shared: return L10n.text("所有环境共享")
        case .profile(let id): return profiles.first { $0.id == id }?.name ?? L10n.text("环境")
        }
    }

    /// The collections with all their folders, in the order of the tree.
    func places(in collections: [BookmarkCollection], profiles: [Profile]) -> [BookmarkPlace] {
        collections.flatMap { collection -> [BookmarkPlace] in
            var out = [BookmarkPlace(collection: collection, folder: nil, title: Self.title(of: collection, profiles: profiles), level: 0)]
            tree(collection).forEach { node, path in
                if node.isFolder { out.append(BookmarkPlace(collection: collection, folder: node.id, title: node.displayTitle, level: path.count + 1)) }
            }
            return out
        }
    }

    /// Fills a pop-up button or submenu. Folder names may repeat, so items are told apart by `representedObject`.
    static func fill(_ menu: NSMenu, with places: [BookmarkPlace], action: Selector? = nil, target: AnyObject? = nil) {
        menu.removeAllItems()
        for place in places {
            if place.level == 0, !menu.items.isEmpty { menu.addItem(.separator()) }
            let item = NSMenuItem(title: place.title, action: action, keyEquivalent: "")
            item.target = target
            item.indentationLevel = min(place.level, 15)
            item.image = NSImage(systemSymbolName: place.level == 0 ? "books.vertical" : "folder", accessibilityDescription: nil)
            item.representedObject = place
            menu.addItem(item)
        }
    }
}

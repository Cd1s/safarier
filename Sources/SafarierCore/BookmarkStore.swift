import Foundation

/// Where bookmarks are kept: with one environment, or for all of them.
public enum BookmarkCollection: Codable, Hashable, Sendable {
    case shared
    case profile(UUID)
}

/// What an action changed, enough to take it back.
public struct BookmarkChange: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let collection: BookmarkCollection
        let before: BookmarkTree
        let after: BookmarkTree
    }

    let entries: [Entry]

    public var isEmpty: Bool { entries.allSatisfy { $0.before == $0.after } }
    public var collections: [BookmarkCollection] { entries.map(\.collection) }
}

/// Reads and writes `bookmarks/shared.json` and `bookmarks/<PROFILE_ID>.json`.
///
/// The manager and every running environment may change them at the same time. Each change therefore reads the file,
/// edits it and writes it back under the file lock of `RecordRepository`. A file that cannot be read (damaged, or written
/// by a newer version) is never overwritten: the change fails instead.
public struct BookmarkStore: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func fileURL(for collection: BookmarkCollection) -> URL {
        switch collection {
        case .shared: return directory.appendingPathComponent("shared.json")
        case .profile(let id): return directory.appendingPathComponent("\(id.uuidString).json")
        }
    }

    private func repository(_ collection: BookmarkCollection) -> RecordRepository<BookmarkNode> {
        RecordRepository(store: JSONDocumentStore<BookmarkNode>(fileURL: fileURL(for: collection), privateFile: true))
    }

    public func tree(_ collection: BookmarkCollection) throws -> BookmarkTree {
        BookmarkTree(try repository(collection).all())
    }

    /// `body` works on the latest state. Nothing is written when it throws or breaks a limit.
    @discardableResult
    public func edit(_ collection: BookmarkCollection, _ body: (inout BookmarkTree) throws -> Void) throws -> BookmarkChange {
        // Like the browsing history: which sites somebody keeps is nobody else's business.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entry = try repository(collection).mutateAll { nodes -> BookmarkChange.Entry in
            let before = BookmarkTree(nodes)
            var after = before
            try body(&after)
            try after.checkLimits()
            nodes = after.nodes
            return .init(collection: collection, before: before, after: after)
        }
        return BookmarkChange(entries: [entry])
    }

    /// Moves or copies items, also between collections. Copies get new IDs.
    ///
    /// Between two files the target is written first: when something goes wrong in the middle, the items exist twice
    /// rather than not at all.
    @discardableResult
    public func transfer(_ ids: Set<UUID>, from source: BookmarkCollection, to target: BookmarkCollection, into parent: UUID? = nil,
                         at index: Int? = nil, copying: Bool) throws -> BookmarkChange {
        if source == target {
            return try edit(source) { tree in
                guard copying else { return try tree.move(ids, into: parent, at: index) }
                let nodes = tree.topmost(ids)
                guard !nodes.isEmpty else { throw BookmarkError.notFound }
                try tree.insert(nodes.map { $0.copied() }, into: parent, at: index)
            }
        }
        let nodes = try tree(source).topmost(ids)
        guard !nodes.isEmpty else { throw BookmarkError.notFound }
        let added = try edit(target) { try $0.insert(copying ? nodes.map { $0.copied() } : nodes, into: parent, at: index) }
        guard !copying else { return added }
        do {
            let removed = try edit(source) { tree in
                // Somebody changed them since they were read: moving the old state would lose that.
                guard tree.topmost(ids) == nodes else { throw BookmarkError.changedMeanwhile }
                tree.remove(ids)
            }
            return BookmarkChange(entries: added.entries + removed.entries)
        } catch {
            _ = try? revert(added)
            throw error
        }
    }

    /// Takes a change back and returns the change that does it again.
    @discardableResult
    public func revert(_ change: BookmarkChange) throws -> BookmarkChange {
        var done: [BookmarkChange.Entry] = []
        do {
            for entry in change.entries.reversed() {
                done += try edit(entry.collection) { tree in
                    guard tree == entry.after else { throw BookmarkError.changedMeanwhile }
                    tree = entry.before
                }.entries
            }
        } catch {
            for entry in done.reversed() {
                _ = try? edit(entry.collection) { tree in if tree == entry.after { tree = entry.before } }
            }
            throw error
        }
        return BookmarkChange(entries: done)
    }

    /// Several steps as one action: when one fails, those before it are taken back.
    @discardableResult
    public func perform(_ steps: [(BookmarkStore) throws -> BookmarkChange]) throws -> BookmarkChange {
        var done = BookmarkChange(entries: [])
        do {
            for step in steps { done = BookmarkChange(entries: done.entries + (try step(self)).entries) }
        } catch {
            _ = try? revert(done)
            throw error
        }
        return done
    }

    /// For a duplicated environment. Does nothing when there is nothing to copy.
    public func copyBookmarks(from source: Profile, to target: Profile) throws {
        guard source.mode == .persistent, target.mode == .persistent else { return }
        let nodes = try tree(.profile(source.id)).nodes
        guard !nodes.isEmpty else { return }
        try edit(.profile(target.id)) { $0 = BookmarkTree(nodes.map { $0.copied() }) }
    }

    public func removeBookmarks(of profileID: UUID) {
        let url = fileURL(for: .profile(profileID))
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("lock"))
    }

    /// Changes whenever the file was replaced, by whichever process.
    public func revision(of collection: BookmarkCollection) -> String? {
        var info = stat()
        guard stat(fileURL(for: collection).path, &info) == 0 else { return nil }
        return "\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec)-\(info.st_mtimespec.tv_nsec)"
    }
}

public extension SafarierWorkspace {
    /// Bookmarks of all environments: `shared.json` and one file per persistent environment that has any.
    var bookmarksDirectory: URL { root.appendingPathComponent("bookmarks", isDirectory: true) }
    var bookmarks: BookmarkStore { BookmarkStore(directory: bookmarksDirectory) }

    /// The collections an environment shows, its own one first. A temporary environment only has the shared bookmarks:
    /// nothing of it may stay on disk.
    static func bookmarkCollections(for profile: Profile) -> [BookmarkCollection] {
        profile.mode == .persistent ? [.profile(profile.id), .shared] : [.shared]
    }
}

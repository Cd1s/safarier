import XCTest
@testable import SafarierCore

final class BookmarkTreeTests: XCTestCase {
    private func page(_ title: String, _ address: String? = nil) -> BookmarkNode {
        BookmarkNode(title: title, url: URL(string: address ?? "https://\(title).example.com/")!)
    }

    /// Titles with their folders, for comparing whole trees.
    private func outline(_ tree: BookmarkTree) -> [String] {
        var out: [String] = []
        tree.forEach { node, path in out.append((path + [node.title]).joined(separator: "/") + (node.isFolder ? "/" : "")) }
        return out
    }

    func testMoveCountsTheDropPositionBeforeTheMove() throws {
        let nodes = ["a", "b", "c", "d"].map { page($0) }
        var tree = BookmarkTree(nodes)
        try tree.move([nodes[0].id], into: nil, at: 3)
        XCTAssertEqual(outline(tree), ["b", "c", "a", "d"])
        try tree.move([nodes[3].id, nodes[0].id], into: nil, at: 0)
        XCTAssertEqual(outline(tree), ["a", "d", "b", "c"], "several items keep their order")
        try tree.move([nodes[1].id], into: nil, at: 2)
        XCTAssertEqual(outline(tree), ["a", "d", "b", "c"], "dropping an item where it is changes nothing")
    }

    func testMoveIntoFolderAndNeverIntoItself() throws {
        let inner = BookmarkNode(folder: "inner"), leaf = page("leaf"), other = page("other")
        let outer = BookmarkNode(folder: "outer", children: [inner, leaf])
        var tree = BookmarkTree([outer, other])
        try tree.move([other.id, leaf.id], into: inner.id)
        XCTAssertEqual(outline(tree), ["outer/", "outer/inner/", "outer/inner/leaf", "outer/inner/other"])
        let before = tree
        XCTAssertThrowsError(try tree.move([outer.id], into: inner.id)) { XCTAssertEqual($0 as? BookmarkError, .intoItself) }
        XCTAssertThrowsError(try tree.move([outer.id], into: outer.id)) { XCTAssertEqual($0 as? BookmarkError, .intoItself) }
        XCTAssertThrowsError(try tree.move([outer.id], into: leaf.id)) { XCTAssertEqual($0 as? BookmarkError, .notFound) }
        XCTAssertThrowsError(try tree.move([UUID()], into: nil)) { XCTAssertEqual($0 as? BookmarkError, .notFound) }
        XCTAssertEqual(tree, before, "a refused move changes nothing")
    }

    func testSelectionInsideASelectedFolderCountsOnce() throws {
        let leaf = page("leaf")
        let folder = BookmarkNode(folder: "folder", children: [leaf])
        var tree = BookmarkTree([folder, page("last")])
        XCTAssertEqual(tree.topmost([leaf.id, folder.id]).map(\.id), [folder.id])
        XCTAssertEqual(tree.remove([leaf.id, folder.id]).map(\.id), [folder.id])
        XCTAssertEqual(outline(tree), ["last"])
    }

    func testInsertKeepsIDsUnique() throws {
        let leaf = page("leaf")
        var tree = BookmarkTree([leaf])
        try tree.insert([BookmarkNode(folder: "again", children: [leaf])])
        var ids: [UUID] = []
        tree.forEach { node, _ in ids.append(node.id) }
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertEqual(tree.node(leaf.id)?.title, "leaf")
    }

    func testUpdateRefusesAddressesThatAreNotWebsites() throws {
        let leaf = page("leaf")
        let folder = BookmarkNode(folder: "folder")
        var tree = BookmarkTree([leaf, folder])
        for address in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", "https://"] {
            guard let url = URL(string: address) else { continue }
            XCTAssertThrowsError(try tree.update(leaf.id, title: "x", url: url), address)
        }
        try tree.update(leaf.id, title: " new\n\u{202E}title ", url: URL(string: "http://new.example.com/")!)
        XCTAssertEqual(tree.node(leaf.id)?.title, "new title")
        XCTAssertEqual(tree.node(leaf.id)?.url?.host, "new.example.com")
        try tree.update(folder.id, title: "renamed", url: leaf.url)
        XCTAssertEqual(tree.node(folder.id)?.isFolder, true, "a folder stays a folder")
    }

    func testMergeJoinsFoldersAndSkipsKnownAddressesPerFolder() throws {
        var tree = BookmarkTree([
            BookmarkNode(folder: "Work", children: [page("old", "https://Example.com")]),
            page("top", "https://example.com/"),
        ])
        let result = try tree.merge([
            BookmarkNode(folder: "Work", children: [page("same", "https://example.com:443/"), page("new", "https://example.com/new")]),
            BookmarkNode(folder: "Work", children: [page("twice", "https://example.com/new")]),
            BookmarkNode(folder: "Fun", children: [page("other", "https://example.com/")]),
        ])
        XCTAssertEqual(result, .init(bookmarks: 2, folders: 1, duplicates: 2))
        XCTAssertEqual(outline(tree), ["Work/", "Work/old", "Work/new", "top", "Fun/", "Fun/other"])
        XCTAssertEqual(try tree.merge([page("again", "https://example.com/")]), .init(duplicates: 1), "importing again adds nothing")
    }

    func testLimitsLeaveTheTreeUntouched() throws {
        var deep = BookmarkNode(folder: "level")
        for _ in 1..<BookmarkTree.maximumDepth { deep = BookmarkNode(folder: "level", children: [deep]) }
        var tree = BookmarkTree([deep])
        XCTAssertNoThrow(try tree.checkLimits())
        let target = BookmarkNode(folder: "target")
        try tree.insert([target])
        let before = tree
        XCTAssertThrowsError(try tree.move([deep.id], into: target.id)) {
            XCTAssertEqual($0 as? BookmarkError, .tooDeep(limit: BookmarkTree.maximumDepth))
        }
        let many = (0..<BookmarkTree.maximumItems).map { page("p", "https://example.com/\($0)") }
        XCTAssertThrowsError(try tree.insert(many)) { XCTAssertEqual($0 as? BookmarkError, .tooMany(limit: BookmarkTree.maximumItems)) }
        XCTAssertEqual(tree, before)
    }

    func testAddressKeyAndRealHost() {
        func key(_ text: String) -> String { BookmarkAddress.key(URL(string: text)!) }
        XCTAssertEqual(key("HTTPS://Example.com:443"), key("https://example.com/"))
        XCTAssertNotEqual(key("http://example.com/"), key("https://example.com/"))
        XCTAssertNotEqual(key("https://example.com/a"), key("https://example.com/A"))
        XCTAssertNotEqual(key("https://example.com/?a"), key("https://example.com/#a"))
        XCTAssertNotEqual(key("https://user@example.com/"), key("https://example.com/"))
        XCTAssertEqual(BookmarkAddress.realHost(of: URL(string: "https://apple.com@example.com:8443/apple.com")!), "example.com:8443")
        // The first letter is Cyrillic.
        for address in ["https://\u{0430}pple.com/", "https://%D0%B0pple.com/", "https://xn--pple-43d.com/"] {
            XCTAssertEqual(BookmarkAddress.realHost(of: URL(string: address)!), "xn--pple-43d.com", address)
        }
        if let url = URL(string: "https://apple.com%2Fx.example.com/") {
            XCTAssertNotEqual(BookmarkAddress.realHost(of: url), "apple.com")
        }
    }
}

final class BookmarkStoreTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }
    private var store: BookmarkStore { workspace.bookmarks }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func page(_ title: String) -> BookmarkNode {
        BookmarkNode(title: title, url: URL(string: "https://\(title).example.com/a?b=c%20d")!, addedAt: Date())
    }

    private func titles(_ collection: BookmarkCollection) throws -> [String] { try store.tree(collection).nodes.map(\.title) }

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    func testCollectionsAreSeparatePrivateFiles() throws {
        let profile = UUID()
        XCTAssertTrue(try store.tree(.shared).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.bookmarksDirectory.path), "reading creates nothing")
        let folder = BookmarkNode(folder: "文件夹", children: [page("one")], addedAt: Date())
        try store.edit(.shared) { try $0.insert([folder]) }
        try store.edit(.profile(profile)) { try $0.insert([self.page("two")]) }
        XCTAssertEqual(try store.tree(.shared).nodes, [folder], "IDs, dates and addresses survive the file")
        XCTAssertEqual(try titles(.profile(profile)), ["two"])
        XCTAssertEqual(store.fileURL(for: .shared), root.appendingPathComponent("bookmarks/shared.json"))
        XCTAssertEqual(store.fileURL(for: .profile(profile)), root.appendingPathComponent("bookmarks/\(profile.uuidString).json"))
        XCTAssertEqual(try permissions(workspace.bookmarksDirectory), 0o700)
        XCTAssertEqual(try permissions(store.fileURL(for: .shared)), 0o600)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL(for: .shared))) as? [String: Any]
        XCTAssertEqual(json?["version"] as? Int, 1)
    }

    func testUnreadableFilesAreNeverOverwritten() throws {
        try FileManager.default.createDirectory(at: workspace.bookmarksDirectory, withIntermediateDirectories: true)
        let file = store.fileURL(for: .shared)
        for content in [#"{"version": 99, "records": []}"#, "{ broken", #"{"version": 1, "records": [{"id": "x"}]}"#] {
            try Data(content.utf8).write(to: file)
            XCTAssertThrowsError(try store.tree(.shared))
            XCTAssertThrowsError(try store.edit(.shared) { try $0.insert([self.page("new")]) })
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), content)
        }
    }

    func testFailedEditWritesNothing() throws {
        try store.edit(.shared) { try $0.insert([self.page("one")]) }
        let before = try Data(contentsOf: store.fileURL(for: .shared))
        XCTAssertThrowsError(try store.edit(.shared) { tree in
            tree.remove(Set(tree.nodes.map(\.id)))
            throw BookmarkError.notFound
        })
        XCTAssertEqual(try Data(contentsOf: store.fileURL(for: .shared)), before)
    }

    func testMoveBetweenCollectionsAndBack() throws {
        let profile = BookmarkCollection.profile(UUID())
        let one = page("one"), two = page("two")
        try store.edit(.shared) { try $0.insert([one, two]) }
        let move = try store.transfer([one.id], from: .shared, to: profile, copying: false)
        XCTAssertEqual(try titles(.shared), ["two"])
        XCTAssertEqual(try store.tree(profile).nodes, [one], "a moved bookmark keeps its ID")
        let undo = try store.revert(move)
        XCTAssertEqual(try titles(.shared), ["one", "two"])
        XCTAssertEqual(try titles(profile), [])
        try store.revert(undo)
        XCTAssertEqual(try titles(.shared), ["two"])
        XCTAssertEqual(try titles(profile), ["one"])
    }

    func testCopyGetsNewIDs() throws {
        let one = page("one")
        try store.edit(.shared) { try $0.insert([one]) }
        try store.transfer([one.id], from: .shared, to: .shared, copying: true)
        XCTAssertEqual(try titles(.shared), ["one", "one"])
        XCTAssertEqual(Set(try store.tree(.shared).nodes.map(\.id)).count, 2)
    }

    func testUndoDoesNotOverwriteALaterChange() throws {
        let profile = BookmarkCollection.profile(UUID())
        let one = page("one")
        try store.edit(.shared) { try $0.insert([one]) }
        let move = try store.transfer([one.id], from: .shared, to: profile, copying: false)
        // Another window adds something to the target in the meantime.
        try store.edit(profile) { try $0.insert([self.page("later")]) }
        XCTAssertThrowsError(try store.revert(move)) { XCTAssertEqual($0 as? BookmarkError, .changedMeanwhile) }
        XCTAssertEqual(try titles(.shared), [], "neither file changes when one of them cannot go back")
        XCTAssertEqual(try titles(profile), ["one", "later"])
    }

    func testConcurrentWritersLoseNothing() throws {
        let store = self.store
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            _ = try? store.edit(.shared) {
                try $0.insert([BookmarkNode(title: "\(index)", url: URL(string: "https://example.com/\(index)")!)])
            }
        }
        XCTAssertEqual(Set(try titles(.shared)), Set((0..<40).map(String.init)))
    }

    func testTemporaryEnvironmentsOnlyHaveTheSharedCollection() {
        let persistent = Profile(name: "p", mode: .persistent), temporary = Profile(name: "t", mode: .ephemeral)
        XCTAssertEqual(SafarierWorkspace.bookmarkCollections(for: persistent), [.profile(persistent.id), .shared])
        XCTAssertEqual(SafarierWorkspace.bookmarkCollections(for: temporary), [.shared])
    }

    func testDuplicatingAndDeletingAnEnvironment() throws {
        let source = Profile(name: "a", mode: .persistent), copy = Profile(name: "b", mode: .persistent)
        let temporary = Profile(name: "c", mode: .ephemeral)
        try store.copyBookmarks(from: source, to: copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.bookmarksDirectory.path))
        try store.edit(.profile(source.id)) { try $0.insert([self.page("one")]) }
        try store.edit(.shared) { try $0.insert([self.page("shared")]) }
        try store.copyBookmarks(from: source, to: copy)
        try store.copyBookmarks(from: source, to: temporary)
        XCTAssertEqual(try titles(.profile(copy.id)), ["one"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(for: .profile(temporary.id)).path))
        workspace.removeRunnerArtifacts(for: source.id)
        let left = try FileManager.default.contentsOfDirectory(atPath: workspace.bookmarksDirectory.path).filter { $0.contains(source.id.uuidString) }
        XCTAssertEqual(left, [])
        XCTAssertEqual(try titles(.shared), ["shared"])
        XCTAssertEqual(try titles(.profile(copy.id)), ["one"])
    }

    func testRevisionFollowsEveryWrite() throws {
        XCTAssertNil(store.revision(of: .shared))
        try store.edit(.shared) { try $0.insert([self.page("one")]) }
        let first = store.revision(of: .shared)
        XCTAssertNotNil(first)
        XCTAssertEqual(store.revision(of: .shared), first)
        try store.edit(.shared) { try $0.update($0.nodes[0].id, title: "two") }
        XCTAssertNotEqual(store.revision(of: .shared), first)
    }

    /// Start page favorites stay where they are: an older version of the app finds them, and nothing is converted.
    @MainActor
    func testStartPageFavoritesAreUntouchedByBookmarks() throws {
        let file = root.appendingPathComponent(StartPageStore.fileName)
        _ = StartPageStore(fileURL: file).addFavorite(title: "Mine", address: "https://mine.example.com/")
        let before = try Data(contentsOf: file)
        try store.edit(.shared) { try $0.insert([self.page("one")]) }
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(StartPageStore(fileURL: file).favorites.last?.title, "Mine")
    }
}

final class AddressSuggestionsTests: XCTestCase {
    private func page(_ title: String, _ address: String) -> AddressSuggestions.Page { .init(title: title, url: URL(string: address)!) }

    private func visit(_ title: String, _ address: String, _ age: Double) -> BrowsingHistoryEntry {
        BrowsingHistoryEntry(url: URL(string: address)!, title: title, visitedAt: Date(timeIntervalSinceReferenceDate: 1_000 - age))
    }

    func testBookmarksAndHistoryShareOneRanking() {
        let suggestions = AddressSuggestions(
            bookmarks: [page("Digital notes", "https://notes.example.com/"), page("支付宝", "https://pay.example.com/")],
            history: [visit("News", "https://news.example.org/git", 0), visit("GitHub", "https://github.com/", 1)]
        )
        XCTAssertEqual(suggestions.matches("git").map(\.title), ["GitHub", "Digital notes", "News"],
                       "the better match wins, whether it is a bookmark or not; the path of an address comes last")
        XCTAssertEqual(suggestions.matches("zfb").map(\.title), ["支付宝"], "pinyin initials")
        XCTAssertEqual(suggestions.matches("https://github.com").first?.title, "GitHub")
        XCTAssertEqual(suggestions.matches("  "), [])
        XCTAssertEqual(suggestions.matches("git", limit: 1).count, 1)
    }

    func testHostCountsLikeTheTitle() {
        let suggestions = AddressSuggestions(bookmarks: [page("A page about example", "https://other.org/")],
                                             history: [visit("Welcome", "https://www.example.com/start", 0)])
        XCTAssertEqual(suggestions.matches("example").map(\.title), ["Welcome", "A page about example"])
    }

    func testAnAddressAppearsOnceWithTheTitleOfItsBookmark() {
        let suggestions = AddressSuggestions(
            bookmarks: [page("Mine", "https://example.com"), page("Mine again", "https://EXAMPLE.com/")],
            history: [visit("Example Domain", "https://example.com/", 0)]
        )
        let found = suggestions.matches("example.com")
        XCTAssertEqual(found.map(\.title), ["Mine"])
        XCTAssertEqual(found.first?.isBookmark, true)
    }

    func testEqualMatchesPreferBookmarksThenRecentVisits() {
        let suggestions = AddressSuggestions(
            bookmarks: [page("Shop one", "https://a.org/1"), page("Shop two", "https://a.org/2")],
            history: [visit("Shop three", "https://a.org/3", 0), visit("", "https://a.org/2", 1), visit("Shop four", "https://a.org/4", 2)]
        )
        XCTAssertEqual(suggestions.matches("shop").map(\.title), ["Shop two", "Shop one", "Shop three", "Shop four"])
    }

    func testRebuildKeepsIdentity() {
        let first = AddressSuggestions(bookmarks: [page("One", "https://one.example.com/")], history: [])
        let second = AddressSuggestions(bookmarks: [page("One", "https://one.example.com/"), page("One more", "https://more.example.com/")],
                                        history: [], reusing: first)
        XCTAssertEqual(second.matches("one").first?.id, first.matches("one").first?.id)
        XCTAssertEqual(second.matches("one").count, 2)
    }
}

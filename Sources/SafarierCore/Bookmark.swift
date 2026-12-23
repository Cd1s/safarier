import Foundation

/// A bookmark or a folder of bookmarks.
public struct BookmarkNode: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    /// nil: a folder.
    public var url: URL?
    public var children: [BookmarkNode]
    public var addedAt: Date?

    public init(id: UUID = UUID(), title: String, url: URL, addedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.children = []
        self.addedAt = addedAt
    }

    public init(id: UUID = UUID(), folder title: String, children: [BookmarkNode] = [], addedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.url = nil
        self.children = children
        self.addedAt = addedAt
    }

    public var isFolder: Bool { url == nil }

    /// What lists and menus show: a page without a title goes by its host.
    public var displayTitle: String {
        if !title.isEmpty { return title }
        return url.map { BookmarkAddress.realHost(of: $0) ?? $0.absoluteString } ?? L10n.text("未命名文件夹")
    }

    /// The same content under new IDs.
    func copied() -> BookmarkNode {
        if let url { return BookmarkNode(title: title, url: url, addedAt: addedAt) }
        return BookmarkNode(folder: title, children: children.map { $0.copied() }, addedAt: addedAt)
    }
}

extension BookmarkNode: Codable {
    private enum CodingKeys: String, CodingKey { case id, title, url, children, addedAt }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        url = try container.decodeIfPresent(URL.self, forKey: .url)
        children = try container.decodeIfPresent([BookmarkNode].self, forKey: .children) ?? []
        addedAt = try container.decodeIfPresent(Date.self, forKey: .addedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(url, forKey: .url)
        if isFolder { try container.encode(children, forKey: .children) }
        try container.encodeIfPresent(addedAt, forKey: .addedAt)
    }
}

extension BookmarkNode: ValidatableRecord {
    public func validate() throws {
        if let url, !BookmarkAddress.isAllowed(url) || !children.isEmpty { throw BookmarkError.invalidAddress }
        for child in children { try child.validate() }
    }
}

public enum BookmarkError: Error, Equatable {
    /// Not an http or https address with a host.
    case invalidAddress
    /// The folder or bookmark is gone, for example removed by another window.
    case notFound
    /// A folder cannot be put into itself or something inside it.
    case intoItself
    case tooMany(limit: Int)
    case tooDeep(limit: Int)
    /// Undo would overwrite something that changed after the action.
    case changedMeanwhile
}

extension BookmarkError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidAddress: return L10n.text("网址格式无效，请输入有效的 http 或 https 网址。")
        case .notFound: return L10n.text("这个书签或文件夹已经不存在了。")
        case .intoItself: return L10n.text("不能把文件夹移到它自己里面。")
        case .tooMany(let limit): return L10n.text("书签太多了，一个集合最多 %lld 项。", limit)
        case .tooDeep(let limit): return L10n.text("文件夹嵌套太深，最多 %lld 层。", limit)
        case .changedMeanwhile: return L10n.text("书签在这之后又改动过，不能撤销。")
        }
    }
}

public enum BookmarkAddress {
    public static let maximumLength = 16_384

    /// A bookmark opens with the trust of the user, so it may only hold an address of a website: `javascript:` would
    /// run in the open page, `file:` would read local files.
    public static func isAllowed(_ url: URL) -> Bool {
        AddressInput.isWebScheme(url) && !(url.host ?? "").isEmpty && url.absoluteString.utf8.count <= maximumLength
    }

    /// The host the connection goes to, in ASCII: `https://apple.com@example.com` is example.com, and a name with
    /// look-alike letters shows as `xn--…`.
    public static func realHost(of url: URL) -> String? {
        // `host(percentEncoded:)` would turn `xn--…` back into the letters it stands for.
        guard var host = encodedHost(url), !host.isEmpty else { return nil }
        // `%D0%B0pple.com` reaches the same server as the name with that letter. Only letters are decoded: an encoded
        // "/" or "@" must not make the host look shorter than it is.
        if host.contains("%"), let decoded = host.removingPercentEncoding,
           decoded.unicodeScalars.allSatisfy({ !$0.isASCII || CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" }),
           let again = URL(string: "https://\(decoded)/").flatMap(encodedHost), !again.contains("%") {
            host = again
        }
        guard let port = url.port else { return host }
        return host + ":\(port)"
    }

    private static func encodedHost(_ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost?.lowercased()
    }

    /// Equal for two spellings of one address: letter case of scheme and host, default port, empty path and `/`.
    public static func key(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = components.percentEncodedHost else {
            return url.absoluteString
        }
        let standardPort = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
        let path = components.percentEncodedPath
        var key = scheme + "://"
        if let user = components.percentEncodedUser { key += user + ":" + (components.percentEncodedPassword ?? "") + "@" }
        key += host.lowercased()
        if let port = components.port, port != standardPort { key += ":\(port)" }
        key += path.isEmpty ? "/" : path
        if let query = components.percentEncodedQuery { key += "?" + query }
        if let fragment = components.percentEncodedFragment { key += "#" + fragment }
        return key
    }
}

public enum BookmarkTitle {
    public static let maximumLength = 1_000

    /// One line without control characters. Marks that reverse the reading direction are dropped too: with them a title
    /// can show an address that is not there.
    public static func cleaned(_ raw: String) -> String {
        var out = String.UnicodeScalarView()
        var length = 0
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
                pendingSpace = !out.isEmpty
                continue
            }
            if (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) { continue }
            if pendingSpace { out.append(" "); length += 1 }
            pendingSpace = false
            out.append(scalar)
            length += 1
            if length >= maximumLength { break }
        }
        return String(out)
    }
}

/// The bookmarks of one collection. Only values: every change is computed here and saved as a whole.
public struct BookmarkTree: Equatable, Sendable {
    public static let maximumItems = 20_000
    public static let maximumDepth = 32

    public internal(set) var nodes: [BookmarkNode]

    public init(_ nodes: [BookmarkNode] = []) { self.nodes = nodes }

    // MARK: Looking things up

    public func node(_ id: UUID) -> BookmarkNode? {
        guard let path = indexPath(of: id) else { return nil }
        var list = nodes
        for index in path.dropLast() { list = list[index].children }
        return list[path[path.count - 1]]
    }

    /// The folder `id` is in, and its place there; the folder is nil at the top level.
    public func position(of id: UUID) -> (parent: UUID?, index: Int)? {
        guard let path = indexPath(of: id) else { return nil }
        var parent: UUID?
        var list = nodes
        for index in path.dropLast() {
            parent = list[index].id
            list = list[index].children
        }
        return (parent, path[path.count - 1])
    }

    public func children(of parent: UUID?) -> [BookmarkNode]? {
        guard let parent else { return nodes }
        guard let node = node(parent), node.isFolder else { return nil }
        return node.children
    }

    /// Every item from top to bottom, with the titles of the folders around it.
    public func forEach(_ body: (_ node: BookmarkNode, _ path: [String]) -> Void) {
        func walk(_ list: [BookmarkNode], _ path: [String]) {
            for node in list {
                body(node, path)
                if node.isFolder { walk(node.children, path + [node.displayTitle]) }
            }
        }
        walk(nodes, [])
    }

    public var bookmarks: [BookmarkNode] {
        var out: [BookmarkNode] = []
        forEach { node, _ in if !node.isFolder { out.append(node) } }
        return out
    }

    public var isEmpty: Bool { nodes.isEmpty }

    public var itemCount: Int { Self.count(nodes) }

    public func bookmark(for url: URL) -> BookmarkNode? {
        let key = BookmarkAddress.key(url)
        func find(_ list: [BookmarkNode]) -> BookmarkNode? {
            for node in list {
                if let url = node.url {
                    if BookmarkAddress.key(url) == key { return node }
                } else if let found = find(node.children) {
                    return found
                }
            }
            return nil
        }
        return find(nodes)
    }

    /// The selected items from top to bottom, without those that are inside another selected folder.
    public func topmost(_ ids: Set<UUID>) -> [BookmarkNode] {
        var out: [BookmarkNode] = []
        func walk(_ list: [BookmarkNode]) {
            for node in list {
                if ids.contains(node.id) { out.append(node) } else { walk(node.children) }
            }
        }
        walk(nodes)
        return out
    }

    // MARK: Changing

    /// Puts `new` into a folder (nil: the top level) before `index` (nil: at the end). IDs that are taken get replaced.
    public mutating func insert(_ new: [BookmarkNode], into parent: UUID? = nil, at index: Int? = nil) throws {
        var taken = Set<UUID>()
        forEach { node, _ in taken.insert(node.id) }
        func unique(_ node: BookmarkNode) -> BookmarkNode {
            let children = node.children.map(unique)
            let id = taken.insert(node.id).inserted ? node.id : UUID()
            if let url = node.url { return BookmarkNode(id: id, title: node.title, url: url, addedAt: node.addedAt) }
            return BookmarkNode(id: id, folder: node.title, children: children, addedAt: node.addedAt)
        }
        let added = new.map(unique)
        try edited {
            try $0.changeChildren(of: parent) { list in
                list.insert(contentsOf: added, at: min(max(0, index ?? list.count), list.count))
            }
        }
    }

    @discardableResult
    public mutating func remove(_ ids: Set<UUID>) -> [BookmarkNode] {
        let removed = topmost(ids)
        guard !removed.isEmpty else { return [] }
        func filtered(_ list: [BookmarkNode]) -> [BookmarkNode] {
            list.compactMap { node in
                guard !ids.contains(node.id) else { return nil }
                guard node.isFolder else { return node }
                var node = node
                node.children = filtered(node.children)
                return node
            }
        }
        nodes = filtered(nodes)
        return removed
    }

    /// `index` counts the items as they are before the move, the way a drop position does.
    public mutating func move(_ ids: Set<UUID>, into parent: UUID?, at index: Int? = nil) throws {
        let moved = topmost(ids)
        guard moved.count > 0 else { throw BookmarkError.notFound }
        guard let siblings = children(of: parent) else { throw BookmarkError.notFound }
        if let parent, moved.contains(where: { BookmarkTree([$0]).node(parent) != nil }) { throw BookmarkError.intoItself }
        let movedIDs = Set(moved.map(\.id))
        let wanted = min(max(0, index ?? siblings.count), siblings.count)
        let target = wanted - siblings.prefix(wanted).filter { movedIDs.contains($0.id) }.count
        try edited {
            $0.remove(movedIDs)
            try $0.changeChildren(of: parent) { $0.insert(contentsOf: moved, at: target) }
        }
    }

    /// `url` is ignored for a folder.
    public mutating func update(_ id: UUID, title: String, url: URL? = nil) throws {
        guard let position = position(of: id) else { throw BookmarkError.notFound }
        if let url, !BookmarkAddress.isAllowed(url) { throw BookmarkError.invalidAddress }
        try changeChildren(of: position.parent) { list in
            list[position.index].title = BookmarkTitle.cleaned(title)
            if !list[position.index].isFolder, let url { list[position.index].url = url }
        }
    }

    public struct MergeResult: Equatable, Sendable {
        public var bookmarks = 0
        public var folders = 0
        /// Addresses the folder already had.
        public var duplicates = 0

        public init(bookmarks: Int = 0, folders: Int = 0, duplicates: Int = 0) {
            self.bookmarks = bookmarks
            self.folders = folders
            self.duplicates = duplicates
        }
    }

    /// Adds what is not there yet: folders of the same name become one, an address stays once per folder.
    @discardableResult
    public mutating func merge(_ imported: [BookmarkNode], into parent: UUID? = nil) throws -> MergeResult {
        var result = MergeResult()
        func merged(_ new: [BookmarkNode], into existing: [BookmarkNode]) -> [BookmarkNode] {
            var list = existing
            var addresses = Set(existing.compactMap { $0.url.map(BookmarkAddress.key) })
            var folders: [String: Int] = [:]
            for (index, node) in existing.enumerated() where node.isFolder && folders[node.title] == nil { folders[node.title] = index }
            for node in new {
                if let url = node.url {
                    guard addresses.insert(BookmarkAddress.key(url)).inserted else { result.duplicates += 1; continue }
                    list.append(node.copied())
                    result.bookmarks += 1
                } else if let index = folders[node.title] {
                    list[index].children = merged(node.children, into: list[index].children)
                } else {
                    result.folders += 1
                    folders[node.title] = list.count
                    list.append(BookmarkNode(folder: node.title, children: merged(node.children, into: []), addedAt: node.addedAt))
                }
            }
            return list
        }
        try edited { tree in
            try tree.changeChildren(of: parent) { $0 = merged(imported, into: $0) }
        }
        return result
    }

    // MARK: Helpers

    /// Runs a change on a copy, so that one that breaks a limit leaves nothing behind.
    private mutating func edited(_ change: (inout BookmarkTree) throws -> Void) throws {
        var copy = self
        try change(&copy)
        try copy.checkLimits()
        self = copy
    }

    func checkLimits() throws {
        if itemCount > Self.maximumItems { throw BookmarkError.tooMany(limit: Self.maximumItems) }
        if Self.depth(nodes) > Self.maximumDepth { throw BookmarkError.tooDeep(limit: Self.maximumDepth) }
    }

    private static func count(_ list: [BookmarkNode]) -> Int { list.reduce(0) { $0 + 1 + count($1.children) } }

    private static func depth(_ list: [BookmarkNode]) -> Int { list.isEmpty ? 0 : 1 + (list.map { depth($0.children) }.max() ?? 0) }

    private func indexPath(of id: UUID) -> [Int]? {
        func find(_ list: [BookmarkNode]) -> [Int]? {
            for (index, node) in list.enumerated() {
                if node.id == id { return [index] }
                if let rest = find(node.children) { return [index] + rest }
            }
            return nil
        }
        return find(nodes)
    }

    private mutating func changeChildren(of parent: UUID?, _ change: (inout [BookmarkNode]) throws -> Void) throws {
        guard let parent else { return try change(&nodes) }
        guard let path = indexPath(of: parent) else { throw BookmarkError.notFound }
        func descend(_ list: inout [BookmarkNode], _ path: ArraySlice<Int>) throws {
            guard let index = path.first else { return try change(&list) }
            guard list[index].isFolder else { throw BookmarkError.notFound }
            try descend(&list[index].children, path.dropFirst())
        }
        try descend(&nodes, path[...])
    }
}

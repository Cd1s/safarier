import Foundation

/// What the address bar offers while somebody types: bookmarks and history in one list, ranked by `ProfileSearch`.
///
/// Title and host count alike, the rest of the address less. Among equally good matches bookmarks come first, those
/// visited last before the others, then history from new to old. An address appears once, with the title of its bookmark.
public struct AddressSuggestions: Sendable {
    public struct Page: Equatable, Sendable {
        public let title: String
        public let url: URL

        public init(title: String, url: URL) {
            self.title = title
            self.url = url
        }
    }

    public struct Suggestion: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let title: String
        public let url: URL
        public let isBookmark: Bool
    }

    /// Enough of an address to recognize it; some carry kilobytes of parameters.
    private static let searchedLength = 512

    private let suggestions: [UUID: Suggestion]
    /// Keeps the IDs over a rebuild, so that `ProfileSearch` can reuse what it has prepared.
    private let ids: [String: UUID]
    private let search: ProfileSearch

    public init(bookmarks: [Page], history: [BrowsingHistoryEntry], reusing previous: AddressSuggestions? = nil) {
        var visits: [String: Int] = [:]
        let historyKeys = history.map { BookmarkAddress.key($0.url) }
        for (index, key) in historyKeys.enumerated() where visits[key] == nil { visits[key] = index }

        var ids: [String: UUID] = [:]
        var suggestions: [UUID: Suggestion] = [:]
        var items: [ProfileSearch.Item] = []
        func add(_ title: String, _ url: URL, key: String, isBookmark: Bool) {
            guard ids[key] == nil else { return }
            let id = previous?.ids[key] ?? UUID()
            ids[key] = id
            let host = BookmarkAddress.realHost(of: url) ?? ""
            let name = title.isEmpty ? host : title
            suggestions[id] = Suggestion(id: id, title: name, url: url, isBookmark: isBookmark)
            items.append(ProfileSearch.Item(id: id, values: [
                .init(.name, name),
                .init(.name, host.hasPrefix("www.") ? String(host.dropFirst(4)) : host),
                .init(.url, String(url.absoluteString.prefix(Self.searchedLength))),
            ]))
        }

        let keyed = bookmarks.map { (page: $0, key: BookmarkAddress.key($0.url)) }
        let ordered = keyed.enumerated().sorted {
            let left = visits[$0.element.key] ?? Int.max, right = visits[$1.element.key] ?? Int.max
            return left == right ? $0.offset < $1.offset : left < right
        }
        for (_, entry) in ordered { add(entry.page.title, entry.page.url, key: entry.key, isBookmark: true) }
        for (entry, key) in zip(history, historyKeys) { add(entry.title, entry.url, key: key, isBookmark: false) }

        self.ids = ids
        self.suggestions = suggestions
        search = ProfileSearch(items: items, reusing: previous?.search)
    }

    /// Nothing for an empty query.
    public func matches(_ query: String, limit: Int = 8) -> [Suggestion] {
        guard !ProfileSearch.isBlank(query) else { return [] }
        return search.search(query).prefix(max(0, limit)).compactMap { suggestions[$0.id] }
    }
}

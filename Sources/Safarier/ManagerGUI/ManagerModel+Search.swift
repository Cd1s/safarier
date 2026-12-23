import Foundation
import SafarierCore

/// An environment in the search results, with what made it match.
struct ProfileSearchHit: Identifiable {
    let profile: Profile
    let match: ProfileSearch.Result
    var id: UUID { profile.id }
}

/// The prepared texts and the last answer. SwiftUI evaluates the sidebar for every change of the model, not only for
/// changes of the query, and preparing pinyin for hundreds of environments on each of them would make typing stutter.
struct ProfileSearchCache {
    private var index: ProfileSearch?
    private var isStale = true
    private var last: (query: String, results: [ProfileSearch.Result])?
    /// How often the index was built; lets a test see that typing does not rebuild it.
    private(set) var buildCount = 0

    /// The old index stays: environments that did not change are taken over from it.
    mutating func invalidate() {
        isStale = true
        last = nil
    }

    mutating func results(for query: String, items: () -> [ProfileSearch.Item]) -> [ProfileSearch.Result] {
        if !isStale, let last, last.query == query { return last.results }
        let current: ProfileSearch
        if let index, !isStale {
            current = index
        } else {
            current = ProfileSearch(items: items(), reusing: index)
            index = current
            isStale = false
            buildCount += 1
        }
        let results = current.search(query)
        last = (query, results)
        return results
    }
}

extension ManagerModel {
    /// Environments that match, best first; all of them in their own order while the query is blank.
    func searchProfiles(_ query: String) -> [ProfileSearchHit] {
        let results = profileSearchCache.results(for: query) { profiles.map { searchItem(for: $0) } }
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return results.compactMap { result in byID[result.id].map { ProfileSearchHit(profile: $0, match: result) } }
    }

    /// The quick switcher is mostly used to get back to something that is open.
    func quickSwitcherHits(_ query: String) -> [ProfileSearchHit] {
        let hits = searchProfiles(query)
        guard ProfileSearch.isBlank(query) else { return hits }
        return Self.openFirst(hits) { runState($0) != .stopped }
    }

    static func openFirst(_ hits: [ProfileSearchHit], isOpen: (UUID) -> Bool) -> [ProfileSearchHit] {
        hits.filter { isOpen($0.id) } + hits.filter { !isOpen($0.id) }
    }

    /// Search profiles by the labels people use to identify accounts: name, group, notes,
    /// bound proxy/subscription/node, and startup URLs.
    func profiles(matching query: String) -> [Profile] {
        searchProfiles(query).map(\.profile)
    }

    private func searchItem(for profile: Profile) -> ProfileSearch.Item {
        // The group comes before the other fields: a row has room for two reasons only.
        var values: [ProfileSearch.FieldValue] = [
            .init(.name, profile.name), .init(.group, group(of: profile)?.name ?? ""), .init(.notes, profile.notes),
        ]
        func add(subscriptionID: UUID, nodeName: String) {
            values.append(.init(.node, nodeName))
            if let subscription = subscription(subscriptionID) { values.append(.init(.subscription, subscription.name)) }
        }
        switch profile.outbound {
        case .proxy(let id):
            guard let exit = proxy(id) else { break }
            values.append(.init(.proxy, exit.name))
            values.append(.init(.proxy, "\(exit.host):\(exit.port)"))
            switch exit.upstream {
            case .proxy(let upstream): if let entry = proxy(upstream) { values.append(.init(.proxy, entry.name)) }
            case .node(let subscriptionID, let name): add(subscriptionID: subscriptionID, nodeName: name)
            case .custom, nil: break
            }
        case .subscriptionNode(let subscriptionID, let nodeName):
            add(subscriptionID: subscriptionID, nodeName: nodeName)
        case .direct(_, let interface):
            if let interface { values.append(.init(.proxy, interface.resolvedDisplayName)) }
        case .customSingbox:
            // The JSON may hold credentials, and nobody remembers an environment by it.
            break
        }
        values += profile.startupURLs.map { ProfileSearch.FieldValue(.url, $0.absoluteString) }
        return ProfileSearch.Item(id: profile.id, values: values)
    }

    /// What choosing an environment means everywhere: show it if it runs, start it if it does not.
    func openOrBringToFront(_ profile: Profile) {
        switch runState(profile.id) {
        case .running: bringToFront(profile)
        case .stopped: launch(profile)
        case .starting: break
        }
    }
}

/// Moving through a result list with the arrow keys while the text field keeps the focus.
enum ResultNavigation {
    /// Stops at both ends. Without a current result the first key press selects the first or last one.
    static func neighbor(of current: UUID?, in ids: [UUID], offset: Int) -> UUID? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else { return offset > 0 ? ids.first : ids.last }
        return ids[min(max(index + offset, 0), ids.count - 1)]
    }

    /// What Return opens: the selected result, or the best one when the selection is not in the list.
    static func target(selected: UUID?, in ids: [UUID]) -> UUID? {
        if let selected, ids.contains(selected) { return selected }
        return ids.first
    }
}

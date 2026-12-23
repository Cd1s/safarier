import Foundation
import Darwin

/// What makes two entries the same node: where it connects and who logs in. Transport, TLS and the name are left out,
/// because providers change them without changing the server.
public struct SubscriptionNodeIdentity: Hashable, Sendable {
    private let type: SubscriptionNodeType
    private let server: String
    private let ports: [ClosedRange<Int>]
    private let credentials: [String]

    public init(_ node: SubscriptionNode) {
        type = node.type
        server = Self.canonicalHost(node.server)
        ports = Self.canonicalPorts(node)
        // UUIDs are compared by value, so their case does not matter.
        let uuid = node.uuid.map { UUID(uuidString: $0)?.uuidString ?? $0 }
        credentials = [uuid, node.username, node.password].map { $0 ?? "" }
            + ["auth", "private_key", "shadow-tls-password"].map { node.parameters[$0] ?? "" }
    }

    /// Lower case ASCII form of a name, or the shortest form of an address.
    static func canonicalHost(_ host: String) -> String {
        let bare = host.withoutIPv6Brackets
        var address = in6_addr()
        if inet_pton(AF_INET6, bare, &address) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil { return String(cString: buffer) }
        }
        var labels = bare.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "。", with: ".")
            .split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if labels.count > 1, labels.last == "" { labels.removeLast() }
        return labels.map { label in
            label.unicodeScalars.allSatisfy(\.isASCII) ? label : punycode(label).map { "xn--" + $0 } ?? label
        }.joined(separator: ".")
    }

    /// RFC 3492. `nil` on overflow, which no real label reaches.
    private static func punycode(_ label: String) -> String? {
        let scalars = label.unicodeScalars.map { Int($0.value) }
        var output = scalars.filter { $0 < 128 }.compactMap { UnicodeScalar($0).map { Character($0) } }
        let basicCount = output.count
        if basicCount > 0 { output.append("-") }
        let digits = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var codePoint = 128, delta = 0, bias = 72, handled = basicCount
        while handled < scalars.count {
            guard let next = scalars.filter({ $0 >= codePoint }).min() else { return nil }
            let (step, overflow) = (next - codePoint).multipliedReportingOverflow(by: handled + 1)
            guard !overflow else { return nil }
            delta += step
            codePoint = next
            for scalar in scalars {
                if scalar < codePoint { delta += 1 }
                guard scalar == codePoint else { continue }
                var rest = delta, position = 36
                while true {
                    let threshold = position <= bias ? 1 : min(position - bias, 26)
                    if rest < threshold { break }
                    output.append(digits[threshold + (rest - threshold) % (36 - threshold)])
                    rest = (rest - threshold) / (36 - threshold)
                    position += 36
                }
                output.append(digits[rest])
                // Adapt the bias.
                var scaled = handled == basicCount ? delta / 700 : delta / 2
                scaled += scaled / (handled + 1)
                var shift = 0
                while scaled > 455 {
                    scaled /= 35
                    shift += 36
                }
                bias = shift + 36 * scaled / (scaled + 38)
                delta = 0
                handled += 1
            }
            delta += 1
            codePoint += 1
        }
        return String(output)
    }

    /// The set of ports, so that neither the order of a list nor the way it is split matters.
    private static func canonicalPorts(_ node: SubscriptionNode) -> [ClosedRange<Int>] {
        let ranges = (node.parameters["server_ports"] ?? "").split(separator: ",").compactMap { item -> ClosedRange<Int>? in
            let bounds = item.split(separator: ":").compactMap { Int($0) }
            guard let first = bounds.first, let last = bounds.last, first <= last else { return nil }
            return first...last
        }
        guard !ranges.isEmpty else { return [node.serverPort...node.serverPort] }
        return ranges.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { merged, range in
            guard let last = merged.last, range.lowerBound <= last.upperBound + 1 else { return merged.append(range) }
            merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
        }
    }
}

/// Finds a node again after a refresh. Environments and proxy chains refer to nodes by name, and providers rename nodes all
/// the time. The reference follows the connection data, never a similar name with other connection data.
public struct SubscriptionNodeMatcher: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// The same node under the same name, or a name that was already unknown before the refresh.
        case unchanged
        case moved(to: String)
        /// The name is still there but leads to another server, and the old server is gone or cannot be told apart.
        case replaced(candidates: [String])
        /// The name is gone. The candidates have the same connection data, but none is clearly the renamed node.
        case missing(candidates: [String])
    }

    private struct Entry {
        let name: String
        let identity: SubscriptionNodeIdentity
    }

    private let old: [Entry]
    private let new: [Entry]
    private let oldByName: [String: SubscriptionNodeIdentity]
    private let newByName: [String: SubscriptionNodeIdentity]

    public init(old: [SubscriptionNode], new: [SubscriptionNode]) {
        self.old = Self.reachable(old)
        self.new = Self.reachable(new)
        oldByName = Dictionary(uniqueKeysWithValues: self.old.map { ($0.name, $0.identity) })
        newByName = Dictionary(uniqueKeysWithValues: self.new.map { ($0.name, $0.identity) })
    }

    /// A name always means the first node that has it.
    private static func reachable(_ nodes: [SubscriptionNode]) -> [Entry] {
        var seen = Set<String>()
        return nodes.filter { seen.insert($0.name).inserted }.map { Entry(name: $0.name, identity: SubscriptionNodeIdentity($0)) }
    }

    public func outcome(for name: String) -> Outcome {
        guard let identity = oldByName[name], newByName[name] != identity else { return .unchanged }
        // Several nodes can share a server and a login and differ only in the transport. One that kept its name is
        // itself, not the renamed node.
        let vanished = old.filter { $0.identity == identity && newByName[$0.name] != identity }.map(\.name)
        let appeared = new.filter { $0.identity == identity && oldByName[$0.name] != identity }.map(\.name)
        if vanished.count == 1, appeared.count == 1 { return .moved(to: appeared[0]) }
        // The best candidate must have this node as its best origin, too. Otherwise it is another renamed node.
        if let index = NodeNameSimilarity.closest(to: name, among: appeared),
           let origin = NodeNameSimilarity.closest(to: appeared[index], among: vanished), vanished[origin] == name {
            return .moved(to: appeared[index])
        }
        let candidates = appeared.isEmpty ? new.filter { $0.identity == identity }.map(\.name) : appeared
        return newByName[name] == nil ? .missing(candidates: candidates) : .replaced(candidates: candidates)
    }
}

/// Compares node names without the parts that providers keep changing.
enum NodeNameSimilarity {
    /// The index of the only name that is clearly closest.
    static func closest(to name: String, among names: [String]) -> Int? {
        let target = Parts(name)
        let scores = names.map { target.similarity(to: Parts($0)) }
        guard let best = scores.max(), best >= 0.6, let index = scores.firstIndex(of: best) else { return nil }
        let second = scores.enumerated().filter { $0.offset != index }.map(\.element).max() ?? 0
        return best - second >= 0.2 || best == 1 && second < 1 ? index : nil
    }

    static func cleaned(_ name: String) -> String { String(Parts(name).text) }

    private struct Parts {
        let text: [Character]
        let flags: Set<String>
        let numbers: [String]

        /// Traffic, dates, remaining days, percentages and multipliers. Plain numbers stay: `US 01` is not `US 02`.
        private static let changing = [
            #"[0-9]{4}[-/.年][0-9]{1,2}([-/.月][0-9]{1,2}日?)?"#,
            #"[0-9]{1,2}月[0-9]{1,2}日"#,
            #"(?<![a-z0-9.])[0-9]+(\.[0-9]+)?\s?([kmgtp]i?b|[gt])(?![a-z0-9])"#,
            #"(?<![a-z0-9.])[0-9]+\s?(天|days?(?![a-z]))"#,
            #"[0-9]+(\.[0-9]+)?\s?%"#,
            #"(?<![a-z0-9.])[0-9]+(\.[0-9]+)?\s?(倍|[x×](?![a-z0-9]))"#,
            #"(?<![a-z0-9])[x×]\s?[0-9]+(\.[0-9]+)?(?![a-z0-9])"#,
        ].joined(separator: "|")

        init(_ name: String) {
            flags = Set(name.filter { $0.unicodeScalars.allSatisfy { (0x1F1E6...0x1F1FF).contains($0.value) } }.map(String.init))
            let folded = String(name.prefix(128)).precomposedStringWithCompatibilityMapping.lowercased()
            let words = folded.replacingOccurrences(of: Self.changing, with: " ", options: .regularExpression)
                .split { !$0.isLetter && !$0.isNumber }
            text = Array(words.joined(separator: " "))
            numbers = String(text).split { !$0.isNumber }.map(String.init).sorted()
        }

        /// 0 for names that contradict each other, 1 for equal names, otherwise by edit distance.
        func similarity(to other: Parts) -> Double {
            guard !text.isEmpty, !other.text.isEmpty, numbers == other.numbers,
                  flags.isEmpty || other.flags.isEmpty || flags == other.flags else { return 0 }
            var row = Array(0...other.text.count)
            for (i, character) in text.enumerated() {
                var diagonal = row[0]
                row[0] = i + 1
                for (j, candidate) in other.text.enumerated() {
                    let substitution = diagonal + (character == candidate ? 0 : 1)
                    diagonal = row[j + 1]
                    row[j + 1] = min(substitution, row[j] + 1, diagonal + 1)
                }
            }
            return 1 - Double(row[other.text.count]) / Double(max(text.count, other.text.count))
        }
    }
}

/// What a refresh did to an environment or a proxy chain that uses a node of the subscription.
public struct NodeReferenceChange: Equatable, Sendable {
    public enum Owner: Equatable, Sendable {
        case environment(String)
        /// A saved proxy that uses the node as its upstream.
        case proxy(String)
    }

    public var owner: Owner
    /// The name before the refresh.
    public var node: String
    public var outcome: SubscriptionNodeMatcher.Outcome

    public init(owner: Owner, node: String, outcome: SubscriptionNodeMatcher.Outcome) {
        self.owner = owner
        self.node = node
        self.outcome = outcome
    }
}

public extension SafarierWorkspace {
    /// Saves the nodes of a refreshed subscription and lets every reference follow its node, all under the lock of the
    /// subscription file. If saving fails, the references are put back, so names and nodes always belong together.
    /// Running environments keep their connection and read the new name when they start again.
    func saveRefreshedNodes(_ nodes: [SubscriptionNode], for id: UUID, at date: Date = Date()) throws -> [NodeReferenceChange] {
        var undo: [() throws -> Void] = []
        do {
            return try subscriptions.mutate(id: id) { record in
                let matcher = SubscriptionNodeMatcher(old: record.nodes, new: nodes)
                var changes: [NodeReferenceChange] = []
                for profile in try profiles.all() where profile.subscriptionID == id {
                    guard let name = profile.nodeName else { continue }
                    let outcome = matcher.outcome(for: name)
                    if outcome == .unchanged { continue }
                    if case .moved(let newName) = outcome {
                        guard try rename(profile.id, subscription: id, from: name, to: newName) else { continue }
                        undo.append { _ = try rename(profile.id, subscription: id, from: newName, to: name) }
                    }
                    changes.append(NodeReferenceChange(owner: .environment(profile.name), node: name, outcome: outcome))
                }
                for proxy in try proxies.all() {
                    guard proxy.upstream?.subscriptionID == id, let name = proxy.upstream?.nodeName else { continue }
                    let outcome = matcher.outcome(for: name)
                    if outcome == .unchanged { continue }
                    if case .moved(let newName) = outcome {
                        guard try renameUpstream(proxy.id, subscription: id, from: name, to: newName) else { continue }
                        undo.append { _ = try renameUpstream(proxy.id, subscription: id, from: newName, to: name) }
                    }
                    changes.append(NodeReferenceChange(owner: .proxy(proxy.name), node: name, outcome: outcome))
                }
                record.nodes = nodes
                record.updatedAt = date
                return changes
            }
        } catch {
            for step in undo.reversed() { try? step() }
            throw error
        }
    }

    /// `false` when the environment was deleted or changed in the meantime; then there is nothing to move.
    private func rename(_ profileID: UUID, subscription: UUID, from name: String, to newName: String) throws -> Bool {
        do {
            return try profiles.mutate(id: profileID) { profile in
                guard profile.subscriptionID == subscription, profile.nodeName == name else { return false }
                profile.nodeName = newName
                return true
            }
        } catch RepositoryError.notFound {
            return false
        }
    }

    private func renameUpstream(_ proxyID: UUID, subscription: UUID, from name: String, to newName: String) throws -> Bool {
        do {
            return try proxies.mutate(id: proxyID) { proxy in
                guard proxy.upstream == .node(subscriptionID: subscription, name: name) else { return false }
                proxy.upstream = .node(subscriptionID: subscription, name: newName)
                return true
            }
        } catch RepositoryError.notFound {
            return false
        }
    }
}

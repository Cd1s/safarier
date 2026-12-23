import XCTest
@testable import SafarierCore

final class SubscriptionNodeMatcherTests: XCTestCase {
    private typealias Outcome = SubscriptionNodeMatcher.Outcome

    private func node(_ name: String, _ server: String = "192.0.2.1", port: Int = 443, password: String = "p", path: String? = nil) -> SubscriptionNode {
        SubscriptionNode(name: name, type: .trojan, server: server, serverPort: port, password: password, tls: true, transportPath: path)
    }

    private func outcome(_ name: String, _ old: [SubscriptionNode], _ new: [SubscriptionNode]) -> Outcome {
        SubscriptionNodeMatcher(old: old, new: new).outcome(for: name)
    }

    // MARK: - Identity

    func testIdentityIgnoresNameTransportAndTLS() {
        var other = node("b", path: "/ws")
        other.serverName = "tls.example.com"
        other.transport = "ws"
        other.parameters = ["fp": "chrome", "insecure": "1"]
        XCTAssertEqual(SubscriptionNodeIdentity(node("a")), SubscriptionNodeIdentity(other))
    }

    func testIdentityNeedsTypeServerPortAndCredentials() {
        let base = SubscriptionNodeIdentity(node("a"))
        var anytls = node("a")
        anytls.type = .anytls
        var user = node("a")
        user.username = "alice"
        for other in [anytls, user, node("a", "192.0.2.2"), node("a", port: 444), node("a", password: "q")] {
            XCTAssertNotEqual(base, SubscriptionNodeIdentity(other))
        }
        func vless(_ uuid: String) -> SubscriptionNodeIdentity {
            SubscriptionNodeIdentity(SubscriptionNode(name: "v", type: .vless, server: "192.0.2.1", serverPort: 443, uuid: uuid))
        }
        XCTAssertEqual(vless("ABCDEF00-0000-0000-0000-000000000001"), vless("abcdef00-0000-0000-0000-000000000001"))
        XCTAssertNotEqual(vless("ABCDEF00-0000-0000-0000-000000000001"), vless("abcdef00-0000-0000-0000-000000000002"))
    }

    func testServerNamesAreComparedInTheirASCIIForm() {
        for (host, expected) in [("Proxy.Example.COM", "proxy.example.com"), ("proxy.example.com.", "proxy.example.com"),
                                 ("Bücher.example", "xn--bcher-kva.example"), ("例え.テスト", "xn--r8jz45g.xn--zckzah"), ("例え。テスト", "xn--r8jz45g.xn--zckzah"),
                                 ("[2001:DB8:0:0::1]", "2001:db8::1"), ("192.0.2.1", "192.0.2.1")] {
            XCTAssertEqual(SubscriptionNodeIdentity.canonicalHost(host), expected, host)
        }
    }

    func testPortSetsDoNotDependOnOrderOrSplitting() {
        func hopping(_ ports: String, first: Int) -> SubscriptionNodeIdentity {
            SubscriptionNodeIdentity(SubscriptionNode(name: "h", type: .hysteria2, server: "192.0.2.1", serverPort: first, password: "p",
                                                      parameters: ["server_ports": ports]))
        }
        XCTAssertEqual(hopping("443:443,2000:3000", first: 443), hopping("2000:2500,2501:3000,443:443", first: 2000))
        XCTAssertNotEqual(hopping("443:443,2000:3000", first: 443), hopping("443:443,2000:3001", first: 443))
        let single = SubscriptionNode(name: "h", type: .hysteria2, server: "192.0.2.1", serverPort: 443, password: "p")
        XCTAssertEqual(hopping("443:443", first: 443), SubscriptionNodeIdentity(single))
    }

    // MARK: - Outcomes

    func testTheOnlyMatchIsFollowedWhateverItsName() {
        XCTAssertEqual(outcome("US", [node("US"), node("JP", "192.0.2.2")], [node("Vereinigte Staaten"), node("JP", "192.0.2.2")]),
                       .moved(to: "Vereinigte Staaten"))
        XCTAssertEqual(outcome("US", [node("US")], [node("US")]), .unchanged)
        XCTAssertEqual(outcome("never there", [node("US")], [node("US")]), .unchanged)
    }

    func testAnotherServerIsNeverAMatch() {
        XCTAssertEqual(outcome("US", [node("US")], [node("US 2", "192.0.2.9"), node("US 3", password: "q")]), .missing(candidates: []))
    }

    func testSwappedNamesFollowTheConnectionData() {
        let old = [node("US", "192.0.2.1"), node("JP", "192.0.2.2")]
        let new = [node("US", "192.0.2.2"), node("JP", "192.0.2.1")]
        XCTAssertEqual(outcome("US", old, new), .moved(to: "JP"))
        XCTAssertEqual(outcome("JP", old, new), .moved(to: "US"))
    }

    func testANewServerBehindAnOldNameIsReported() {
        XCTAssertEqual(outcome("US", [node("US")], [node("US", "192.0.2.9")]), .replaced(candidates: []))
        // The old server is still there under two names that say nothing, so it stays with the name.
        XCTAssertEqual(outcome("US", [node("US")], [node("US", "192.0.2.9"), node("Alpha"), node("Beta")]), .replaced(candidates: ["Alpha", "Beta"]))
    }

    func testSeveralMatchesNeedAClearlyClosestName() {
        let old = [node("🇺🇸 US 01 | 9.5GB | x1.5", path: "/us"), node("🇯🇵 JP 01 | 9.5GB", path: "/jp"), node("到期 2026-12-31")]
        let new = [node("到期 2027-01-31"), node("🇯🇵 JP 01 | 8 GB", path: "/jp"), node("🇺🇸 US 01 | 8 GB | 2x", path: "/us")]
        XCTAssertEqual(outcome("🇺🇸 US 01 | 9.5GB | x1.5", old, new), .moved(to: "🇺🇸 US 01 | 8 GB | 2x"))
        XCTAssertEqual(outcome("🇯🇵 JP 01 | 9.5GB", old, new), .moved(to: "🇯🇵 JP 01 | 8 GB"))

        let candidates = ["Premium A", "Premium B"]
        XCTAssertEqual(outcome("US", [node("US")], candidates.map { node($0) }), .missing(candidates: candidates))
        // Equal once the changing parts are gone.
        XCTAssertEqual(outcome("US 9GB", [node("US 9GB")], [node("US 8GB"), node("US 7GB")]), .missing(candidates: ["US 8GB", "US 7GB"]))
    }

    /// Nodes behind one CDN address differ only in the path. Their exits can be in different countries.
    func testAnotherNodeOfTheSameServerDoesNotTakeOver() {
        let old = [node("US", path: "/us"), node("JP", path: "/jp")]
        XCTAssertEqual(outcome("US", old, [node("JP", path: "/jp")]), .missing(candidates: ["JP"]), "JP kept its name, so it is not US renamed")
        XCTAssertEqual(outcome("US", old, [node("JP 8GB", path: "/jp")]), .missing(candidates: ["JP 8GB"]), "This is JP renamed")
        XCTAssertEqual(outcome("JP", old, [node("JP 8GB", path: "/jp")]), .moved(to: "JP 8GB"))
        XCTAssertEqual(outcome("US", old, old), .unchanged)
    }

    func testANameMeansItsFirstNode() {
        let new = [node("Same", "192.0.2.9"), node("Same")]
        XCTAssertEqual(outcome("US", [node("US")], new), .missing(candidates: []), "Moving to this name would lead to the other server")
    }

    func testNamesAreComparedWithoutChangingParts() {
        for (name, expected) in [("🇺🇸 US-01 剩余 12.5 GB", "us 01 剩余"), ("HK 02 ×2", "hk 02"), ("HK 02 2.0倍", "hk 02"), ("Exp: 2026-12-31 US", "exp us"),
                                 ("US 80% 30 days", "us"), ("Node 10", "node 10"), ("Box x86", "box")] {
            XCTAssertEqual(NodeNameSimilarity.cleaned(name), expected, name)
        }
        XCTAssertEqual(NodeNameSimilarity.closest(to: "Hong Kong 01", among: ["Hong Kong 02", "HongKong 01"]), 1)
        XCTAssertNil(NodeNameSimilarity.closest(to: "Hong Kong 01", among: ["Hong Kong 02"]), "Another number is another node")
        XCTAssertNil(NodeNameSimilarity.closest(to: "🇺🇸 Premium", among: ["🇯🇵 Premium"]), "Another flag is another country")
        XCTAssertNil(NodeNameSimilarity.closest(to: "🇺🇸", among: ["🇺🇸"]), "Nothing left to compare")
    }

    // MARK: - Saving

    func testReferencesMoveTogetherWithTheSubscription() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let subscription = Subscription(name: "s", url: URL(string: "https://example.com/sub")!,
                                        nodes: [node("US", "192.0.2.1"), node("JP", "192.0.2.2"), node("Gone", "192.0.2.3")])
        try workspace.subscriptions.insert(subscription)
        func profile(_ name: String, _ node: String, _ id: UUID) -> Profile {
            var profile = Profile(name: name, mode: .persistent)
            profile.setOutbound(.subscriptionNode(subscriptionID: id, nodeName: node))
            return profile
        }
        let us = profile("us", "US", subscription.id), jp = profile("jp", "JP", subscription.id), gone = profile("gone", "Gone", subscription.id)
        let other = profile("other subscription", "US", UUID())
        for item in [us, jp, gone, other] { try workspace.profiles.insert(item) }
        let proxy = ProxySettings(name: "exit", kind: .socks5, host: "192.0.2.8", port: 1080, upstream: .node(subscriptionID: subscription.id, name: "US"))
        try workspace.proxies.insert(proxy)

        let refreshed = [node("US", "192.0.2.2"), node("JP", "192.0.2.1")]
        let changes = try workspace.saveRefreshedNodes(refreshed, for: subscription.id)
        XCTAssertEqual(changes, [
            NodeReferenceChange(owner: .environment("us"), node: "US", outcome: .moved(to: "JP")),
            NodeReferenceChange(owner: .environment("jp"), node: "JP", outcome: .moved(to: "US")),
            NodeReferenceChange(owner: .environment("gone"), node: "Gone", outcome: .missing(candidates: [])),
            NodeReferenceChange(owner: .proxy("exit"), node: "US", outcome: .moved(to: "JP")),
        ])
        XCTAssertEqual(try workspace.subscriptions.record(id: subscription.id)?.nodes, refreshed)
        func server(_ profile: Profile) throws -> String? {
            try workspace.boundNode(for: XCTUnwrap(workspace.profiles.record(id: profile.id)))?.node.server
        }
        XCTAssertEqual(try server(us), "192.0.2.1")
        XCTAssertEqual(try server(jp), "192.0.2.2")
        XCTAssertThrowsError(try server(gone)) {
            XCTAssertEqual($0 as? WorkspaceError, .nodeNotFound(subscription: "s", node: "Gone"))
        }
        XCTAssertEqual(try workspace.profiles.record(id: other.id), other)
        guard case .node(let upstream)? = try workspace.validateProxyChain(XCTUnwrap(workspace.proxies.record(id: proxy.id))) else {
            return XCTFail("The upstream is lost")
        }
        XCTAssertEqual(upstream.server, "192.0.2.1")
        XCTAssertEqual(try workspace.saveRefreshedNodes(refreshed, for: subscription.id), [], "Nothing is moved or reported twice")
    }

    func testAFailedSaveLeavesNamesAndNodesAsTheyWere() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let subscription = Subscription(name: "s", url: URL(string: "https://example.com/sub")!, nodes: [node("US")])
        try workspace.subscriptions.insert(subscription)
        var profile = Profile(name: "us", mode: .persistent)
        profile.setOutbound(.subscriptionNode(subscriptionID: subscription.id, nodeName: "US"))
        try workspace.profiles.insert(profile)
        let proxy = ProxySettings(name: "exit", kind: .socks5, host: "192.0.2.8", port: 1080, upstream: .node(subscriptionID: subscription.id, name: "US"))
        try workspace.proxies.insert(proxy)

        // The second node is invalid, so the subscription is refused after the references were moved.
        XCTAssertThrowsError(try workspace.saveRefreshedNodes([node("US new"), node("", "192.0.2.2")], for: subscription.id))
        XCTAssertEqual(try workspace.subscriptions.record(id: subscription.id), subscription)
        XCTAssertEqual(try workspace.profiles.record(id: profile.id), profile)
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), proxy)
    }
}

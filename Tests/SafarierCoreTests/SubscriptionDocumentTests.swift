import XCTest
@testable import SafarierCore

/// `subscriptions.json` with node types that older versions do not know.
final class SubscriptionDocumentTests: XCTestCase {
    /// The node model of version 1.7.0, reduced to what decides whether a document can be read.
    private struct LegacySubscription: Codable, Sendable {
        enum NodeType: String, Codable { case vless, vmess, trojan, shadowsocks, socks, http, anytls, hysteria2, mieru }
        struct Node: Codable { let name: String; let type: NodeType }
        let name: String
        let nodes: [Node]
    }

    private let old = SubscriptionNode(name: "old", type: .trojan, server: "192.0.2.1", serverPort: 443, password: "p", tls: true)
    private let new = [
        SubscriptionNode(name: "tuic", type: .tuic, server: "192.0.2.2", serverPort: 443, uuid: "00000000-0000-0000-0000-000000000001",
                         password: "p", tls: true, parameters: ["congestion_control": "bbr"]),
        SubscriptionNode(name: "hysteria", type: .hysteria, server: "192.0.2.3", serverPort: 443, parameters: ["up": "10 Mbps", "down": "50 Mbps"]),
        SubscriptionNode(name: "ssh", type: .ssh, server: "192.0.2.4", serverPort: 22, username: "root", password: "p"),
    ]

    private func subscription(_ nodes: [SubscriptionNode]) -> Subscription {
        Subscription(name: "s", url: URL(string: "https://example.com/sub")!, nodes: nodes)
    }

    private func version(of data: Data) throws -> Int {
        try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? Int)
    }

    func testDocumentsWithoutNewTypesStayReadableForOlderVersions() throws {
        let records = [subscription([old])]
        let data = try JSONDocumentStore<Subscription>.encode(records)
        XCTAssertEqual(try version(of: data), 1)
        XCTAssertEqual(try JSONDocumentStore<Subscription>.decode(data), records)
        XCTAssertEqual(try JSONDecoder().decode(JSONDocumentStore<LegacySubscription>.Document.self, from: data).records.first?.nodes.count, 1)
    }

    /// An older version reports an error and leaves the file alone; it does not crash or drop the nodes.
    func testNewTypesRaiseTheVersionAndRoundTrip() throws {
        for node in new {
            try node.validate()
            let records = [subscription([old]), subscription([old, node])]
            let data = try JSONDocumentStore<Subscription>.encode(records)
            XCTAssertEqual(try version(of: data), 2, node.name)
            XCTAssertEqual(try JSONDocumentStore<Subscription>.decode(data), records, node.name)
            XCTAssertThrowsError(try JSONDecoder().decode(JSONDocumentStore<LegacySubscription>.Document.self, from: data), node.name)
        }
    }

    func testAFutureVersionIsNamedEvenWhenItsRecordsDoNotDecode() {
        let data = Data(#"{"version":3,"records":[{"nodes":[{"type":"from-the-future"}]}]}"#.utf8)
        XCTAssertThrowsError(try JSONDocumentStore<Subscription>.decode(data)) {
            XCTAssertEqual($0 as? JSONDocumentStore<Subscription>.StoreError, .unsupportedVersion(3))
        }
    }

    func testRepositoryKeepsNewNodesAcrossEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = SubscriptionRepository.subscriptions(in: root)
        var record = subscription([old] + new)
        try repository.insert(record)
        record.name = "renamed"
        try repository.update(record)
        XCTAssertEqual(try SubscriptionRepository.subscriptions(in: root).all(), [record])
    }

    func testBandwidthUnits() {
        for (text, expected) in [("100", "100 Mbps"), ("30 Mbps", "30 Mbps"), ("30Mbps", "30 Mbps"), (" 50 mbps ", "50 Mbps"), ("640 KBps", "640 KBps"),
                                 ("2 gbps", "2 Gbps"), ("1 MBps", "1 MBps"), ("1000000 bps", "1000000 bps")] {
            XCTAssertEqual(NodeBandwidth.canonical(text), expected, text)
        }
        // Zero, too slow for Hysteria, ambiguous, not a number, out of range.
        for text in ["", "0", "-5", "10 Kbps", "100 MBPS", "fast", "1.5 Mbps", "10 Mb/s", "9223372036854775807 Tbps"] {
            XCTAssertNil(NodeBandwidth.canonical(text), text)
        }
    }

    func testInvalidOptionsOfNewTypesAreRefused() {
        func refuses(_ index: Int, _ expected: SubscriptionNodeValidationError, _ change: (inout SubscriptionNode) -> Void) {
            var node = new[index]
            change(&node)
            XCTAssertThrowsError(try node.validate()) { XCTAssertEqual($0 as? SubscriptionNodeValidationError, expected) }
        }
        refuses(0, .invalidField("uuid")) { $0.uuid = "not-a-uuid" }
        refuses(0, .missingCredential) { $0.password = nil }
        refuses(0, .unsupportedOption("congestion_control: brutal")) { $0.parameters["congestion_control"] = "brutal" }
        refuses(0, .invalidField("heartbeat")) { $0.parameters["heartbeat"] = "10" }
        refuses(0, .unsupportedOption("Reality over QUIC")) { $0.parameters["security"] = "reality" }
        refuses(1, .missingField("up")) { $0.parameters["up"] = nil }
        refuses(1, .invalidField("auth")) { $0.parameters["auth"] = "%%" }
        refuses(1, .invalidField("server_ports")) { $0.parameters["server_ports"] = "3000:2000" }
        refuses(2, .missingCredential) { $0.password = nil }
        refuses(2, .unsupportedOption("private key file")) { $0.parameters["private_key"] = "/Users/Shared/id_ed25519" }
        refuses(2, .invalidField("host key")) { $0.parameters["host_key"] = "ssh-ed25519" }
    }
}

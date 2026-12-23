import XCTest
import SafarierCore
import SafarierNetwork
@testable import SafarierBackup

final class CredentialFilterTests: XCTestCase {
    private func fields<T: Encodable>(_ value: T) throws -> Set<String> {
        guard case .object(let object) = try JSONTree(encoding: value) else { return [] }
        return Set(object.keys)
    }

    /// A new field must be sorted into one of the two lists before it can appear in a backup without encryption.
    func testEveryFieldIsKnownToBeHarmlessOrLeftOut() throws {
        let pin = LocalNetworkInterfacePin(serviceID: "s", displayName: "Wi-Fi", interfaceName: "en0")
        var profile = Profile(name: "a", mode: .persistent, proxyID: UUID(), timeZoneIdentifier: "Asia/Tokyo", startURL: URL(string: "https://example.com"),
                              subscriptionID: UUID(), nodeName: "n", deviceModel: "m", customOutboundJSON: "{}", localNetworkInterface: pin, groupID: UUID(), isPinned: true)
        profile.notes = "x"
        XCTAssertEqual(try fields(profile).subtracting(CredentialFilter.profileFields), ["notes"])
        let proxy = ProxySettings(name: "a", kind: .socks5, host: "h", port: 1, username: "u", upstream: .custom("{}"))
        XCTAssertEqual(try fields(proxy).subtracting(CredentialFilter.proxyFields), ["username"])
        let subscription = Subscription(name: "a", url: URL(string: "https://example.com")!, updatedAt: Date())
        XCTAssertEqual(try fields(subscription).subtracting(CredentialFilter.subscriptionFields), ["updatedAt"])
        let favorite = StartPageFavorite(title: "a", url: URL(string: "https://example.com")!, symbol: "s", glyph: "g", glyphDesign: "d", background: "b", foreground: "f")
        XCTAssertEqual(try fields(favorite), CredentialFilter.favoriteFields)
        let bookmark = BookmarkNode(title: "a", url: URL(string: "https://example.com")!, addedAt: Date())
        XCTAssertEqual(try fields(bookmark).union(fields(BookmarkNode(folder: "b"))), CredentialFilter.bookmarkFields)
        XCTAssertEqual(try fields(ProfileGroup(name: "a")), CredentialFilter.groupFields)
        XCTAssertEqual(try fields(StartPageSettings()), ["favorites", "hiddenSections"])
    }

    func testUnencryptedBackupContainsNoCredential() async throws {
        let mac = try TestMac()
        defer { mac.remove() }
        let environment = try FullEnvironment(on: mac)
        let file = mac.folder.appendingPathComponent("plain.safarierbackup")
        let manifest = try await mac.exporter.export(to: file, options: BackupOptions(passphrase: nil))
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(text.contains("SECRET"), "found \(text.components(separatedBy: "SECRET").dropFirst().map { $0.prefix(20) })")
        XCTAssertFalse(text.contains("sub.example.com"))
        XCTAssertTrue(text.contains("Shop"))
        XCTAssertTrue(manifest.isCredentialFree)

        let codes = Set(manifest.notes.map(\.code))
        XCTAssertTrue(codes.isSuperset(of: ["credentialsRemoved", "contentLeftOut", "addressesShortened"]), "\(codes)")
        let removed = try XCTUnwrap(manifest.notes.first { $0.code == "credentialsRemoved" })
        XCTAssertEqual(Set(removed.names), ["Entry", "Exit", "Provider", "Pasted", "Custom"])

        // Nothing may connect directly because its proxy was taken away.
        let other = try TestMac()
        defer { other.remove() }
        try await other.importBackup(file, passphrase: nil)
        let profiles = try other.workspace.profiles.all()
        let shop = try XCTUnwrap(profiles.first { $0.name == "Shop" })
        XCTAssertEqual(shop.outbound, .proxy(environment.exit.id))
        XCTAssertEqual(shop.startupTabs.map(\.url.absoluteString), ["https://example.com/start", "https://example.com/login"])
        XCTAssertEqual(try other.workspace.proxies.record(id: environment.exit.id)?.upstream, .proxy(environment.entry.id))
        XCTAssertEqual(try other.workspace.bookmarks.tree(.shared).bookmarks.map { $0.url?.absoluteString }, ["https://shared.example.com/", "https://example.com/page"])
        XCTAssertEqual(try other.workspace.bookmarks.tree(.profile(shop.id)).bookmarks.map(\.title), ["Page"])
        XCTAssertTrue(manifest.notes.first { $0.code == "addressesShortened" }?.names.contains("Shop") == true)
        let node = try XCTUnwrap(profiles.first { $0.name == "Node" })
        XCTAssertThrowsError(try other.workspace.boundNode(for: node))
        let custom = try XCTUnwrap(profiles.first { $0.name == "Custom" }?.customOutboundJSON)
        let outbound = try CustomOutbound.parse(custom)
        XCTAssertEqual(outbound["server"], .string("custom.example.com"))
        XCTAssertNil(outbound["password"])
    }

    func testAddresses() {
        for (address, expected) in [
            ("https://example.com", "https://example.com"),
            ("https://example.com/news/today/", "https://example.com/news/today/"),
            ("https://user:pass@example.com:8443/a?b=c#d", "https://example.com:8443/a"),
            ("https://hooks.example.com/services/T00/B00/a1b2c3d4e5f6g7h8", "https://hooks.example.com/services/T00/B00/"),
            ("https://docs.example.com/d/1AbCdEfGhIjKlMnOpQrStUv/edit", "https://docs.example.com/d/"),
            ("https://example.com/login;session=abc", "https://example.com/"),
            ("https://ja.example.org/wiki/%E6%9D%B1%E4%BA%AC", "https://ja.example.org/wiki/%E6%9D%B1%E4%BA%AC"),
            ("http://[2001:db8::1]:8080/x", "http://[2001:db8::1]:8080/x"),
        ] {
            XCTAssertEqual(CredentialFilter.withoutCredentials(URL(string: address)!).absoluteString, expected)
        }
    }

    func testOutboundsAndHosts() throws {
        XCTAssertEqual(CredentialFilter.outbound("not JSON"), "{}", "still an outbound, and one that cannot connect")
        let filtered = CredentialFilter.outbound(#"{"type":"vless","server":"a.example.com","server_port":443,"uuid":"SECRET","tls":{"server_name":"SECRET"},"method":"user:SECRET pass"}"#)
        XCTAssertFalse(filtered.contains("SECRET"))
        XCTAssertEqual(Set(try CustomOutbound.parse(filtered).keys), ["type", "server", "server_port", "tag"])
        XCTAssertEqual(CredentialFilter.host("user:SECRET@proxy.example.com"), "proxy.example.com")
        XCTAssertEqual(CredentialFilter.host("[2001:db8::1]"), "[2001:db8::1]")
        XCTAssertEqual(CredentialFilter.host("a b"), "proxy.invalid")

        var filter = CredentialFilter()
        let pasted = ProxySettings(name: "socks5://u:SECRET@h.example.com:1", kind: .socks5, host: "h.example.com", port: 1)
        XCTAssertEqual(try filter.proxy(pasted)["name"], .string("h.example.com:1"))
    }

    func testSecretsRequireEncryption() async throws {
        let mac = try TestMac()
        defer { mac.remove() }
        try mac.workspace.profiles.insert(Profile(name: "a", mode: .persistent))
        let file = mac.folder.appendingPathComponent("x")
        await assertThrowsAsync(.secretsNeedEncryption) { try await mac.exporter.export(to: file, options: BackupOptions(passphrase: nil, includesPasswords: true)) }
        await assertThrowsAsync(.secretsNeedEncryption) { try await mac.exporter.export(to: file, options: BackupOptions(passphrase: nil, includesWebsiteData: true)) }
        await assertThrowsAsync(.passphraseTooShort(10)) { try await mac.exporter.export(to: file, options: BackupOptions(passphrase: "short")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}

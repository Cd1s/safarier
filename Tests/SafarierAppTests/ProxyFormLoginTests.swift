import XCTest
import SafarierCore
@testable import Safarier

/// A login must never reach a server it was not entered for.
@MainActor
final class ProxyFormLoginTests: XCTestCase {
    private var root: URL!
    private var credentials: InMemoryCredentialStore!
    private var model: ManagerModel!
    private let saved = ProxySettings(name: "P", kind: .socks5, host: "192.0.2.1", port: 1080, username: "bob")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        credentials = InMemoryCredentialStore()
        model = ManagerModel(workspace: SafarierWorkspace(root: root), credentials: credentials)
        try model.saveProxy(saved, password: "old-secret", isNew: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func form(afterPasting line: String, typed password: String = "") throws -> ProxyFormLogin {
        var login = ProxyFormLogin(username: saved.username)
        login.password = password
        login.fill(from: try XCTUnwrap(ProxyStringParser.parse(line)), previousHost: saved.host)
        return login
    }

    /// Saves like the form does and returns the password the proxy then has.
    private func save(_ login: ProxyFormLogin, host: String) throws -> String? {
        var proxy = saved
        proxy.host = host
        proxy.username = login.isOn ? login.username : nil
        try model.saveProxy(proxy, password: try login.passwordToSave(), isNew: false)
        return try credentials.password(forKey: proxy.credentialKey)
    }

    func testOtherServerWithoutLoginClearsTheLogin() throws {
        for typed in ["", "typed-secret"] {
            let login = try form(afterPasting: "192.0.2.2:8080", typed: typed)
            XCTAssertEqual([login.username, login.password], ["", ""])
            XCTAssertFalse(login.isOn)
            XCTAssertEqual(login.cleared, .login)
        }
        XCTAssertNil(try save(form(afterPasting: "192.0.2.2:8080"), host: "192.0.2.2"))
    }

    /// An empty password field usually keeps the saved password. After such a change it must not.
    func testOtherServerOrUserWithoutPasswordNeedsANewOne() throws {
        for line in ["alice@192.0.2.2:8080", "bob@192.0.2.2:8080", "alice@192.0.2.1:1080"] {
            var login = try form(afterPasting: line, typed: "typed-secret")
            XCTAssertEqual(login.password, "", line)
            XCTAssertEqual(login.cleared, .password, line)
            XCTAssertThrowsError(try save(login, host: "192.0.2.2"), line)
            XCTAssertEqual(try credentials.password(forKey: saved.credentialKey), "old-secret", line)
            login.password = "new-secret"
            XCTAssertEqual(try login.passwordToSave(), "new-secret", line)
        }
    }

    func testEmptyingAPastedPasswordOrTurningTheLoginOnAgainDoesNotBringTheOldOneBack() throws {
        var login = try form(afterPasting: "bob:pasted@192.0.2.2:8080")
        XCTAssertNil(login.cleared)
        XCTAssertEqual(login.password, "pasted")
        login.password = ""
        XCTAssertThrowsError(try login.passwordToSave())

        login = try form(afterPasting: "192.0.2.2:8080")
        (login.isOn, login.username) = (true, "bob")
        XCTAssertThrowsError(try login.passwordToSave())
    }

    func testSameServerAndTypingKeepTheLogin() throws {
        for line in ["192.0.2.1:9090", "bob@192.0.2.1:9090"] {
            let login = try form(afterPasting: line, typed: "typed-secret")
            XCTAssertEqual([login.username, login.password], ["bob", "typed-secret"], line)
            XCTAssertNil(login.cleared, line)
        }
        XCTAssertEqual(try save(form(afterPasting: "192.0.2.1:9090"), host: "192.0.2.1"), "old-secret")
        // The fields themselves are plain values; editing the user name leaves the password alone.
        var typed = ProxyFormLogin(username: "bob")
        typed.password = "typed-secret"
        typed.username = "alice"
        XCTAssertEqual(try typed.passwordToSave(), "typed-secret")
        XCTAssertNil(ProxyStringParser.parseForAutoFill(oldValue: "192.0.2.2:808", newValue: "192.0.2.2:8080"))
    }
}

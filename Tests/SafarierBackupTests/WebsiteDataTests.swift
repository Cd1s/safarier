import WebKit
import XCTest
import SafarierCore
import SafarierWebKit
@testable import SafarierBackup

/// Moves real website data from one data store to another.
@MainActor
final class WebsiteDataTests: XCTestCase {
    private let source = UUID()
    private let target = UUID()
    private var folder: URL!

    override func setUp() async throws { folder = temporaryFolder() }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        for id in [source, target] { try? await WebKitWebsiteData().removeData(for: id) }
    }

    private func page(_ id: UUID) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 200, height: 200), configuration: configuration)
        view.loadHTMLString("<p>storage</p>", baseURL: URL(string: "https://example.com/")!)
        for _ in 0..<200 where view.isLoading || view.url?.host() != "example.com" { try await Task.sleep(nanoseconds: 50_000_000) }
        return view
    }

    private static let database = """
    const db = await new Promise((done, fail) => {
        const request = indexedDB.open('notes', 1);
        request.onupgradeneeded = () => request.result.createObjectStore('store');
        request.onsuccess = () => done(request.result);
        request.onerror = () => fail(request.error);
    });
    """

    private func fill() async throws {
        let view = try await page(source)
        _ = try await view.callAsyncJavaScript(Self.database + """
        localStorage.setItem('theme', 'dark');
        await new Promise((done, fail) => {
            const change = db.transaction('store', 'readwrite', { durability: 'strict' });
            change.objectStore('store').put('hello', 'greeting');
            change.oncomplete = done;
            change.onerror = () => fail(change.error);
        });
        db.close();
        """, contentWorld: .page)
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "session", .value: "abc", .domain: ".example.com", .path: "/", .secure: "TRUE", .expires: Date(timeIntervalSinceNow: 86_400),
            HTTPCookiePropertyKey("HttpOnly"): "TRUE", .sameSitePolicy: "lax",
        ]))
        await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        // Local storage is written to disk a moment later.
        let origins = WebKitWebsiteData.dataStoreFolder(for: source).appendingPathComponent("Origins")
        for _ in 0..<200 {
            let files = (try? FileTree.files(in: origins).map(\.name)) ?? []
            if files.contains(where: { $0.hasSuffix("localstorage.sqlite3") }), files.contains(where: { $0.contains("IndexedDB/") }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 1_500_000_000)
    }

    private func assertTargetHasEverything(file: StaticString = #filePath, line: UInt = #line) async throws {
        let view = try await page(target)
        let result = try await view.callAsyncJavaScript(Self.database + """
        const greeting = await new Promise((done, fail) => {
            const request = db.transaction('store').objectStore('store').get('greeting');
            request.onsuccess = () => done(request.result);
            request.onerror = () => fail(request.error);
        });
        db.close();
        return [localStorage.getItem('theme'), greeting];
        """, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["dark", "hello"], file: file, line: line)
        let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
        let cookie = try XCTUnwrap(cookies.first { $0.name == "session" }, file: file, line: line)
        XCTAssertEqual(cookie.value, "abc", file: file, line: line)
        XCTAssertEqual(cookie.domain, ".example.com", file: file, line: line)
        XCTAssertTrue(cookie.isSecure && cookie.isHTTPOnly, file: file, line: line)
        XCTAssertEqual(cookie.sameSitePolicy?.rawValue.lowercased(), "lax", file: file, line: line)
    }

    func testMovesCookiesLocalStorageAndIndexedDB() async throws {
        try await fill()
        let data = WebKitWebsiteData()
        let isComplete = try await data.exportWebsiteData(for: source, to: folder)
        XCTAssertTrue(isComplete)
        XCTAssertEqual(FileManager.default.fileExists(atPath: folder.appendingPathComponent("local-storage.bin").path), WebKitWebsiteData.canRestoreLocalStorage)
        try await data.importWebsiteData(from: folder, for: target)
        try await assertTargetHasEverything()
    }

    /// The way it goes on macOS 14 and 15, where WebKit has no interface for local storage.
    func testMovesLocalStorageAsFiles() async throws {
        try await fill()
        var data = WebKitWebsiteData()
        data.usesLocalStorageInterface = false
        let isComplete = try await data.exportWebsiteData(for: source, to: folder)
        XCTAssertTrue(isComplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("local-storage.bin").path))
        XCTAssertEqual(try FileTree.files(in: folder).filter { $0.name.hasSuffix("-shm") || $0.name.contains("CacheStorage") }.map(\.name), [])
        try await data.importWebsiteData(from: folder, for: target)
        try await assertTargetHasEverything()
    }

    func testAnUnusedEnvironmentHasNoData() async throws {
        let data = WebKitWebsiteData()
        let hasData = await data.hasData(for: source)
        XCTAssertFalse(hasData)
        _ = try await data.exportWebsiteData(for: source, to: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testExtensionDataGetsTheIdentityOfTheNewEnvironment() async throws {
        let old = UUID(), new = UUID()
        let storage = DataStoreManager.extensionStorageDirectory(for: source)
            .appendingPathComponent(WebExtensionSupport.contextIdentifier(recordID: old, profileID: source))
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        try Data("rows".utf8).write(to: storage.appendingPathComponent("LocalStorage.db"))
        let data = WebKitWebsiteData()
        XCTAssertFalse(try data.exportExtensionData(UUID(), for: source, to: folder))
        XCTAssertTrue(try data.exportExtensionData(old, for: source, to: folder))
        try data.importExtensionData(from: folder, new, for: target)
        let copy = DataStoreManager.extensionStorageDirectory(for: target)
            .appendingPathComponent(WebExtensionSupport.contextIdentifier(recordID: new, profileID: target)).appendingPathComponent("LocalStorage.db")
        XCTAssertEqual(try Data(contentsOf: copy), Data("rows".utf8))
        let hasData = await data.hasData(for: target)
        XCTAssertTrue(hasData)
        try await data.removeData(for: target)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testLinksInAFolderDoNotLeadOutside() throws {
        let tree = folder.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("a").path, withDestinationPath: "/etc/hosts")
        XCTAssertThrowsError(try FileTree.copy(tree, to: folder.appendingPathComponent("copy")) { _ in false })
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("copy").path))
    }
}

import XCTest
@testable import SafarierCore

final class UserScriptTests: XCTestCase {
    func testParseMetadataAndMatchURLs() throws {
        let source = """
        // ==UserScript==
        // @name         Demo Helper
        // @namespace    https://safarier.sh/scripts
        // @version      1.2.0
        // @description  Injects demo badge
        // @match        https://*.example.com/*
        // @include      http://localhost:8080/*
        // @exclude      https://secret.example.com/*
        // @run-at       document-start
        // @grant        GM_getValue
        // @grant        GM_setValue
        // @grant        GM_addStyle
        // @noframes
        // ==/UserScript==

        console.log('hello');
        """
        let meta = try UserScriptParser.parse(source)
        XCTAssertEqual(meta.name, "Demo Helper")
        XCTAssertEqual(meta.namespace, "https://safarier.sh/scripts")
        XCTAssertEqual(meta.version, "1.2.0")
        XCTAssertEqual(meta.runAt, .documentStart)
        XCTAssertEqual(meta.grants, ["GM_getValue", "GM_setValue", "GM_addStyle"])
        XCTAssertTrue(meta.noFrames)

        XCTAssertTrue(UserScriptMatcher.matches(url: URL(string: "https://sub.example.com/page?a=1")!, metadata: meta))
        XCTAssertTrue(UserScriptMatcher.matches(url: URL(string: "https://example.com/")!, metadata: meta))
        XCTAssertTrue(UserScriptMatcher.matches(url: URL(string: "http://localhost:8080/test")!, metadata: meta))
        XCTAssertFalse(UserScriptMatcher.matches(url: URL(string: "https://secret.example.com/admin")!, metadata: meta))
        XCTAssertFalse(UserScriptMatcher.matches(url: URL(string: "https://other.org/")!, metadata: meta))
    }

    func testWorkspaceImportEnableGlobalAndRemoveUserScript() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-ws-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let scriptURL = root.appendingPathComponent("demo.user.js")
        try Data("""
        // ==UserScript==
        // @name         My Script
        // @version      1.0.0
        // @match        *://*/*
        // ==/UserScript==
        window.__demo = 1;
        """.utf8).write(to: scriptURL)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profileA = UUID()
        let profileB = UUID()

        let record = try workspace.importUserScript(from: scriptURL)
        XCTAssertEqual(record.name, "My Script")
        XCTAssertTrue(try workspace.enabledUserScripts(for: profileA).isEmpty)

        try workspace.enableUserScript(record.id, for: profileA)
        XCTAssertEqual(try workspace.enabledUserScripts(for: profileA).count, 1)
        XCTAssertTrue(try workspace.enabledUserScripts(for: profileB).isEmpty)

        try workspace.setUserScriptGlobal(record.id, enabled: true)
        XCTAssertEqual(try workspace.enabledUserScripts(for: profileB).count, 1)

        // 原地更新保留 ID 与启用状态
        try Data("""
        // ==UserScript==
        // @name         My Script
        // @version      2.0.0
        // @match        *://*/*
        // ==/UserScript==
        window.__demo = 2;
        """.utf8).write(to: scriptURL)
        let updated = try workspace.importUserScript(from: scriptURL)
        XCTAssertEqual(updated.id, record.id)
        XCTAssertEqual(updated.version, "2.0.0")
        XCTAssertTrue(updated.enabledForAllProfiles)

        _ = try workspace.removeUserScript("My Script")
        XCTAssertTrue(try workspace.userScriptRecords().isEmpty)
    }

    func testValueStorePersistsPerProfileAndScript() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-kv-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UserScriptValueStore(baseDirectory: root)
        let p1 = UUID()
        let s1 = UUID()
        store.setValue("hello", profileID: p1, scriptID: s1, key: "greeting")
        store.setValue(42, profileID: p1, scriptID: s1, key: "count")
        XCTAssertEqual(store.getValue(profileID: p1, scriptID: s1, key: "greeting") as? String, "hello")
        XCTAssertEqual(store.listKeys(profileID: p1, scriptID: s1), ["count", "greeting"])
        store.deleteValue(profileID: p1, scriptID: s1, key: "count")
        XCTAssertEqual(store.listKeys(profileID: p1, scriptID: s1), ["greeting"])
    }
}

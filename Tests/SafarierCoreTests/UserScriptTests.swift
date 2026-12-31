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

        XCTAssertTrue(UserScriptPageMatcher.matches(url: URL(string: "https://sub.example.com/page?a=1")!, metadata: meta))
        XCTAssertTrue(UserScriptPageMatcher.matches(url: URL(string: "https://example.com/")!, metadata: meta))
        XCTAssertTrue(UserScriptPageMatcher.matches(url: URL(string: "http://localhost:8080/test")!, metadata: meta))
        XCTAssertFalse(UserScriptPageMatcher.matches(url: URL(string: "https://secret.example.com/admin")!, metadata: meta))
        XCTAssertFalse(UserScriptPageMatcher.matches(url: URL(string: "https://other.org/")!, metadata: meta))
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

    func testInPlaceUpdateReturnsAffectedProfilesAcrossExplicitAndGlobalScopes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-affected-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profileA = Profile(name: "Alpha", mode: .ephemeral)
        let profileB = Profile(name: "Beta", mode: .ephemeral)
        let profileC = Profile(name: "Gamma", mode: .ephemeral)
        try workspace.profiles.insert(profileA)
        try workspace.profiles.insert(profileB)
        try workspace.profiles.insert(profileC)

        let scriptURL = root.appendingPathComponent("shared.user.js")
        try Data("""
        // ==UserScript==
        // @name         Shared Helper
        // @namespace    https://safarier.sh/ns
        // @version      1.0.0
        // @match        https://example.com/*
        // @grant        GM_getValue
        // ==/UserScript==
        window.__ver = '1.0.0';
        """.utf8).write(to: scriptURL)

        let initial = try workspace.importUserScriptWithReport(from: scriptURL)
        XCTAssertFalse(initial.replacedExisting)
        XCTAssertNil(initial.previousVersion)
        XCTAssertTrue(initial.affectedProfileIDs.isEmpty)

        try workspace.enableUserScript(initial.record.id, for: profileA.id)
        try workspace.enableUserScript(initial.record.id, for: profileB.id)

        // 同名（大小写不敏感）同 @namespace 原地更新：返回所有已启用环境
        try Data("""
        // ==UserScript==
        // @name         shared helper
        // @namespace    https://safarier.sh/ns
        // @version      1.1.0
        // @match        https://example.com/*
        // @grant        GM_getValue
        // @grant        GM_setValue
        // ==/UserScript==
        window.__ver = '1.1.0';
        """.utf8).write(to: scriptURL)

        let explicitUpdate = try workspace.importUserScriptWithReport(from: scriptURL)
        XCTAssertTrue(explicitUpdate.replacedExisting)
        XCTAssertEqual(explicitUpdate.previousVersion, "1.0.0")
        XCTAssertEqual(explicitUpdate.record.id, initial.record.id)
        XCTAssertEqual(explicitUpdate.record.version, "1.1.0")
        XCTAssertEqual(explicitUpdate.affectedProfileIDs, Set([profileA.id, profileB.id]))

        // 开启全局启用并单独排除 profileC：原地更新应返回 Alpha + Beta，排除 Gamma
        try workspace.setUserScriptGlobal(initial.record.id, enabled: true)
        try workspace.disableUserScript(initial.record.id, for: profileC.id)

        try Data("""
        // ==UserScript==
        // @name         Shared Helper
        // @namespace    https://safarier.sh/ns
        // @version      2.0.0
        // @match        https://example.com/*
        // @grant        GM_getValue
        // ==/UserScript==
        window.__ver = '2.0.0';
        """.utf8).write(to: scriptURL)

        let globalUpdate = try workspace.importUserScriptWithReport(from: scriptURL)
        XCTAssertTrue(globalUpdate.replacedExisting)
        XCTAssertEqual(globalUpdate.previousVersion, "1.1.0")
        XCTAssertEqual(globalUpdate.record.id, initial.record.id)
        XCTAssertEqual(globalUpdate.record.version, "2.0.0")
        XCTAssertEqual(globalUpdate.affectedProfileIDs, Set([profileA.id, profileB.id]))
        XCTAssertTrue(try workspace.userScriptSource(for: initial.record.id).contains("window.__ver = '2.0.0';"))
    }

    func testInPlaceUpdateAtomicVersionSwitchAndNamespaceIsolation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-atomic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profileA = Profile(name: "Work", mode: .ephemeral)
        try workspace.profiles.insert(profileA)

        let scriptURL = root.appendingPathComponent("atomic.user.js")
        try Data("""
        // ==UserScript==
        // @name         Atomic Script
        // @namespace    https://safarier.sh/alpha
        // @version      1.0.0
        // @match        https://a.example.com/*
        // @grant        GM_getValue
        // ==/UserScript==
        window.__atomic = 1;
        """.utf8).write(to: scriptURL)

        let v1 = try workspace.importUserScriptWithReport(from: scriptURL)
        try workspace.enableUserScript(v1.record.id, for: profileA.id)

        // 原子切换到 v2：源码、版本、匹配规则与 @grant 同步生效，保留原 ID 与启用状态
        try Data("""
        // ==UserScript==
        // @name         Atomic Script
        // @namespace    https://safarier.sh/alpha
        // @version      2.0.0
        // @match        https://b.example.com/*
        // @grant        GM_xmlhttpRequest
        // ==/UserScript==
        window.__atomic = 2;
        """.utf8).write(to: scriptURL)

        let v2 = try workspace.importUserScriptWithReport(from: scriptURL)
        XCTAssertTrue(v2.replacedExisting)
        XCTAssertEqual(v2.previousVersion, "1.0.0")
        XCTAssertEqual(v2.record.id, v1.record.id)
        XCTAssertEqual(v2.record.version, "2.0.0")
        XCTAssertEqual(v2.record.matches, ["https://b.example.com/*"])
        XCTAssertEqual(v2.record.grants, ["GM_xmlhttpRequest"])
        XCTAssertEqual(v2.affectedProfileIDs, Set([profileA.id]))
        XCTAssertTrue(try workspace.userScriptSource(for: v1.record.id).contains("window.__atomic = 2;"))
        XCTAssertEqual(try workspace.userScriptRecords().count, 1)

        // 同名但不同 @namespace 不触发原地更新，应创建独立脚本记录
        try Data("""
        // ==UserScript==
        // @name         Atomic Script
        // @namespace    https://safarier.sh/beta
        // @version      1.0.0
        // @match        https://c.example.com/*
        // ==/UserScript==
        window.__atomic = 3;
        """.utf8).write(to: scriptURL)

        let otherNamespace = try workspace.importUserScriptWithReport(from: scriptURL)
        XCTAssertFalse(otherNamespace.replacedExisting)
        XCTAssertNil(otherNamespace.previousVersion)
        XCTAssertNotEqual(otherNamespace.record.id, v1.record.id)
        XCTAssertTrue(otherNamespace.affectedProfileIDs.isEmpty)
        XCTAssertEqual(try workspace.userScriptRecords().count, 2)

        // 确认原地原子替换后脚本目录无残留 staging/backup 临时文件
        let entries = try FileManager.default.contentsOfDirectory(atPath: workspace.userScriptsDirectory.path)
        XCTAssertFalse(entries.contains { $0.contains(".staging.") || $0.contains(".backup.") })

        // 目标脚本文件丢失时，原地更新仍应通过 moveItem 恢复新文件且不残留临时文件
        try FileManager.default.removeItem(at: workspace.userScriptFileURL(for: v1.record.id))
        try Data("""
        // ==UserScript==
        // @name         Atomic Script
        // @namespace    https://safarier.sh/alpha
        // @version      3.0.0
        // @match        https://b.example.com/*
        // ==/UserScript==
        window.__atomic = 3;
        """.utf8).write(to: scriptURL)

        let v3 = try workspace.importUserScriptWithReport(from: scriptURL)
        XCTAssertTrue(v3.replacedExisting)
        XCTAssertEqual(v3.previousVersion, "2.0.0")
        XCTAssertEqual(v3.record.id, v1.record.id)
        XCTAssertEqual(v3.affectedProfileIDs, Set([profileA.id]))
        XCTAssertTrue(try workspace.userScriptSource(for: v1.record.id).contains("window.__atomic = 3;"))
        let entriesAfterRecover = try FileManager.default.contentsOfDirectory(atPath: workspace.userScriptsDirectory.path)
        XCTAssertFalse(entriesAfterRecover.contains { $0.contains(".staging.") || $0.contains(".backup.") })
    }

    func testHostsHaveOneSpelling() {
        let cases: [(String, String?)] = [
            ("Example.COM", "example.com"), ("example.com.", "example.com"), ("127.1", "127.0.0.1"), ("0x7f.0.0.1", "127.0.0.1"),
            ("2130706433", "127.0.0.1"), ("0177.0.0.1", "127.0.0.1"), ("[0:0:0:0:0:0:0:1]", "::1"), ("::FFFF:127.0.0.1", "::ffff:127.0.0.1"),
            ("xn--bcher-kva.example", "xn--bcher-kva.example"), ("%6cocalhost", nil), ("b\u{fc}cher.example", nil), ("a b", nil), ("", nil), (".", nil), ("[::1", nil),
        ]
        for (raw, expected) in cases { XCTAssertEqual(UserScriptHost.canonical(raw), expected, raw) }
    }

    func testConnectListFollowsTampermonkey() {
        let list = UserScriptConnectList([
            "example.com", "*.wild.example", "https://api.full.example:8443/path", "8.8.8.8", "localhost", "self", "com", "[::1]:6800", "B\u{dc}CHER.example",
        ])
        XCTAssertFalse(list.declaresAll)
        for host in ["example.com", "a.example.com", "a.b.example.com", "wild.example", "x.wild.example", "api.full.example", "8.8.8.8", "localhost", "::1", "xn--bcher-kva.example"] {
            XCTAssertTrue(list.names(host), host)
        }
        for host in ["notexample.com", "example.com.evil.test", "full.example", "18.8.8.8", "other.com", "self", "127.0.0.1"] {
            XCTAssertFalse(list.names(host), host)
        }
        let all = UserScriptConnectList(["*"])
        XCTAssertTrue(all.declaresAll)
        XCTAssertFalse(all.names("example.com"), "`*` only allows offering every host")
    }

    func testConnectDecisionsArePerEnvironmentAndScript() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-connect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UserScriptConnectStore(baseDirectory: root)
        let (profile, script) = (UUID(), UUID())
        try store.set(.allow, host: "a.example", profileID: profile, scriptID: script)
        try store.set(.deny, host: "b.example", profileID: profile, scriptID: script)
        XCTAssertEqual(UserScriptConnectStore(baseDirectory: root).decisions(profileID: profile, scriptID: script), ["a.example": .allow, "b.example": .deny])
        XCTAssertEqual(store.decisions(profileID: UUID(), scriptID: script), [:])
        XCTAssertEqual(store.decisions(profileID: profile, scriptID: UUID()), [:])
        try store.set(nil, host: "a.example", profileID: profile, scriptID: script)
        XCTAssertEqual(store.decisions(profileID: profile, scriptID: script), ["b.example": .deny])
    }

    /// Scripts installed before `@connect` was read keep the hosts their header lists.
    func testOldRecordsGetConnectFromTheirSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-old-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("old.user.js")
        try Data("""
        // ==UserScript==
        // @name     Old
        // @version  1.0
        // @match    https://example.com/*
        // @grant    GM_xmlhttpRequest
        // @connect  api.example.com
        // @domain   legacy.example
        // ==/UserScript==
        """.utf8).write(to: source)
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importUserScript(from: source)
        XCTAssertEqual(record.connects, ["api.example.com", "legacy.example"])

        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: workspace.userScriptsStoreURL)) as? [String: Any])
        var records = try XCTUnwrap(document["records"] as? [[String: Any]])
        records[0].removeValue(forKey: "connects")
        records[0].removeValue(forKey: "metadataRevision")
        document["records"] = records
        try JSONSerialization.data(withJSONObject: document).write(to: workspace.userScriptsStoreURL)
        XCTAssertEqual(try workspace.userScriptRecords(), [record])
    }
}

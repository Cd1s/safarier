import XCTest
@testable import SafarierCore

final class UserScriptUpdateTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-update-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// The list in Tampermonkey's documentation of `@version`, oldest first. It also puts `1.1.1.1.1` before `1.1.1.1`,
    /// which contradicts its rule for missing parts; that pair is left out.
    func testVersionOrderFollowsTampermonkey() {
        let ascending = [
            "Alpha-v1", "Alpha-v2", "Alpha-v10", "Beta", "0.5pre3", "0.5prelimiary", "0.6pre4", "0.6pre5", "0.7pre4", "0.7pre10", "1.-1", "1",
            "1.1a", "1.1aa", "1.1ab", "1.1b", "1.1c", "1.1.-1", "1.1", "1.1.1.1.1", "1.1.1.1.2", "1.9", "1.10.0-alpha", "1.10", "1.11.0-0.3.7",
            "1.11.0-alpha", "1.11.0-alpha.1", "1.11.0-alpha+1", "1.12+1", "1.12+1.1", "1.12+2", "1.12+2.1", "1.12+3", "1.12+4", "1.12", "2.0",
            "16.4", "2023-08-17.alpha", "2023-08-17", "2023-08-17_14-04", "2023-08-17+alpha", "2023-09-11_14-0", "20231223123456789012345",
        ]
        for (index, version) in ascending.enumerated() {
            for later in ascending[(index + 1)...] {
                XCTAssertTrue(UserScriptVersion.isNewer(later, than: version), "\(later) > \(version)")
                XCTAssertFalse(UserScriptVersion.isNewer(version, than: later), "\(version) < \(later)")
            }
        }
        for equal in [["1", "1.", "1.0", "1.0.0"], ["1.1", "1.1.0", "1.1.00"], ["1.10", "1.10.0"], ["1.12+1", "1.12+1.0"], ["16.4", "16.04"], ["2023-08-17_14-04", "2023-08-17_14-04.0"]] {
            for version in equal { XCTAssertEqual(UserScriptVersion.compare(equal[0], version), .orderedSame, "\(equal[0]) == \(version)") }
        }
    }

    func testChecksums() {
        let data = Data("hello".utf8)
        let sha256 = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        let address = "https://cdn.example/lib.js"
        // fork 的校验和语义：多算法声明要求全部匹配（AND），弱算法写错也拒绝，不取尾随者。
        for right in [
            "", "#", "#section", "#sha256=\(sha256)", "#sha256=\(sha256.uppercased())", "#sha256-LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=",
            "#sha256=LPJNul-wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ", "#md5=5d41402abc4b2a76b9719d911017c592",
        ] { XCTAssertTrue(UserScriptIntegrity.accepts(data, for: address + right), right) }
        for wrong in ["#sha256=", "#sha256=\(sha256.dropLast())", "#sha256=00", "#md5=0000", "#sha256=\(sha256),md5=0000",
                      "#md5=0000,sha256=\(sha256)", "#md5=0000;sha256=\(sha256)"] {
            XCTAssertFalse(UserScriptIntegrity.accepts(data, for: address + wrong), wrong)
        }
    }

    func testResourceCacheChecksWhatItReturns() throws {
        let cache = UserScriptResourceCache(directory: root)
        let plain = "https://cdn.example/a.txt"
        let checked = "https://cdn.example/lib.js#md5=5d41402abc4b2a76b9719d911017c592"
        XCTAssertNil(cache.entry(for: plain))
        try cache.store(Data("hello".utf8), mimeType: "text/plain", for: plain)
        try cache.store(Data("hello".utf8), mimeType: "text/javascript", for: checked)
        XCTAssertEqual(cache.entry(for: plain)?.mimeType, "text/plain")
        XCTAssertEqual(cache.entry(for: checked)?.data, Data("hello".utf8))
        XCTAssertNil(cache.entry(for: "https://cdn.example/lib.js"), "another checksum is another file")

        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where file.pathExtension.isEmpty {
            try Data("changed".utf8).write(to: file)
        }
        XCTAssertNil(cache.entry(for: checked), "a file that no longer matches is downloaded again")
        cache.keepOnly([plain])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
    }

    private func source(name: String = "Tool", version: String, extra: [String] = []) -> String {
        (["// ==UserScript==", "// @name \(name)", "// @version \(version)", "// @match https://example.com/*"] + extra.map { "// \($0)" } + ["// ==/UserScript=="]).joined(separator: "\n")
    }

    func testHeaderFilesAndUpdateAddresses() throws {
        let workspace = SafarierWorkspace(root: root)
        let page = try XCTUnwrap(URL(string: "https://scripts.example/tools/tool.user.js"))
        let record = try workspace.importUserScript(
            code: source(version: "1", extra: ["@require lib.js", "@require https://cdn.example/x.js", "@resource  icon   /images/icon.png", "@resource broken"]),
            sourceURL: page
        ).record
        XCTAssertEqual(record.resources, [UserScriptResource(name: "icon", url: "/images/icon.png")])
        XCTAssertEqual(record.dependencies, ["https://scripts.example/tools/lib.js", "https://cdn.example/x.js", "https://scripts.example/images/icon.png"])
        XCTAssertEqual(record.updateCheckURL, page)
        XCTAssertEqual(record.updateDownloadURL, page)
        XCTAssertEqual(try workspace.userScriptRecords(), [record], "everything is stored")

        func addresses(_ extra: [String]) throws -> [String?] {
            let record = try workspace.importUserScript(code: source(version: "1", extra: extra), sourceURL: page).record
            return [record.updateCheckURL?.absoluteString, record.updateDownloadURL?.absoluteString]
        }
        XCTAssertEqual(try addresses(["@updateURL https://u.example/a.meta.js", "@downloadURL https://u.example/a.user.js"]), ["https://u.example/a.meta.js", "https://u.example/a.user.js"])
        XCTAssertEqual(try addresses(["@updateURL https://u.example/a.meta.js"]), ["https://u.example/a.meta.js", page.absoluteString])
        XCTAssertEqual(try addresses(["@updateURL https://u.example/a.meta.js", "@downloadURL none"]), [nil, nil])
        let local = try workspace.importUserScript(code: source(name: "Local", version: "1")).record
        XCTAssertNil(local.updateCheckURL)
    }

    /// An update belongs to the script it was looked up for, also when the author renamed it.
    func testUpdateKeepsIdentityAndEnvironments() throws {
        let workspace = SafarierWorkspace(root: root)
        let environment = UUID()
        let old = try workspace.importUserScript(code: source(version: "1")).record
        try workspace.enableUserScript(old.id, for: environment)
        let result = try workspace.importUserScript(code: source(name: "Tool Next", version: "2"), replacing: old.id)
        XCTAssertEqual(result.record.id, old.id)
        XCTAssertEqual(result.previousVersion, "1")
        XCTAssertEqual(try workspace.userScriptRecords().map(\.name), ["Tool Next"])
        XCTAssertTrue(result.record.isEnabled(for: environment))
        XCTAssertThrowsError(try workspace.importUserScript(code: source(version: "3"), replacing: UUID()))
    }

    func testChangesNameWhatAScriptGains() throws {
        let old = try UserScriptParser.parse(source(version: "1", extra: ["@grant GM_getValue", "@connect a.example", "@exclude https://example.com/admin*"]))
        let new = try UserScriptParser.parse(source(version: "2", extra: ["@grant GM_getValue", "@grant GM_xmlhttpRequest", "@connect b.example", "@match *://*/*", "@require https://cdn.example/x.js"]))
        let changes = UserScriptChanges(from: old, to: new)
        XCTAssertEqual(changes.grants.added, ["GM_xmlhttpRequest"])
        XCTAssertEqual(changes.pages.added, ["*://*/*"])
        XCTAssertEqual(changes.connects.added, ["b.example"])
        XCTAssertEqual(changes.connects.removed, ["a.example"])
        XCTAssertEqual(changes.exclusions.removed, ["https://example.com/admin*"])
        XCTAssertEqual(changes.requires.added, ["https://cdn.example/x.js"])
        XCTAssertFalse(changes.isEmpty)
        XCTAssertTrue(UserScriptChanges(from: old, to: old).isEmpty)
    }
}

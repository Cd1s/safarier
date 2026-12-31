import XCTest
@testable import SafarierCore

final class SafariExtensionCatalogTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("safari-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testFindsWebExtensionsInAppsAndOneFolderDown() throws {
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        try makeApp(apps.appendingPathComponent("Vault.app"), displayName: "Vault",
                    appex: "safari", manifest: #"{"manifest_version":2,"name":"__MSG_extName__","version":"2025.7.0","default_locale":"en"}"#,
                    messages: ["en": #"{"ExtName":{"message":"Vault Password Manager"}}"#])
        try makeApp(apps.appendingPathComponent("Utilities/Grabber.app"), displayName: nil,
                    appex: "Grabber Extension", manifest: #"{"manifest_version":3,"name":"Grabber","version":"1.8.0"}"#)
        try makeApp(apps.appendingPathComponent("Deep/Nested/Hidden.app"), displayName: "Hidden",
                    appex: "e", manifest: #"{"manifest_version":3,"name":"Too Deep","version":"1"}"#)
        try makeApp(apps.appendingPathComponent("Legacy.app"), displayName: "Legacy", appex: "old",
                    point: "com.apple.Safari.extension", manifest: #"{"manifest_version":2,"name":"Legacy","version":"1"}"#)
        try makeApp(apps.appendingPathComponent("Blocker.app"), displayName: "Blocker", appex: "rules",
                    point: "com.apple.Safari.content-blocker", manifest: nil)
        try makeApp(apps.appendingPathComponent("Old.app"), displayName: "Old", appex: "v1",
                    manifest: #"{"manifest_version":1,"name":"Ancient","version":"1"}"#)
        try makeApp(apps.appendingPathComponent("Empty.app"), displayName: "Empty", appex: "none", manifest: nil)

        let found = SafariExtensionCatalog.installed(in: [apps, root.appendingPathComponent("missing")])
        XCTAssertEqual(found.map(\.name), ["Grabber", "Vault Password Manager"])
        XCTAssertEqual(found.map(\.appName), ["Grabber", "Vault"], "falls back to CFBundleName, then the file name")
        XCTAssertEqual(found.map(\.version), ["1.8.0", "2025.7.0"])
        XCTAssertEqual(found.last?.bundleURL.lastPathComponent, "safari.appex")
    }

    func testSameAppListedOnceThroughTwoRoots() throws {
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        try makeApp(apps.appendingPathComponent("Vault.app"), displayName: "Vault", appex: "safari",
                    manifest: #"{"manifest_version":3,"name":"Vault","version":"1"}"#)
        let alias = root.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias.appendingPathComponent("Vault.app"), withDestinationURL: apps.appendingPathComponent("Vault.app"))
        XCTAssertEqual(SafariExtensionCatalog.installed(in: [apps, alias]).count, 1)
    }

    func testImportUsesTheDefaultLocaleName() throws {
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let localized = try makeExtension("localized", manifest: #"{"manifest_version":3,"name":"__MSG_appName__","version":"1","default_locale":"de"}"#,
                                          messages: ["de": #"{"APPNAME":{"message":"Werkzeug"}}"#, "en": #"{"appName":{"message":"Tool"}}"#])
        XCTAssertEqual(try workspace.importExtension(from: localized).name, "Werkzeug")

        let missing = try makeExtension("missing", manifest: #"{"manifest_version":3,"name":"__MSG_absent__","version":"1","default_locale":"en"}"#,
                                        messages: ["en": #"{"other":{"message":"Other"}}"#])
        XCTAssertEqual(try workspace.importExtension(from: missing).name, "__MSG_absent__")

        // default_locale 不能跳出 `_locales`：fork 的 manifest 加载器只认 `_locales` 直接子目录，
        // "../../outside" 被忽略后回退到合法的 "en" 候选，占位按 `_locales/en` 解析。
        let outside = root.appendingPathComponent("sources/outside", isDirectory: true)   // escaping/_locales/../../outside
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(#"{"leak":{"message":"Leaked"}}"#.utf8).write(to: outside.appendingPathComponent("messages.json"))
        let escaping = try makeExtension("escaping", manifest: #"{"manifest_version":3,"name":"__MSG_leak__","version":"1","default_locale":"../../outside"}"#,
                                         messages: ["en": #"{"leak":{"message":"Local"}}"#])
        XCTAssertEqual(try workspace.importExtension(from: escaping).name, "Local")
    }

    func testInstalledMatchesNameAndVersion() throws {
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: try makeExtension("tool", manifest: #"{"manifest_version":3,"name":"Tool","version":"2"}"#))
        let item = InstalledSafariExtension(bundleURL: root, appName: "Tool", name: "Tool", rawName: "Tool", version: "2")
        XCTAssertTrue(workspace.isInstalled(item, among: [record]))
        XCTAssertFalse(workspace.isInstalled(InstalledSafariExtension(bundleURL: root, appName: "Tool", name: "Tool", rawName: "Tool", version: "3"), among: [record]))
    }

    /// 早期版本把 `__MSG_x__` 原样记成名称。升级后同一个扩展要认作已安装，不能再装一份；
    /// 同样写着 `__MSG_extName__` 的另一个扩展照常安装。
    func testLegacyPlaceholderNamedRecordStillCountsAsInstalled() throws {
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        try makeApp(apps.appendingPathComponent("Vault.app"), displayName: "Vault", appex: "safari",
                    manifest: #"{"manifest_version":2,"name":"__MSG_extName__","version":"7","default_locale":"en"}"#,
                    messages: ["en": #"{"extName":{"message":"Vault Password Manager"}}"#])
        try makeApp(apps.appendingPathComponent("Other.app"), displayName: "Other", appex: "safari",
                    manifest: #"{"manifest_version":2,"name":"__MSG_extName__","version":"7","default_locale":"en"}"#,
                    messages: ["en": #"{"extName":{"message":"Other Tool"}}"#])
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let vault = apps.appendingPathComponent("Vault.app/Contents/PlugIns/safari.appex")
        let imported = try workspace.importExtension(from: vault)
        let profileID = UUID()
        try workspace.enableExtension(imported.id, for: profileID, consentedTo: try workspace.extensionPermissions(for: imported))
        // 改回早期版本记下的名称。
        let original = try XCTUnwrap(workspace.extensionRecord(matching: imported.id.uuidString))
        var legacy = SafarierExtensionRecord(id: original.id, name: "__MSG_extName__", version: original.version, manifestVersion: original.manifestVersion,
                                             enabledProfileIDs: original.enabledProfileIDs, profileConsents: original.profileConsents,
                                             logicalID: original.logicalID, revision: original.revision)
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([legacy])

        let records = try workspace.extensionRecords()
        let found = SafariExtensionCatalog.installed(in: [apps])
        XCTAssertEqual(found.map(\.name), ["Other Tool", "Vault Password Manager"])
        XCTAssertEqual(found.map { workspace.isInstalled($0, among: records) }, [false, true])
        XCTAssertThrowsError(try workspace.importExtension(from: vault)) { error in
            guard case WorkspaceError.extensionAlreadyInstalled = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertEqual(try workspace.importExtension(from: apps.appendingPathComponent("Other.app/Contents/PlugIns/safari.appex")).name, "Other Tool")
        XCTAssertEqual(try workspace.enabledExtensions(for: profileID).map(\.id), [legacy.id], "the legacy record keeps its ID and consent")
    }

    private func makeExtension(_ name: String, manifest: String, messages: [String: String] = [:]) throws -> URL {
        let directory = root.appendingPathComponent("sources/\(name)", isDirectory: true)
        try write(manifest: manifest, messages: messages, to: directory)
        return directory
    }

    private func makeApp(_ app: URL, displayName: String?, appex: String, point: String = SafariExtensionCatalog.extensionPoint,
                         manifest: String?, messages: [String: String] = [:]) throws {
        var appInfo: [String: Any] = ["CFBundleName": app.deletingPathExtension().lastPathComponent]
        if let displayName { appInfo["CFBundleDisplayName"] = displayName } else { appInfo = [:] }
        try writePlist(appInfo, to: app.appendingPathComponent("Contents/Info.plist"))
        let bundle = app.appendingPathComponent("Contents/PlugIns/\(appex).appex", isDirectory: true)
        try writePlist(["NSExtension": ["NSExtensionPointIdentifier": point]], to: bundle.appendingPathComponent("Contents/Info.plist"))
        let resources = bundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        if let manifest { try write(manifest: manifest, messages: messages, to: resources) }
    }

    private func write(manifest: String, messages: [String: String], to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("manifest.json"))
        for (locale, json) in messages {
            let folder = directory.appendingPathComponent("_locales/\(locale)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(json.utf8).write(to: folder.appendingPathComponent("messages.json"))
        }
    }

    private func writePlist(_ value: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0).write(to: url)
    }
}

import XCTest
@testable import SafarierCore

final class WebExtensionWorkspaceTests: XCTestCase {
    func testImportEnableDisableAndRemoveUnpackedExtension() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-workspace-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Example Tools","version":"1.2.3","content_scripts":[{"matches":["https://example.com/*"],"js":["content.js"]}]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data("console.log('example');".utf8).write(to: source.appendingPathComponent("content.js"))

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profileID = UUID()
        let record = try workspace.importExtension(from: source)
        XCTAssertEqual(record.name, "Example Tools")
        XCTAssertEqual(record.version, "1.2.3")
        XCTAssertEqual(record.manifestVersion, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString).appendingPathComponent("manifest.json").path))
        XCTAssertTrue(try workspace.enabledExtensions(for: profileID).isEmpty)

        let summary = try workspace.extensionPermissions(for: record)
        try workspace.enableExtension(record.id, for: profileID, consentedTo: summary)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileID), [record.withProfile(profileID, consent: summary)])
        try workspace.disableExtension(record.id, for: profileID)
        XCTAssertTrue(try workspace.enabledExtensions(for: profileID).isEmpty)
        XCTAssertEqual(try workspace.removeExtension(name: "example tools"), record)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
    }

    func testImportAppexResourcesAndRejectUnsupportedManifest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-appex-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Demo.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":2,"name":"App Extension","version":"1"}"#.utf8).write(to: resources.appendingPathComponent("manifest.json"))
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: root.appendingPathComponent("Demo.appex"))
        XCTAssertEqual(record.manifestVersion, 2)

        let bad = root.appendingPathComponent("bad", isDirectory: true)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":1,"name":"Old","version":"1"}"#.utf8).write(to: bad.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try workspace.importExtension(from: bad)) { error in
            guard case WorkspaceError.unsupportedExtensionManifestVersion(1) = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testReplaceExistingSameVersionUpdatesDestinationModificationDate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-replace-mtime-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Replace Test","version":"1.0.0"}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data("console.log('v1');".utf8).write(to: source.appendingPathComponent("content.js"))

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let original = try workspace.importExtension(from: source)
        let destination = workspace.extensionsDirectory.appendingPathComponent(original.id.uuidString, isDirectory: true)
        let staleDate = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: destination.path)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: source.path)

        try Data("console.log('v1-updated');".utf8).write(to: source.appendingPathComponent("content.js"))
        let replaced = try workspace.importExtension(from: source, replaceExisting: true)
        XCTAssertEqual(replaced.id, original.id)
        let updatedContent = try String(contentsOf: destination.appendingPathComponent("content.js"), encoding: .utf8)
        XCTAssertEqual(updatedContent, "console.log('v1-updated');")
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        let mtime = try XCTUnwrap(attrs[.modificationDate] as? Date)
        XCTAssertGreaterThan(mtime, staleDate)
    }

    func testEnablementFollowsProfileLifecycle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-lifecycle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Wallet","version":"2.0"}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let original = UUID(), clone = UUID(), other = UUID()

        XCTAssertEqual(try workspace.extensionRecord(matching: "wallet").id, record.id)
        XCTAssertEqual(try workspace.extensionRecord(matching: record.id.uuidString).id, record.id)
        XCTAssertThrowsError(try workspace.extensionRecord(matching: "missing"))

        try workspace.enableExtension(record.id, for: original, consentedTo: try workspace.extensionPermissions(for: record))
        try workspace.copyExtensionEnablement(from: original, to: clone)
        try workspace.copyExtensionEnablement(from: other, to: UUID())
        XCTAssertEqual(try workspace.extensionRecords().first?.enabledProfileIDs, [original, clone])
        XCTAssertEqual(try workspace.enabledExtensions(for: clone).map(\.id), [record.id])

        try workspace.forgetExtensions(for: original)
        XCTAssertEqual(try workspace.extensionRecords().first?.enabledProfileIDs, [clone])
        XCTAssertNil(try workspace.extensionRecords().first?.consents[original.uuidString])
        XCTAssertEqual(try workspace.removeExtension(id: record.id).id, record.id)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
    }

    /// 早期版本只记启用、没让用户确认权限；扩展申请的权限变了也要重新确认。
    func testEnablementRequiresConsentToCurrentPermissions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-consent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Cookies","version":"1","permissions":["storage"]}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profileID = UUID()

        // An enabled record written by an earlier version: no consent recorded.
        var legacy = record
        legacy.enabledProfileIDs = [profileID]
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([legacy])
        XCTAssertTrue(try workspace.enabledExtensions(for: profileID).isEmpty)
        XCTAssertFalse(workspace.isExtensionEnabled(legacy, for: profileID))

        try workspace.enableExtension(record.id, for: profileID, consentedTo: try workspace.extensionPermissions(for: record))
        XCTAssertEqual(try workspace.enabledExtensions(for: profileID).map(\.id), [record.id])

        let manifest = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString).appendingPathComponent("manifest.json")
        try Data(#"{"manifest_version":3,"name":"Cookies","version":"1","permissions":["storage","cookies"]}"#.utf8).write(to: manifest)
        XCTAssertTrue(try workspace.enabledExtensions(for: profileID).isEmpty, "new permissions need a new confirmation")

        try workspace.disableExtension(record.id, for: profileID)
        XCTAssertTrue(try workspace.extensionRecords().first?.consents.isEmpty ?? false)
    }

    /// `devtools_page` 会在检查器的数据存储和进程池里运行，导入时去掉。
    func testImportRemovesDevtoolsPage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-devtools-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Panel","version":"1","devtools_page":"devtools.html","permissions":["storage"]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let copied = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString).appendingPathComponent("manifest.json")
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: copied)) as? [String: Any])
        XCTAssertNil(manifest["devtools_page"])
        XCTAssertEqual(manifest["permissions"] as? [String], ["storage"])
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("manifest.json"))) as? [String: Any])
        XCTAssertEqual(original["devtools_page"] as? String, "devtools.html", "the user's source folder is untouched")
    }

    /// Importing through a symbolic link copies the real files; cleaning the copy never touches the user's folder.
    func testImportThroughSymlinkLeavesSourceUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-symlink-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("build", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let manifest = #"{"manifest_version":3,"name":"Linked","version":"1","devtools_page":"devtools.html"}"#
        try Data(manifest.utf8).write(to: source.appendingPathComponent("manifest.json"))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let record = try workspace.importExtension(from: link)
        let installed = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString)
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: installed.path), "the copy is a real folder")
        XCTAssertEqual(String(decoding: try Data(contentsOf: source.appendingPathComponent("manifest.json")), as: UTF8.self), manifest)

        // An install from an earlier version that copied the link itself is refused rather than written through.
        let legacy = SafarierExtensionRecord(name: "Legacy", version: "1", manifestVersion: 3)
        try FileManager.default.createSymbolicLink(at: workspace.extensionsDirectory.appendingPathComponent(legacy.id.uuidString), withDestinationURL: source)
        XCTAssertThrowsError(try workspace.sanitizeExtensionManifest(for: legacy))
        XCTAssertEqual(String(decoding: try Data(contentsOf: source.appendingPathComponent("manifest.json")), as: UTF8.self), manifest)
    }

    /// Two installed versions with the same name: a name alone must not pick one.
    func testSameNameVersionsRequireAnID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-versions-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        var installed: [SafarierExtensionRecord] = []
        for version in ["1", "2"] {
            let source = root.appendingPathComponent("v\(version)", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data(#"{"manifest_version":3,"name":"Twin","version":"\#(version)"}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
            installed.append(try workspace.importExtension(from: source))
        }
        XCTAssertThrowsError(try workspace.extensionRecord(matching: "twin")) { error in
            guard case WorkspaceError.extensionNameAmbiguous(_, let versions) = error else { return XCTFail("unexpected error: \(error)") }
            XCTAssertEqual(versions.count, 2)
        }
        XCTAssertThrowsError(try workspace.removeExtension(name: "Twin"))
        XCTAssertEqual(try workspace.extensionRecord(matching: installed[1].id.uuidString).version, "2")
    }

    func testPermissionSummarySeparatesApiPermissionsHostsAndOptional() {
        let mv3 = ExtensionPermissionSummary(manifest: [
            "permissions": ["storage", "tabs"],
            "host_permissions": ["https://api.example.org/*"],
            "optional_permissions": ["cookies"],
            "optional_host_permissions": ["https://*/*"],
            "content_scripts": [["matches": ["https://example.com/*", "https://api.example.org/*"]]],
        ])
        XCTAssertEqual(mv3.permissions, ["storage", "tabs"])
        XCTAssertEqual(mv3.hosts, ["https://api.example.org/*", "https://example.com/*"])
        XCTAssertEqual(mv3.optional, ["cookies", "https://*/*"])
        XCTAssertFalse(mv3.coversAllSites)

        let mv2 = ExtensionPermissionSummary(manifest: ["permissions": ["<all_urls>", "webRequest"]])
        XCTAssertEqual(mv2.permissions, ["webRequest"])
        XCTAssertEqual(mv2.hosts, ["<all_urls>"])
        XCTAssertTrue(mv2.coversAllSites)

        // Order does not matter; optional permissions are asked separately and not part of the consent.
        let reordered = ExtensionPermissionSummary(manifest: [
            "permissions": ["tabs", "storage"],
            "host_permissions": ["https://example.com/*", "https://api.example.org/*"],
        ])
        XCTAssertEqual(reordered.fingerprint, mv3.fingerprint)
        // A pattern containing a comma is not the same consent as two patterns.
        XCTAssertNotEqual(
            ExtensionPermissionSummary(permissions: [], hosts: ["https://a.example/*,https://b.example/*"], optional: []).fingerprint,
            ExtensionPermissionSummary(permissions: [], hosts: ["https://a.example/*", "https://b.example/*"], optional: []).fingerprint
        )
        // Sites that may only message the extension are not host access.
        let messaging = ExtensionPermissionSummary(manifest: ["externally_connectable": ["matches": ["https://bank.example/*"]]])
        XCTAssertTrue(messaging.hosts.isEmpty)
    }

    /// 1.7.0 recorded a consent every time an extension was enabled, without showing its permissions. Those records do
    /// not count, and its leftover fields do not keep the store from loading.
    func testConsentRecordedWithoutShowingPermissionsDoesNotCount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-blind-consent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Blind","version":"1","permissions":["cookies"]}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: source)
        let profileID = UUID()
        let json: [[String: Any]] = [[
            "id": record.id.uuidString, "name": "Blind", "version": "1", "manifestVersion": 3, "allowInPrivateBrowsing": true,
            "enabledProfileIDs": [profileID.uuidString], "consents": [profileID.uuidString: #"{"hosts":[],"permissions":["cookies"]}"#],
        ]]
        try JSONSerialization.data(withJSONObject: ["version": 1, "records": json] as [String: Any]).write(to: workspace.extensionsStoreURL)

        XCTAssertEqual(try workspace.extensionRecords().first?.enabledProfileIDs, [profileID])
        XCTAssertTrue(try workspace.enabledExtensions(for: profileID).isEmpty)
        try workspace.enableExtension(record.id, for: profileID, consentedTo: try workspace.extensionPermissions(for: record))
        XCTAssertEqual(try workspace.enabledExtensions(for: profileID).map(\.id), [record.id])
    }

    /// Replacing the files of an installed extension: the same permissions keep it on, other permissions turn it off
    /// until they are confirmed, and the new copy is cleaned like the first one.
    func testReplacingWithOtherPermissionsNeedsANewConfirmation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-replace-consent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func write(_ permissions: String) throws {
            try Data(#"{"manifest_version":3,"name":"Swap","version":"1","devtools_page":"d.html","permissions":[\#(permissions)]}"#.utf8)
                .write(to: source.appendingPathComponent("manifest.json"))
        }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        try write(#""storage""#)
        let record = try workspace.importExtension(from: source)
        let profileID = UUID()
        try workspace.enableExtension(record.id, for: profileID, consentedTo: try workspace.extensionPermissions(for: record))

        XCTAssertThrowsError(try workspace.importExtension(from: source)) { XCTAssertEqual($0 as? WorkspaceError, .extensionAlreadyInstalled("Swap")) }
        try workspace.importExtension(from: source, replaceExisting: true)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileID).map(\.id), [record.id])

        try write(#""storage","cookies""#)
        try workspace.importExtension(from: source, replaceExisting: true)
        XCTAssertTrue(try workspace.enabledExtensions(for: profileID).isEmpty)
        XCTAssertEqual(try workspace.extensionRecords().count, 1)
        let folder = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("manifest.json"))) as? [String: Any])
        XCTAssertNil(manifest["devtools_page"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: workspace.extensionsDirectory.path), [record.id.uuidString], "no staging copy is left behind")
    }
}

private extension SafarierExtensionRecord {
    func withProfile(_ profileID: UUID, consent: ExtensionPermissionSummary) -> SafarierExtensionRecord {
        var copy = self
        copy.enabledProfileIDs.insert(profileID)
        copy.consents[profileID.uuidString] = consent.fingerprint
        return copy
    }
}

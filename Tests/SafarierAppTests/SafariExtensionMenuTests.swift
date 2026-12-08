import XCTest
import SafarierCore
@testable import Safarier

/// 环境详情「安装扩展」菜单背后的流程：列出未安装的扩展，选中后安装；取消确认时不启用，确认后只在当前环境启用。
@MainActor
final class SafariExtensionMenuTests: XCTestCase {
    private var root: URL!
    private var model: ManagerModel!
    private var found: [InstalledSafariExtension] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("safari-menu-\(UUID().uuidString)", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        for name in ["Vault", "Grabber"] {
            let contents = apps.appendingPathComponent("\(name).app/Contents/PlugIns/safari.appex/Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["NSExtension": ["NSExtensionPointIdentifier": "com.apple.Safari.web-extension"]], format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            try Data(#"{"manifest_version":3,"name":"\#(name)","version":"1","permissions":["storage"]}"#.utf8)
                .write(to: contents.appendingPathComponent("Resources/manifest.json"))
        }
        model = ManagerModel(workspace: SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true)))
        found = SafariExtensionCatalog.installed(in: [apps])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testChoosingAnExtensionInstallsItAndEnablesOnlyAfterConfirming() throws {
        let here = Profile(name: "here", mode: .persistent), other = Profile(name: "other", mode: .persistent)
        try model.workspace.profiles.insert(here)
        try model.workspace.profiles.insert(other)
        model.reload()
        XCTAssertEqual(model.notInstalled(found).map(\.name), ["Grabber", "Vault"])

        // 选中后安装，弹出确认前还没有启用；取消就停在这里。
        let vault = try XCTUnwrap(model.installExtension(from: try XCTUnwrap(found.last).bundleURL))
        XCTAssertEqual(model.notInstalled(found).map(\.name), ["Grabber"])
        XCTAssertFalse(model.isExtension(vault, enabledFor: here.id))

        let grabber = try XCTUnwrap(model.installExtension(from: try XCTUnwrap(found.first).bundleURL))
        model.enableExtension(grabber, for: here, consentedTo: model.extensionPermissions(grabber))
        let stored = try XCTUnwrap(model.extensions.first { $0.id == grabber.id })
        XCTAssertTrue(model.isExtension(stored, enabledFor: here.id))
        XCTAssertFalse(model.isExtension(stored, enabledFor: other.id))
        XCTAssertTrue(model.notInstalled(found).isEmpty, "the menu turns back into the plain install button")
    }
}

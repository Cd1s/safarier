import XCTest
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 环境详情「安装扩展」菜单背后的流程：列出未安装的扩展，选中后安装；取消确认时不启用，确认后只在当前环境启用。
@MainActor
final class SafariExtensionMenuTests: XCTestCase {
    private var root: URL!
    private var model: ManagerModel!
    private var found: [InstalledSafariExtension] = []

    override func setUpWithError() throws {
        _ = NSApplication.shared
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
        model.enableExtension(grabber, for: here, consentedTo: try XCTUnwrap(model.extensionPermissions(grabber)))
        let stored = try XCTUnwrap(model.extensions.first { $0.id == grabber.id })
        XCTAssertTrue(model.isExtension(stored, enabledFor: here.id))
        XCTAssertFalse(model.isExtension(stored, enabledFor: other.id))
        XCTAssertTrue(model.notInstalled(found).isEmpty, "the menu turns back into the plain install button")
    }

    func testRemovingAnExtensionDeletesItsRecordAndFiles() throws {
        let vault = try XCTUnwrap(model.installExtension(from: try XCTUnwrap(found.last).bundleURL))
        let files = model.workspace.extensionsDirectory.appendingPathComponent(vault.id.uuidString)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.path))
        model.removeExtension(vault)
        XCTAssertTrue(model.extensions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.path))
        XCTAssertEqual(model.notInstalled(found).map(\.name), ["Grabber", "Vault"], "删掉后又能从菜单安装")
    }

    /// Duplicating an environment in the manager carries its extensions over, and deleting it leaves no link behind.
    func testDuplicateAndDeleteKeepExtensionLinksInStep() async throws {
        let source = Profile(name: "source", mode: .persistent)
        try model.workspace.profiles.insert(source)
        let vault = try XCTUnwrap(model.installExtension(from: try XCTUnwrap(found.last).bundleURL))
        model.enableExtension(vault, for: source, consentedTo: try XCTUnwrap(model.extensionPermissions(vault)))
        let copy = try XCTUnwrap(model.duplicate(source))
        XCTAssertEqual(try model.workspace.enabledExtensions(for: copy.id).map(\.id), [vault.id])

        model.delete(source, purgeData: false)
        for _ in 0..<100 where model.profile(source.id) != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(model.profile(source.id))
        let record = try model.workspace.extensionRecord(matching: vault.id.uuidString)
        XCTAssertEqual(record.enabledProfileIDs, [copy.id])
        XCTAssertNil(record.consents[source.id.uuidString])

        model.disableExtension(record, for: copy)
        XCTAssertTrue(try model.workspace.enabledExtensions(for: copy.id).isEmpty)
    }

    /// Extensions turned on by a version that never showed their permissions appear switched off in the manager.
    func testUnconfirmedExtensionsShowAsOff() throws {
        let profile = Profile(name: "legacy", mode: .persistent)
        try model.workspace.profiles.insert(profile)
        var record = try XCTUnwrap(model.installExtension(from: try XCTUnwrap(found.last).bundleURL))
        record.enabledProfileIDs = [profile.id]
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: model.workspace.extensionsStoreURL).save([record])
        model.reload()
        XCTAssertFalse(model.isExtension(try XCTUnwrap(model.extensions.first), enabledFor: profile.id))
    }

    /// 浏览窗口「开发 → 安装本机的 Safari 扩展」：打开前列出还没安装的扩展，选中后安装并先询问是否启用。
    func testDevelopMenuListsSafariExtensionsAndAsksBeforeEnabling() throws {
        let develop = try XCTUnwrap(BrowserMenu.make().items.first { $0.title == "开发" }?.submenu)
        let menu = try XCTUnwrap(develop.items.first { $0.title == "安装本机的 Safari 扩展" }?.submenu)
        XCTAssertTrue(menu.delegate === SafariExtensionsMenuDelegate.shared, "菜单打开前重新查找")

        BrowserMenu.updateSafariExtensions(in: menu, available: [])
        XCTAssertEqual(menu.items.map(\.title), ["没有可安装的 Safari 扩展"])
        XCTAssertNil(menu.items.first?.action, "提示项是灰的")
        BrowserMenu.updateSafariExtensions(in: menu, available: found)
        BrowserMenu.updateSafariExtensions(in: menu, available: found)
        XCTAssertEqual(menu.items.map(\.title), ["Grabber", "Vault"], "反复刷新不重复")
        XCTAssertEqual(menu.items.map { $0.representedObject as? URL }, found.map(\.bundleURL))

        let profile = Profile(name: "browser", mode: .ephemeral)
        let choice = SafarierWebKitInfo.userAgentSafariVersion(loadedWebKit: "20621.3.11.11.3", installedSafari: "27.0", safariStagedWebKit: "20625.1.29.18.28")
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), userAgentVersion: choice)
            .make(profile: profile, proxy: nil, processLanguages: [])
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: model.workspace)
        let controller = session.openWindow(url: nil)
        defer { for open in session.openControllers { open.window.close() } }
        // 经 AppKit 派发菜单项自己的动作，确认 selector 接到了浏览窗口上。
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(menu.items[1].action), to: controller, from: menu.items[1]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(try model.workspace.extensionRecords().map(\.name), ["Vault"])
        XCTAssertTrue(try model.workspace.enabledExtensions(for: profile.id).isEmpty)
        try answerPermissionSheet(of: controller, with: .alertSecondButtonReturn)
        XCTAssertTrue(try model.workspace.enabledExtensions(for: profile.id).isEmpty, "取消后不启用")

        // The switch in the browser's scripts and extensions panel asks in the same way.
        let panel = UserScriptsPopoverController(windowController: controller)
        let toggle = try XCTUnwrap(Self.views(of: NSSwitch.self, in: panel.view).first)
        XCTAssertEqual(toggle.state, .off)
        toggle.performClick(nil)
        XCTAssertTrue(try model.workspace.enabledExtensions(for: profile.id).isEmpty)
        try answerPermissionSheet(of: controller, with: .alertFirstButtonReturn)
        XCTAssertEqual(try model.workspace.enabledExtensions(for: profile.id).map(\.name), ["Vault"])
    }

    /// The sheet names the permissions from the manifest; answers it and waits until it is gone.
    private func answerPermissionSheet(of controller: BrowserWindowController, with response: NSApplication.ModalResponse) throws {
        let sheet = try XCTUnwrap(controller.window.attachedSheet, "启用前先确认权限")
        let texts = Self.views(of: NSTextField.self, in: try XCTUnwrap(sheet.contentView)).map(\.stringValue)
        XCTAssertTrue(texts.contains { $0.contains("接口权限：storage") }, "\(texts)")
        controller.window.endSheet(sheet, returnCode: response)
        let deadline = Date().addingTimeInterval(5)
        while controller.window.attachedSheet === sheet, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    private static func views<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
        (root as? T).map { [$0] } ?? root.subviews.flatMap { views(of: type, in: $0) }
    }
}

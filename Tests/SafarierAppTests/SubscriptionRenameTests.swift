import XCTest
import SafarierCore
@testable import Safarier

/// 重命名订阅：只改名称，节点、来源和环境绑定不变，刷新后名称保留。
@MainActor
final class SubscriptionRenameTests: XCTestCase {
    private var root: URL!
    private let link = "ss://2022-blake3-aes-128-gcm:++++////AQIDBAUGBwgJCg==@ss.example.com:8388#node-a"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sub-rename-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("SAFARIER_HOME", root.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("SAFARIER_HOME")
        try? FileManager.default.removeItem(at: root)
    }

    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func testRenameKeepsSourceNodesAndBindings() throws {
        XCTAssertEqual(ManagerCLI.run(["sub", "add", "--name", "1", "--url", link]), 0)
        let original = try XCTUnwrap(workspace.subscriptions.all().first)
        let bound = Profile(name: "bound", mode: .ephemeral, subscriptionID: original.id, nodeName: "node-a")
        try workspace.profiles.insert(bound)

        let model = ManagerModel(workspace: workspace)
        let saved = try model.renameSubscription(original, to: "  机场 A  ")
        XCTAssertEqual(saved, "机场 A")

        let renamed = try XCTUnwrap(workspace.subscriptions.record(id: original.id))
        XCTAssertEqual(renamed.name, "机场 A")
        XCTAssertEqual(renamed.url, original.url)
        XCTAssertEqual(renamed.nodes, original.nodes)
        XCTAssertEqual(model.subscriptions.first?.name, "机场 A")
        let profile = try XCTUnwrap(workspace.profiles.record(id: bound.id))
        XCTAssertEqual(profile.subscriptionID, original.id)
        XCTAssertEqual(profile.nodeName, "node-a")
    }

    func testRenameRejectsEmptyName() throws {
        XCTAssertEqual(ManagerCLI.run(["sub", "add", "--name", "keep", "--url", link]), 0)
        let original = try XCTUnwrap(workspace.subscriptions.all().first)
        let model = ManagerModel(workspace: workspace)
        XCTAssertThrowsError(try model.renameSubscription(original, to: "   "))
        XCTAssertEqual(try workspace.subscriptions.record(id: original.id)?.name, "keep")
    }

    func testRefreshKeepsRenamedName() throws {
        XCTAssertEqual(ManagerCLI.run(["sub", "add", "--name", "old", "--url", link]), 0)
        let original = try XCTUnwrap(workspace.subscriptions.all().first)
        let model = ManagerModel(workspace: workspace)
        try model.renameSubscription(original, to: "new")
        let current = try XCTUnwrap(model.subscriptions.first)
        model.refresh(current)
        spin(until: { !model.refreshing.contains(current.id) && model.subscriptions.first?.updatedAt != original.updatedAt })
        XCTAssertEqual(try workspace.subscriptions.record(id: original.id)?.name, "new")
        XCTAssertEqual(model.subscriptions.first?.name, "new")
    }
}

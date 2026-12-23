import SwiftUI
import XCTest
import SafarierCore
@testable import Safarier

/// Groups, pins, several selected environments, the launch queue and undo in the manager, and the same on the command line.
@MainActor
final class ManagerOrganizeTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }
    private let undoManager = UndoManager()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("organize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("SAFARIER_HOME", root.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("SAFARIER_HOME")
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func insert(_ name: String, group: ProfileGroup? = nil, mode: ProfileMode = .ephemeral, proxyID: UUID? = nil) throws -> Profile {
        let profile = Profile(name: name, mode: mode, proxyID: proxyID, groupID: group?.id)
        try workspace.profiles.insert(profile)
        return profile
    }

    private func makeModel() -> ManagerModel {
        let model = ManagerModel(workspace: workspace)
        model.undoManager = undoManager
        return model
    }

    /// Ends the undo group of the current event, as between two clicks.
    private func nextEvent() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }

    private func names(_ model: ManagerModel) -> [[String]] { model.sections.map { $0.profiles.map(\.name) } }

    // MARK: - Selection and collapsed groups

    func testSeveralSelectedEnvironmentsHaveNoSingleDetail() throws {
        let a = try insert("a"), b = try insert("b")
        let model = makeModel()
        XCTAssertEqual(model.selection, .profile(a.id))
        model.selectedItems = [.profile(a.id), .profile(b.id)]
        XCTAssertNil(model.selection)
        XCTAssertNil(model.selectedProfile)
        XCTAssertEqual(model.targets(at: a.id), [a.id, b.id], "a menu on one of them is about all")
        try workspace.profiles.delete(id: a.id)
        model.reload()
        XCTAssertEqual(model.selection, .profile(b.id), "what no longer exists is not selected")
        XCTAssertEqual(model.targets(at: a.id), [a.id])
    }

    func testCollapsedGroupsAreRememberedAndHideFromActions() throws {
        let suite = "ManagerOrganizeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let group = try workspace.createProfileGroup(name: "Work")
        let inside = try insert("inside", group: group), outside = try insert("outside")

        let model = ManagerModel(workspace: workspace, defaults: defaults)
        model.selectedItems = [.profile(inside.id), .profile(outside.id)]
        model.setCollapsed(true, groups: [group.id])
        XCTAssertEqual(model.selectedProfileIDs, [outside.id], "an action must not reach environments that are not visible")

        let next = ManagerModel(workspace: workspace, defaults: defaults)
        XCTAssertEqual(next.collapsedGroups, [group.id])
        XCTAssertEqual(next.selection, .profile(outside.id), "the start selects something visible instead of expanding the group")
        next.selection = .profile(inside.id)
        XCTAssertEqual(next.collapsedGroups, [], "going to an environment shows it")
        XCTAssertEqual(ManagerModel(workspace: workspace, defaults: defaults).collapsedGroups, [])
    }

    func testCollapsingAGroupMovesTheSelectionToItAndOpeningBringsItBack() throws {
        let work = try workspace.createProfileGroup(name: "Work"), shops = try workspace.createProfileGroup(name: "Shops")
        let a = try insert("a", group: work), b = try insert("b", group: work), c = try insert("c", group: shops)
        let model = makeModel()
        defer { model.setCollapsed(false, groups: [work.id, shops.id]) }
        for selected in [[a], [a, b]] {
            model.select(Set(selected.map(\.id)))
            model.setCollapsed(true, groups: [work.id])
            XCTAssertEqual(model.selectedProfileIDs, [], "a shortcut has nothing to act on")
            XCTAssertNil(model.selection)
            XCTAssertEqual(model.selectedGroup, work.id)
            XCTAssertEqual(model.groupOfSelection?.id, work.id)
            model.setCollapsed(false, groups: [work.id])
            XCTAssertEqual(model.selectedProfileIDs, Set(selected.map(\.id)))
            XCTAssertNil(model.selectedGroup)
        }

        model.selection = .profile(a.id)
        model.setCollapsed(true, groups: [work.id])
        model.selection = .profile(c.id)
        model.setCollapsed(false, groups: [work.id])
        XCTAssertEqual(model.selection, .profile(c.id), "what was selected since stays")

        model.select([a.id, c.id])
        model.setCollapsed(true, groups: [work.id, shops.id])
        XCTAssertNil(model.selectedGroup, "two groups: neither stands for the selection")
        XCTAssertEqual(model.selectedProfileIDs, [])
        XCTAssertEqual(model.selectedItems, [])

        model.selectGroup(shops.id)
        model.deleteGroup(shops)
        XCTAssertNil(model.selectedGroup)
    }

    /// Without any click of the user: another process files the selected environment in a collapsed group.
    func testAnEnvironmentThatBecomesHiddenIsNoLongerActedOn() throws {
        let work = try workspace.createProfileGroup(name: "Work")
        let a = try insert("a")
        let model = makeModel()
        model.setCollapsed(true, groups: [work.id])
        defer { model.setCollapsed(false, groups: [work.id]) }
        model.selection = .profile(a.id)
        try workspace.profiles.mutate(id: a.id) { $0.groupID = work.id }
        model.reload()
        XCTAssertEqual(model.selectedProfileIDs, [])
        try workspace.profiles.mutate(id: a.id) { $0.isPinned = true }
        model.reload()
        XCTAssertEqual(model.selectedProfileIDs, [a.id], "pinned ones are listed above the groups")
    }

    func testSearchWithoutHitsLeavesNothingToActOn() throws {
        let work = try workspace.createProfileGroup(name: "Work")
        let a = try insert("alpha"), b = try insert("beta"), hidden = try insert("hidden", group: work)
        let model = makeModel()
        defer { model.setCollapsed(false, groups: [work.id]) }
        model.select([a.id, b.id])
        model.searchQuery = "zzz"
        XCTAssertEqual(model.selectedProfileIDs, [])
        XCTAssertNil(model.selection)
        model.searchQuery = "zzzz"
        model.searchQuery = ""
        XCTAssertEqual(model.selectedProfileIDs, [a.id, b.id], "back after the search")

        model.setCollapsed(true, groups: [work.id])
        model.searchQuery = "hidden"
        XCTAssertEqual(model.selectedProfileIDs, [hidden.id], "a result is visible whatever its group")
        // Renamed elsewhere, so that it is no longer a result of the same search.
        try workspace.profiles.mutate(id: hidden.id) { $0.name = "renamed" }
        model.reload()
        XCTAssertEqual(model.selectedProfileIDs, [])
        try workspace.profiles.mutate(id: hidden.id) { $0.name = "hidden" }
        model.reload()
        model.searchQuery = ""
        XCTAssertEqual(model.selection, .profile(hidden.id))
        XCTAssertEqual(model.collapsedGroups, [], "what was found is visible in the list as well")

        model.searchQuery = "alpha"
        model.selection = .profile(b.id)
        XCTAssertEqual(model.searchQuery, "", "going to an environment ends a search that hides it")
        XCTAssertEqual(model.selectedProfileIDs, [b.id])
    }

    /// Groups and environments are two files. After a crash between the two writes, one may refer to a group that is not there.
    func testAnUnknownGroupMeansNoGroupEverywhere() async throws {
        let empty = try workspace.createProfileGroup(name: "Empty")
        let lost = ProfileGroup(name: "Lost")
        let a = try insert("a", group: lost), b = try insert("b")
        let model = makeModel()
        XCTAssertEqual(names(model), [[], ["a", "b"]])
        XCTAssertEqual(model.selectedProfileIDs, [a.id])
        XCTAssertNil(model.groupOfSelection)
        XCTAssertNil(model.group(of: a))
        XCTAssertEqual(model.profiles(matching: "a").map(\.id), [a.id])

        XCTAssertTrue(model.canStep([a.id], by: 1))
        model.step([a.id], by: 1)
        XCTAssertEqual(names(model), [[], ["b", "a"]])
        model.perform(.pin, on: [a.id])
        model.perform(.unpin, on: [a.id])
        model.perform(.duplicate, on: [a.id, b.id])
        XCTAssertEqual(model.sections.last?.profiles.count, 4)
        let editor = model.editor(for: try XCTUnwrap(model.profile(a.id)))
        editor.values.notes = "still editable"
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved, editor.errorText ?? "")

        let listed = try json(run("profile", "list", "--group", "none", "--json"))
        XCTAssertEqual(listed.count, 4)
        XCTAssertTrue(listed.allSatisfy { $0["group"] is NSNull && $0["groupID"] is NSNull })
        XCTAssertEqual(try json(run("group", "list", "--json")).map { $0["profiles"] as? Int }, [0])

        model.perform(.move(to: empty.id), on: [a.id])
        XCTAssertEqual(names(model).first, ["a"], "and it can be filed again")
        XCTAssertNil(model.message)
    }

    // MARK: - Changes and undo

    func testGroupLifecycleCanBeUndoneStepByStep() throws {
        let a = try insert("a"), b = try insert("b"), c = try insert("c")
        let model = makeModel()
        let work = try model.createGroup(name: "Work", color: .red, members: [a.id, b.id])
        nextEvent()
        XCTAssertEqual(names(model), [["a", "b"], ["c"]])
        let shops = try model.createGroup(name: "Shops", color: .green, members: [c.id])
        nextEvent()
        try model.updateGroup(work, name: "Office", color: .blue)
        nextEvent()
        model.mergeGroup(try XCTUnwrap(model.group(work.id)), into: shops)
        nextEvent()
        XCTAssertEqual(names(model), [["a", "b", "c"], []])
        XCTAssertEqual(model.groups.map(\.name), ["Shops"])

        undoManager.undo()
        XCTAssertEqual(names(model), [["a", "b"], ["c"], []])
        XCTAssertEqual(model.groups.map(\.name), ["Office", "Shops"])
        undoManager.undo()
        XCTAssertEqual(model.groups.map(\.name), ["Work", "Shops"])
        XCTAssertEqual(model.groups.first?.color, .red)
        undoManager.undo()
        undoManager.undo()
        XCTAssertEqual(names(model), [["a", "b", "c"]])
        XCTAssertFalse(undoManager.canUndo)
        XCTAssertEqual(try workspace.profiles.all(), [a, b, c], "exactly as before")

        undoManager.redo()
        XCTAssertEqual(names(model), [["a", "b"], ["c"]])
        XCTAssertEqual(try workspace.profileGroups.all(), [work])
    }

    func testFailedGroupChangesReportAndChangeNothing() throws {
        let a = try insert("a")
        let model = makeModel()
        let work = try model.createGroup(name: "Work", color: .red, members: [])
        nextEvent()
        XCTAssertThrowsError(try model.createGroup(name: "work", color: .red, members: [a.id])) {
            XCTAssertEqual($0 as? ProfileGroupError, .duplicateName("work"))
        }
        XCTAssertThrowsError(try model.updateGroup(work, name: "  ", color: .red))
        XCTAssertNil(model.message, "the sheet shows these errors itself")
        XCTAssertNil(try workspace.profiles.record(id: a.id)?.groupID)
        undoManager.undo()
        XCTAssertEqual(model.groups, [], "failed changes leave nothing to undo")
    }

    func testDropMovesTheWholeSelectionAndUndoRestoresTheOrder() throws {
        let group = try workspace.createProfileGroup(name: "Work")
        let a = try insert("a"), b = try insert("b"), c = try insert("c"), d = try insert("d", group: group)
        let model = makeModel()
        model.selectedItems = [.profile(a.id), .profile(c.id)]
        model.drop([b.id], in: .group(group.id), before: d.id)
        nextEvent()
        XCTAssertEqual(names(model), [["b", "d"], ["a", "c"]], "an environment outside the selection moves alone")
        model.drop([c.id], in: .group(group.id), before: d.id)
        nextEvent()
        XCTAssertEqual(names(model), [["b", "a", "c", "d"], []])
        XCTAssertTrue(model.canStep([d.id], by: -1))
        model.step([d.id], by: -1)
        nextEvent()
        XCTAssertEqual(names(model), [["b", "a", "d", "c"], []])
        for _ in 0..<3 { undoManager.undo() }
        XCTAssertEqual(try workspace.profiles.all(), [a, b, c, d])

        model.selectedItems = []
        model.drop([a.id], in: .ungrouped, before: b.id)
        nextEvent()
        XCTAssertFalse(undoManager.canUndo, "dropped where it was: nothing to undo")
    }

    func testBulkAssignSkipsRunningAndUnsavedAndCanBeUndone() throws {
        let proxy = ProxySettings(name: "exit", kind: .socks5, host: "127.0.0.1", port: 1080)
        try workspace.proxies.insert(proxy)
        let a = try insert("a"), b = try insert("b"), c = try insert("c", proxyID: proxy.id)
        let model = makeModel()
        model.editor(for: b).values.notes = "draft"
        let ids: Set<UUID> = [a.id, b.id, c.id]
        let plan = model.bulkPlan(.assignProxy(proxy.id), for: ids)
        XCTAssertEqual(plan.affected.map(\.id), [a.id])
        XCTAssertEqual(plan.skipped.map(\.reason), [.unsavedChanges, .unchanged])
        model.perform(.assignProxy(proxy.id), on: ids)
        nextEvent()
        let changed = try XCTUnwrap(workspace.profiles.record(id: a.id))
        XCTAssertEqual(changed.outbound, .proxy(proxy.id))
        XCTAssertTrue(changed.spi.contains(.disableWebRTC))
        XCTAssertEqual(try workspace.profiles.record(id: b.id), b)
        undoManager.undo()
        XCTAssertEqual(try workspace.profiles.all(), [a, b, c])
    }

    /// Outbounds name their node. After a refresh the old name can belong to another server: undoing must not go there.
    func testUndoFollowsNodesThatARefreshRenamed() throws {
        func node(_ name: String, _ server: String) -> SubscriptionNode { SubscriptionNode(name: name, type: .socks, server: server, serverPort: 1080) }
        let subscription = Subscription(name: "s", url: try XCTUnwrap(URL(string: "https://sub.example/x")), nodes: [node("A", "one.example"), node("B", "two.example")])
        try workspace.subscriptions.insert(subscription)
        var a = Profile(name: "a", mode: .ephemeral)
        a.setOutbound(.subscriptionNode(subscriptionID: subscription.id, nodeName: "A"))
        try workspace.profiles.insert(a)
        func used() throws -> String? { try workspace.profiles.record(id: a.id)?.nodeName }
        let model = makeModel()
        model.perform(.assignNode(subscriptionID: subscription.id, nodeName: "B"), on: [a.id])
        nextEvent()
        XCTAssertEqual(try used(), "B")

        // The provider renames both, and the name `A` now leads to the second server.
        _ = try workspace.saveRefreshedNodes([node("A new", "one.example"), node("A", "two.example")], for: subscription.id)
        XCTAssertEqual(try used(), "A")
        undoManager.undo()
        XCTAssertEqual(try used(), "A new", "the first server, under its new name")
        nextEvent()
        undoManager.redo()
        XCTAssertEqual(try used(), "A")
        nextEvent()
        XCTAssertNil(model.message)

        _ = try workspace.saveRefreshedNodes([node("A", "two.example")], for: subscription.id)
        undoManager.undo()
        XCTAssertEqual(try used(), "A", "the first server is gone: the exit stays, and the user is told")
        XCTAssertTrue(model.message?.detail.contains("a") == true)
    }

    /// The form knows nothing of groups and pins, so filing an environment must neither lose its draft nor block saving it.
    func testDraftSurvivesFilingAndSavingItKeepsTheGroup() async throws {
        let a = try insert("a")
        let model = makeModel()
        let editor = model.editor(for: a)
        editor.values.notes = "draft"
        let group = try model.createGroup(name: "Work", color: .red, members: [a.id])
        XCTAssertEqual(editor.values.notes, "draft")
        // Another process files it as well, and this manager has not read that yet.
        try workspace.profiles.mutate(id: a.id) { $0.isPinned = true }
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved, editor.errorText ?? "")
        let record = try XCTUnwrap(workspace.profiles.record(id: a.id))
        XCTAssertEqual(record.notes, "draft")
        XCTAssertEqual(record.organization, ProfileOrganization(groupID: group.id, isPinned: true))
        XCTAssertFalse(editor.hasChanges)
    }

    func testGroupsAreReorderedByDropAndKeyboard() throws {
        for name in ["A", "B", "C"] { try workspace.createProfileGroup(name: name) }
        let model = makeModel()
        let original = model.groups
        func names() -> String { model.groups.map(\.name).joined() }
        model.dropGroup(original[0].id, on: .group(original[2].id))
        nextEvent()
        XCTAssertEqual(names(), "BCA")
        model.dropGroup(original[2].id, on: .pinned)
        nextEvent()
        XCTAssertEqual(names(), "CBA")
        model.dropGroup(original[2].id, on: .ungrouped)
        nextEvent()
        XCTAssertEqual(names(), "BAC")
        model.moveGroup(original[1], by: 1)
        nextEvent()
        XCTAssertEqual(names(), "ABC")
        model.moveGroup(original[0], by: -1)
        nextEvent()
        XCTAssertEqual(try workspace.profileGroups.all(), original)
        undoManager.undo()
        XCTAssertEqual(names(), "BAC", "the step that changed nothing is not in the history")
    }

    // MARK: - New environments and search

    func testNewEnvironmentStartsInTheGroupOfTheSelection() async throws {
        let work = try workspace.createProfileGroup(name: "Work"), shops = try workspace.createProfileGroup(name: "Shops")
        let a = try insert("a", group: work), b = try insert("b", group: work), c = try insert("c", group: shops), d = try insert("d")
        let model = makeModel()
        func group(_ profiles: Profile...) -> UUID? {
            model.selectedItems = Set(profiles.map { ManagerModel.Selection.profile($0.id) })
            return model.groupOfSelection?.id
        }
        XCTAssertEqual(group(a), work.id)
        XCTAssertEqual(group(a, b), work.id)
        XCTAssertNil(group(a, c))
        XCTAssertNil(group(a, d))
        XCTAssertNil(group(d))
        XCTAssertNil(group())

        model.setCollapsed(true, groups: [shops.id])
        let editor = ProfileEditorState(original: nil, group: shops.id)
        editor.values.name = "new"
        let saved = await editor.save(using: model, selectSavedProfile: true)
        XCTAssertTrue(saved, editor.errorText ?? "")
        let created = try XCTUnwrap(model.profiles.first { $0.name == "new" })
        XCTAssertEqual(created.groupID, shops.id)
        XCTAssertEqual(model.selection, .profile(created.id))
        XCTAssertEqual(model.collapsedGroups, [], "the new environment is visible")

        let late = ProfileEditorState(original: nil, group: work.id)
        late.values.name = "late"
        model.deleteGroup(work)
        let savedLate = await late.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(savedLate)
        XCTAssertNil(model.profiles.first { $0.name == "late" }?.groupID, "the group was deleted while the form was open")
    }

    func testSearchFindsEnvironmentsByGroupAndSaysSo() throws {
        let group = try workspace.createProfileGroup(name: "Amazon 店铺")
        let member = try insert("member", group: group)
        let named = try insert("amazon login")
        try insert("other")
        let model = makeModel()
        XCTAssertEqual(model.profiles(matching: "amazon").map(\.id), [named.id, member.id])
        XCTAssertEqual(model.searchProfiles("amazon").last?.match.otherMatches.map(\.field), [.group])
        XCTAssertEqual(model.profiles(matching: "dianpu").map(\.id), [member.id], "by its pronunciation")
        XCTAssertEqual(model.profiles(matching: "member amazon").map(\.id), [member.id])

        try model.updateGroup(group, name: "Etsy", color: .red)
        XCTAssertEqual(model.profiles(matching: "etsy").map(\.id), [member.id])
        XCTAssertEqual(model.profiles(matching: "amazon").map(\.id), [named.id], "the old name is forgotten")
        model.deleteGroup(try XCTUnwrap(model.groups.first))
        XCTAssertEqual(model.profiles(matching: "etsy").map(\.id), [])
    }

    // MARK: - Several environments at once

    func testOneIsActedOnDirectlyAndSeveralShowAPlanFirst() throws {
        let a = try insert("a"), b = try insert("b")
        let model = makeModel()
        model.request(.pin, for: [a.id])
        XCTAssertNil(model.sheet)
        XCTAssertEqual(model.profile(a.id)?.isPinned, true)
        model.request(.delete, for: [a.id])
        guard case .deleteProfile(let profile)? = model.confirmation else { return XCTFail("one environment keeps its confirmation") }
        XCTAssertEqual(profile.id, a.id)

        for action in [BulkAction.start, .stop, .pin, .move(to: nil), .duplicate, .delete] {
            model.sheet = nil
            model.request(action, for: [a.id, b.id])
            guard case .bulk(let shown, let ids)? = model.sheet else { return XCTFail("\(action) must show what it will do") }
            XCTAssertEqual(shown, action)
            XCTAssertEqual(ids, [a.id, b.id])
        }
        XCTAssertEqual(try workspace.profiles.all().count, 2, "nothing has happened yet")
    }

    func testBulkDuplicateKeepsGroupsAndSelectsTheCopies() throws {
        let group = try workspace.createProfileGroup(name: "Work")
        let a = try insert("a", group: group), b = try insert("b")
        let model = makeModel()
        model.setCollapsed(true, groups: [group.id])
        model.perform(.duplicate, on: [a.id, b.id])
        XCTAssertEqual(names(model), [["a", "a 副本"], ["b", "b 副本"]])
        XCTAssertEqual(model.selectedProfileIDs, Set(model.profiles.map(\.id)).subtracting([a.id, b.id]))
        XCTAssertEqual(model.collapsedGroups, [], "the copies are visible")
    }

    /// Each persistent environment has bookmarks of its own: copies take them along, and deleting says that they go too.
    func testBulkActionsTakeBookmarksIntoAccount() async throws {
        let a = try insert("a", mode: .persistent), b = try insert("b", mode: .persistent), c = try insert("c")
        let store = workspace.bookmarks
        let site = BookmarkNode(title: "Site", url: try XCTUnwrap(URL(string: "https://site.example/")))
        for profile in [a, b] { try store.edit(.profile(profile.id)) { try $0.insert([site.copied()]) } }
        let model = makeModel()
        XCTAssertNil(model.bookmarksNote(deleting: [c]))
        XCTAssertTrue(model.bookmarksNote(deleting: [a])?.contains("这个环境自己的 1 个书签") == true)
        XCTAssertTrue(model.bookmarksNote(deleting: [a, b, c])?.contains("这些环境自己的 2 个书签") == true)

        model.perform(.duplicate, on: [a.id, b.id])
        let copy = try XCTUnwrap(model.profiles.first { $0.name == "a 副本" })
        XCTAssertEqual(try store.tree(.profile(copy.id)).bookmarks.map(\.title), ["Site"])
        await model.delete([a, b], purgeData: false)?.value
        for profile in [a, b] { XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(for: .profile(profile.id)).path), profile.name) }
        XCTAssertEqual(try store.tree(.profile(copy.id)).bookmarks.count, 1)
    }

    func testBulkDeleteGoesOnAfterAFailure() async throws {
        let a = try insert("a"), b = try insert("b"), c = try insert("c")
        let model = makeModel()
        // Started from the command line a moment ago: the manager does not know yet.
        let lock = try ProfileLock.acquire(profileID: a.id, in: workspace.locksDirectory)
        defer { lock.release() }
        let task = model.delete([a, b], purgeData: true)
        XCTAssertEqual(model.purging, [a.id, b.id])
        model.launch(b)
        XCTAssertEqual(model.runState(b.id), .stopped, "an environment that is being deleted cannot be started")
        await task?.value
        XCTAssertEqual(try workspace.profiles.all(), [a, c])
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.purging, [])
    }

    func testLaunchQueueStartsInTurnAndCanBeStopped() throws {
        let all = try ["a", "b", "c", "d", "e"].map { try insert($0) }
        let broken = try insert("broken", proxyID: UUID())
        let model = makeModel()
        var started: [String] = []
        model.startQueued = { started.append($0.name) }
        var load = SystemLoad(physicalMemory: 8 << 30, availableMemory: 6 << 30, isUnderPressure: false, processCount: 100, processLimit: 2000)
        model.systemLoad = { load }
        model.launchPacing.maxInFlight = 2

        model.perform(.start, on: Set((all + [broken]).map(\.id)))
        XCTAssertEqual(started, ["a", "b"])
        XCTAssertEqual(model.runState(all[2].id), .starting, "waiting ones cannot be started twice")
        XCTAssertEqual(model.runState(broken.id), .stopped, "without its proxy it would only fail")

        load.isUnderPressure = true
        model.advanceLaunchQueue(now: Date().addingTimeInterval(10))
        XCTAssertEqual(started, ["a", "b"])
        XCTAssertEqual(model.launchQueue.waitReason, .memory)
        model.advanceLaunchQueue(force: true, now: Date().addingTimeInterval(10))
        XCTAssertEqual(started, ["a", "b", "c"], "one at a time")

        model.perform(.stop, on: [all[3].id])
        XCTAssertEqual(model.launchQueue.pending, [all[4].id])
        try workspace.profiles.delete(id: all[4].id)
        model.reload()
        XCTAssertTrue(model.launchQueue.isEmpty)
        XCTAssertEqual(model.runState(all[3].id), .stopped)
    }

    // MARK: - Views

    /// The sidebar, the sheets and the detail for several environments can be laid out, also with an empty group.
    func testViewsRender() throws {
        let work = try workspace.createProfileGroup(name: "Work", color: .red)
        try workspace.createProfileGroup(name: "Empty", color: .green)
        let a = try insert("a", group: work), b = try insert("b", mode: .persistent), c = try insert("c", group: work)
        try workspace.profiles.mutate(id: c.id) { $0.isPinned = true }
        let model = makeModel()
        let ids: Set<UUID> = [a.id, b.id]
        model.select(ids)
        let views: [(String, AnyView)] = [
            ("sidebar", AnyView(ManagerSidebar(model: model))),
            ("group", AnyView(ProfileGroupDetailView(model: model, group: work))),
            ("selection", AnyView(BulkSelectionView(model: model, ids: ids))),
            ("bulk", AnyView(BulkActionSheet(model: model, action: .move(to: work.id), ids: ids))),
            ("delete", AnyView(BulkActionSheet(model: model, action: .delete, ids: ids))),
            ("assign", AnyView(BulkActionSheet(model: model, action: nil, ids: ids))),
            ("editor", AnyView(ProfileGroupEditor(model: model, original: nil, members: ids))),
        ]
        for (name, view) in views {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: view)
            window.contentView = host
            window.orderFrontRegardless()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            XCTAssertGreaterThan(host.fittingSize.height, 0, name)
            window.close()
        }
        XCTAssertEqual(model.selectedProfileIDs, ids, "showing the list does not change the selection")
    }

    func testDraggedEnvironmentsArriveAsTheirIDs() async throws {
        let ids = [UUID(), UUID()]
        var providers = ids.map { ProfileDrag.provider(for: $0) }
        providers.append(NSItemProvider(object: "text" as NSString))
        let received = await ProfileDrag.ids(from: providers)
        XCTAssertEqual(received, Set(ids))
        let group = UUID()
        let dragged = [ProfileDrag.provider(forGroup: group)]
        let asGroup = await ProfileDrag.ids(from: dragged, as: ProfileDrag.groupType)
        XCTAssertEqual(asGroup, [group])
        let asEnvironment = await ProfileDrag.ids(from: dragged)
        XCTAssertEqual(asEnvironment, [], "a group is never taken for an environment")
    }

    // MARK: - Command line

    private func run(_ arguments: String..., status: Int32 = 0, line: UInt = #line) -> String {
        fflush(stdout)
        let saved = dup(STDOUT_FILENO)
        let file = root.appendingPathComponent("stdout-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let descriptor = open(file.path, O_WRONLY)
        dup2(descriptor, STDOUT_FILENO)
        let result = ManagerCLI.run(arguments)
        fflush(stdout)
        dup2(saved, STDOUT_FILENO)
        close(saved)
        close(descriptor)
        XCTAssertEqual(result, status, arguments.joined(separator: " "), line: line)
        return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }

    private func json(_ text: String) throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
    }

    func testCommandLineFilesAndFiltersEnvironments() throws {
        let a = try insert("a"), b = try insert("b")
        _ = run("profile", "update", a.id.uuidString, "--group", "Work", status: 64)
        let id = run("group", "create", "--name", "Work", "--color", "teal").trimmingCharacters(in: .whitespacesAndNewlines)
        _ = run("group", "create", "--name", "WORK", status: 64)
        _ = run("group", "create", "--name", "none", status: 64)
        _ = run("group", "create", "--name", "Other", "--color", "ultraviolet", status: 64)

        _ = run("profile", "update", a.id.uuidString, "--group", "work", "--pin")
        var expected = a
        expected.organization = ProfileOrganization(groupID: UUID(uuidString: id), isPinned: true)
        XCTAssertEqual(try workspace.profiles.all(), [expected, b], "nothing but group and pin changed")
        _ = run("profile", "update", a.id.uuidString, "--pin", "--no-pin", status: 64)

        let listed = try json(run("profile", "list", "--group", "Work", "--json"))
        XCTAssertEqual(listed.map { $0["name"] as? String }, ["a"])
        XCTAssertEqual(listed.first?["group"] as? String, "Work")
        XCTAssertEqual(listed.first?["groupID"] as? String, id)
        XCTAssertEqual(listed.first?["pinned"] as? Bool, true)
        let rest = try json(run("profile", "list", "--group", "none", "--json"))
        XCTAssertEqual(rest.map { $0["name"] as? String }, ["b"])
        XCTAssertTrue(rest.first?["group"] is NSNull, "present in every entry")
        let table = run("profile", "list")
        XCTAssertTrue(table.contains("Work") && table.contains("pinned"), table)
        _ = run("profile", "list", "--group", "Wrok", status: 64)

        _ = run("group", "update", id, "--name", "Office")
        _ = run("group", "create", "--name", "Shops")
        let groups = try json(run("group", "list", "--json"))
        XCTAssertEqual(groups.map { $0["name"] as? String }, ["Office", "Shops"])
        XCTAssertEqual(groups.map { $0["profiles"] as? Int }, [1, 0])
        XCTAssertEqual(groups.first?["color"] as? String, "teal")

        _ = run("group", "delete", "Office", "--merge-into", "office", status: 64)
        _ = run("group", "delete", "Office", "--merge-into", "Shops")
        XCTAssertEqual(try json(run("profile", "list", "--group", "Shops", "--json")).count, 1)
        _ = run("profile", "update", a.id.uuidString, "--group", "none", "--no-pin")
        XCTAssertEqual(try workspace.profiles.all(), [a, b])

        let created = run("profile", "create", "--name", "c", "--group", "Shops", "--pin").trimmingCharacters(in: .whitespacesAndNewlines)
        let record = try XCTUnwrap(workspace.profiles.record(id: XCTUnwrap(UUID(uuidString: created))))
        XCTAssertTrue(record.isPinned)
        XCTAssertNotNil(record.groupID)
    }

    func testTwoGroupsWithOneNameAreNotGuessed() throws {
        let a = try insert("a")
        let twins = [ProfileGroup(name: "Work"), ProfileGroup(name: "work")]
        try JSONDocumentStore<ProfileGroup>(fileURL: root.appendingPathComponent("groups.json")).save(twins)
        _ = run("profile", "update", a.id.uuidString, "--group", "Work", status: 64)
        _ = run("group", "delete", "Work", status: 64)
        XCTAssertEqual(try workspace.profiles.all(), [a])
        XCTAssertEqual(try workspace.profileGroups.all(), twins)
        XCTAssertThrowsError(try ManagerCLI.parseGroup("Work", in: twins)) { error in
            let message = (error as? CLIError)?.message ?? ""
            for twin in twins { XCTAssertTrue(message.contains(twin.id.uuidString), message) }
        }
        _ = run("profile", "update", a.id.uuidString, "--group", twins[1].id.uuidString)
        XCTAssertEqual(try workspace.profiles.record(id: a.id)?.groupID, twins[1].id)
    }

    /// Subscription nodes and custom outbounds are stored with their credentials.
    func testJSONListHasNoCredentials() throws {
        var profile = Profile(name: "custom", mode: .ephemeral)
        profile.setOutbound(.customSingbox(#"{"type":"socks","server":"exit.example","password":"hunter2"}"#))
        try workspace.profiles.insert(profile)
        let text = run("profile", "list", "--json")
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertEqual(try json(text).first?["outbound"] as? String, "custom:sing-box")
    }
}

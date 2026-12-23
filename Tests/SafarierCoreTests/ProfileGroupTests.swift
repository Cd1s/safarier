import XCTest
@testable import SafarierCore

/// Groups as records, and what older and newer versions make of each other's files.
final class ProfileGroupTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("groups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Groups

    func testNamesAreTrimmedUniqueAndLimited() throws {
        let group = try workspace.createProfileGroup(name: "  Work ", color: .red)
        XCTAssertEqual(group.name, "Work")
        XCTAssertThrowsError(try workspace.createProfileGroup(name: "work")) { XCTAssertEqual($0 as? ProfileGroupError, .duplicateName("work")) }
        XCTAssertThrowsError(try workspace.createProfileGroup(name: " ")) { XCTAssertEqual($0 as? ProfileGroupError, .emptyName) }
        XCTAssertThrowsError(try workspace.createProfileGroup(name: String(repeating: "x", count: 65))) {
            XCTAssertEqual($0 as? ProfileGroupError, .nameTooLong(65))
        }
        let other = try workspace.createProfileGroup(name: "Other")
        XCTAssertNotEqual(other.color, .red, "new groups get a color that is not in use")
        XCTAssertThrowsError(try workspace.updateProfileGroup(other.id, name: "WORK"))
        XCTAssertEqual(try workspace.updateProfileGroup(group.id, name: "WORK").name, "WORK", "its own name is not taken")
        XCTAssertEqual(try workspace.profileGroups.all().map(\.name), ["WORK", "Other"])
    }

    func testRenameMergeAndDeleteLeaveEverythingElseOfTheEnvironmentsAlone() throws {
        let work = try workspace.createProfileGroup(name: "Work")
        let shops = try workspace.createProfileGroup(name: "Shops")
        let first = Profile(name: "a", mode: .persistent, proxyID: UUID(), notes: "n", groupID: work.id, isPinned: true)
        let second = Profile(name: "b", mode: .ephemeral, groupID: shops.id)
        try workspace.profiles.insert(first)
        try workspace.profiles.insert(second)

        try workspace.updateProfileGroup(work.id, name: "Office", color: .pink)
        XCTAssertEqual(try workspace.profiles.all(), [first, second])

        try workspace.removeProfileGroup(work.id, movingMembersTo: shops.id)
        var expected = first
        expected.groupID = shops.id
        XCTAssertEqual(try workspace.profiles.all(), [expected, second])
        XCTAssertEqual(try workspace.profileGroups.all(), [shops])

        XCTAssertThrowsError(try workspace.removeProfileGroup(shops.id, movingMembersTo: shops.id), "into itself would lose the group")
        XCTAssertThrowsError(try workspace.removeProfileGroup(shops.id, movingMembersTo: UUID()))
        XCTAssertEqual(try workspace.profiles.all(), [expected, second])

        try workspace.removeProfileGroup(shops.id)
        XCTAssertEqual(try workspace.profiles.all().map(\.groupID), [nil, nil])
        XCTAssertEqual(try workspace.profiles.all().map(\.isPinned), [true, false])
    }

    /// One record that an earlier version accepted must not keep the user from deleting a group.
    func testOneInvalidEnvironmentDoesNotBlockOrganizing() throws {
        let group = try workspace.createProfileGroup(name: "Work")
        let odd = Profile(name: "odd", mode: .persistent, deviceModel: "model-of-another-version", groupID: group.id)
        try JSONDocumentStore<Profile>(fileURL: root.appendingPathComponent("profiles.json"), privateFile: true).save([odd])
        XCTAssertThrowsError(try odd.validate())
        XCTAssertNoThrow(try workspace.removeProfileGroup(group.id))
        XCTAssertNil(try workspace.profiles.record(id: odd.id)?.groupID)
    }

    func testAColorOfALaterVersionSurvives() throws {
        let id = UUID()
        let json = #"{"version":1,"records":[{"id":"\#(id.uuidString)","name":"Later","colorName":"ultraviolet"}]}"#
        try Data(json.utf8).write(to: root.appendingPathComponent("groups.json"))
        XCTAssertEqual(try workspace.profileGroups.all().first?.color, .gray)
        try workspace.updateProfileGroup(id, name: "Renamed")
        XCTAssertEqual(try workspace.profileGroups.all().first?.colorName, "ultraviolet")
    }

    func testCopyStaysInTheGroupButIsNotPinned() {
        let group = UUID()
        let copy = Profile(name: "a", mode: .persistent, groupID: group, isPinned: true).duplicated(name: "b")
        XCTAssertEqual(copy.groupID, group)
        XCTAssertFalse(copy.isPinned)
    }

    // MARK: - Files of other versions

    /// The stored fields of version 1.7.0. Decoding ignores unknown keys and saving drops them, as in that version.
    private struct OldProfile: Codable, Equatable, Sendable {
        var id: UUID
        var name: String
        var mode: ProfileMode
        var proxyID: UUID?
        var createdAt: Date
        var languages: [String]
        var timeZoneIdentifier: String?
        var followProxyLanguages: Bool
        var followProxyTimeZone: Bool
        var startupTabs: [StartupTab]
        var startURL: URL?
        var notes: String
        var spi: SPIFeatures
        var hideApplePayCardStatus: Bool
        var subscriptionID: UUID?
        var nodeName: String?
        var deviceModel: String?
        var customOutboundJSON: String?
        var bypassSystemProxy: Bool
        var localNetworkInterface: LocalNetworkInterfacePin?
        var allowsLocalNetworkAccess: Bool
    }

    private var oldStore: JSONDocumentStore<OldProfile> {
        JSONDocumentStore(fileURL: root.appendingPathComponent("profiles.json"), privateFile: true)
    }

    private var stored: [[String: Any]] {
        get throws {
            let data = try Data(contentsOf: root.appendingPathComponent("profiles.json"))
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(document["version"] as? Int, 1, "a higher version would lock older versions out of all environments")
            return try XCTUnwrap(document["records"] as? [[String: Any]])
        }
    }

    func testFilesWithoutGroupsLoadAndStayTheSame() throws {
        let plain = Profile(name: "plain", mode: .persistent, notes: "n")
        try workspace.profiles.insert(plain)
        let record = try XCTUnwrap(stored.first)
        XCTAssertNil(record["groupID"], "nothing new in the file until groups are used")
        XCTAssertNil(record["isPinned"])

        let old = try oldStore.load()
        try oldStore.save(old)
        XCTAssertEqual(try workspace.profiles.all(), [plain])
        for name in ["groups.json", "organization.json"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path), name)
        }
    }

    /// Browser windows that were open during an update still run the older version and save the file from there.
    func testNothingIsLostWhenAnOlderVersionSaves() throws {
        let group = try workspace.createProfileGroup(name: "Work", color: .teal)
        let tab = StartupTab(url: URL(string: "https://example.com/a")!, isEnabled: true)
        let full = Profile(name: "full", mode: .persistent, proxyID: UUID(), languages: ["th-TH"], timeZoneIdentifier: "Asia/Bangkok",
                           notes: "n", spi: .all, hideApplePayCardStatus: false, startupTabs: [tab], allowsLocalNetworkAccess: true,
                           groupID: group.id, isPinned: true)
        let other = Profile(name: "other", mode: .ephemeral, groupID: group.id)
        try workspace.profiles.insert(full)
        try workspace.profiles.insert(other)

        // The older version renames one environment, adds one, and saves all of them.
        var old = try oldStore.load()
        XCTAssertEqual(old.map(\.name), ["full", "other"])
        old[1].name = "renamed"
        var added = old[0]
        added.id = UUID()
        added.name = "added"
        old.append(added)
        try oldStore.save(old)
        XCTAssertNil(try stored.first?["groupID"], "that version cannot keep it")

        var expected = [full, other]
        expected[1].name = "renamed"
        XCTAssertEqual(Array(try workspace.profiles.all().prefix(2)), expected)
        XCTAssertEqual(try workspace.profiles.all().last?.organization, ProfileOrganization(), "a new environment is in no group")
        XCTAssertEqual(try workspace.profileGroups.all(), [group])

        // The next change by this version writes everything back, also when it is about something else.
        try workspace.profiles.mutate(id: other.id) { $0.notes = "x" }
        XCTAssertEqual(try stored.first?["groupID"] as? String, group.id.uuidString)
        XCTAssertEqual(try workspace.profiles.record(id: full.id), full)
    }

    func testTheCopyNeverBringsBackAGroupThatWasLeft() throws {
        let group = try workspace.createProfileGroup(name: "Work")
        let profile = Profile(name: "a", mode: .persistent, groupID: group.id, isPinned: true)
        try workspace.profiles.insert(profile)
        try workspace.profiles.mutate(id: profile.id) { $0.organization = ProfileOrganization() }
        XCTAssertEqual(try workspace.profiles.record(id: profile.id)?.organization, ProfileOrganization())
        try oldStore.save(try oldStore.load())
        XCTAssertEqual(try workspace.profiles.record(id: profile.id)?.organization, ProfileOrganization())
    }

    /// A refresh writes the environments whose node was renamed. Groups, pins and their copy have to stay in step.
    func testARefreshThatRenamesANodeKeepsGroupsAndPins() throws {
        func node(_ name: String) -> SubscriptionNode { SubscriptionNode(name: name, type: .socks, server: "192.0.2.1", serverPort: 1080) }
        let subscription = Subscription(name: "s", url: try XCTUnwrap(URL(string: "https://example.com/sub")), nodes: [node("US")])
        try workspace.subscriptions.insert(subscription)
        let group = try workspace.createProfileGroup(name: "Work")
        var bound = Profile(name: "bound", mode: .ephemeral, groupID: group.id, isPinned: true)
        bound.setOutbound(.subscriptionNode(subscriptionID: subscription.id, nodeName: "US"))
        let other = Profile(name: "other", mode: .persistent, groupID: group.id)
        try workspace.profiles.insert(bound)
        try workspace.profiles.insert(other)
        let mirror = root.appendingPathComponent("organization.json")
        let copy = try Data(contentsOf: mirror)

        XCTAssertEqual(try workspace.saveRefreshedNodes([node("US new")], for: subscription.id).count, 1)
        bound.nodeName = "US new"
        XCTAssertEqual(try workspace.profiles.all(), [bound, other])
        XCTAssertEqual(try Data(contentsOf: mirror), copy)

        // An older version saves in between: the next rename must not write its loss down as the new state.
        try oldStore.save(try oldStore.load())
        XCTAssertEqual(try workspace.saveRefreshedNodes([node("US newer")], for: subscription.id).count, 1)
        bound.nodeName = "US newer"
        XCTAssertEqual(try workspace.profiles.all(), [bound, other])
        XCTAssertEqual(try Data(contentsOf: mirror), copy)
    }

    func testADamagedCopyDoesNotLockAnybodyOut() throws {
        let profile = Profile(name: "a", mode: .persistent, isPinned: true)
        try workspace.profiles.insert(profile)
        try Data("{".utf8).write(to: root.appendingPathComponent("organization.json"))
        XCTAssertEqual(try workspace.profiles.all(), [profile])
        try oldStore.save(try oldStore.load())
        XCTAssertEqual(try workspace.profiles.all().map(\.name), ["a"])
        XCTAssertNoThrow(try workspace.profiles.mutate(id: profile.id) { $0.isPinned = true })
        try oldStore.save(try oldStore.load())
        XCTAssertEqual(try workspace.profiles.all(), [profile], "repaired by the next change")
    }
}

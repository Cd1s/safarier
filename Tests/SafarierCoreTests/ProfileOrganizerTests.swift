import XCTest
@testable import SafarierCore

/// Order of the environment list, and undoing changes to it.
final class ProfileOrganizerTests: XCTestCase {
    private let work = ProfileGroup(name: "Work", color: .blue)
    private let shops = ProfileGroup(name: "Shops", color: .green)
    private var groups: [ProfileGroup] { [work, shops] }

    private func profile(_ name: String, _ group: ProfileGroup? = nil, pinned: Bool = false) -> Profile {
        Profile(name: name, mode: .persistent, groupID: group?.id, isPinned: pinned)
    }

    /// "Pinned: a b | Work: c | Shops: | -: d"
    private func layout(_ profiles: [Profile], _ groups: [ProfileGroup]? = nil) -> String {
        let groups = groups ?? self.groups
        return ProfileOrganizer.sections(profiles, groups: groups).map { content in
            let title: String
            switch content.section {
            case .pinned: title = "Pinned"
            case .group(let id): title = groups.first { $0.id == id }!.name
            case .ungrouped: title = "-"
            }
            return ([title + ":"] + content.profiles.map(\.name)).joined(separator: " ")
        }.joined(separator: " | ")
    }

    private func ids(_ names: String..., in profiles: [Profile]) -> Set<UUID> {
        Set(profiles.filter { names.contains($0.name) }.map(\.id))
    }

    private lazy var sample = [
        profile("a"), profile("b", work), profile("c", shops), profile("d", work, pinned: true), profile("e", work), profile("f"), profile("g", work),
    ]

    func testSectionsKeepFileOrderAndShowEmptyGroups() {
        XCTAssertEqual(layout(sample), "Pinned: d | Work: b e g | Shops: c | -: a f")
        XCTAssertEqual(layout([profile("a")]), "Work: | Shops: | -: a")
        XCTAssertEqual(layout([], []), "-:")
        XCTAssertEqual(layout([profile("a", ProfileGroup(name: "deleted"))]), "Work: | Shops: | -: a", "a group that is gone counts as none")
    }

    func testMoveWithinAndBetweenSections() {
        func move(_ names: Set<String>, to target: ProfileSection, before anchor: String?) -> String {
            let moving = Set(sample.filter { names.contains($0.name) }.map(\.id))
            let result = ProfileOrganizer.move(moving, to: target, before: sample.first { $0.name == anchor }?.id, in: sample, groups: groups)
            XCTAssertEqual(Set(result.map(\.id)), Set(sample.map(\.id)), "nothing is lost")
            XCTAssertEqual(result.count, sample.count, "nothing is doubled")
            return layout(result)
        }
        XCTAssertEqual(move(["g"], to: .group(work.id), before: "b"), "Pinned: d | Work: g b e | Shops: c | -: a f")
        XCTAssertEqual(move(["b"], to: .group(work.id), before: nil), "Pinned: d | Work: e g b | Shops: c | -: a f")
        XCTAssertEqual(move(["a"], to: .group(work.id), before: "e"), "Pinned: d | Work: b a e g | Shops: c | -: f")
        XCTAssertEqual(move(["b", "f"], to: .group(shops.id), before: nil), "Pinned: d | Work: e g | Shops: c b f | -: a")
        XCTAssertEqual(move(["b"], to: .ungrouped, before: "a"), "Pinned: d | Work: e g | Shops: c | -: b a f")
        XCTAssertEqual(move(["b"], to: .pinned, before: "d"), "Pinned: b d | Work: e g | Shops: c | -: a f")
        XCTAssertEqual(move(["d"], to: .group(shops.id), before: "c"), "Work: b e g | Shops: d c | -: a f", "leaving the pinned section unpins")
        XCTAssertEqual(move(["b", "e"], to: .group(work.id), before: "e"), "Pinned: d | Work: b e g | Shops: c | -: a f",
                       "in front of one that moves as well: they stay in front of what follows")
        XCTAssertEqual(move(["b", "g"], to: .group(work.id), before: "e"), "Pinned: d | Work: b g e | Shops: c | -: a f")
        XCTAssertEqual(move(["b"], to: .group(shops.id), before: "a"), "Pinned: d | Work: e g | Shops: c b | -: a f",
                       "a neighbor from another section means the end")
        XCTAssertEqual(move(["b"], to: .group(UUID()), before: nil), layout(sample), "an unknown group changes nothing")
        XCTAssertEqual(move([], to: .pinned, before: nil), layout(sample))
    }

    func testPinningKeepsTheGroup() throws {
        let pinned = ProfileOrganizer.move(ids("b", in: sample), to: .pinned, in: sample, groups: groups)
        XCTAssertEqual(pinned.first { $0.name == "b" }?.groupID, work.id)
        XCTAssertEqual(layout(pinned.map { BulkAction.unpin.applied(to: $0) }), "Work: d b e g | Shops: c | -: a f",
                       "unpinned environments are back in their group")
    }

    func testStepStopsAtTheEndsOfTheSection() throws {
        func step(_ names: Set<String>, _ offset: Int) -> String? {
            let moving = Set(sample.filter { names.contains($0.name) }.map(\.id))
            return ProfileOrganizer.step(moving, by: offset, in: sample, groups: groups).map { layout($0) }
        }
        XCTAssertEqual(step(["e"], -1), "Pinned: d | Work: e b g | Shops: c | -: a f")
        XCTAssertEqual(step(["e"], 1), "Pinned: d | Work: b g e | Shops: c | -: a f")
        XCTAssertEqual(step(["b"], 1), "Pinned: d | Work: e b g | Shops: c | -: a f")
        XCTAssertEqual(step(["b", "e"], 1), "Pinned: d | Work: g b e | Shops: c | -: a f")
        XCTAssertEqual(step(["a"], 1), "Pinned: d | Work: b e g | Shops: c | -: f a")
        XCTAssertNil(step(["b"], -1))
        XCTAssertNil(step(["g"], 1))
        XCTAssertNil(step(["d"], 1), "alone in its section")
        XCTAssertNil(step(["a", "b"], 1), "in two sections there is no common direction")
        XCTAssertNil(step([], 1))
    }

    func testGroupsMoveWithTheSameRules() {
        let third = ProfileGroup(name: "Third")
        let all = [work, shops, third]
        func names(_ groups: [ProfileGroup]) -> String { groups.map(\.name).joined(separator: " ") }
        func onto(_ id: UUID, _ target: UUID) -> String { names(ProfileOrganizer.moveGroup(id, toPlaceOf: target, in: all)) }
        XCTAssertEqual(onto(work.id, shops.id), "Shops Work Third")
        XCTAssertEqual(onto(work.id, third.id), "Shops Third Work")
        XCTAssertEqual(onto(third.id, work.id), "Third Work Shops")
        XCTAssertEqual(onto(third.id, shops.id), "Work Third Shops")
        XCTAssertEqual(onto(work.id, work.id), names(all))
        XCTAssertEqual(onto(UUID(), work.id), names(all))
        XCTAssertEqual(onto(work.id, UUID()), names(all))
        XCTAssertEqual(names(ProfileOrganizer.moveGroup(third.id, before: work.id, in: all)), "Third Work Shops")
        XCTAssertEqual(names(ProfileOrganizer.moveGroup(work.id, before: work.id, in: all)), names(all), "in front of itself")
        XCTAssertEqual(names(ProfileOrganizer.moveGroup(work.id, in: all)), "Shops Third Work")
    }

    // MARK: - Undo

    private func makeChange(_ before: [Profile], _ after: [Profile], _ groupsBefore: [ProfileGroup]? = nil, _ groupsAfter: [ProfileGroup]? = nil) -> MetadataChange {
        MetadataChange(profilesBefore: before, profilesAfter: after, groupsBefore: groupsBefore ?? groups, groupsAfter: groupsAfter ?? groups)
    }

    func testUndoRestoresOrderGroupAndPin() {
        let after = ProfileOrganizer.move(ids("a", "g", in: sample), to: .pinned, in: sample, groups: groups)
        let change = makeChange(sample, after)
        XCTAssertEqual(change.reverted(after), sample)
        XCTAssertEqual(change.inverse.reverted(sample), after, "redo")
    }

    func testUndoKeepsWhatHappenedSince() {
        var after = sample.map { BulkAction.move(to: shops.id).applied(to: $0) }
        let change = makeChange(sample, after)
        after[0].name = "renamed"
        after[1].groupID = nil
        after.remove(at: 5)
        let added = profile("new", shops)
        after.append(added)

        let undone = change.reverted(after)
        XCTAssertEqual(undone.map(\.name), ["renamed", "b", "c", "d", "e", "g", "new"])
        XCTAssertNil(undone[0].groupID, "back to no group, with the new name")
        XCTAssertNil(undone[1].groupID, "moved again since: stays there")
        XCTAssertEqual(undone[4].groupID, work.id)
        XCTAssertEqual(undone.last, added)
    }

    func testUndoOfAnOutboundRestoresWebRTCAndLeavesLaterEdits() {
        let proxy = UUID()
        let before = [Profile(name: "x", mode: .persistent), Profile(name: "y", mode: .persistent)]
        var after = before.map { BulkAction.assignProxy(proxy).applied(to: $0) }
        XCTAssertTrue(after[0].spi.contains(.disableWebRTC))
        let change = makeChange(before, after)
        XCTAssertEqual(change.reverted(after), before)

        after[1].setOutbound(.proxy(UUID()))
        let undone = change.reverted(after)
        XCTAssertEqual(undone[0], before[0])
        XCTAssertEqual(undone[1], after[1], "an exit chosen since is not replaced by a direct connection")
    }

    func testUndoOfGroupChanges() {
        XCTAssertEqual(makeChange([], [], groups, [shops]).reverted([shops]), groups, "a deleted group returns to its place")
        XCTAssertEqual(makeChange([], [], [work], groups).reverted(groups), [work], "a new group goes away")
        XCTAssertEqual(makeChange([], [], groups, [shops, work]).reverted([shops, work]), groups)

        var renamed = work
        renamed.name = "Office"
        XCTAssertEqual(makeChange([], [], groups, [renamed, shops]).reverted([renamed, shops]), groups)
        var again = renamed
        again.name = "Studio"
        XCTAssertEqual(makeChange([], [], groups, [renamed, shops]).reverted([again, shops]), [again, shops])
        let added = ProfileGroup(name: "Added")
        XCTAssertEqual(makeChange([], [], groups, [shops]).reverted([shops, added]), [work, shops, added])
    }
}

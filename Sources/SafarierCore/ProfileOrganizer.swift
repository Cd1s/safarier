import Foundation

/// How an environment is filed in the manager. None of it affects how the environment runs.
public struct ProfileOrganization: Equatable, Sendable {
    public var groupID: UUID?
    public var isPinned: Bool

    public init(groupID: UUID? = nil, isPinned: Bool = false) {
        self.groupID = groupID
        self.isPinned = isPinned
    }
}

public extension Profile {
    var organization: ProfileOrganization {
        get { ProfileOrganization(groupID: groupID, isPinned: isPinned) }
        set {
            groupID = newValue.groupID
            isPinned = newValue.isPinned
        }
    }
}

/// A second copy of groups and pins, in a file that versions without groups never touch.
///
/// Those versions rewrite all of `profiles.json` without the fields they do not know. That happens without going back to
/// an old version on purpose: browser windows that stay open during an update still run the old one, and adding a startup
/// tab there would take all environments out of their groups. Such a file lacks the `organized` mark, and because the
/// version that wrote it could not change groups or pins, the copy is still right.
struct OrganizationMirror: Sendable {
    private struct Entry: Codable, Equatable, Sendable {
        let id: UUID
        let groupID: UUID?
        let isPinned: Bool
    }

    private let store: JSONDocumentStore<Entry>

    init(directory: URL) {
        store = JSONDocumentStore(fileURL: directory.appendingPathComponent("organization.json"), privateFile: true)
    }

    func restore(_ profiles: [Profile]) -> [Profile] {
        // Unreadable: the environments themselves must stay usable.
        guard let entries = try? store.load(), !entries.isEmpty else { return profiles }
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return profiles.map { profile in
            guard let entry = byID[profile.id], profile.organization == ProfileOrganization() else { return profile }
            var profile = profile
            profile.organization = ProfileOrganization(groupID: entry.groupID, isPinned: entry.isPinned)
            return profile
        }
    }

    /// Called in the file lock of `profiles.json`, and before that file is written: a copy that is behind could bring back
    /// groups that the user has left.
    func save(_ profiles: [Profile]) throws {
        let entries = profiles.filter { $0.organization != ProfileOrganization() }
            .map { Entry(id: $0.id, groupID: $0.groupID, isPinned: $0.isPinned) }
        let existing = try? store.load()
        // Without groups there is no file. An unreadable one is replaced.
        if entries != existing { try store.save(entries) }
    }
}

/// A part of the environment list.
public enum ProfileSection: Hashable, Sendable {
    /// Pinned environments of all groups. They keep their group and return to it when they are unpinned.
    case pinned
    case group(UUID)
    case ungrouped
}

public struct ProfileSectionContent: Equatable, Sendable {
    public let section: ProfileSection
    public let profiles: [Profile]
}

/// The order of the environment list. There is no stored position: the order of the records in `profiles.json` is the
/// order within every section, which older versions show and keep as well.
public enum ProfileOrganizer {
    public static func section(of profile: Profile, groupIDs: Set<UUID>) -> ProfileSection {
        if profile.isPinned { return .pinned }
        if let id = profile.groupID, groupIDs.contains(id) { return .group(id) }
        return .ungrouped
    }

    /// Pinned environments if there are any, then every group, also empty ones, then the rest.
    public static func sections(_ profiles: [Profile], groups: [ProfileGroup]) -> [ProfileSectionContent] {
        let groupIDs = Set(groups.map(\.id))
        let bySection = Dictionary(grouping: profiles) { section(of: $0, groupIDs: groupIDs) }
        var sections: [ProfileSection] = bySection[.pinned] == nil ? [] : [.pinned]
        sections += groups.map { .group($0.id) }
        sections.append(.ungrouped)
        return sections.map { ProfileSectionContent(section: $0, profiles: bySection[$0] ?? []) }
    }

    /// Moves environments to a section, in front of `anchor` or to its end. They keep the order in which they are listed,
    /// and all others keep theirs. Unknown environments are ignored; an unknown group changes nothing.
    public static func move(
        _ ids: Set<UUID>, to target: ProfileSection, before anchor: UUID? = nil, in profiles: [Profile], groups: [ProfileGroup]
    ) -> [Profile] {
        let groupIDs = Set(groups.map(\.id))
        if case .group(let id) = target, !groupIDs.contains(id) { return profiles }
        let listed = sections(profiles, groups: groups).flatMap(\.profiles)
        var moved = listed.filter { ids.contains($0.id) }
        guard !moved.isEmpty else { return profiles }

        // Dropped in front of an environment that moves too: what follows it is the real neighbor.
        let members = listed.filter { section(of: $0, groupIDs: groupIDs) == target }
        let next = anchor.flatMap { id in members.firstIndex { $0.id == id } }
            .flatMap { index in members[index...].first { !ids.contains($0.id) } }

        for index in moved.indices {
            switch target {
            case .pinned: moved[index].isPinned = true
            case .group(let id): moved[index].organization = ProfileOrganization(groupID: id)
            case .ungrouped: moved[index].organization = ProfileOrganization()
            }
        }
        var result = profiles.filter { !ids.contains($0.id) }
        let position: Int
        if let next, let index = result.firstIndex(where: { $0.id == next.id }) {
            position = index
        } else if let last = result.lastIndex(where: { section(of: $0, groupIDs: groupIDs) == target }) {
            position = last + 1
        } else {
            position = result.endIndex
        }
        result.insert(contentsOf: moved, at: position)
        return result
    }

    /// Moves environments one place up (-1) or down (1) within their section, for the keyboard. nil when they are at the
    /// end already or not all in one section.
    public static func step(_ ids: Set<UUID>, by offset: Int, in profiles: [Profile], groups: [ProfileGroup]) -> [Profile]? {
        let containing = sections(profiles, groups: groups).filter { $0.profiles.contains { ids.contains($0.id) } }
        guard containing.count == 1, let section = containing.first else { return nil }
        let members = section.profiles.map(\.id)
        guard let first = members.firstIndex(where: ids.contains), let last = members.lastIndex(where: ids.contains) else { return nil }
        let anchor: UUID?
        if offset < 0 {
            guard first > 0 else { return nil }
            anchor = members[first - 1]
        } else {
            guard last < members.count - 1 else { return nil }
            anchor = last + 2 < members.count ? members[last + 2] : nil
        }
        return move(ids, to: section.section, before: anchor, in: profiles, groups: groups)
    }
}

/// Undoes a change of metadata without undoing what happened since: only what still is as the change left it goes back.
/// The command line or a browser window may have changed the same file in the meantime.
public struct MetadataChange: Equatable, Sendable {
    public var profilesBefore: [Profile]
    public var profilesAfter: [Profile]
    public var groupsBefore: [ProfileGroup]
    public var groupsAfter: [ProfileGroup]

    public init(profilesBefore: [Profile], profilesAfter: [Profile], groupsBefore: [ProfileGroup], groupsAfter: [ProfileGroup]) {
        self.profilesBefore = profilesBefore
        self.profilesAfter = profilesAfter
        self.groupsBefore = groupsBefore
        self.groupsAfter = groupsAfter
    }

    public var isEmpty: Bool { profilesBefore == profilesAfter && groupsBefore == groupsAfter }

    /// The change that redoes what `reverted` undid.
    public var inverse: MetadataChange {
        MetadataChange(profilesBefore: profilesAfter, profilesAfter: profilesBefore, groupsBefore: groupsAfter, groupsAfter: groupsBefore)
    }

    /// Never adds or removes environments, and changes nothing but group, pin, outbound with its WebRTC protection, and order.
    public func reverted(_ current: [Profile]) -> [Profile] {
        let before = Dictionary(profilesBefore.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(profilesAfter.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let restored = current.map { profile -> Profile in
            guard let old = before[profile.id], let new = after[profile.id] else { return profile }
            var profile = profile
            if old.groupID != new.groupID, profile.groupID == new.groupID { profile.groupID = old.groupID }
            if old.isPinned != new.isPinned, profile.isPinned == new.isPinned { profile.isPinned = old.isPinned }
            if old.outbound != new.outbound, profile.outbound == new.outbound {
                profile.setOutbound(old.outbound)
                if old.spi != new.spi, profile.spi == new.spi { profile.spi = old.spi }
            }
            return profile
        }
        return Self.reordered(restored, from: profilesAfter.map(\.id), to: profilesBefore.map(\.id))
    }

    public func reverted(_ current: [ProfileGroup]) -> [ProfileGroup] {
        let before = Dictionary(groupsBefore.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(groupsAfter.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var restored = current
            .filter { before[$0.id] != nil || after[$0.id] == nil }
            .map { group in after[group.id] == group ? before[group.id] ?? group : group }
        for (index, group) in groupsBefore.enumerated() where after[group.id] == nil && !restored.contains(where: { $0.id == group.id }) {
            restored.insert(group, at: min(index, restored.count))
        }
        return Self.reordered(restored, from: groupsAfter.map(\.id), to: groupsBefore.map(\.id))
    }

    /// Records that were added since stay where they are.
    private static func reordered<Record: Identifiable>(_ records: [Record], from after: [UUID], to before: [UUID]) -> [Record] where Record.ID == UUID {
        let known = Set(records.map(\.id)).intersection(after).intersection(before)
        let old = before.filter(known.contains)
        guard records.map(\.id).filter(known.contains) == after.filter(known.contains), old != after.filter(known.contains) else { return records }
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next = old.makeIterator()
        return records.map { record in
            guard known.contains(record.id), let id = next.next(), let moved = byID[id] else { return record }
            return moved
        }
    }
}

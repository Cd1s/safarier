import Foundation

/// The colors a group can have. The manager maps them to system colors, which follow light and dark mode.
public enum ProfileGroupColor: String, CaseIterable, Sendable {
    case blue, purple, pink, red, orange, yellow, green, teal, gray
}

/// A named, colored set of environments in the manager. The environments refer to it with `Profile.groupID`.
///
/// Groups live in their own file, `groups.json`. Older versions do not know the file and leave it alone.
public struct ProfileGroup: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    /// Kept as text: a color added by a later version survives being saved by this one.
    public var colorName: String

    public static let maxNameLength = 64

    public var color: ProfileGroupColor {
        get { ProfileGroupColor(rawValue: colorName) ?? .gray }
        set { colorName = newValue.rawValue }
    }

    public init(id: UUID = UUID(), name: String, color: ProfileGroupColor = .blue) {
        self.id = id
        self.name = name
        self.colorName = color.rawValue
    }

    /// The color fewest groups have, in palette order, so that new groups are easy to tell apart.
    public static func suggestedColor(for groups: [ProfileGroup]) -> ProfileGroupColor {
        let palette = ProfileGroupColor.allCases.filter { $0 != .gray }
        let uses = palette.map { color in groups.filter { $0.color == color }.count }
        return palette[uses.firstIndex(of: uses.min() ?? 0) ?? 0]
    }
}

public enum ProfileGroupError: Error, Equatable {
    case emptyName
    case nameTooLong(Int)
    /// Names have to be unique: the command line refers to groups by name.
    case duplicateName(String)
}

extension ProfileGroup: ValidatableRecord {
    public func validate() throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProfileGroupError.emptyName }
        guard trimmed.count <= Self.maxNameLength else { throw ProfileGroupError.nameTooLong(trimmed.count) }
    }

    func isNamed(_ other: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(other.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }
}

public typealias ProfileGroupRepository = RecordRepository<ProfileGroup>

public extension RecordRepository where Record == ProfileGroup {
    /// `directory/groups.json`
    static func profileGroups(in directory: URL) -> ProfileGroupRepository {
        RecordRepository(store: JSONDocumentStore<ProfileGroup>(
            fileURL: directory.appendingPathComponent("groups.json"), privateFile: true
        ))
    }
}

public extension SafarierWorkspace {
    @discardableResult
    func createProfileGroup(name: String, color: ProfileGroupColor? = nil) throws -> ProfileGroup {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return try profileGroups.mutateAll { groups in
            guard !groups.contains(where: { $0.isNamed(name) }) else { throw ProfileGroupError.duplicateName(name) }
            let group = ProfileGroup(name: name, color: color ?? ProfileGroup.suggestedColor(for: groups))
            groups.append(group)
            return group
        }
    }

    /// Renames and recolors. The environments refer to the group by ID and are not touched.
    @discardableResult
    func updateProfileGroup(_ id: UUID, name: String? = nil, color: ProfileGroupColor? = nil) throws -> ProfileGroup {
        try profileGroups.mutateAll { groups in
            guard let index = groups.firstIndex(where: { $0.id == id }) else { throw RepositoryError.notFound(id) }
            if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) {
                guard !groups.contains(where: { $0.id != id && $0.isNamed(name) }) else { throw ProfileGroupError.duplicateName(name) }
                groups[index].name = name
            }
            if let color { groups[index].color = color }
            return groups[index]
        }
    }

    /// Deletes a group. Its environments move to `target`, or are in no group afterwards; nothing else about them changes.
    @discardableResult
    func removeProfileGroup(_ id: UUID, movingMembersTo target: UUID? = nil) throws -> ProfileGroup {
        let groups = try profileGroups.all()
        guard groups.contains(where: { $0.id == id }) else { throw RepositoryError.notFound(id) }
        if let target, target == id || !groups.contains(where: { $0.id == target }) { throw RepositoryError.notFound(target) }
        // The environments first: if the second step fails, the group is only empty and can be deleted again.
        try profiles.mutateAll(validating: false) { profiles in
            for index in profiles.indices where profiles[index].groupID == id { profiles[index].groupID = target }
        }
        return try profileGroups.delete(id: id)
    }
}

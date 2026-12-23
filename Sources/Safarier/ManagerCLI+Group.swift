import Foundation
import SafarierCore

/// An environment in `profile list --json`. Not the stored record: that one may contain the credentials of a custom outbound.
struct ProfileListEntry: Encodable {
    let id: UUID
    let name: String
    let mode: String
    let running: Bool
    let outbound: String
    let languages: [String]
    let timeZone: String?
    let spi: String
    let device: String?
    /// Name and ID, or null. Always present, so that a script need not tell "no group" from "older version".
    let group: String?
    let groupID: UUID?
    let pinned: Bool

    init(_ profile: Profile, group: String?, isRunning: Bool, outbound: String) {
        id = profile.id
        name = profile.name
        mode = profile.mode.rawValue
        running = isRunning
        self.outbound = outbound
        languages = profile.resolvedLanguages()
        timeZone = profile.followProxyTimeZone ? "proxy" : profile.timeZoneIdentifier
        spi = profile.spi.description
        device = profile.deviceModel
        self.group = group
        groupID = group == nil ? nil : profile.groupID
        pinned = profile.isPinned
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, mode, running, outbound, languages, timeZone, spi, device, group, groupID, pinned
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(mode, forKey: .mode)
        try container.encode(running, forKey: .running)
        try container.encode(outbound, forKey: .outbound)
        try container.encode(languages, forKey: .languages)
        try container.encode(timeZone, forKey: .timeZone)
        try container.encode(spi, forKey: .spi)
        try container.encode(device, forKey: .device)
        try container.encode(group, forKey: .group)
        try container.encode(groupID, forKey: .groupID)
        try container.encode(pinned, forKey: .pinned)
    }
}

struct GroupListEntry: Encodable {
    let id: UUID
    let name: String
    let color: String
    let profiles: Int
}

extension ManagerCLI {
    static let organizeUsage = L10n.text("""
      safarier profile list [--group GROUP|none] [--json]
      safarier profile create/update … [--group GROUP|none] [--pin | --no-pin]
      safarier group list [--json]
      safarier group create --name NAME [--color COLOR]
      safarier group update GROUP [--name NAME] [--color COLOR]
      safarier group delete GROUP [--merge-into GROUP]
    GROUP 是组的名称或 ID；none 表示不分组。删除组不会删除环境，--merge-into 把它们移到另一个组。
    """)

    static func printJSON(_ value: some Encodable) throws -> Int32 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
        return 0
    }

    /// An open manager shows the change at once instead of when it is used the next time.
    static func notifyManager(_ workspace: SafarierWorkspace) {
        ProfilesSyncNotification.post(scope: ProfilesSyncNotification.workspaceScope(for: workspace.root))
    }

    /// nil for `none`. A name that does not exist is an error: creating the group would turn every typo into one.
    static func parseGroup(_ raw: String, in groups: [ProfileGroup]) throws -> ProfileGroup? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased() == "none" { return nil }
        return try resolveGroup(name, in: groups)
    }

    private static func resolveGroup(_ raw: String, in groups: [ProfileGroup]) throws -> ProfileGroup {
        if let id = UUID(uuidString: raw), let group = groups.first(where: { $0.id == id }) { return group }
        let named = groups.filter { $0.name.caseInsensitiveCompare(raw) == .orderedSame }
        // This version does not create two groups with one name, but the file may have been edited by hand.
        if named.count > 1 {
            throw CLIError(L10n.text("有多个名为「%@」的组，请改用 ID：\n%@", raw, named.map { "\($0.id.uuidString) \($0.name)" }.joined(separator: "\n")))
        }
        if let group = named.first { return group }
        throw CLIError(groups.isEmpty
            ? L10n.text("找不到组「%@」，还没有任何组。用 group create --name NAME 新建。", raw)
            : L10n.text("找不到组「%@」，现有：%@", raw, groups.map(\.name).joined(separator: ", ")))
    }

    private static func parseColor(_ raw: String) throws -> ProfileGroupColor {
        guard let color = ProfileGroupColor(rawValue: raw.lowercased()) else {
            throw CLIError(L10n.text("--color 只能是 %@", ProfileGroupColor.allCases.map(\.rawValue).joined(separator: ", ")))
        }
        return color
    }

    static func listGroups(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let counts = Dictionary(grouping: try workspace.profiles.all().compactMap(\.groupID), by: { $0 }).mapValues(\.count)
        let entries = try workspace.profileGroups.all().map {
            GroupListEntry(id: $0.id, name: $0.name, color: $0.colorName, profiles: counts[$0.id] ?? 0)
        }
        if args.flag("--json") { return try printJSON(entries) }
        printTable(["ID", "COLOR", "PROFILES", "NAME"], entries.map { [$0.id.uuidString, $0.color, String($0.profiles), $0.name] })
        return 0
    }

    static func createGroup(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let name = try args.required("--name")
        // `--group none` could never mean this group.
        guard name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none" else {
            throw CLIError(L10n.text("组名不能是 none，它表示不分组"))
        }
        let group = try workspace.createProfileGroup(name: name, color: try args.value("--color").map(parseColor))
        notifyManager(workspace)
        print(group.id.uuidString)
        return 0
    }

    static func updateGroup(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let group = try resolveGroup(try args.positional(0, name: "GROUP"), in: workspace.profileGroups.all())
        let name = args.value("--name")
        let color = try args.value("--color").map(parseColor)
        guard name != nil || color != nil else { throw CLIError(L10n.text("请提供 --name 或 --color")) }
        let updated = try workspace.updateProfileGroup(group.id, name: name, color: color)
        notifyManager(workspace)
        print(L10n.text("已更新 %@", updated.name))
        return 0
    }

    static func deleteGroup(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let groups = try workspace.profileGroups.all()
        let group = try resolveGroup(try args.positional(0, name: "GROUP"), in: groups)
        let target = try args.value("--merge-into").map { try resolveGroup($0, in: groups) }
        guard target?.id != group.id else { throw CLIError(L10n.text("不能把组合并到它自己")) }
        try workspace.removeProfileGroup(group.id, movingMembersTo: target?.id)
        notifyManager(workspace)
        print(L10n.text("已删除 %@", group.name))
        return 0
    }
}

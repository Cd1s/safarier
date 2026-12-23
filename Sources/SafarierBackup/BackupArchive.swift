import Foundation
import SafarierCore
import SafarierNetwork

/// A backup that has been read completely and found to be sound. Nothing has been written at that point.
public final class BackupArchive: @unchecked Sendable {
    public let manifest: BackupManifest
    public let isEncrypted: Bool

    let reader: BackupReader
    let profiles: [Profile]
    let proxies: [ProxySettings]
    let subscriptions: [Subscription]
    let groups: [ProfileGroup]
    let sharedBookmarks: [BookmarkNode]
    let bookmarks: [UUID: [BookmarkNode]]
    let extensions: [BackupExtension]
    let scripts: [BackupScript]
    let startPage: StartPageSettings?
    let passwords: [UUID: String]
    /// Fields and folders this version does not know.
    let unknown: [String]

    public static func isEncrypted(_ url: URL) throws -> Bool { try BackupReader.isEncrypted(url) }

    /// Takes a second or more: the key derivation is slow on purpose, and every byte is read. Do not call it on the main thread.
    public init(url: URL, passphrase: String?) throws {
        reader = try BackupReader(url: url, passphrase: passphrase)
        manifest = reader.manifest
        isEncrypted = reader.isEncrypted
        try reader.verify()

        var unknown = Set<String>()
        profiles = try Self.documents(reader, BackupPath.profiles, &unknown)
        proxies = try Self.documents(reader, BackupPath.proxies, &unknown)
        subscriptions = try Self.documents(reader, BackupPath.subscriptions, &unknown)
        groups = try Self.documents(reader, BackupPath.groups, &unknown)
        sharedBookmarks = try Self.bookmarks(reader, BackupPath.sharedBookmarks, &unknown)
        var bookmarks: [UUID: [BookmarkNode]] = [:]
        for profile in profiles where profile.mode == .persistent { bookmarks[profile.id] = try Self.bookmarks(reader, BackupPath.bookmarks(profile.id), &unknown) }
        self.bookmarks = bookmarks
        extensions = try Self.list(reader, BackupPath.extensions, &unknown)
        scripts = try Self.list(reader, BackupPath.scripts, &unknown)
        startPage = try Self.value(reader, BackupPath.startPage).map { (settings: StartPageSettings) in
            var settings = settings
            settings.favorites.removeAll { AddressInput.webURL(for: $0.url.absoluteString) == nil }
            return settings
        }
        let passwords: [String: String] = try Self.value(reader, BackupPath.passwords) ?? [:]
        self.passwords = try passwords.reduce(into: [:]) { result, item in
            // Two spellings of one ID are two keys in the file.
            guard let id = UUID(uuidString: item.key), result[id] == nil else { throw BackupError.damaged(BackupPath.passwords) }
            result[id] = item.value
        }
        guard !profiles.isEmpty else { throw BackupError.damaged(BackupPath.profiles) }
        let ids: [[UUID]] = [profiles.map(\.id), proxies.map(\.id), subscriptions.map(\.id), groups.map(\.id), extensions.map(\.id), scripts.map(\.id)]
        try Self.requireUnique(ids.flatMap { $0 })
        unknown.formUnion(try Self.checkContents(reader, profiles: profiles, subscriptions: subscriptions, extensions: extensions, scripts: scripts))
        self.unknown = unknown.sorted()
    }

    // MARK: - Records

    private static func documents<Record: ValidatableRecord>(_ reader: BackupReader, _ path: String, _ unknown: inout Set<String>) throws -> [Record] {
        guard reader.has(path) else { return [] }
        let data = try reader.data(path)
        let records: [Record]
        do {
            records = try JSONDocumentStore<Record>.decode(data)
        } catch JSONDocumentStore<Record>.StoreError.unsupportedVersion {
            throw BackupError.newerVersion
        } catch {
            throw reader.manifest.unreadable(path)
        }
        for record in records {
            do { try record.validate() } catch { throw reader.manifest.unreadable(path) }
        }
        try addUnknownFields(of: records, in: data, to: &unknown)
        return records
    }

    /// Only addresses of websites, and within the limits of a collection.
    private static func bookmarks(_ reader: BackupReader, _ path: String, _ unknown: inout Set<String>) throws -> [BookmarkNode] {
        let nodes: [BookmarkNode] = try documents(reader, path, &unknown)
        var tree = BookmarkTree()
        do { try tree.insert(nodes) } catch { throw BackupError.damaged(path) }
        // Not `nodes`: an ID that appears twice has been replaced here.
        return tree.nodes
    }

    private static func list<Record: Codable>(_ reader: BackupReader, _ path: String, _ unknown: inout Set<String>) throws -> [Record] {
        guard let list: RecordList<Record> = try value(reader, path) else { return [] }
        try addUnknownFields(of: list.records, in: reader.data(path), to: &unknown)
        return list.records
    }

    private static func value<T: Decodable>(_ reader: BackupReader, _ path: String) throws -> T? {
        guard reader.has(path) else { return nil }
        let data = try reader.data(path)
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw reader.manifest.unreadable(path) }
    }

    private static func addUnknownFields<Record: Codable>(of records: [Record], in data: Data, to unknown: inout Set<String>) throws {
        guard let stored = try JSONDecoder().decode(JSONTree.self, from: data)["records"] else { return }
        unknown.formUnion(try stored.fields(missingIn: JSONTree(encoding: records)))
    }

    private static func requireUnique(_ ids: [UUID]) throws {
        guard Set(ids).count == ids.count else { throw BackupError.damaged("duplicate ID") }
    }

    // MARK: - Files

    /// Every file has to belong to one of the records. Returns the names of folders that this version does not know.
    private static func checkContents(_ reader: BackupReader, profiles: [Profile], subscriptions: [Subscription], extensions: [BackupExtension], scripts: [BackupScript]) throws -> Set<String> {
        let persistent = Set(profiles.filter { $0.mode == .persistent }.map(\.id))
        let profileIDs = Set(profiles.map(\.id))
        let subscriptionIDs = Set(subscriptions.map(\.id))
        let extensionIDs = Set(extensions.map(\.id))
        let scriptIDs = Set(scripts.map(\.id))
        let records: Set<String> = [
            BackupPath.profiles, BackupPath.proxies, BackupPath.subscriptions, BackupPath.groups, BackupPath.extensions,
            BackupPath.scripts, BackupPath.startPage, BackupPath.passwords,
        ]
        var unknown = Set<String>()
        for path in reader.manifest.entries.map(\.path) {
            let parts = path.split(separator: "/").map(String.init)
            func id(_ index: Int, _ suffix: String = "") -> UUID? {
                guard parts.indices.contains(index), parts[index].hasSuffix(suffix) else { return nil }
                return UUID(uuidString: String(parts[index].dropLast(suffix.count)))
            }
            func require(_ condition: Bool) throws { guard condition else { throw BackupError.damaged(path) } }
            switch parts[0] {
            case "records":
                if !records.contains(path) { unknown.insert(path) }
            case "inline-subscriptions":
                try require(parts.count == 2 && id(1, ".txt").map(subscriptionIDs.contains) == true)
                guard String(data: try reader.data(path, limit: 16 << 20), encoding: .utf8) != nil else { throw BackupError.damaged(path) }
            case "history":
                try require(parts.count == 2 && id(1, ".json").map(persistent.contains) == true)
                let _: HistoryDocument? = try value(reader, path)
            case "bookmarks":
                try require(path == BackupPath.sharedBookmarks || (parts.count == 2 && id(1, ".json").map(persistent.contains) == true))
            case "userscripts":
                try require(parts.count == 2 && id(1, ".user.js").map(scriptIDs.contains) == true)
            case "userscript-values":
                try require(parts.count == 3 && id(1).map(persistent.contains) == true && id(2, ".json").map(scriptIDs.contains) == true)
                guard (try? JSONSerialization.jsonObject(with: reader.data(path))) is [String: Any] else { throw BackupError.damaged(path) }
            case "extensions":
                try require(parts.count > 2 && id(1).map(extensionIDs.contains) == true)
            case "extension-data":
                try require(parts.count > 3 && id(1).map(persistent.contains) == true && id(2).map(extensionIDs.contains) == true)
            case "website-data":
                try require(parts.count > 2 && id(1).map(persistent.contains) == true)
            default:
                unknown.insert(parts[0])
            }
        }
        for script in scripts {
            guard Set(script.profiles).isSubset(of: profileIDs),
                  let source = String(data: try reader.data(BackupPath.script(script.id), limit: 32 << 20), encoding: .utf8),
                  (try? UserScriptParser.parse(source, fallbackName: script.name)) != nil else { throw BackupError.damaged(BackupPath.scripts) }
        }
        for record in extensions {
            let manifest = BackupPath.extensionFiles(record.id) + "/manifest.json"
            guard Set(record.profiles).isSubset(of: profileIDs),
                  (try? JSONSerialization.jsonObject(with: reader.data(manifest))) is [String: Any] else { throw BackupError.damaged(BackupPath.extensions) }
        }
        return unknown
    }

    func source(of script: BackupScript) throws -> String {
        String(decoding: try reader.data(BackupPath.script(script.id), limit: 32 << 20), as: UTF8.self)
    }
}

import Foundation

/// The table of contents: first in the file, so a backup can be inspected without reading all of it.
public struct BackupManifest: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var path: String
        public var size: Int
        /// SHA-256, hexadecimal.
        public var checksum: String
    }

    public var createdAt: Date
    public var appVersion: String?
    public var systemVersion: String
    public var containsPasswords: Bool
    public var containsWebsiteData: Bool
    /// Made without a passphrase, so everything that is or may contain a credential was left out.
    public var isCredentialFree: Bool
    public var notes: [BackupNote]
    /// What a reader must understand to import this file correctly. A later version adds a name here when ignoring an
    /// addition would be wrong; additions that can be ignored need nothing.
    public var requiredFeatures: [String]
    public var entries: [Entry]

    static let supportedFeatures: Set<String> = []

    static let maximumSize = 64 << 20
    static let maximumEntries = 200_000

    /// Everything that can be checked without reading the entries.
    func validate(payloadSize: Int) throws {
        guard Set(requiredFeatures).isSubset(of: Self.supportedFeatures) else { throw BackupError.newerVersion }
        guard entries.count <= Self.maximumEntries else { throw BackupError.tooLarge }
        var total = 0
        var names = EntryNames()
        for entry in entries {
            try names.insert(entry.path)
            let (sum, overflow) = total.addingReportingOverflow(entry.size)
            guard entry.size >= 0, !overflow else { throw BackupError.damaged("size") }
            total = sum
            guard entry.checksum.count == 64, entry.checksum.allSatisfy(\.isHexDigit) else { throw BackupError.damaged("checksum") }
        }
        guard total == payloadSize else { throw BackupError.damaged("length") }
    }

    /// Why a record with a correct checksum cannot be read. A later version may use a value this one does not have, such as
    /// a new kind of node or Mac model; calling that damage would send the user looking for the wrong problem.
    func unreadable(_ path: String, by version: String? = currentAppVersion) -> BackupError {
        guard let version, let appVersion, appVersion.compare(version, options: .numeric) == .orderedDescending else { return .damaged(path) }
        return .newerVersion
    }

    static var currentAppVersion: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
}

/// The names of entries become file names, so they may not lead anywhere but down, and no two may be the same file.
struct EntryNames {
    private var files = Set<String>()
    private var folders = Set<String>()

    static func isSafe(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 1000 else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.count <= 255
                && part.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && $0 != "\\" }
        }
    }

    /// macOS volumes usually treat `A` and `a`, and `é` in one or two code points, as the same name.
    private static func key(_ path: String) -> String {
        path.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
    }

    mutating func insert(_ path: String) throws {
        guard Self.isSafe(path) else { throw BackupError.damaged("name") }
        let key = Self.key(path)
        guard files.insert(key).inserted, !folders.contains(key) else { throw BackupError.damaged("duplicate") }
        var parent = key
        while let slash = parent.lastIndex(of: "/") {
            parent = String(parent[..<slash])
            guard !files.contains(parent) else { throw BackupError.damaged("duplicate") }
            guard folders.insert(parent).inserted else { break }
        }
    }
}

/// Where things are in a backup.
enum BackupPath {
    static let profiles = "records/profiles.json"
    static let proxies = "records/proxies.json"
    static let subscriptions = "records/subscriptions.json"
    static let groups = "records/groups.json"
    static let extensions = "records/extensions.json"
    static let scripts = "records/userscripts.json"
    static let startPage = "records/start-page.json"
    static let passwords = "records/proxy-passwords.json"

    static let sharedBookmarks = "bookmarks/shared.json"

    static func bookmarks(_ profile: UUID) -> String { "bookmarks/\(profile.uuidString).json" }
    static func inlineSubscription(_ id: UUID) -> String { "inline-subscriptions/\(id.uuidString).txt" }
    static func history(_ profile: UUID) -> String { "history/\(profile.uuidString).json" }
    static func script(_ id: UUID) -> String { "userscripts/\(id.uuidString).user.js" }
    static func scriptValues(_ profile: UUID, _ script: UUID) -> String { "userscript-values/\(profile.uuidString)/\(script.uuidString).json" }
    static func extensionFiles(_ id: UUID) -> String { "extensions/\(id.uuidString)" }
    static func extensionData(_ profile: UUID, _ id: UUID) -> String { "extension-data/\(profile.uuidString)/\(id.uuidString)" }
    static func websiteData(_ profile: UUID) -> String { "website-data/\(profile.uuidString)" }
}

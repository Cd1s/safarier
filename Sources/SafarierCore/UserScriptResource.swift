import CryptoKit
import Foundation

/// A named file from `@resource`.
public struct UserScriptResource: Codable, Equatable, Sendable {
    public var name: String
    public var url: String

    public init(name: String, url: String) {
        self.name = name
        self.url = url
    }
}

/// Downloaded `@require` and `@resource` files, shared by all environments: the content does not depend on who fetched
/// it. The address with its checksum is the key, so a changed line in the header is a new file.
public struct UserScriptResourceCache: Sendable {
    public struct Entry: Equatable, Sendable {
        public let data: Data
        public let mimeType: String
    }

    private struct Info: Codable {
        var url: String
        var mimeType: String
    }

    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private func fileURL(_ address: String) -> URL {
        let name = SHA256.hash(data: Data(address.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    /// `nil` when it is not downloaded, or no longer what the header asks for.
    public func entry(for address: String) -> Entry? {
        let file = fileURL(address)
        guard let data = try? Data(contentsOf: file),
              let info = try? JSONDecoder().decode(Info.self, from: Data(contentsOf: file.appendingPathExtension("json"))),
              info.url == address, UserScriptIntegrity.accepts(data, for: address) else { return nil }
        return Entry(data: data, mimeType: info.mimeType)
    }

    public func store(_ data: Data, mimeType: String, for address: String) throws {
        let file = fileURL(address)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        try JSONEncoder().encode(Info(url: address, mimeType: mimeType)).write(to: file.appendingPathExtension("json"), options: .atomic)
    }

    /// Removes files no installed script uses any more.
    public func keepOnly(_ addresses: Set<String>) {
        let names = Set(addresses.map { fileURL($0).lastPathComponent })
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where !names.contains(file.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// What a new version of a script would change about what it may do. Shown before an update is applied.
public struct UserScriptChanges: Equatable, Sendable {
    public struct Lists: Equatable, Sendable {
        public var added: [String]
        public var removed: [String]
        public var isEmpty: Bool { added.isEmpty && removed.isEmpty }

        init(_ old: [String], _ new: [String]) {
            added = new.filter { !old.contains($0) }
            removed = old.filter { !new.contains($0) }
        }
    }

    public let grants: Lists
    /// `@match` and `@include`: where the script runs.
    public let pages: Lists
    /// `@exclude` and `@exclude-match`: removing one makes the script run on more pages.
    public let exclusions: Lists
    public let connects: Lists
    /// `@require`: code from other addresses.
    public let requires: Lists
    /// `@resource`: other files, by address.
    public let resources: Lists

    public var isEmpty: Bool { [grants, pages, exclusions, connects, requires, resources].allSatisfy(\.isEmpty) }

    public init(from old: UserScriptMetadata, to new: UserScriptMetadata) {
        grants = Lists(old.grants, new.grants)
        pages = Lists(old.matches + old.includes, new.matches + new.includes)
        exclusions = Lists(old.excludes + old.excludeMatches, new.excludes + new.excludeMatches)
        connects = Lists(old.connects, new.connects)
        requires = Lists(old.requires, new.requires)
        resources = Lists(old.resources.map(\.url), new.resources.map(\.url))
    }
}

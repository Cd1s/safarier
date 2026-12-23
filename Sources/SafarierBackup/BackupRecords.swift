import Foundation
import SafarierCore

/// An extension in a backup. Its files are entries of their own.
///
/// There is no field for the permissions the user confirmed: consent is given on one Mac for one environment, and a file
/// must not be able to claim it.
struct BackupExtension: Codable, Equatable {
    var id: UUID
    var name: String
    var version: String
    var profiles: [UUID]
}

/// A userscript in a backup. Everything else about it is read from its source again.
struct BackupScript: Codable, Equatable {
    var id: UUID
    var name: String
    var sourceURL: String?
    var profiles: [UUID]
    /// Also runs in environments that are created later. Only used when a whole workspace is restored.
    var isForAllProfiles: Bool
}

struct RecordList<Record: Codable>: Codable {
    var records: [Record]
}

/// The part of `groups.json` a backup needs. The file is shared with the manager, which has more to say about groups.
struct BackupGroup: ValidatableRecord, Equatable {
    var id: UUID
    var name: String
    var colorName: String?

    func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 64 else { throw BackupError.invalidRecord(name) }
    }

    static func repository(in workspace: SafarierWorkspace) -> RecordRepository<BackupGroup> {
        RecordRepository(store: JSONDocumentStore<BackupGroup>(fileURL: workspace.root.appendingPathComponent("groups.json"), privateFile: true))
    }
}

/// The history file of an environment, as `BrowsingHistoryStore` writes it.
struct HistoryDocument: Codable {
    var version: Int
    var entries: [BrowsingHistoryEntry]
    var lastSessionTabURLs: [URL]
}

/// A folder only this user can read, for the time of one export or import.
struct StagingFolder {
    static let prefix = ".backup-"
    let url: URL

    init(in workspace: SafarierWorkspace) throws {
        try PrivateFile.createDirectory(at: workspace.root, closing: false)
        url = workspace.root.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
        try PrivateFile.createDirectory(at: url)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

/// Only one export or import at a time works on a workspace. The kernel releases the lock when a process ends.
final class BackupLock {
    private let descriptor: Int32

    init(_ workspace: SafarierWorkspace) throws {
        try PrivateFile.createDirectory(at: workspace.locksDirectory, closing: false)
        let url = workspace.locksDirectory.appendingPathComponent("backup.lock")
        descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path]) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw BackupError.importInProgress
        }
        // Whoever made these has ended without cleaning up: it would still have the lock.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: workspace.root.path)) ?? [] where name.hasPrefix(StagingFolder.prefix) {
            try? FileManager.default.removeItem(at: workspace.root.appendingPathComponent(name))
        }
    }

    deinit { close(descriptor) }
}

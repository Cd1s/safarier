import Foundation
import Darwin

/// 可落盘、可校验的记录。
public protocol ValidatableRecord: Codable, Identifiable, Sendable where ID == UUID {
    func validate() throws
}

extension Profile: ValidatableRecord {}
extension ProxySettings: ValidatableRecord {}

public enum RepositoryError: Error, Equatable {
    case duplicateID(UUID)
    case notFound(UUID)
}

/// 基于 `JSONDocumentStore` 的通用 CRUD。每次操作都 load → 改 → save，不做缓存。
public final class RecordRepository<Record: ValidatableRecord>: @unchecked Sendable {
    private let store: JSONDocumentStore<Record>
    private let lock = NSLock()

    public init(store: JSONDocumentStore<Record>) {
        self.store = store
    }

    /// 保持文件里的顺序。
    public func all() throws -> [Record] {
        try locked { try store.load() }
    }

    public func record(id: UUID) throws -> Record? {
        try locked { try store.load().first { $0.id == id } }
    }

    /// `check` 在文件锁内拿到写入前的全部记录，用于跨记录的约束；抛错时不写入。
    public func insert(_ record: Record, check: ([Record]) throws -> Void = { _ in }) throws {
        try record.validate()
        try mutate { records in
            guard !records.contains(where: { $0.id == record.id }) else {
                throw RepositoryError.duplicateID(record.id)
            }
            try check(records)
            records.append(record)
        }
    }

    public func update(_ record: Record, check: ([Record]) throws -> Void = { _ in }) throws {
        try record.validate()
        try mutate { records in
            guard let index = records.firstIndex(where: { $0.id == record.id }) else {
                throw RepositoryError.notFound(record.id)
            }
            try check(records)
            records[index] = record
        }
    }

    /// 在同一把文件锁内按 ID 读取最新记录、执行局部修改、校验并保存；修改或校验失败不写回。
    @discardableResult
    public func mutate<T>(id: UUID, _ body: (inout Record) throws -> T) throws -> T {
        try mutate { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw RepositoryError.notFound(id)
            }
            var record = records[index]
            let result = try body(&record)
            try record.validate()
            records[index] = record
            return result
        }
    }

    @discardableResult
    public func delete(id: UUID, check: ([Record]) throws -> Void = { _ in }) throws -> Record {
        try mutate { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw RepositoryError.notFound(id)
            }
            try check(records)
            return records.remove(at: index)
        }
    }

    /// 一次修改多条记录（同一把文件锁内读取、修改、校验并保存）；修改或校验失败不写回。
    /// `validating: false` is for changes that no rule of `validate()` covers, such as the order: one record that an
    /// earlier version accepted and this one does not must not block them for all the others.
    @discardableResult
    public func mutateAll<T>(validating: Bool = true, _ body: (inout [Record]) throws -> T) throws -> T {
        try mutate { records in
            let result = try body(&records)
            if validating { for record in records { try record.validate() } }
            return result
        }
    }

    /// 在同一把文件锁内完成读取、修改和保存；修改失败不写回。
    /// JSON 原子替换会改变 inode，因此锁独立文件，且不在解锁后删除它。
    private func mutate<T>(_ body: (inout [Record]) throws -> T) throws -> T {
        try locked {
            let url = store.fileURL.appendingPathExtension("lock")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path]) }
            defer { close(fd) }
            while flock(fd, LOCK_EX) != 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
            defer { flock(fd, LOCK_UN) }
            var records = try store.load()
            let result = try body(&records)
            try store.save(records)
            return result
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

public typealias ProfileRepository = RecordRepository<Profile>
public typealias ProxyRepository = RecordRepository<ProxySettings>

public extension RecordRepository where Record == Profile {
    /// 文件位于 `directory/profiles.json`。
    static func profiles(in directory: URL) -> ProfileRepository {
        let mirror = OrganizationMirror(directory: directory)
        return RecordRepository(store: JSONDocumentStore<Profile>(
            fileURL: directory.appendingPathComponent("profiles.json"), privateFile: true,
            didLoad: { $0.organized == true ? $0.records : mirror.restore($0.records) },
            willSave: { try mirror.save($0) }
        ))
    }
}

public extension RecordRepository where Record == ProxySettings {
    /// 文件位于 `directory/proxies.json`。
    static func proxies(in directory: URL) -> ProxyRepository {
        RecordRepository(store: JSONDocumentStore<ProxySettings>(
            fileURL: directory.appendingPathComponent("proxies.json"), privateFile: true
        ))
    }
}

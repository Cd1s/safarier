import Foundation
import Darwin

/// 通用的本地 JSON 元数据存储：带版本号，原子写入，文件不存在时视为空列表。
/// 含自定义出站等敏感字段的记录使用私有文件写入。
public final class JSONDocumentStore<Record: Codable & Sendable>: @unchecked Sendable {
    public struct Document: Codable {
        public var version: Int
        public var records: [Record]
        /// Written with environments only. An older version drops it when it saves, together with the groups and pins.
        public var organized: Bool?
    }

    // 旧版不认识 upstream，却能把代理解码成单跳；只有代理文档支持版本 2。
    public static var currentVersion: Int { Record.self == ProxySettings.self ? 2 : 1 }

    public let fileURL: URL
    private let privateFile: Bool
    private let didLoad: (@Sendable (Document) -> [Record])?
    private let willSave: (@Sendable ([Record]) throws -> Void)?

    /// `didLoad` may complete the records of a file, `willSave` sees them before they are written.
    init(fileURL: URL, privateFile: Bool = false, didLoad: (@Sendable (Document) -> [Record])?, willSave: (@Sendable ([Record]) throws -> Void)?) {
        self.fileURL = fileURL
        self.privateFile = privateFile
        self.didLoad = didLoad
        self.willSave = willSave
    }

    public convenience init(fileURL: URL, privateFile: Bool = false) {
        self.init(fileURL: fileURL, privateFile: privateFile, didLoad: nil, willSave: nil)
    }

    public func load() throws -> [Record] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        let document = try Self.decodeDocument(data)
        return didLoad?(document) ?? document.records
    }

    public func save(_ records: [Record]) throws {
        let data = try Self.encode(records)
        try willSave?(records)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if privateFile {
            // 先以 0600 创建临时文件再原子替换，避免首次保存时短暂暴露认证信息。
            let temporary = fileURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard rename(temporary.path, fileURL.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: fileURL.path])
            }
        } else {
            try data.write(to: fileURL, options: .atomic)
        }
    }

    public static func encode(_ records: [Record]) throws -> Data {
        let encoder = JSONEncoder()
        // 用默认的参考日秒数（Double）：能精确往返。ISO 8601 会丢掉秒以下精度，读回的记录就不再相等。
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // 含任一前置时，整个文件必须让旧版拒绝读取。无前置的代理仍保留旧版兼容性。
        let hasUpstream = (records as? [ProxySettings])?.contains { $0.upstream != nil } == true
        return try encoder.encode(Document(version: hasUpstream ? 2 : 1, records: records, organized: Record.self == Profile.self ? true : nil))
    }

    public static func decode(_ data: Data) throws -> [Record] {
        try decodeDocument(data).records
    }

    private static func decodeDocument(_ data: Data) throws -> Document {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let document = try decoder.decode(Document.self, from: data)
        guard document.version <= currentVersion else {
            throw StoreError.unsupportedVersion(document.version)
        }
        return document
    }

    public enum StoreError: Error, Equatable {
        case unsupportedVersion(Int)
    }
}

public extension FileManager {
    /// `~/Library/Application Support/Safarier/`；设置了 `SAFARIER_HOME` 时改用该目录（测试、冒烟用）。
    static func safarierSupportDirectory() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["SAFARIER_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base.appendingPathComponent("Safarier", isDirectory: true)
    }
}

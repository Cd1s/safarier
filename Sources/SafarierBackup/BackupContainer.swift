import CommonCrypto
import CryptoKit
import Foundation
import SafarierCore

/// The file format; `docs/backup.md` describes it.
///
///     preamble   magic, format version, length of the header, header (JSON)
///     checksum   SHA-256 of the preamble
///     key check  HMAC-SHA-256 of the preamble, only when encrypted
///     body       the payload, in sealed chunks when encrypted
///
/// The payload is the manifest with its length and checksum, followed by the entries in the order of the manifest.
enum BackupContainer {
    static let magic = Data("SAFARIER BACKUP\n".utf8)
    static let version: UInt16 = 1
    static let maximumHeaderSize = 64 << 10

    struct Header: Codable, Equatable {
        /// `nil`: not encrypted.
        var encryption: Encryption?
    }

    struct Encryption: Codable, Equatable {
        static let keyDerivationName = "PBKDF2-HMAC-SHA512"
        static let cipherName = "AES-256-GCM-CHUNKED"

        var keyDerivation = Encryption.keyDerivationName
        var iterations: Int
        var salt: Data
        var cipher = Encryption.cipherName
        var chunkSize: Int
    }

    static func preamble(_ header: Header) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = try encoder.encode(header)
        return magic + bytes(version) + bytes(UInt32(json.count)) + json
    }

    static func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    static func integer<T: FixedWidthInteger>(_ data: Data, as type: T.Type) -> T { data.reduce(0) { $0 << 8 | T($1) } }
}

public enum BackupPassphrase {
    public static let minimumLength = 10

    public static func check(_ passphrase: String) throws {
        guard passphrase.count >= minimumLength else { throw BackupError.passphraseTooShort(minimumLength) }
    }
}

/// Seals the payload in chunks, each with AES-GCM.
///
/// The nonce is the number of the chunk and whether it is the last one (the STREAM construction). A chunk that was moved,
/// repeated or left out, or an end that was cut off, therefore fails authentication. Nonces never repeat under one key,
/// because the key comes from a salt that is new for every file. The preamble is authenticated with every chunk.
struct ChunkSealer {
    static let tagSize = 16
    /// OWASP recommends 210,000 for this function (2023); a backup is opened rarely and can be attacked for years.
    static let defaultIterations = 1_000_000
    /// A file cannot make this Mac calculate for hours.
    static let maximumIterations = 20_000_000
    static let defaultChunkSize = 256 << 10

    let chunkSize: Int
    let keyCheck: Data
    private let key: SymmetricKey
    private let associatedData: Data

    init(passphrase: String, preamble: Data, encryption: BackupContainer.Encryption) throws {
        guard encryption.keyDerivation == BackupContainer.Encryption.keyDerivationName,
              encryption.cipher == BackupContainer.Encryption.cipherName else { throw BackupError.newerVersion }
        guard (1...Self.maximumIterations).contains(encryption.iterations), (16...1024).contains(encryption.salt.count),
              (1 << 10...16 << 20).contains(encryption.chunkSize) else { throw BackupError.damaged("header") }
        let master = try Self.deriveKey(passphrase, salt: encryption.salt, iterations: encryption.iterations)
        func subkey(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: encryption.salt, info: Data(purpose.utf8), outputByteCount: 32)
        }
        chunkSize = encryption.chunkSize
        key = subkey("safarier backup 1: chunks")
        keyCheck = Data(HMAC<SHA256>.authenticationCode(for: preamble, using: subkey("safarier backup 1: header")))
        associatedData = Data(SHA256.hash(data: preamble))
    }

    private static func deriveKey(_ passphrase: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        // The same letters typed on another keyboard or system may arrive in other code points.
        let password = Array(passphrase.precomposedStringWithCanonicalMapping.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBytes { password in
            salt.withUnsafeBytes { salt in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), password.bindMemory(to: CChar.self).baseAddress, password.count,
                    salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), UInt32(iterations), &derived, 32
                )
            }
        }
        guard status == kCCSuccess else { throw BackupError.damaged("key derivation \(status)") }
        defer { derived.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        return SymmetricKey(data: derived)
    }

    private func nonce(_ index: Int, isLast: Bool) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: BackupContainer.bytes(UInt32(isLast ? 1 : 0)) + BackupContainer.bytes(UInt64(index)))
    }

    func seal(_ chunk: Data, index: Int, isLast: Bool) throws -> Data {
        let box = try AES.GCM.seal(chunk, using: key, nonce: nonce(index, isLast: isLast), authenticating: associatedData)
        return box.ciphertext + box.tag
    }

    func open(_ sealed: Data, index: Int, isLast: Bool) throws -> Data {
        guard sealed.count > Self.tagSize else { throw BackupError.damaged("chunk \(index)") }
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce(index, isLast: isLast), ciphertext: sealed.dropLast(Self.tagSize), tag: sealed.suffix(Self.tagSize))
            return try AES.GCM.open(box, using: key, authenticating: associatedData)
        } catch {
            throw BackupError.damaged("chunk \(index)")
        }
    }
}

/// Writes a backup next to its destination and moves it there when it is complete.
struct BackupWriter {
    /// A file on this Mac that becomes an entry.
    struct Source {
        var path: String
        var file: URL
    }

    var passphrase: String?
    var iterations = ChunkSealer.defaultIterations
    var chunkSize = ChunkSealer.defaultChunkSize

    /// `sources` must not change any more. `manifest` gets its entries here.
    func write(_ sources: [Source], manifest: BackupManifest, to destination: URL, replacing: Bool) throws -> BackupManifest {
        var manifest = manifest
        var names = EntryNames()
        manifest.entries = try sources.map { source in
            guard EntryNames.isSafe(source.path) else { throw BackupError.unsupportedFileName((source.path as NSString).lastPathComponent) }
            do { try names.insert(source.path) } catch { throw BackupError.unsupportedFileName((source.path as NSString).lastPathComponent) }
            var hash = SHA256()
            var size = 0
            try Self.read(source.file) { hash.update(data: $0); size += $0.count }
            return BackupManifest.Entry(path: source.path, size: size, checksum: hash.finalize().hexadecimal)
        }
        guard manifest.entries.count <= BackupManifest.maximumEntries else { throw BackupError.tooLarge }
        let encodedManifest = try JSONEncoder().encode(manifest)
        guard encodedManifest.count <= BackupManifest.maximumSize else { throw BackupError.tooLarge }

        let encryption = passphrase.map { _ in
            BackupContainer.Encryption(iterations: iterations, salt: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }, chunkSize: chunkSize)
        }
        let preamble = try BackupContainer.preamble(BackupContainer.Header(encryption: encryption))
        var sealer: ChunkSealer?
        if let passphrase, let encryption { sealer = try ChunkSealer(passphrase: passphrase, preamble: preamble, encryption: encryption) }

        if !replacing, access(destination.path, F_OK) == 0 { throw BackupError.fileExists(destination.lastPathComponent) }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).safarierbackup")
        do {
            try PrivateFile.create(temporary)
            let handle = try PrivateFile.openForAppending(temporary)
            defer { try? handle.close() }
            try handle.write(contentsOf: preamble + Data(SHA256.hash(data: preamble)))
            if let sealer { try handle.write(contentsOf: sealer.keyCheck) }
            var output = Output(handle: handle, sealer: sealer)
            try output.append(BackupContainer.bytes(UInt32(encodedManifest.count)))
            try output.append(encodedManifest)
            try output.append(Data(SHA256.hash(data: encodedManifest)))
            for (source, entry) in zip(sources, manifest.entries) {
                var size = 0
                try Self.read(source.file) { size += $0.count; try output.append($0) }
                guard size == entry.size else { throw BackupError.damaged("source") }
            }
            try output.finish()
            try handle.synchronize()
            // Not `rename`: something may have appeared under that name since the check above.
            let flags = replacing ? 0 : UInt32(RENAME_EXCL)
            guard renamex_np(temporary.path, destination.path, flags) == 0 || (errno == ENOTSUP && rename(temporary.path, destination.path) == 0) else {
                if errno == EEXIST { throw BackupError.fileExists(destination.lastPathComponent) }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: destination.path])
            }
        } catch {
            unlink(temporary.path)
            throw error
        }
        return manifest
    }

    private static func read(_ file: URL, _ body: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        while true {
            try Task.checkCancellation()
            let isAtEnd = try autoreleasepool {
                guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return true }
                try body(data)
                return false
            }
            if isAtEnd { return }
        }
    }

    /// Holds one chunk back, because the last one is sealed differently.
    private struct Output {
        let handle: FileHandle
        let sealer: ChunkSealer?
        var pending = Data()
        var index = 0

        mutating func append(_ data: Data) throws {
            guard let sealer else { return try handle.write(contentsOf: data) }
            pending.append(data)
            while pending.count > sealer.chunkSize {
                try handle.write(contentsOf: sealer.seal(Data(pending.prefix(sealer.chunkSize)), index: index, isLast: false))
                pending = Data(pending.dropFirst(sealer.chunkSize))
                index += 1
            }
        }

        mutating func finish() throws {
            guard let sealer else { return }
            try handle.write(contentsOf: sealer.seal(pending, index: index, isLast: true))
        }
    }
}

/// Reads a backup. Nothing it returns is unchecked: chunks are authenticated when they are read, and entries are compared
/// with their checksum before they are handed out.
final class BackupReader {
    let manifest: BackupManifest
    let isEncrypted: Bool

    private let body: Body
    private let locations: [String: (offset: Int, entry: BackupManifest.Entry)]

    static func isEncrypted(_ url: URL) throws -> Bool {
        try Preamble(File(url)).header.encryption != nil
    }

    init(url: URL, passphrase: String?) throws {
        let file = try File(url)
        let preamble = try Preamble(file)
        var bodyOffset = preamble.end
        var sealer: ChunkSealer?
        if let encryption = preamble.header.encryption {
            guard let passphrase else { throw BackupError.passphraseRequired }
            let candidate = try ChunkSealer(passphrase: passphrase, preamble: preamble.data, encryption: encryption)
            let stored = try file.read(at: bodyOffset, count: 32)
            guard HMACComparison.isEqual(stored, candidate.keyCheck) else { throw BackupError.wrongPassphrase }
            bodyOffset += 32
            sealer = candidate
        }
        let body = try Body(file: file, offset: bodyOffset, sealer: sealer)

        let size = Int(BackupContainer.integer(try body.read(at: 0, count: 4), as: UInt32.self))
        guard size <= BackupManifest.maximumSize else { throw BackupError.tooLarge }
        let encoded = try body.read(at: 4, count: size)
        guard try body.read(at: 4 + size, count: 32) == Data(SHA256.hash(data: encoded)) else { throw BackupError.damaged("manifest") }
        guard let manifest = try? JSONDecoder().decode(BackupManifest.self, from: encoded) else { throw BackupError.damaged("manifest") }
        var offset = 4 + size + 32
        try manifest.validate(payloadSize: body.size - offset)
        var locations: [String: (offset: Int, entry: BackupManifest.Entry)] = [:]
        for entry in manifest.entries {
            locations[entry.path] = (offset, entry)
            offset += entry.size
        }
        self.manifest = manifest
        self.isEncrypted = sealer != nil
        self.body = body
        self.locations = locations
    }

    func has(_ path: String) -> Bool { locations[path] != nil }

    /// Paths below a folder.
    func paths(in folder: String) -> [String] { manifest.entries.map(\.path).filter { $0.hasPrefix(folder + "/") } }

    /// Reads and checks everything without keeping it.
    func verify() throws {
        for entry in manifest.entries { try read(entry.path) { _ in } }
    }

    func data(_ path: String, limit: Int = 64 << 20) throws -> Data {
        guard let size = locations[path]?.entry.size else { throw BackupError.damaged(path) }
        guard size <= limit else { throw BackupError.tooLarge }
        var result = Data(capacity: size)
        try read(path) { result.append($0) }
        return result
    }

    /// Writes one entry to a new file. The file is removed again if its content is not what the manifest says.
    func extract(_ path: String, to file: URL) throws {
        try PrivateFile.createDirectory(at: file.deletingLastPathComponent(), closing: false)
        try PrivateFile.create(file)
        do {
            let handle = try PrivateFile.openForAppending(file)
            defer { try? handle.close() }
            try read(path) { try handle.write(contentsOf: $0) }
        } catch {
            unlink(file.path)
            throw error
        }
    }

    /// `use` gets the content before the checksum is known; callers discard it when this throws.
    private func read(_ path: String, _ use: (Data) throws -> Void) throws {
        guard let (start, entry) = locations[path] else { throw BackupError.damaged(path) }
        var hash = SHA256()
        var position = 0
        while position < entry.size {
            try Task.checkCancellation()
            try autoreleasepool {
                let data = try body.read(at: start + position, count: min(1 << 20, entry.size - position))
                hash.update(data: data)
                try use(data)
                position += data.count
            }
        }
        guard hash.finalize().hexadecimal == entry.checksum.lowercased() else { throw BackupError.damaged(path) }
    }

    private struct File {
        let handle: FileHandle
        let size: Int

        init(_ url: URL) throws {
            // Without O_NONBLOCK, opening a pipe waits until something writes to it.
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw BackupError.notABackup }
            size = Int(info.st_size)
        }

        func read(at offset: Int, count: Int) throws -> Data {
            guard count >= 0, offset >= 0, count <= size, offset <= size - count else { throw BackupError.damaged("length") }
            guard count > 0 else { return Data() }
            try handle.seek(toOffset: UInt64(offset))
            guard let data = try handle.read(upToCount: count), data.count == count else { throw BackupError.damaged("length") }
            return data
        }
    }

    private struct Preamble {
        let header: BackupContainer.Header
        let data: Data
        /// Behind the checksum.
        let end: Int

        init(_ file: File) throws {
            let fixed = BackupContainer.magic.count + 6
            guard let start = try? file.read(at: 0, count: fixed), start.starts(with: BackupContainer.magic) else { throw BackupError.notABackup }
            let version = BackupContainer.integer(start.dropFirst(BackupContainer.magic.count).prefix(2), as: UInt16.self)
            // Before anything else is looked at: a later version may arrange the rest differently.
            guard version <= BackupContainer.version else { throw BackupError.newerVersion }
            let length = Int(BackupContainer.integer(start.suffix(4), as: UInt32.self))
            guard version > 0, length <= BackupContainer.maximumHeaderSize else { throw BackupError.damaged("header") }
            data = try file.read(at: 0, count: fixed + length)
            guard try file.read(at: data.count, count: 32) == Data(SHA256.hash(data: data)),
                  let header = try? JSONDecoder().decode(BackupContainer.Header.self, from: data.dropFirst(fixed)) else {
                throw BackupError.damaged("header")
            }
            self.header = header
            end = data.count + 32
        }
    }

    /// The payload as one range of bytes, sealed or not.
    private final class Body {
        let size: Int
        private let file: File
        private let offset: Int
        private let sealer: ChunkSealer?
        private var cached: (index: Int, data: Data)?

        init(file: File, offset: Int, sealer: ChunkSealer?) throws {
            self.file = file
            self.offset = offset
            self.sealer = sealer
            let stored = file.size - offset
            guard stored > 0 else { throw BackupError.damaged("length") }
            guard let sealer else { size = stored; return }
            size = stored - Self.count(stored, sealer.chunkSize + ChunkSealer.tagSize) * ChunkSealer.tagSize
            guard size > 0 else { throw BackupError.damaged("length") }
        }

        private static func count(_ total: Int, _ part: Int) -> Int { (total + part - 1) / part }

        func read(at position: Int, count: Int) throws -> Data {
            guard count >= 0, position >= 0, count <= size, position <= size - count else { throw BackupError.damaged("length") }
            guard let sealer else { return try file.read(at: offset + position, count: count) }
            var result = Data(capacity: count)
            var position = position
            while result.count < count {
                let chunk = try self.chunk(position / sealer.chunkSize, sealer)
                let start = position % sealer.chunkSize
                guard start < chunk.count else { throw BackupError.damaged("length") }
                let part = chunk.dropFirst(start).prefix(count - result.count)
                result.append(part)
                position += part.count
            }
            return result
        }

        private func chunk(_ index: Int, _ sealer: ChunkSealer) throws -> Data {
            if let cached, cached.index == index { return cached.data }
            let stride = sealer.chunkSize + ChunkSealer.tagSize
            let stored = file.size - offset
            let start = index * stride
            let sealed = try file.read(at: offset + start, count: min(stride, stored - start))
            let data = try sealer.open(sealed, index: index, isLast: start + sealed.count == stored)
            cached = (index, data)
            return data
        }
    }
}

private enum HMACComparison {
    /// Takes the same time wherever the first difference is.
    static func isEqual(_ a: Data, _ b: Data) -> Bool {
        a.count == b.count && zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

extension Sequence where Element == UInt8 {
    var hexadecimal: String { map { String(format: "%02x", $0) }.joined() }
}

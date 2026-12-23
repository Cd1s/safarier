import CryptoKit
import XCTest
@testable import SafarierBackup

final class BackupContainerTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("test.safarierbackup") }
    private let contents: [(path: String, data: Data)] = [
        ("records/a.json", Data("first".utf8)), ("empty", Data()), ("files/large", Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 31) })),
    ]
    private let chunkSize = 1024

    override func setUpWithError() throws {
        folder = temporaryFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func write(passphrase: String?) throws -> Data {
        let sources = try contents.enumerated().map { index, entry in
            let source = folder.appendingPathComponent("source-\(index)")
            try entry.data.write(to: source)
            return BackupWriter.Source(path: entry.path, file: source)
        }
        _ = try BackupWriter(passphrase: passphrase, iterations: 1000, chunkSize: chunkSize).write(sources, manifest: .empty(), to: file, replacing: true)
        return try Data(contentsOf: file)
    }

    private func readAll(passphrase: String?) throws -> [Data] {
        let reader = try BackupReader(url: file, passphrase: passphrase)
        try reader.verify()
        return try contents.map { try reader.data($0.path) }
    }

    private func readAll(_ data: Data, passphrase: String? = testPassphrase) throws -> [Data] {
        try data.write(to: file)
        return try readAll(passphrase: passphrase)
    }

    func testRoundTripWithAndWithoutEncryption() throws {
        for passphrase in [testPassphrase, nil] {
            let data = try write(passphrase: passphrase)
            XCTAssertEqual(try readAll(passphrase: passphrase), contents.map(\.data))
            XCTAssertEqual(try BackupReader.isEncrypted(file), passphrase != nil)
            XCTAssertEqual(data.range(of: Data("records/a.json".utf8)) == nil, passphrase != nil, "names are secret as well")
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".") }, [])
    }

    func testTwoBackupsOfTheSameContentShareNothing() throws {
        XCTAssertNotEqual(try write(passphrase: testPassphrase).suffix(1000), try write(passphrase: testPassphrase).suffix(1000))
    }

    func testOnlyTheRightPassphraseOpensABackup() throws {
        _ = try write(passphrase: "pässword-long")
        assertThrows(.wrongPassphrase, try readAll(passphrase: "password-long"))
        assertThrows(.passphraseRequired, try readAll(passphrase: nil))
        XCTAssertNoThrow(try readAll(passphrase: "pa\u{0308}ssword-long"), "the same letters in other code points")
    }

    /// Published result for PBKDF2-HMAC-SHA512 with these inputs, so that a backup can be opened without Safarier too.
    func testKeyDerivationIsTheStandardOne() throws {
        let encryption = BackupContainer.Encryption(iterations: 1, salt: Data("salt-salt-salt-salt".utf8), chunkSize: 1024)
        let preamble = Data("preamble".utf8)
        let sealer = try ChunkSealer(passphrase: "password", preamble: preamble, encryption: encryption)
        // One iteration of PBKDF2 is a single HMAC over the salt and the block number.
        let master = HMAC<SHA512>.authenticationCode(for: encryption.salt + Data([0, 0, 0, 1]), using: SymmetricKey(data: Data("password".utf8))).prefix(32)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(master)), salt: encryption.salt, info: Data("safarier backup 1: header".utf8), outputByteCount: 32)
        XCTAssertEqual(sealer.keyCheck, Data(HMAC<SHA256>.authenticationCode(for: preamble, using: key)))
    }

    /// Cut anywhere, the file is refused.
    func testEveryTruncationIsNoticed() throws {
        for passphrase in [testPassphrase, nil] {
            let data = try write(passphrase: passphrase)
            for length in Array(stride(from: 0, to: data.count, by: 97)) + [data.count - 1] {
                XCTAssertThrowsError(try readAll(data.prefix(length), passphrase: passphrase), "\(length) of \(data.count)") { XCTAssert($0 is BackupError, "\($0)") }
            }
        }
    }

    func testEveryChangedByteIsNoticed() throws {
        for passphrase in [testPassphrase, nil] {
            let data = try write(passphrase: passphrase)
            for position in Array(stride(from: 0, to: data.count, by: 41)) + [data.count - 1] {
                var changed = data
                changed[position] ^= 0x01
                XCTAssertThrowsError(try readAll(changed, passphrase: passphrase), "byte \(position)") { XCTAssert($0 is BackupError, "\($0)") }
            }
        }
    }

    func testMovedMissingRepeatedAndAddedChunksAreNoticed() throws {
        let data = try write(passphrase: testPassphrase)
        let stride = chunkSize + ChunkSealer.tagSize
        let header = try BackupContainer.preamble(.init(encryption: .init(iterations: 1000, salt: Data(count: 32), chunkSize: chunkSize))).count + 64
        let start = data.prefix(header)
        var chunks: [Data] = []
        var rest = data.dropFirst(header)
        while !rest.isEmpty { chunks.append(Data(rest.prefix(stride))); rest = rest.dropFirst(stride) }
        XCTAssertGreaterThan(chunks.count, 4)
        XCTAssertNoThrow(try readAll(start + chunks.joined()), "taken apart and put together again")

        var swapped = chunks
        swapped.swapAt(1, 2)
        let changes: [(String, [Data])] = [
            ("swapped", swapped), ("missing", Array(chunks[0...1] + chunks[3...])), ("without the end", Array(chunks.dropLast())),
            ("repeated", Array(chunks[0...2] + chunks[2...])), ("added", chunks + [Data(count: 100)]), ("end twice", chunks + [chunks.last!]),
        ]
        for (name, changed) in changes {
            XCTAssertThrowsError(try readAll(start + changed.joined()), name) {
                guard case .damaged? = $0 as? BackupError else { return XCTFail("\(name): \($0)") }
            }
        }
    }

    func testOtherFilesAndNewerVersions() throws {
        assertThrows(.notABackup, try readAll(Data()))
        assertThrows(.notABackup, try readAll(Data("PK\u{03}\u{04} something else entirely".utf8)))
        assertThrows(.notABackup, try BackupReader.isEncrypted(folder))
        // The rest of a newer file may look different, so only its version counts.
        assertThrows(.newerVersion, try readAll(BackupContainer.magic + BackupContainer.bytes(BackupContainer.version + 1) + BackupContainer.bytes(UInt32.max)))
        assertThrows(.newerVersion, try readAll(RawBackup.plain([]) { $0.requiredFeatures = ["sync"] }, passphrase: nil))
        let header = Data(#"{"encryption":{"keyDerivation":"ARGON2","iterations":1,"salt":"AAAAAAAAAAAAAAAAAAAAAAAAAAA=","cipher":"X","chunkSize":1024}}"#.utf8)
        assertThrows(.newerVersion, try readAll(RawBackup.container(manifest: Data(), body: Data(), header: header)))
    }

    func testAFileCannotAskForEndlessWork() throws {
        let header = Data(#"{"encryption":{"keyDerivation":"PBKDF2-HMAC-SHA512","iterations":4000000000,"salt":"AAAAAAAAAAAAAAAAAAAAAAAAAAA=","cipher":"AES-256-GCM-CHUNKED","chunkSize":1024}}"#.utf8)
        assertThrows(.damaged("header"), try readAll(RawBackup.container(manifest: Data(), body: Data(), header: header)))
    }

    func testHostileNames() throws {
        let entry = Data("x".utf8)
        for name in ["/etc/passwd", "../outside", "a/../../b", "a//b", "a/", ".", "a/./b", "", "a\u{0}b", "a\nb", "a\\b", String(repeating: "a", count: 300)] {
            assertThrows(.damaged("name"), try readAll(RawBackup.plain([(name, entry)]), passphrase: nil), name)
        }
        for names in [["a", "a"], ["a", "A"], ["é", "e\u{0301}"], ["a", "a/b"], ["a/b", "a"], ["a/b/c", "A/B"]] {
            assertThrows(.damaged("duplicate"), try readAll(RawBackup.plain(names.map { ($0, entry) }), passphrase: nil), "\(names)")
        }
    }

    func testHostileSizesAndChecksums() throws {
        let entries = [(path: "a", data: Data("12345".utf8)), (path: "b", data: Data("67890".utf8))]
        let changes: [(String, BackupError, (inout BackupManifest) -> Void)] = [
            ("negative", .damaged("size"), { $0.entries[0].size = -5; $0.entries[1].size = 15 }),
            ("overflow", .damaged("size"), { $0.entries[0].size = .max; $0.entries[1].size = .max }),
            ("too long", .damaged("length"), { $0.entries[1].size = 6 }),
            ("too short", .damaged("length"), { $0.entries[1].size = 4 }),
            ("no checksum", .damaged("checksum"), { $0.entries[0].checksum = "" }),
            ("other checksum", .damaged("a"), { $0.entries[0].checksum = String(repeating: "0", count: 64) }),
            // Together they are as long as before, but neither is what the manifest says.
            ("moved border", .damaged("a"), { $0.entries[0].size = 4; $0.entries[1].size = 6 }),
        ]
        for (name, expected, change) in changes {
            try RawBackup.plain(entries, change: change).write(to: file)
            XCTAssertThrowsError(try BackupReader(url: file, passphrase: nil).verify(), name) { XCTAssertEqual($0 as? BackupError, expected, name) }
        }
    }

    func testAnExistingFileIsOnlyReplacedOnRequest() throws {
        try Data("mine".utf8).write(to: file)
        let writer = BackupWriter(passphrase: nil)
        assertThrows(.fileExists("test.safarierbackup"), try writer.write([], manifest: .empty(), to: file, replacing: false))
        XCTAssertEqual(try Data(contentsOf: file), Data("mine".utf8))
        // A failure on the way leaves the old file and nothing else.
        let missing = BackupWriter.Source(path: "a", file: folder.appendingPathComponent("missing"))
        XCTAssertThrowsError(try writer.write([missing], manifest: .empty(), to: file, replacing: true))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["test.safarierbackup"])
        XCTAssertEqual(try Data(contentsOf: file), Data("mine".utf8))
    }
}

import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class BatchProxyImportTests: XCTestCase {
    /// Records every access and fails or runs a side effect on request.
    private final class ScriptedCredentials: CredentialStore, @unchecked Sendable {
        private(set) var stored: [String: String] = [:]
        private(set) var reads = 0
        private(set) var writes = 0
        var failWrite: Int?
        /// Mimics a store that saved the item before it reported the error.
        var storesBeforeFailing = false
        var failsRemoving = false
        var onWrite: (() throws -> Void)?

        func password(forKey key: String) throws -> String? {
            reads += 1
            return stored[key]
        }

        func setPassword(_ password: String, forKey key: String) throws {
            writes += 1
            if writes == failWrite {
                if storesBeforeFailing { stored[key] = password }
                throw CredentialStoreError.keychain(-25293)
            }
            stored[key] = password
            try onWrite?()
        }

        func removePassword(forKey key: String) throws {
            if failsRemoving { throw CredentialStoreError.keychain(-25293) }
            stored[key] = nil
        }
    }

    private var root: URL!
    private var workspace: SafarierWorkspace!
    private var credentials: ScriptedCredentials!
    private var model: ManagerModel!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        workspace = SafarierWorkspace(root: root)
        credentials = ScriptedCredentials()
        model = ManagerModel(workspace: workspace, credentials: credentials)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func item(_ host: String, _ user: String? = nil, _ password: String? = nil, name: String = "New") -> (proxy: ProxySettings, password: String?) {
        (proxy: ProxySettings(name: name, kind: .socks5, host: host, port: 1080, username: user), password: password)
    }

    // MARK: - All or nothing

    func testFailedKeychainWriteLeavesNoNewSecretEvenWhenTheItemWasStored() throws {
        let kept = item("192.0.2.9", "keep", "keep-secret", name: "Kept")
        try model.saveProxy(kept.proxy, password: kept.password, isNew: true)
        let before = credentials.stored
        credentials.failWrite = credentials.writes + 2
        credentials.storesBeforeFailing = true

        let result = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.2", "b", "two"), item("192.0.2.3", "c", "three")])
        XCTAssertNotNil(result.transactionError)
        XCTAssertEqual(credentials.stored, before)
        XCTAssertEqual(try workspace.proxies.all().map(\.name), ["Kept"])
    }

    func testFailedMetadataSaveRemovesNewSecretsOnly() throws {
        let kept = item("192.0.2.9", "keep", "keep-secret", name: "Kept")
        try model.saveProxy(kept.proxy, password: kept.password, isNew: true)
        let before = credentials.stored
        // The passwords are written, then the metadata turns out to be unreadable.
        let file = root.appendingPathComponent("proxies.json")
        credentials.onWrite = { try Data("broken".utf8).write(to: file) }

        let result = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.2", "b", "two")])
        XCTAssertNotNil(result.transactionError)
        XCTAssertTrue(result.imported.isEmpty)
        XCTAssertEqual(credentials.stored, before)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "broken", "an unreadable file must not be replaced")
    }

    func testSecretsThatCannotBeRemovedAreReported() {
        credentials.failWrite = 2
        credentials.failsRemoving = true
        let result = model.importProxiesBatch([item("192.0.2.1", "a", "hunter2"), item("192.0.2.2", "b", "hunter3")])
        XCTAssertEqual(result.transactionError?.contains("app.safarier.proxy"), true)
        XCTAssertEqual(result.transactionError?.contains("hunter"), false)
        XCTAssertEqual(credentials.stored.count, 1)
        for key in credentials.stored.keys {
            XCTAssertEqual(result.transactionError?.contains(key), true, "the message names what is left")
        }
    }

    func testProxySavedByAnotherProcessMeanwhileIsKeptAndRespected() throws {
        let other = SafarierWorkspace(root: root)
        var didInsert = false
        credentials.onWrite = {
            guard !didInsert else { return }
            didInsert = true
            try other.insertProxy(ProxySettings(name: "new", kind: .socks5, host: "192.0.2.2", port: 1080))
        }
        let result = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.2")])
        XCTAssertEqual(try workspace.proxies.all().map(\.name), ["new", "New (2)"])
        XCTAssertEqual(result.importedIndices, [0])
        XCTAssertEqual(result.skipped.map(\.index), [1], "the other process has already saved this one")
    }

    func testLoginSavedByAnotherProcessMeanwhileIsNotDoubled() throws {
        for failsRemoving in [false, true] {
            try workspace.proxies.mutateAll { $0.removeAll() }
            credentials = ScriptedCredentials()
            let store = credentials!
            model = ManagerModel(workspace: workspace, credentials: store)
            let other = SafarierWorkspace(root: root)
            let saved = ProxySettings(name: "Other", kind: .socks5, host: "192.0.2.1", port: 1080, username: "a")
            store.onWrite = {
                store.onWrite = nil
                try store.setPassword("hunter2", forKey: saved.credentialKey)
                try other.insertProxy(saved)
                store.failsRemoving = failsRemoving
            }
            let result = model.importProxiesBatch([item("192.0.2.1", "a", "hunter2"), item("192.0.2.1", "a", "different")])
            XCTAssertNil(result.transactionError)
            XCTAssertEqual(result.skipped.map(\.index), [0])
            XCTAssertEqual(result.importedIndices, [1])
            XCTAssertEqual(try workspace.proxies.all().map(\.name), ["Other", "New"])

            let used = Set(try workspace.proxies.all().map(\.credentialKey))
            let unused = store.stored.keys.filter { !used.contains($0) }
            XCTAssertEqual(unused.count, failsRemoving ? 1 : 0)
            XCTAssertEqual(store.stored[saved.credentialKey], "hunter2")
            if let key = unused.first {
                XCTAssertEqual(result.cleanupError?.contains(key), true)
            } else {
                XCTAssertNil(result.cleanupError)
            }
        }
    }

    // MARK: - Names and duplicates

    func testNamesDifferingOnlyInCaseOrWidthAreNumbered() {
        XCTAssertEqual(
            ManagerModel.resolveBatchProxyNames(draftNames: ["us-1", "\u{FF35}\u{FF33}\u{FF0D}\u{FF11}", "US-1 (2)", "US-1", ""], existingNames: ["US-1"]),
            ["us-1 (2)", "\u{FF35}\u{FF33}\u{FF0D}\u{FF11} (3)", "US-1 (2) (2)", "US-1 (4)", ""]
        )
        let names = ManagerModel.resolveBatchProxyNames(draftNames: Array(repeating: "Same", count: 20_000), existingNames: [])
        XCTAssertEqual(names.last, "Same (20000)")
    }

    func testRepeatedAndSavedProxiesAreSkipped() {
        let items = [
            item("proxy.example.com", "a", "one"), item("PROXY.example.com", "a", "one"),
            item("proxy.example.com", "a", "other"), item("192.0.2.1"), item("192.0.2.1"),
        ]
        let first = model.importProxiesBatch(items)
        XCTAssertEqual(first.importedIndices, [0, 2, 3], "another password is another login")
        XCTAssertEqual(first.skipped.map(\.index), [1, 4])

        let second = model.importProxiesBatch(items)
        XCTAssertTrue(second.imported.isEmpty)
        XCTAssertEqual(second.skipped.count, items.count)
        XCTAssertEqual(model.proxies.count, 3)
        XCTAssertEqual(credentials.stored.count, 2)
    }

    /// Each read can bring up a Keychain prompt, so only a login that matches in everything but the password justifies one.
    func testSavedPasswordsAreReadOnlyForAPossibleDuplicate() {
        _ = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.2", "b", "two")])
        let reads = credentials.reads
        _ = model.importProxiesBatch([item("192.0.2.1"), item("192.0.2.3", "a", "one"), item("192.0.2.1", "z", "one")])
        XCTAssertEqual(credentials.reads, reads)
        _ = model.importProxiesBatch([item("192.0.2.1", "a", "one"), item("192.0.2.1", "a", "changed")])
        XCTAssertEqual(credentials.reads, reads + 1)
    }

    // MARK: - Files

    func testStoppingALoadStopsTheRead() async {
        final class Flag: @unchecked Sendable { var isStopped = false }
        let flag = Flag()
        let session = BatchProxyImportSession { _ in
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if Task.isCancelled { flag.isStopped = true; throw CancellationError() }
                usleep(1000)
            }
            return ""
        }
        session.load(root)
        let load = session.loadTask
        session.cancelLoading()
        await load?.value
        XCTAssertTrue(flag.isStopped)
        XCTAssertNil(session.report, "stopping is no error")
    }

    func testCancelledReadThrows() async throws {
        let file = root.appendingPathComponent("list.txt")
        try "192.0.2.1:1080".write(to: file, atomically: true, encoding: .utf8)
        let read = Task.detached { () throws -> String in
            while !Task.isCancelled { usleep(1000) }
            return try ManagerModel.readImportText(at: file)
        }
        read.cancel()
        let result = await read.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testFileDecodingAndSpecialFiles() throws {
        let file = root.appendingPathComponent("list.txt")
        try XCTUnwrap("192.0.2.1:1080".data(using: .utf16)).write(to: file)
        XCTAssertEqual(try ManagerModel.readImportText(at: file), "192.0.2.1:1080")
        // GBK text has an even number of bytes here and would pass as UTF-16 full of unrelated characters.
        try Data([0xC3, 0xC0, 0xB9, 0xFA]).write(to: file)
        XCTAssertThrowsError(try ManagerModel.readImportText(at: file)) { XCTAssertEqual($0 as? ImportFileSizeError, .undecodable) }

        let pipe = root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertThrowsError(try ManagerModel.readImportText(at: pipe)) { XCTAssertEqual($0 as? ImportFileSizeError, .notRegularFile) }
        XCTAssertThrowsError(try ManagerModel.readImportText(at: root)) { XCTAssertEqual($0 as? ImportFileSizeError, .notRegularFile) }
    }

    // MARK: - Session

    func testPreviewShowsStateOfEveryLineWithoutPasswords() {
        let session = BatchProxyImportSession()
        session.setText("192.0.2.1:1080:alice:hunter2\n192.0.2.1:1080:alice:hunter2\nhttp://[2001:db8::1]:8080\nalice:hunter2:x")
        let rows = session.rows(existingNames: ["socks5 \u{B7} 192.0.2.1"])
        XCTAssertEqual(rows.map(\.state), [
            .ready(name: "SOCKS5 \u{B7} 192.0.2.1 (2)", detail: "SOCKS5 \u{B7} 192.0.2.1:1080", hasLogin: true),
            .duplicate(ofLine: 1),
            .ready(name: "HTTP \u{B7} 2001:db8::1", detail: "HTTP CONNECT \u{B7} [2001:db8::1]:8080", hasLogin: false),
            .rejected(.invalidPort),
        ])
        XCTAssertFalse(String(describing: rows).contains("hunter2"))
        XCTAssertFalse(DisplayText.proxyParseFailure(.invalidPort).contains("hunter2"))

        session.defaultKind = .httpConnect
        XCTAssertEqual(session.candidates.first?.item.proxy.kind, .httpConnect)
    }

    func testPastedTextHasTheSameSizeLimitAsAFile() {
        let session = BatchProxyImportSession()
        session.setText("192.0.2.1:1080")
        session.setText(String(repeating: "a", count: ManagerModel.maxImportFileBytes + 1))
        XCTAssertEqual(session.text, "192.0.2.1:1080")
        XCTAssertNotNil(session.report)
    }

    func testLongTextIsParsedInTheBackgroundAndOnlyTheLastTextCounts() async {
        let session = BatchProxyImportSession()
        let long = String(repeating: "# comment\n", count: 10_000)
        session.setText(long + "192.0.2.1:1")
        XCTAssertTrue(session.isParsing)
        XCTAssertFalse(session.importAll(into: model), "nothing may be imported before the text is parsed")
        let first = session.parseTask
        session.setText(long + "192.0.2.1:2")
        await first?.value
        await session.parseTask?.value
        XCTAssertFalse(session.isParsing)
        XCTAssertEqual(session.lines.map(\.parsed?.port), [2])
    }

    func testFileIsReadOffTheMainThreadAndCanBeCancelled() async {
        let gate = DispatchSemaphore(value: 0)
        let session = BatchProxyImportSession { _ in
            XCTAssertFalse(Thread.isMainThread)
            gate.wait()
            return "192.0.2.1:1080"
        }
        session.setText("192.0.2.2:1080")
        session.load(root)
        XCTAssertTrue(session.isLoadingFile)
        XCTAssertFalse(session.importAll(into: model))
        session.cancelLoading()
        XCTAssertFalse(session.isLoadingFile)
        gate.signal()
        await session.loadTask?.value
        XCTAssertEqual(session.text, "192.0.2.2:1080", "a cancelled load must not replace the text")

        session.load(root)
        gate.signal()
        await session.loadTask?.value
        XCTAssertEqual(session.text, "192.0.2.1:1080")
    }
}

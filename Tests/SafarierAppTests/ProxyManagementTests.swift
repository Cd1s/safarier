import XCTest
import SafarierCore
import SafarierNetwork
import SafarierWebKit
@testable import Safarier

@MainActor
final class ProxyManagementTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!
    private var credentials: InMemoryCredentialStore!
    private var model: ManagerModel!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        workspace = SafarierWorkspace(root: root)
        credentials = InMemoryCredentialStore()
        model = ManagerModel(workspace: workspace, credentials: credentials)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testAuthenticatedProxyIsReusableAndUsesExistingWebKitPath() throws {
        let proxy = ProxySettings(name: "Shared", kind: .httpConnect, host: "127.0.0.1", port: 8080, username: "user")
        try model.saveProxy(proxy, password: "secret-password", isNew: true)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret-password")
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("proxies.json"), encoding: .utf8).contains("secret-password"))
        for name in ["One", "Two"] {
            let profile = Profile(name: name, mode: .ephemeral, proxyID: proxy.id)
            try model.save(profile, isNew: true)
            let output = try WebViewConfigurationFactory(credentials: credentials).make(profile: profile, proxy: proxy)
            XCTAssertEqual(output.configuration.websiteDataStore.proxyConfigurations.count, 1)
            XCTAssertNil(profile.customOutboundJSON)
        }
        XCTAssertEqual(model.profiles(using: proxy).count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.singboxDirectory.path))
        var edited = proxy
        edited.kind = .socks5
        edited.host = "proxy.example"
        try model.saveProxy(edited, password: nil, isNew: false)
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), edited)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret-password")
        XCTAssertEqual(try workspace.profiles.all().map(\.proxyID), [proxy.id, proxy.id])
    }

    func testPasswordReplacementAuthenticationRemovalAndDelete() throws {
        var proxy = ProxySettings(name: "Auth", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        XCTAssertThrowsError(try model.saveProxy(proxy, password: nil, isNew: true))
        XCTAssertTrue(try workspace.proxies.all().isEmpty)
        try model.saveProxy(proxy, password: "old", isNew: true)
        try model.saveProxy(proxy, password: "new", isNew: false)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "new")
        proxy.username = nil
        try model.saveProxy(proxy, password: nil, isNew: false)
        XCTAssertNil(try credentials.password(forKey: proxy.credentialKey))
        proxy.username = "user"
        try model.saveProxy(proxy, password: "again", isNew: false)
        try model.deleteProxy(proxy)
        XCTAssertTrue(model.proxies.isEmpty)
        XCTAssertNil(try credentials.password(forKey: proxy.credentialKey))
        XCTAssertNil(model.selection)
    }

    func testDeleteChecksLatestProfileReferencesAndKeepsCredentials() throws {
        let proxy = ProxySettings(name: "Used", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "secret", isNew: true)
        // 模拟 CLI 在管理器刷新前添加引用。
        let profile = Profile(name: "CLI profile", mode: .ephemeral, proxyID: proxy.id)
        try workspace.profiles.insert(profile)
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertThrowsError(try model.deleteProxy(proxy))
        XCTAssertNotNil(try workspace.proxies.record(id: proxy.id))
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret")
    }

    func testMetadataWriteFailureRestoresOriginalPassword() throws {
        let proxy = ProxySettings(name: "Before", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "old", isNew: true)
        let lock = root.appendingPathComponent("proxies.json.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        var edited = proxy
        edited.name = "After"
        XCTAssertThrowsError(try model.saveProxy(edited, password: "new", isNew: false))
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), proxy)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old")
    }

    func testCredentialFailureDoesNotSaveMetadata() throws {
        struct UnavailableCredentials: CredentialStore {
            func password(forKey key: String) throws -> String? { nil }
            func setPassword(_ password: String, forKey key: String) throws { throw CredentialStoreError.keychain(-1) }
            func removePassword(forKey key: String) throws {}
        }
        let model = ManagerModel(workspace: workspace, credentials: UnavailableCredentials())
        let proxy = ProxySettings(name: "Auth", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        XCTAssertThrowsError(try model.saveProxy(proxy, password: "secret", isNew: true))
        XCTAssertTrue(try workspace.proxies.all().isEmpty)
    }

    func testLegacyCustomOutboundIsPreservedWhenChoosingAnotherProxy() throws {
        let json = #"{"type":"http","server":"proxy.example","server_port":8080,"username":"user","password":"secret"}"#
        let old = Profile(name: "Previous manual config", mode: .ephemeral, customOutboundJSON: json)
        try workspace.profiles.insert(old)
        model.reload()
        XCTAssertEqual(model.profile(old.id)?.customOutboundJSON, json)
        XCTAssertEqual(model.duplicate(old)?.customOutboundJSON, json)
        let proxy = ProxySettings(name: "Shared", kind: .httpConnect, host: "proxy.example", port: 8080)
        try model.saveProxy(proxy, password: nil, isNew: true)
        var switched = old
        switched.customOutboundJSON = nil
        switched.proxyID = proxy.id
        try model.save(switched, isNew: false)
        XCTAssertEqual(try workspace.profiles.record(id: old.id)?.proxyID, proxy.id)
        XCTAssertNil(try workspace.profiles.record(id: old.id)?.customOutboundJSON)
    }

    func testUpstreamReferencesProtectUnusedProxiesAndSubscriptions() throws {
        var entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080)
        try model.saveProxy(entry, password: nil, isNew: true)
        var exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, upstream: .proxy(entry.id))
        try model.saveProxy(exit, password: nil, isNew: true)
        XCTAssertThrowsError(try model.deleteProxy(entry))
        XCTAssertEqual(model.proxies(using: entry).map(\.id), [exit.id])
        entry.upstream = .custom(#"{"type":"socks","server":"192.0.2.3","server_port":1080}"#)
        XCTAssertThrowsError(try model.saveProxy(entry, password: nil, isNew: false))
        let subscription = Subscription(name: "Entry nodes", url: URL(string: "https://example.com/sub")!, nodes: [
            SubscriptionNode(name: "Node", type: .socks, server: "192.0.2.3", serverPort: 1080),
        ])
        try workspace.subscriptions.insert(subscription)
        exit.upstream = .node(subscriptionID: subscription.id, name: "Node")
        try model.saveProxy(exit, password: nil, isNew: false)
        model.delete(subscription)
        XCTAssertNotNil(try workspace.subscriptions.record(id: subscription.id))
        XCTAssertNotNil(model.message)
        try model.deleteProxy(entry)
        exit.upstream = nil
        try model.saveProxy(exit, password: nil, isNew: false)
        model.delete(subscription)
        XCTAssertNil(try workspace.subscriptions.record(id: subscription.id))
    }

    func testChainedProxyCannotBeAppliedDirectlyToWebKit() throws {
        let proxy = ProxySettings(name: "Chain", kind: .socks5, host: "192.0.2.1", port: 1080, upstream: .proxy(UUID()))
        XCTAssertThrowsError(try ProxyConfigurationBuilder.makeConfiguration(for: proxy, password: nil)) {
            XCTAssertEqual($0 as? ProxyConfigurationError, .unresolvedChain)
        }
        for kind in ProxyKind.allCases {
            let single = ProxySettings(name: "Single", kind: kind, host: "192.0.2.1", port: 1080)
            XCTAssertFalse(try ProxyConfigurationBuilder.makeConfiguration(for: single, password: nil).allowFailover)
        }
    }

    func testInvalidCustomUpstreamDoesNotReplaceSavedConfigOrPassword() async throws {
        guard SingboxProcessManager.locateExecutable() != nil else { throw XCTSkip("本机没有 sing-box") }
        let proxy = ProxySettings(name: "Original", kind: .socks5, host: "192.0.2.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "old-password", isNew: true)
        var draft = proxy
        draft.upstream = .custom(#"{"type":"socks","server":"192.0.2.2","server_port":1080,"invalid_option":true}"#)
        do {
            try await model.saveProxyValidated(draft, password: "new-password", isNew: false)
            XCTFail("无效自定义前置不能覆盖旧配置")
        } catch { }
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), proxy)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old-password")
        draft.upstream = .custom(#"{"type":"socks","server":"192.0.2.2","server_port":1080}"#)
        try await model.saveProxyValidated(draft, password: nil, isNew: false)
        XCTAssertNotNil(try workspace.proxies.record(id: proxy.id)?.upstream)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old-password")
    }

    func testBatchImportAvoidsKeychainForNoAuthAndMatchesPreviewNames() throws {
        final class CountingCredentials: CredentialStore, @unchecked Sendable {
            var calls = 0
            private var store: [String: String] = [:]
            func password(forKey key: String) throws -> String? { calls += 1; return store[key] }
            func setPassword(_ password: String, forKey key: String) throws { calls += 1; store[key] = password }
            func removePassword(forKey key: String) throws { calls += 1; store[key] = nil }
        }
        let counting = CountingCredentials()
        let localModel = ManagerModel(workspace: workspace, credentials: counting)

        let existing = ProxySettings(name: "US-IP", kind: .socks5, host: "192.0.2.1", port: 1080)
        try localModel.saveProxy(existing, password: nil, isNew: true)
        XCTAssertEqual(counting.calls, 0, "无认证代理保存不应触碰钥匙串")

        let drafts = [
            ProxySettings(name: "US-IP", kind: .socks5, host: "198.51.100.1", port: 1080),
            ProxySettings(name: "us-ip", kind: .httpConnect, host: "198.51.100.2", port: 8080),
            ProxySettings(name: "BadHost", kind: .socks5, host: "   ", port: 1080)
        ]
        let previewNames = ManagerModel.resolveBatchProxyNames(
            draftNames: ["US-IP", "us-ip"],
            existingNames: localModel.proxies.map(\.name)
        )
        XCTAssertEqual(previewNames, ["US-IP (2)", "us-ip (3)"])

        let batch = localModel.importProxiesBatch(
            drafts.map { (proxy: $0, password: nil) },
            selectFirstImported: false
        )
        XCTAssertNil(batch.transactionError)
        XCTAssertEqual(batch.imported.count, 2)
        XCTAssertEqual(batch.imported.map(\.name), previewNames)
        XCTAssertEqual(batch.skipped.count, 1)
        XCTAssertEqual(counting.calls, 0, "批量导入无认证代理全程不应触碰钥匙串")
    }

    func testBatchImportRollsBackCredentialsOnFailureAndProtectsExistingSecrets() throws {
        let existing = ProxySettings(name: "HK-Node", kind: .socks5, host: "192.0.2.10", port: 1080, username: "keep")
        try model.saveProxy(existing, password: "keep-secret", isNew: true)

        final class FailOnSecondWriteCredentials: CredentialStore, @unchecked Sendable {
            private let lock = NSLock()
            private let backing = InMemoryCredentialStore()
            private var writeCount = 0
            private var _writtenKeys: [String] = []
            var writtenKeys: [String] {
                lock.lock()
                defer { lock.unlock() }
                return _writtenKeys
            }

            func password(forKey key: String) throws -> String? {
                try backing.password(forKey: key)
            }
            func setPassword(_ password: String, forKey key: String) throws {
                lock.lock()
                writeCount += 1
                let current = writeCount
                lock.unlock()
                if current == 2 {
                    throw CredentialStoreError.keychain(-25291)
                }
                lock.lock()
                _writtenKeys.append(key)
                lock.unlock()
                try backing.setPassword(password, forKey: key)
            }
            func removePassword(forKey key: String) throws {
                try backing.removePassword(forKey: key)
            }
        }

        let flakyCredentials = FailOnSecondWriteCredentials()
        let failingModel = ManagerModel(workspace: workspace, credentials: flakyCredentials)
        let beforeCount = try workspace.proxies.all().count
        let batchDrafts = ProxyStringParser.parseBatch(
            """
            socks5://a:secret1@203.0.113.10:1080#Batch-A
            socks5://b:secret2@203.0.113.11:1080#Batch-B
            """
        ).compactMap(\.parsed)
        let failingItems: [(proxy: ProxySettings, password: String?)] = batchDrafts.map { draft in
            (
                proxy: ProxySettings(
                    name: draft.suggestedName ?? "\(draft.host):\(draft.port)",
                    kind: draft.kind ?? .socks5,
                    host: draft.host,
                    port: draft.port,
                    username: draft.username
                ),
                password: draft.password
            )
        }

        let failedResult = failingModel.importProxiesBatch(failingItems, selectFirstImported: false)
        XCTAssertNotNil(failedResult.transactionError)
        XCTAssertTrue(failedResult.imported.isEmpty)
        XCTAssertEqual(try workspace.proxies.all().count, beforeCount)
        for key in flakyCredentials.writtenKeys {
            XCTAssertNil(try flakyCredentials.password(forKey: key))
        }
        XCTAssertEqual(try credentials.password(forKey: existing.credentialKey), "keep-secret")
    }

    func testValidateImportFileSizeGuardsRegularFileAndFourMegabyteLimit() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let validFile = root.appendingPathComponent("valid-proxies.txt")
        try "socks5://192.0.2.1:1080\n".write(to: validFile, atomically: true, encoding: .utf8)
        XCTAssertNoThrow(try ManagerModel.validateImportFileSize(at: validFile))

        let oversizedFile = root.appendingPathComponent("oversized.txt")
        let oversizedData = Data(repeating: UInt8(ascii: "a"), count: ManagerModel.maxImportFileBytes + 1)
        try oversizedData.write(to: oversizedFile)
        XCTAssertThrowsError(try ManagerModel.validateImportFileSize(at: oversizedFile)) { error in
            XCTAssertEqual(error as? ImportFileSizeError, .fileTooLarge(maxMegabytes: 4))
        }

        XCTAssertThrowsError(try ManagerModel.validateImportFileSize(at: root)) { error in
            XCTAssertEqual(error as? ImportFileSizeError, .notRegularFile)
        }
    }

    func testBatchProxyLineReadinessAndPartialSuccessPhysicalLineRemoval() {
        let blankUserLine = ProxyStringParser.parseBatch("socks5://%20:secret@192.0.2.40:1080#BlankUser").first
        XCTAssertNotNil(blankUserLine)
        XCTAssertFalse(ProxyEditorView.isBatchLineReady(blankUserLine!))

        let missingPasswordLine = ProxyStringParser.parseBatch("socks5://u2@192.0.2.42:1080#MissingPass").first
        XCTAssertNotNil(missingPasswordLine)
        XCTAssertFalse(ProxyEditorView.isBatchLineReady(missingPasswordLine!))
        XCTAssertTrue(ProxyEditorView.isBatchLineMissingPassword(missingPasswordLine!))

        let rawBatch = """
        # keep comment
        socks5://u1:p1@192.0.2.41:1080#OK-1
        socks5://u2@192.0.2.42:1080#MissingPass
        socks5://u3:p3@192.0.2.43:1080#OK-2
        """
        let lines = ProxyStringParser.parseBatch(rawBatch)
        let submitted: [(lineNumber: Int, proxy: ProxySettings, password: String?)] = lines.compactMap { line in
            guard let parsed = line.parsed else { return nil }
            let proxy = ProxySettings(
                name: parsed.defaultDisplayName(fallbackKind: .socks5),
                kind: parsed.kind ?? .socks5,
                host: parsed.host,
                port: parsed.port,
                username: parsed.username
            )
            return (line.lineNumber, proxy, parsed.password)
        }
        let imported = [submitted[0].proxy, submitted[2].proxy]
        let importedNumbers = ProxyEditorView.importedLineNumbers(submitted: submitted, imported: imported)
        XCTAssertEqual(importedNumbers, [2, 4])

        let remaining = ProxyEditorView.removingPhysicalLines(importedNumbers, from: rawBatch)
        XCTAssertEqual(
            remaining,
            """
            # keep comment
            socks5://u2@192.0.2.42:1080#MissingPass
            """
        )
    }

    func testDisplayTextSanitizesDiagnosticTextAndDescribesProxyValidationError() {
        let rawDiagnostic = """
        拉取失败：socks5://alice:p#ss@word@proxy.example.com:1080/path?token=topsecret123&API_Key=k999&email=alice@example.com#HK@01
        本地文件：/Users/alice/Documents/private/sub.yaml 临时目录：/private/var/folders/ab/cd123/T/safarier-tmp
        """
        let sanitized = DisplayText.sanitizeDiagnosticText(rawDiagnostic)
        XCTAssertFalse(sanitized.contains("p#ss@word"))
        XCTAssertFalse(sanitized.contains("topsecret123"))
        XCTAssertFalse(sanitized.contains("k999"))
        XCTAssertFalse(sanitized.contains("/Users/alice"))
        XCTAssertFalse(sanitized.contains("/private/var/folders/ab"))
        XCTAssertTrue(sanitized.contains("socks5://***@proxy.example.com:1080"))
        XCTAssertTrue(sanitized.contains("email=alice@example.com"))

        let emptyHostText = DisplayText.describe(ProxyValidationError.emptyHost)
        XCTAssertFalse(emptyHostText.contains("ProxyValidationError"))
        let badHostText = DisplayText.describe(ProxyValidationError.invalidHost("http://bob:hunter2@bad.invalid"))
        XCTAssertFalse(badHostText.contains("hunter2"))
        let badPortText = DisplayText.describe(ProxyValidationError.invalidPort(70000))
        XCTAssertTrue(badPortText.contains("70000"))
        XCTAssertFalse(badPortText.contains("ProxyValidationError"))

        let colonError = "dial http://alice:secret@proxy.example.com:8080: connection refused"
        XCTAssertTrue(DisplayText.sanitizeDiagnosticText(colonError).contains("http://***@proxy.example.com:8080:"))

        let bracketError = "[http://alice:secret@proxy.example.com:8080] and [http://bob:hunter2@[2001:db8::1]:8080]"
        let sanitizedBracket = DisplayText.sanitizeDiagnosticText(bracketError)
        XCTAssertTrue(sanitizedBracket.contains("[http://***@proxy.example.com:8080]"))
        XCTAssertTrue(sanitizedBracket.contains("[http://***@[2001:db8::1]:8080]"))

        XCTAssertEqual(
            DisplayText.sanitizeDiagnosticText("http://alice:2026/secret@proxy.example.com:8080"),
            "http://***@proxy.example.com:8080"
        )
        XCTAssertEqual(
            DisplayText.sanitizeDiagnosticText("http://alice@corp.example.com:p/ss@proxy.example.com:8080"),
            "http://***@proxy.example.com:8080"
        )
        XCTAssertEqual(
            DisplayText.sanitizeDiagnosticText("http://alice:secret@proxy.example.com:8080#contact@ops.example.com"),
            "http://***@proxy.example.com:8080#contact@ops.example.com"
        )

        let exclamation = "Failed: socks5://alice:s3cr3t@proxy.example.com:1080! and https://bob:hunter2@proxy.example.com!"
        let sanitizedExclamation = DisplayText.sanitizeDiagnosticText(exclamation)
        XCTAssertTrue(sanitizedExclamation.contains("socks5://***@proxy.example.com:1080!"))
        XCTAssertTrue(sanitizedExclamation.contains("https://***@proxy.example.com!"))

        XCTAssertEqual(
            DisplayText.sanitizeDiagnosticText("Invalid proxy `socks5://alice:s3cr3t@proxy.example.com:1080`"),
            "Invalid proxy `socks5://***@proxy.example.com:1080`"
        )

        let intranetWithPort = "http://intranet:8080/api?email=alice@example.com"
        XCTAssertEqual(DisplayText.sanitizeDiagnosticText(intranetWithPort), intranetWithPort)

        let intranetNoPort = "http://intranet/api?email=alice@example.com"
        XCTAssertEqual(DisplayText.sanitizeDiagnosticText(intranetNoPort), intranetNoPort)

        XCTAssertEqual(
            DisplayText.sanitizeDiagnosticText("https://alice:p/w@proxy.example.com/api?email=a@example.com"),
            "https://***@proxy.example.com/api?email=a@example.com"
        )
    }
}

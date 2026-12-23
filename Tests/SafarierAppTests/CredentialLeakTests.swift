import Darwin
import WebKit
import XCTest
import SafarierCore
import SafarierNetwork
import SafarierWebKit
@testable import Safarier

/// Sends every kind of credential through the command line, the logs and the diagnostics, and looks for it in the output.
@MainActor
final class CredentialLeakTests: XCTestCase {
    private static let secret = "HUNTER2canary"
    private static let uuid = "c0dec0de-1111-4222-8333-c0dec0dec0de"
    private var root: URL!
    private var previousHome: String?

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("leak-\(UUID().uuidString)", isDirectory: true)
        try PrivateFile.createDirectory(at: root)
        previousHome = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("SAFARIER_HOME", previousHome, 1) } else { unsetenv("SAFARIER_HOME") }
        try? FileManager.default.removeItem(at: root)
    }

    /// What the process writes to stdout and stderr while `body` runs.
    private func output(of body: () throws -> Void) throws -> String {
        let file = root.appendingPathComponent("output-\(UUID().uuidString)")
        try PrivateFile.create(file)
        let handle = try PrivateFile.openForAppending(file)
        fflush(stdout)
        let saved = [dup(STDOUT_FILENO), dup(STDERR_FILENO)]
        dup2(handle.fileDescriptor, STDOUT_FILENO)
        dup2(handle.fileDescriptor, STDERR_FILENO)
        defer {
            fflush(stdout)
            for (copy, target) in zip(saved, [STDOUT_FILENO, STDERR_FILENO]) { dup2(copy, target); close(copy) }
        }
        try body()
        fflush(stdout)
        return try String(contentsOf: file, encoding: .utf8)
    }

    private func assertClean(_ text: String, _ message: String = "", line: UInt = #line) {
        XCTAssertFalse(text.contains(Self.secret), "\(message): \(text)", line: line)
        XCTAssertFalse(text.lowercased().contains(Self.uuid), "\(message): \(text)", line: line)
    }

    func testCommandLineNeverPrintsCredentials() throws {
        let workspace = SafarierWorkspace(root: root)
        // Port 1 refuses the connection, and the system error repeats the whole address.
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:1/s/\(Self.secret)?token=\(Self.secret)"))
        let subscription = Subscription(name: "sub", url: url)
        try workspace.subscriptions.insert(subscription)
        let commands: [[String]] = [
            ["sub", "list"], ["sub", "update"], ["sub", "update", subscription.id.uuidString],
            ["sub", "add", "--name", "x", "--url", url.absoluteString],
            ["sub", "add", "--name", "x", "--url", "ss://\(Self.secret)"],
            ["sub", "add", "--name", "x", "--url", "vless://\(Self.uuid)@"],
            ["prxy", "add", "--password", Self.secret],
        ]
        for command in commands {
            let text = try output { _ = ManagerCLI.run(command) }
            XCTAssertFalse(text.isEmpty, "\(command.prefix(2))")
            assertClean(text, "\(command.prefix(2))")
        }
        XCTAssertTrue(try output { _ = ManagerCLI.run(["sub", "list"]) }.contains("http://127.0.0.1:1/…"), "the server stays recognizable")
    }

    func testErrorsKeepTheirMeaningWithoutCredentials() throws {
        let url = try XCTUnwrap(URL(string: "https://sub.example/s/\(Self.secret)"))
        let system = URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: url.absoluteString])
        let errors: [Error] = [
            system, system as NSError, SubscriptionParseError.invalidLine(Self.secret), SubscriptionValidationError.invalidURL(url.absoluteString),
            ProxyValidationError.invalidHost("user:\(Self.secret)@proxy.example:1080"), AgentIPCError.remoteError("password=\(Self.secret)"),
        ]
        for error in errors { assertClean(DisplayText.describeForLog(error), "\(type(of: error))") }
        XCTAssertTrue(DisplayText.describeForLog(SingboxConfigError.invalidInboundPort(70_000)).contains("invalidInboundPort(70000)"))
        XCTAssertEqual(DisplayText.withoutSecrets(try XCTUnwrap(URL(string: "https://user:\(Self.secret)@sub.example:8443"))), "https://sub.example:8443/…")
    }

    /// sing-box writes into the Runner log. Good and malformed credentials of every protocol, checked with the real program.
    func testSingboxLogContainsNoCredentials() throws {
        guard let executable = SingboxProcessManager.locateExecutable(), FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw XCTSkip("no sing-box on this machine")
        }
        let log = root.appendingPathComponent("runner.log")
        let manager = SingboxProcessManager(executableURL: executable, stateDirectory: root.appendingPathComponent("sing-box"),
                                            logHandle: try PrivateFile.openForAppending(log))
        defer { manager.stopAll() }
        var outbounds: [[String: Any]] = [
            ["type": "socks", "username": Self.secret, "password": Self.secret],
            ["type": "http", "username": Self.secret, "password": Self.secret],
            ["type": "shadowsocks", "method": "aes-128-gcm", "password": Self.secret],
            ["type": "shadowsocks", "method": "2022-blake3-aes-128-gcm", "password": Self.secret],
            ["type": "vmess", "uuid": Self.uuid], ["type": "vmess", "uuid": Self.secret], ["type": "vless", "uuid": Self.secret],
            ["type": "ssh", "user": "u", "private_key": Self.secret], ["type": "ssh", "user": "u", "password": Self.secret],
        ]
        for type in ["trojan", "anytls", "hysteria2"] {
            outbounds.append(["type": type, "password": Self.secret, "tls": ["enabled": true, "server_name": "x.example"]])
        }
        for outbound in outbounds {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: outbound.merging(["server": "127.0.0.1", "server_port": 1]) { $1 }), as: UTF8.self)
            let id = UUID()
            _ = try? manager.start(profileID: id, outboundJSON: json)
            if let port = try? manager.waitUntilReady(profileID: id, timeout: 5) { requestThroughSOCKS(port: port) }
            try? manager.stop(profileID: id)
        }
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.contains("outbound"), "the attempts must have been logged: \(text)")
        assertClean(text)
    }

    func testDiagnosticsAndCapabilityReportContainNoCredentials() throws {
        _ = NSApplication.shared
        let credentials = InMemoryCredentialStore()
        let proxy = ProxySettings(name: "p", kind: .socks5, host: "127.0.0.1", port: 1, username: "user-\(Self.secret)")
        try credentials.setPassword(Self.secret, forKey: proxy.credentialKey)
        let profile = Profile(name: "leak", mode: .ephemeral, proxyID: proxy.id)
        let factoryOutput = try WebViewConfigurationFactory(credentials: credentials, safariApplicationName: nil).make(profile: profile, proxy: proxy, processLanguages: [])
        assertClean(factoryOutput.report.lines().joined(separator: "\n"), "capabilities")

        let session = BrowserSession(profile: profile, output: factoryOutput, outboundDescription: "p", diagnostics: SPIDiagnostics())
        let controller = session.openWindow(url: nil)
        defer { controller.window.close() }
        // Nothing listens on port 1, so the page fails and is written to the log.
        let text = try output {
            controller.openURL(URL(string: "http://user:\(Self.secret)@site.example/\(Self.secret)?token=\(Self.secret)")!)
            let deadline = Date().addingTimeInterval(10)
            while controller.failedURL == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        XCTAssertTrue(text.contains("[load-error]"), text)
        assertClean(text, "load error")
        let summary = controller.sanitizedDiagnosticsSummary()
        XCTAssertFalse(summary.contains("token="), summary)
        XCTAssertFalse(summary.contains("user:"), summary)
    }

    private func requestThroughSOCKS(port: Int) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0), on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 64)
        // Greeting without authentication, then CONNECT 192.0.2.1:80.
        for message: [UInt8] in [[5, 1, 0], [5, 1, 0, 1, 192, 0, 2, 1, 0, 80], Array("GET / HTTP/1.0\r\n\r\n".utf8)] {
            _ = write(descriptor, message, message.count)
            if read(descriptor, &buffer, buffer.count) <= 0 { return }
        }
    }
}

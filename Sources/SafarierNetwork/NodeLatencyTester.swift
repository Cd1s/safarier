import Foundation
import Darwin
import SafarierCore

public extension ProxyConnectionTester {
    /// Node tests use a shorter deadline than a saved proxy's full connection diagnostic.
    static let nodeTimeout: TimeInterval = 8
    typealias NodeTestUpdate = @Sendable (UUID, Result<ProxyConnectionResult, Error>) async -> Void
    typealias NodeBatchTest = @Sendable ([SubscriptionNode], @escaping NodeTestUpdate) async throws -> Void

    static func check(nodes: [SubscriptionNode], update: @escaping NodeTestUpdate) async throws {
        try await check(nodes: nodes, executableURL: SingboxProcessManager.defaultExecutableURL,
                        target: endpoint, certificate: nil, timeout: nodeTimeout, update: update)
    }

    /// More nodes are tested one batch after the other. curl itself runs at most 300 transfers at once.
    static let maximumParallelNodes = 256
    /// Each of these needs a process of its own.
    private static let maximumParallelBridges = 16

    /// One sing-box and one parallel curl process serve each batch. Results stream as each
    /// request completes; neither slow nodes nor curl's final exit status hide successful peers.
    static func check(
        nodes: [SubscriptionNode], executableURL: URL, target: URL, certificate: URL?, timeout: TimeInterval,
        stateDirectory: URL? = nil, batchSize: Int = maximumParallelNodes, update: @escaping NodeTestUpdate
    ) async throws {
        var seen = Set<UUID>()
        var valid: [SubscriptionNode] = []
        for node in nodes where seen.insert(node.id).inserted {
            try Task.checkCancellation()
            do { try node.validateForRuntime(); valid.append(node) }
            catch { await update(node.id, .failure(error)) }
        }
        guard !valid.isEmpty else { return }
        // Finder-launched apps can inherit a 256-file soft limit. Parallel sockets and response
        // files need more room; only raise this process's soft limit, preserving the hard limit.
        var limits = rlimit()
        if getrlimit(RLIMIT_NOFILE, &limits) == 0 {
            let desired = min(limits.rlim_max, rlim_t(max(1_024, min(valid.count, batchSize) * 4 + 64)))
            if limits.rlim_cur < desired {
                limits.rlim_cur = desired
                _ = setrlimit(RLIMIT_NOFILE, &limits)
            }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            let native = valid.filter { $0.type != .mieru }
            if !native.isEmpty {
                group.addTask {
                    for start in stride(from: 0, to: native.count, by: batchSize) {
                        try Task.checkCancellation()
                        try await checkBatch(nodes: Array(native[start..<min(start + batchSize, native.count)]),
                                             executableURL: executableURL, target: target,
                                             certificate: certificate, timeout: timeout,
                                             stateDirectory: stateDirectory, update: update)
                    }
                }
            }
            // Mieru uses its own executable, so it retains a dedicated bridge per node. Each worker takes every n-th node.
            let bridged = valid.filter { $0.type == .mieru }
            for worker in 0..<min(maximumParallelBridges, bridged.count) {
                group.addTask {
                    for index in stride(from: worker, to: bridged.count, by: maximumParallelBridges) {
                        let node = bridged[index]
                        do {
                            let result = try await check(node: node, executableURL: executableURL) { proxy, password in
                                try await check(proxy: proxy, password: password, target: target,
                                                certificate: certificate, timeout: timeout)
                            }
                            await update(node.id, .success(result))
                        } catch is CancellationError { throw CancellationError() }
                        catch { await update(node.id, .failure(error)) }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    /// Also used by injected executors in the manager's concurrency tests.
    static func checkConcurrently(nodes: [SubscriptionNode], using tester: @escaping NodeTest,
                                  update: @escaping NodeTestUpdate) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for node in nodes {
                group.addTask {
                    do { await update(node.id, .success(try await tester(node))) }
                    catch is CancellationError { throw CancellationError() }
                    catch { await update(node.id, .failure(error)) }
                }
            }
            try await group.waitForAll()
        }
    }

    private static func checkBatch(
        nodes: [SubscriptionNode], executableURL: URL, target: URL, certificate: URL?, timeout: TimeInterval,
        stateDirectory: URL?, update: @escaping NodeTestUpdate
    ) async throws {
        // One outbound that sing-box refuses would keep the whole batch from starting.
        let nodes = try await NodeOutboundCheck.runnable(nodes, executableURL: executableURL) { await update($0, .failure($1)) }
        guard !nodes.isEmpty else { return }
        let directory = (stateDirectory ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("safarier-node-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let manager = SingboxProcessManager(executableURL: executableURL, stateDirectory: directory)
        defer {
            manager.stopAll()
            try? FileManager.default.removeItem(at: directory)
        }
        let id = UUID()
        let password = UUID().uuidString
        let startup = Task.detached {
            try Task.checkCancellation()
            let port = try manager.port(for: id)
            let configuration = try nodeTestConfiguration(nodes: nodes, inboundPort: port, password: password)
            try manager.start(profileID: id, configuration: configuration)
            return try manager.waitUntilReady(profileID: id, timeout: 5)
        }
        let port = try await withTaskCancellationHandler {
            try await startup.value
        } onCancel: { startup.cancel() }
        try Task.checkCancellation()
        try await runParallel(nodes: nodes, port: port, password: password, target: target,
                              certificate: certificate, timeout: timeout, directory: directory, update: update)
    }

    /// The outbounds of all nodes, each tagged with its node's ID, and the node every outbound belongs to.
    static func nodeTestOutbounds(_ nodes: [SubscriptionNode]) -> (outbounds: [[String: SingboxJSONValue]], owners: [SubscriptionNode]) {
        var outbounds: [[String: SingboxJSONValue]] = []
        var owners: [SubscriptionNode] = []
        for node in nodes {
            let own = SingboxConfigBuilder.tagged(SingboxConfigBuilder.makeOutbound(node), carrier: SingboxConfigBuilder.makeCarrier(node),
                                                  tag: node.id.uuidString)
            outbounds += own
            owners += own.map { _ in node }
        }
        return (outbounds, owners)
    }

    /// A separate authenticated SOCKS user selects each outbound, allowing one listener without
    /// port allocation races. Unmatched traffic is rejected; there is no direct outbound.
    static func nodeTestConfiguration(nodes: [SubscriptionNode], inboundPort: Int, password: String) throws -> SingboxConfiguration {
        guard (1...65535).contains(inboundPort) else { throw SingboxConfigError.invalidInboundPort(inboundPort) }
        let outbounds = nodeTestOutbounds(nodes).outbounds
        var rules: [SingboxJSONValue] = []
        var users: [SingboxJSONValue] = []
        for node in nodes {
            try node.validateForRuntime()
            guard node.type != .mieru else { throw SingboxConfigError.mieruRequiresBridge }
            let key = node.id.uuidString
            users.append(.object(["username": .string(key), "password": .string(password)]))
            rules.append(.object(["auth_user": .array([.string(key)]),
                                  "action": .string("route"), "outbound": .string(key)]))
        }
        rules.append(.object(["action": .string("reject")]))
        return SingboxConfiguration(
            log: ["level": .string("error")],
            inbounds: [["type": .string("socks"), "tag": .string("node-tests"),
                        "listen": .string("127.0.0.1"), "listen_port": .number(inboundPort), "users": .array(users)]],
            outbounds: outbounds, route: ["rules": .array(rules)],
            dns: SingboxConfigBuilder.nodeDNS(for: outbounds)
        )
    }

    private static func runParallel(
        nodes: [SubscriptionNode], port: Int, password: String, target: URL, certificate: URL?,
        timeout: TimeInterval, directory: URL, update: @escaping NodeTestUpdate
    ) async throws {
        guard target.scheme == "https" else { throw ProxyConnectionError.invalidResponse }
        try Task.checkCancellation()
        let metricsURL = directory.appendingPathComponent("metrics")
        guard FileManager.default.createFile(atPath: metricsURL.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: metricsURL)
        let reader = try FileHandle(forReadingFrom: metricsURL)
        defer { try? output.close(); try? reader.close() }
        var config: [String] = []
        for node in nodes {
            let key = node.id.uuidString
            let local = ProxySettings(name: "Node test", kind: .socks5, host: "127.0.0.1", port: port, username: key)
            var entry = ProxyGeoResolver.curlConfig(url: target.absoluteString, proxy: local, password: password)
            entry += "silent\nfail\nproto = \"=https\"\nmax-filesize = 65536\n"
            entry += "max-time = \"\(max(0.1, timeout))\"\nconnect-timeout = \"\(min(5, max(0.1, timeout)))\"\n"
            let bodyURL = directory.appendingPathComponent(key)
            guard FileManager.default.createFile(atPath: bodyURL.path, contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            entry += "output = \"\(ProxyGeoResolver.curlEscape(bodyURL.path))\"\n"
            // stderr is unbuffered, so a fast node appears before the slowest one finishes.
            entry += "write-out = \"%{stderr}\(key)\\t%{exitcode}\\t%{http_code}\\t%{http_connect}\\t%{time_total}\\n\"\n"
            if let certificate { entry += "cacert = \"\(ProxyGeoResolver.curlEscape(certificate.path))\"\n" }
            config.append(entry)
        }
        let input = Pipe()
        defer { try? input.fileHandleForReading.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["-q", "--parallel", "--parallel-immediate", "--parallel-max", String(nodes.count), "-K", "-"]
        process.environment = ProxyGeoResolver.curlEnvironment
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = output
        try process.run()
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                let cleanupDeadline = Date().addingTimeInterval(2)
                while process.isRunning, Date() < cleanupDeadline { usleep(10_000) }
            }
        }
        guard ProxyGeoResolver.writeConfig(Data(config.joined(separator: "next\n").utf8), to: input.fileHandleForWriting) else {
            throw ProxyConnectionError.connection
        }
        var pending = Set(nodes.map(\.id))
        var buffer = Data()
        let deadline = Date().addingTimeInterval(timeout + 2)
        while true {
            try Task.checkCancellation()
            let running = process.isRunning
            buffer.append(try reader.readToEnd() ?? Data())
            while let newline = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[..<newline], as: UTF8.self)
                buffer.removeSubrange(...newline)
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count == 5, let key = UUID(uuidString: String(fields[0])),
                      let code = Int32(fields[1]), pending.remove(key) != nil else { continue }
                let result = Result {
                    try readResult(exitCode: code, metrics: fields.dropFirst(2).joined(separator: "\n"),
                                   bodyURL: directory.appendingPathComponent(key.uuidString))
                }
                await update(key, result)
            }
            if !running { break }
            guard Date() < deadline else { throw ProxyConnectionError.timeout }
            try await Task.sleep(for: .milliseconds(25))
        }
        // Foundation already reaps the child when isRunning becomes false. waitUntilExit()
        // can hang on a different thread after an async suspension, even after curl exits.
        for key in pending {
            await update(key, .failure(ProxyConnectionError.transfer(process.terminationStatus)))
        }
    }
}

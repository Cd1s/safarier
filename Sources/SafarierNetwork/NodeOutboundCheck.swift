import Foundation
import Darwin
import SafarierCore

/// sing-box refuses to start when a single outbound is wrong. This finds the wrong ones, so that the others can run.
enum NodeOutboundCheck {
    /// sing-box refused the outbound of one node.
    struct Rejection: Error, LocalizedError, Equatable {
        let detail: String
        var errorDescription: String? { L10n.text("sing-box 不接受这个节点：%@", detail) }
    }

    /// Returns the nodes that can run together and reports each of the others once.
    static func runnable(
        _ nodes: [SubscriptionNode], executableURL: URL, reject: (UUID, Error) async -> Void
    ) async throws -> [SubscriptionNode] {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw SingboxProcessError.executableNotFound(executableURL)
        }
        try SingboxProcessManager.clearQuarantine(of: executableURL, bundled: SingboxProcessManager.bundledExecutableURL())
        var remaining = nodes
        while !remaining.isEmpty {
            try Task.checkCancellation()
            let batch = ProxyConnectionTester.nodeTestOutbounds(remaining)
            let configuration = SingboxConfiguration(
                log: ["level": .string("error")], inbounds: [], outbounds: batch.outbounds, route: [:],
                dns: SingboxConfigBuilder.nodeDNS(for: batch.outbounds)
            )
            let data = try configuration.encoded()
            let message = try await Task.detached { try failureMessage(data, executableURL: executableURL) }.value
            // Without an index it is not the fault of one node. Starting the core reports such an error.
            guard let message, let (index, detail) = parse(message), batch.owners.indices.contains(index) else { return remaining }
            let node = batch.owners[index]
            remaining.removeAll { $0.id == node.id }
            await reject(node.id, Rejection(detail: redacted(detail, node: node)))
        }
        return []
    }

    /// `initialize outbound[3]: unsupported flow: x` or `decode config at stdin: outbounds[3].up: invalid format`.
    static func parse(_ message: String) -> (index: Int, detail: String)? {
        let plain = message.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        guard let marker = plain.range(of: #"outbounds?\[[0-9]{1,9}\]"#, options: .regularExpression),
              let index = Int(plain[marker].filter(\.isNumber)) else { return nil }
        let detail = plain[marker.upperBound...].prefix { !$0.isNewline }
            .trimmingCharacters(in: CharacterSet(charactersIn: ":. "))
        return (index, detail)
    }

    /// sing-box can quote the value it does not accept.
    static func redacted(_ detail: String, node: SubscriptionNode) -> String {
        let secrets = [node.password, node.uuid, node.username].compactMap { $0 }
            + ["auth", "obfs", "obfs-password", "private_key", "private_key_passphrase", "shadow-tls-password"].compactMap { node.parameters[$0] }
        var text = detail
        for secret in secrets.sorted(by: { $0.count > $1.count }) where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "***")
        }
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }

    /// `nil` when sing-box accepts the configuration. It goes through standard input, so no file holds the credentials.
    private static func failureMessage(_ configuration: Data, executableURL: URL) throws -> String? {
        let process = Process()
        let input = Pipe(), errors = Pipe()
        process.executableURL = executableURL
        process.arguments = ["check", "-c", "stdin"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let pid = process.processIdentifier
        let watchdog = DispatchWorkItem { if process.isRunning { kill(pid, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
        defer { watchdog.cancel() }
        _ = ProxyGeoResolver.writeConfig(configuration, to: input.fileHandleForWriting)
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? nil : String(decoding: output, as: UTF8.self)
    }
}

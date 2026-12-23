import Foundation
import Network

/// Minimal HTTP server and HTTP CONNECT proxy on 127.0.0.1 that records every request it receives.
final class RecordingServer: @unchecked Sendable {
    struct Request: Sendable {
        /// "proxy" when the request arrived inside a CONNECT tunnel.
        let via: String
        let target: String?
        let path: String
        let query: [String: String]
        let headers: [String: String]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "RecordingServer")
    private var recorded: [Request] = []
    /// Response body for a request (default `{}`), called on the server's queue.
    var reply: (Request) -> String = { _ in "{}" }
    /// Requests that are recorded and never answered, called on the server's queue.
    var holds: (Request) -> Bool = { _ in false }
    /// Status line and extra headers for a request (default a plain 200), called on the server's queue.
    var head: (Request) -> (status: String, headers: [String]) = { _ in ("200 OK", []) }

    /// `host: nil` listens on every interface (used for a target reached through a non-loopback address).
    init(host: String? = "127.0.0.1") throws {
        let parameters = NWParameters.tcp
        if let host { parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any) }
        listener = try NWListener(using: parameters)
    }

    var requests: [Request] { queue.sync { recorded } }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    /// Stops listening and closes every accepted connection, returning once the listener reports it is cancelled.
    func shutDown() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                for connection in connections { connection.cancel() }
                connections.removeAll()
                listener.stateUpdateHandler = { state in
                    if case .cancelled = state { continuation.resume() }
                }
                listener.cancel()
            }
        }
    }

    /// The first matching request among those after the first `after` recorded ones.
    @discardableResult
    func waitForRequest(timeout: TimeInterval, after: Int = 0, where matches: @escaping (Request) -> Bool) async throws -> Request {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = requests.dropFirst(after).first(where: matches) { return found }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let seen = requests.map { "\($0.via) \($0.target ?? "-") \($0.path)" }
        throw NSError(domain: "RecordingServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "no matching request within \(timeout)s; received: \(seen)"])
    }

    private var connections: [NWConnection] = []

    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        readHead(connection, buffer: Data(), tunnel: nil)
    }

    private func readHead(_ connection: NWConnection, buffer: Data, tunnel: String?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil { connection.cancel() } else { self.readHead(connection, buffer: buffer, tunnel: tunnel) }
                return
            }
            self.handle(String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection, tunnel: tunnel)
        }
    }

    private func handle(_ head: String, on connection: NWConnection, tunnel: String?) {
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ").map(String.init)
        guard requestLine.count >= 2 else { return connection.cancel() }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if requestLine[0] == "CONNECT" {
            connection.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in
                self?.readHead(connection, buffer: Data(), tunnel: requestLine[1])
            })
            return
        }
        let components = URLComponents(string: requestLine[1].hasPrefix("/") ? "http://local" + requestLine[1] : requestLine[1])
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let request = Request(via: tunnel == nil ? "direct" : "proxy", target: tunnel, path: components?.path ?? requestLine[1], query: query, headers: headers)
        recorded.append(request)
        if holds(request) { return }
        let body = Data(reply(request).utf8)
        let answer = self.head(request)
        let type = answer.headers.contains { $0.lowercased().hasPrefix("content-type:") } ? "" : "Content-Type: application/json\r\n"
        let extra = answer.headers.map { $0 + "\r\n" }.joined()
        let response = "HTTP/1.1 \(answer.status)\r\n\(type)Access-Control-Allow-Origin: *\r\n\(extra)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(response.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// HTTP request recorder on plain BSD sockets, for an address Network.framework listeners do not accept on.
final class SocketRecorder: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var paths: [String] = []
    private var accepted = 0

    /// TCP connections accepted so far, including ones that never sent an HTTP request (TLS handshakes).
    var acceptedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return accepted
    }

    init(host: String) throws {
        let listening = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        guard listening >= 0, inet_pton(AF_INET, host, &address.sin_addr) == 1 else { throw POSIXError(.EINVAL) }
        var reuse: Int32 = 1
        setsockopt(listening, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listening, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(listening, 16) == 0 else { close(listening); throw POSIXError(.EADDRNOTAVAIL) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listening, $0, &length) } }
        fd = listening
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.start()
    }

    func stop() { close(fd) }

    func received(from tag: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return paths.contains { $0.contains("from=\(tag)") }
    }

    func wait(timeout: TimeInterval, for tag: String) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if received(from: tag) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return false
    }

    private func acceptLoop() {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            lock.lock(); accepted += 1; lock.unlock()
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = recv(client, &buffer, buffer.count, 0)
            if count > 0, let line = String(decoding: buffer[0..<count], as: UTF8.self).split(separator: "\r\n").first {
                let parts = line.split(separator: " ")
                if parts.count >= 2 {
                    lock.lock(); paths.append(String(parts[1])); lock.unlock()
                }
            }
            let response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
            _ = response.withCString { send(client, $0, strlen($0), 0) }
            close(client)
        }
    }
}

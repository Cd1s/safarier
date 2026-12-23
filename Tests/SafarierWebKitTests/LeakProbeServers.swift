import CryptoKit
import Darwin
import Foundation
import Network
import Security

// Servers for ProxyLeakMatrixTests. The question they answer is always the same: did the proxy open this connection to
// the origin? For each one it opens, the proxy issues a ticket for the source port, and the origin takes the ticket when
// it accepts the connection. A connection without a ticket is a leak, even from a port the proxy used before.

struct LeakProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Thin wrappers around blocking BSD sockets.
enum LeakSocket {
    static let any = in_addr_t(0)
    static let loopback = in_addr_t(UInt32(0x7F00_0001).bigEndian)

    /// `host` is in network byte order.
    static func address(port: UInt16, host: in_addr_t) -> sockaddr_in {
        var value = sockaddr_in()
        value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        value.sin_family = sa_family_t(AF_INET)
        value.sin_port = port.bigEndian
        value.sin_addr = in_addr(s_addr: host)
        return value
    }

    static func open(_ type: Int32) throws -> Int32 {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else { throw LeakProbeError("socket: errno \(errno)") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    static func bound(_ type: Int32, port: UInt16 = 0, host: in_addr_t, listens: Bool = true) throws -> Int32 {
        let fd = try open(type)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var local = address(port: port, host: host)
        let status = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard status == 0, type != SOCK_STREAM || !listens || listen(fd, 128) == 0 else {
            let code = errno
            close(fd)
            throw LeakProbeError("bind \(port): errno \(code)")
        }
        return fd
    }

    static func localPort(_ fd: Int32) -> UInt16 {
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return UInt16(bigEndian: local.sin_port)
    }

    /// Everything the proxy dials lives on this machine. `willConnect` gets the source port before the first packet leaves,
    /// so the other end cannot see the connection earlier than the caller knows its port.
    static func connectLoopback(port: UInt16, willConnect: (UInt16) -> Void) -> Int32? {
        guard let fd = try? bound(SOCK_STREAM, host: loopback, listens: false) else { return nil }
        willConnect(localPort(fd))
        var remote = address(port: port, host: loopback)
        let status = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard status == 0 else { close(fd); return nil }
        return fd
    }

    static func read(_ fd: Int32, count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var filled = 0
        while filled < count {
            let received = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + filled, count - filled, 0) }
            guard received > 0 else { return nil }
            filled += received
        }
        return bytes
    }

    @discardableResult
    static func write(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let written = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + sent, bytes.count - sent, 0) }
            guard written > 0 else { return false }
            sent += written
        }
        return true
    }

    /// Waits until `fd` is readable; false on timeout, so loops can look at their stop flag.
    static func readable(_ fd: Int32, milliseconds: Int32 = 100) -> Bool {
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&item, 1, milliseconds) > 0
    }

    static func receiveDatagram(_ fd: Int32) -> (bytes: [UInt8], from: sockaddr_in)? {
        var bytes = [UInt8](repeating: 0, count: 65_536)
        var remote = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let received = bytes.withUnsafeMutableBytes { buffer in
            withUnsafeMutablePointer(to: &remote) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, buffer.baseAddress, buffer.count, 0, $0, &length) }
            }
        }
        guard received >= 0 else { return nil }
        return (Array(bytes[0..<received]), remote)
    }

    static func sendDatagram(_ fd: Int32, _ bytes: [UInt8], to remote: sockaddr_in) {
        var remote = remote
        _ = bytes.withUnsafeBytes { buffer in
            withUnsafePointer(to: &remote) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buffer.baseAddress, buffer.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// This machine's address on its network. Unlike 127.0.0.1 it gets no special treatment from the network stack.
    static func machineAddress() -> in_addr_t? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var item = list
        while let entry = item {
            item = entry.pointee.ifa_next
            guard let raw = entry.pointee.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET),
                  String(cString: entry.pointee.ifa_name).hasPrefix("en") else { continue }
            let host = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if host != 0 { return host }
        }
        return nil
    }

    static func text(_ host: in_addr_t) -> String {
        withUnsafeBytes(of: host) { $0.map { String($0) }.joined(separator: ".") }
    }

    static func thread(_ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.stackSize = 512 * 1024
        thread.start()
    }
}

/// SOCKS5 (CONNECT and UDP ASSOCIATE) and HTTP CONNECT on one loopback port. Every destination is dialled on this
/// machine, whatever its name, so names that do not exist anywhere work as long as the client leaves them to the proxy.
final class LeakProxy: @unchecked Sendable {
    struct Target: Sendable {
        let host: String
        let port: UInt16
    }

    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var stopped = false
    private var open: Set<Int32> = []
    private var targetList: [Target] = []
    /// Source port → the connection it was issued for.
    private var tickets: [UInt16: UUID] = [:]
    private var relayPorts: Set<UInt16> = []
    /// Descriptor of an open upstream connection → its ticket.
    private var issued: [Int32: (port: UInt16, id: UUID)] = [:]
    private var associations = 0
    private var relayed = 0
    private let finished = DispatchSemaphore(value: 0)

    init() throws {
        listener = try LeakSocket.bound(SOCK_STREAM, host: LeakSocket.loopback)
        port = LeakSocket.localPort(listener)
        LeakSocket.thread { [self] in acceptLoop() }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Destinations clients asked for.
    var targets: [Target] { locked { targetList } }
    /// True once for each connection the proxy opened from `port`.
    func takeTicket(_ port: UInt16) -> Bool { locked { tickets.removeValue(forKey: port) != nil } }
    /// Whether the proxy is relaying UDP from `port` right now.
    func isRelaying(_ port: UInt16) -> Bool { locked { relayPorts.contains(port) } }
    var udpAssociations: Int { locked { associations } }
    var relayedDatagrams: Int { locked { relayed } }

    /// Refuses new connections and drops the running ones, like a proxy process that died.
    func stop() {
        let wasStopped = locked { () -> Bool in
            defer { stopped = true }
            if !stopped { for fd in open { shutdown(fd, SHUT_RDWR) } }
            return stopped
        }
        if !wasStopped { _ = finished.wait(timeout: .now() + 5) }
    }

    private var isStopped: Bool { locked { stopped } }

    private func acceptLoop() {
        while !isStopped {
            guard LeakSocket.readable(listener) else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { continue }
            guard track(client) else { continue }
            LeakSocket.thread { [self] in serve(client) }
        }
        close(listener)
        finished.signal()
    }

    /// False when the proxy already stopped; the descriptor is closed then.
    private func track(_ fd: Int32) -> Bool {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let accepted = locked { () -> Bool in
            guard !stopped else { return false }
            open.insert(fd)
            return true
        }
        if !accepted { close(fd) }
        return accepted
    }

    private func release(_ fd: Int32) {
        let ticket = locked { () -> (port: UInt16, id: UUID)? in
            open.remove(fd)
            return issued.removeValue(forKey: fd)
        }
        close(fd)
        // Normally the origin took the ticket long ago. The short delay is for a connection it has not accepted yet.
        if let ticket {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [self] in discardTicket(ticket.port, ticket.id) }
        }
    }

    private func serve(_ client: Int32) {
        defer { release(client) }
        guard let first = LeakSocket.read(client, count: 1)?.first else { return }
        if first == 5 {
            serveSOCKS(client)
        } else {
            serveCONNECT(client, first: first)
        }
    }

    private func serveSOCKS(_ client: Int32) {
        guard let methods = LeakSocket.read(client, count: 1)?.first, LeakSocket.read(client, count: Int(methods)) != nil,
              LeakSocket.write(client, [5, 0]),
              let request = LeakSocket.read(client, count: 4) else { return }
        let host: String
        switch request[3] {
        case 1:
            guard let raw = LeakSocket.read(client, count: 4) else { return }
            host = raw.map(String.init).joined(separator: ".")
        case 3:
            guard let length = LeakSocket.read(client, count: 1)?.first, let raw = LeakSocket.read(client, count: Int(length)) else { return }
            host = String(decoding: raw, as: UTF8.self)
        case 4:
            guard let raw = LeakSocket.read(client, count: 16) else { return }
            host = "[" + raw.map { String($0, radix: 16) }.joined(separator: ":") + "]"
        default:
            return
        }
        guard let rawPort = LeakSocket.read(client, count: 2) else { return }
        let port = UInt16(rawPort[0]) << 8 | UInt16(rawPort[1])
        if request[1] == 3 { return associate(client) }
        guard request[1] == 1, let upstream = dial(Target(host: host, port: port)) else {
            LeakSocket.write(client, [5, 5, 0, 1, 0, 0, 0, 0, 0, 0])
            return
        }
        LeakSocket.write(client, [5, 0, 0, 1, 127, 0, 0, 1, 0, 0])
        relay(client, upstream)
    }

    private func serveCONNECT(_ client: Int32, first: UInt8) {
        var head = [first]
        while !head.suffix(4).elementsEqual([13, 10, 13, 10]) {
            guard head.count < 16_384, let next = LeakSocket.read(client, count: 1) else { return }
            head += next
        }
        let line = String(decoding: head, as: UTF8.self).split(separator: "\r\n").first?.split(separator: " ") ?? []
        guard line.count >= 2, line[0] == "CONNECT", let colon = line[1].lastIndex(of: ":"),
              let port = UInt16(line[1][line[1].index(after: colon)...]),
              let upstream = dial(Target(host: String(line[1][..<colon]), port: port)) else {
            LeakSocket.write(client, Array("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8))
            return
        }
        LeakSocket.write(client, Array("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        relay(client, upstream)
    }

    private func dial(_ target: Target) -> Int32? {
        locked { targetList.append(target) }
        let id = UUID()
        var source: UInt16 = 0
        let upstream = LeakSocket.connectLoopback(port: target.port) { port in
            source = port
            locked { tickets[port] = id }
        }
        guard let upstream else { discardTicket(source, id); return nil }
        guard track(upstream) else { return nil }
        locked { issued[upstream] = (source, id) }
        return upstream
    }

    private func discardTicket(_ port: UInt16, _ id: UUID) {
        locked { () -> Void in if tickets[port] == id { tickets[port] = nil } }
    }

    private func relay(_ client: Int32, _ upstream: Int32) {
        let back = DispatchSemaphore(value: 0)
        LeakSocket.thread {
            Self.pump(from: upstream, to: client)
            back.signal()
        }
        Self.pump(from: client, to: upstream)
        back.wait()
        release(upstream)
    }

    private static func pump(from source: Int32, to destination: Int32) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = recv(source, &buffer, buffer.count, 0)
            guard count > 0, LeakSocket.write(destination, Array(buffer[0..<count])) else { break }
        }
        shutdown(destination, SHUT_WR)
    }

    /// One UDP relay per association. It lives as long as the control connection.
    private func associate(_ client: Int32) {
        guard let inbound = try? LeakSocket.bound(SOCK_DGRAM, host: LeakSocket.loopback),
              let outbound = try? LeakSocket.bound(SOCK_DGRAM, host: LeakSocket.loopback) else { return }
        let relayPort = LeakSocket.localPort(inbound)
        let source = LeakSocket.localPort(outbound)
        defer {
            _ = locked { relayPorts.remove(source) }
            close(inbound)
            close(outbound)
        }
        locked {
            associations += 1
            relayPorts.insert(source)
        }
        LeakSocket.write(client, [5, 0, 0, 1, 127, 0, 0, 1, UInt8(relayPort >> 8), UInt8(relayPort & 0xFF)])
        var peer: sockaddr_in?
        while !isStopped {
            // The client sends nothing on the control connection; readable means it closed it.
            if LeakSocket.readable(client, milliseconds: 0) { return }
            if LeakSocket.readable(inbound, milliseconds: 20), let packet = LeakSocket.receiveDatagram(inbound), packet.bytes.count > 10 {
                peer = packet.from
                let bytes = packet.bytes
                let hostEnd: Int
                switch bytes[3] {
                case 1: hostEnd = 8
                case 3: hostEnd = 5 + Int(bytes[4])
                default: hostEnd = 20
                }
                guard bytes.count >= hostEnd + 2 else { continue }
                let port = UInt16(bytes[hostEnd]) << 8 | UInt16(bytes[hostEnd + 1])
                locked { relayed += 1 }
                LeakSocket.sendDatagram(outbound, Array(bytes[(hostEnd + 2)...]), to: LeakSocket.address(port: port, host: LeakSocket.loopback))
            }
            if LeakSocket.readable(outbound, milliseconds: 0), let packet = LeakSocket.receiveDatagram(outbound), let peer {
                let port = UInt16(bigEndian: packet.from.sin_port)
                var reply: [UInt8] = [0, 0, 0, 1, 127, 0, 0, 1, UInt8(port >> 8), UInt8(port & 0xFF)]
                reply.append(contentsOf: packet.bytes)
                LeakSocket.sendDatagram(inbound, reply, to: peer)
            }
        }
    }
}

/// Records UDP packets on one port and answers STUN binding requests, so ICE behaves as with a real STUN server.
final class LeakDatagramRecorder: @unchecked Sendable {
    struct Datagram: Sendable {
        let proxied: Bool
        let isSTUN: Bool
    }

    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var stopped = false
    private var received: [Datagram] = []
    private let isProxied: @Sendable (UInt16) -> Bool

    init(isProxied: @escaping @Sendable (UInt16) -> Bool) throws {
        self.isProxied = isProxied
        fd = try LeakSocket.bound(SOCK_DGRAM, host: LeakSocket.any)
        port = LeakSocket.localPort(fd)
        LeakSocket.thread { [self] in loop() }
    }

    var datagrams: [Datagram] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private func loop() {
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { break }
            guard LeakSocket.readable(fd), let packet = LeakSocket.receiveDatagram(fd) else { continue }
            let bytes = packet.bytes
            let isSTUN = bytes.count >= 20 && bytes[4..<8].elementsEqual([0x21, 0x12, 0xA4, 0x42])
            let proxied = isProxied(UInt16(bigEndian: packet.from.sin_port))
            lock.lock()
            received.append(Datagram(proxied: proxied, isSTUN: isSTUN))
            lock.unlock()
            if isSTUN, bytes[0] == 0, bytes[1] == 1 {
                // XOR-MAPPED-ADDRESS with the address the packet came from.
                let port = UInt16(bigEndian: packet.from.sin_port) ^ 0x2112
                let host = UInt32(bigEndian: packet.from.sin_addr.s_addr) ^ 0x2112_A442
                var reply: [UInt8] = [1, 1, 0, 12]
                reply.append(contentsOf: bytes[4..<20])
                reply.append(contentsOf: [0, 0x20, 0, 8, 0, 1, UInt8(port >> 8), UInt8(port & 0xFF)] as [UInt8])
                withUnsafeBytes(of: host.bigEndian) { reply.append(contentsOf: $0) }
                LeakSocket.sendDatagram(fd, reply, to: packet.from)
            }
        }
        close(fd)
    }
}

/// A name server for test domains, reached through /etc/resolver. It makes the names used by the matrix resolvable for
/// everything on this machine, so a lookup or a connection that skips the proxy succeeds and is recorded instead of
/// failing quietly. Writing to /etc/resolver needs root: this works on GitHub runners, where sudo asks for no password.
final class LeakNameServer: @unchecked Sendable {
    static let domains = ["safarier-leak.test", "safarier-other.test"]

    let port: UInt16
    private let answer: in_addr_t
    private let fd: Int32
    private let lock = NSLock()
    private var stopped = false
    private var names: [String] = []

    /// One server per test process, answering with this machine's address. nil when the resolver cannot be installed here.
    /// The files stay behind; the runner is thrown away after the job.
    static let shared = install(answer: LeakSocket.machineAddress() ?? LeakSocket.loopback)

    private static func install(answer: in_addr_t) -> LeakNameServer? {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
              let server = try? LeakNameServer(answer: answer) else { return nil }
        let script = domains.map {
            "printf 'nameserver 127.0.0.1\\nport \(server.port)\\ntimeout 2\\n' > /etc/resolver/\($0)"
        }.joined(separator: " && ")
        guard sudo("mkdir -p /etc/resolver && " + script) else { server.stop(); return nil }
        // configd needs a moment to pick up the files. A new name every time, because failures are cached.
        for attempt in 0..<60 {
            if lookup("ready\(attempt).\(domains[1])"), lookup("ready\(attempt).\(domains[0])") { return server }
            Thread.sleep(forTimeInterval: 0.25)
        }
        server.stop()
        return nil
    }

    static func lookup(_ name: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        defer { if let result { freeaddrinfo(result) } }
        return getaddrinfo(name, nil, &hints, &result) == 0
    }

    private static func sudo(_ script: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", "/bin/sh", "-c", script]
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private init(answer: in_addr_t) throws {
        self.answer = answer
        fd = try LeakSocket.bound(SOCK_DGRAM, host: LeakSocket.loopback)
        port = LeakSocket.localPort(fd)
        LeakSocket.thread { [self] in loop() }
    }

    /// Every name this machine tried to resolve, in lower case.
    var lookups: [String] {
        lock.lock()
        defer { lock.unlock() }
        return names
    }

    private func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private func loop() {
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { break }
            guard LeakSocket.readable(fd), let packet = LeakSocket.receiveDatagram(fd), let reply = respond(to: packet.bytes) else { continue }
            LeakSocket.sendDatagram(fd, reply, to: packet.from)
        }
        close(fd)
    }

    private func respond(to query: [UInt8]) -> [UInt8]? {
        guard query.count > 16 else { return nil }
        var labels: [String] = []
        var index = 12
        while index < query.count, query[index] != 0 {
            let end = index + 1 + Int(query[index])
            guard end < query.count else { return nil }
            labels.append(String(decoding: query[(index + 1)..<end], as: UTF8.self))
            index = end
        }
        guard index + 5 <= query.count else { return nil }
        lock.lock()
        names.append(labels.joined(separator: ".").lowercased())
        lock.unlock()
        let question = Array(query[12..<(index + 5)])
        let isAddress = query[index + 1] == 0 && query[index + 2] == 1
        let answers: UInt8 = isAddress ? 1 : 0
        var reply: [UInt8] = Array(query[0..<2])
        reply.append(contentsOf: [0x85, 0x80, 0, 1, 0, answers, 0, 0, 0, 0] as [UInt8])
        reply.append(contentsOf: question)
        if isAddress {
            reply.append(contentsOf: [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4] as [UInt8])
            withUnsafeBytes(of: answer) { reply.append(contentsOf: $0) }
        }
        return reply
    }
}

/// HTTP/1.1 and HTTPS origin on every interface of this machine. It records every connection and the path of every
/// request, and whether the proxy opened the connection. Channels that connect without sending a request get a port of
/// their own.
final class LeakOrigin: @unchecked Sendable {
    struct Hit: Sendable {
        /// Last path component without its extension.
        let tag: String
        let proxied: Bool
        /// User-Agent, to tell which program asked.
        var agent = ""
    }

    struct Reply: Sendable {
        var type = "text/plain"
        var status = "200 OK"
        var headers: [String] = []
        var body = Data()
    }

    let httpPort: UInt16
    let tlsPort: UInt16
    /// Ports that only record who connects, by channel.
    let barePorts: [String: UInt16]
    let certificate: LeakCertificate.Made
    private let queue: DispatchQueue
    private let listeners: [NWListener]
    private let state: State

    private final class State: @unchecked Sendable {
        var hits: [Hit] = []
        var direct = 0
        var openings: [String: Data] = [:]
        var connections: [NWConnection] = []
        var routes: [String: Reply] = [:]
        let takeTicket: @Sendable (UInt16) -> Bool

        init(takeTicket: @escaping @Sendable (UInt16) -> Bool) { self.takeTicket = takeTicket }
    }

    /// `identity` gets the HTTP port, because the certificate names URLs on it. `bare` lists the channels that get a port
    /// of their own; nil means any free port.
    init(
        bare: [String: UInt16?], takeTicket: @escaping @Sendable (UInt16) -> Bool,
        identity: (UInt16) throws -> LeakCertificate.Made
    ) async throws {
        let queue = DispatchQueue(label: "LeakOrigin")
        let state = State(takeTicket: takeTicket)
        let plain = NWParameters.tcp
        let http = try NWListener(using: plain)
        httpPort = try await Self.start(http, on: queue, state: state)
        let certificate = try identity(httpPort)
        self.certificate = certificate
        guard let local = sec_identity_create(certificate.identity) else { throw LeakProbeError("sec_identity_create") }
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, local)
        let secure = try NWListener(using: NWParameters(tls: options))
        tlsPort = try await Self.start(secure, on: queue, state: state)
        var listeners = [http, secure]
        var ports: [String: UInt16] = [:]
        for (tag, wanted) in bare {
            let parameters = NWParameters.tcp
            // Labs that need a fixed port run one after another, and the last one may still be closing.
            parameters.allowLocalEndpointReuse = wanted != nil
            let listener = try NWListener(using: parameters, on: wanted.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any)
            ports[tag] = try await Self.start(listener, on: queue, state: state, bareTag: tag)
            listeners.append(listener)
        }
        barePorts = ports
        self.listeners = listeners
        self.queue = queue
        self.state = state
        queue.sync { state.routes["/r/aia.cer"] = Reply(type: "application/pkix-cert", body: certificate.issuer) }
    }

    var hits: [Hit] { queue.sync { state.hits } }
    /// TCP connections the proxy did not open, whether or not they sent a request.
    var directConnections: Int { queue.sync { state.direct } }
    /// The first bytes received on a channel's own port.
    func opening(_ tag: String) -> Data? { queue.sync { state.openings[tag] } }

    func route(_ path: String, _ reply: Reply) { queue.sync { state.routes[path] = reply } }

    func stop() {
        for listener in listeners { listener.cancel() }
        queue.sync {
            for connection in state.connections { connection.cancel() }
            state.connections.removeAll()
        }
    }

    private static func start(_ listener: NWListener, on queue: DispatchQueue, state: State, bareTag: String? = nil) async throws -> UInt16 {
        listener.newConnectionHandler = { connection in
            var proxied = false
            if case .hostPort(_, let port) = connection.endpoint { proxied = state.takeTicket(port.rawValue) }
            if !proxied { state.direct += 1 }
            state.connections.append(connection)
            connection.start(queue: queue)
            if let bareTag {
                state.hits.append(Hit(tag: bareTag, proxied: proxied))
                connection.receive(minimumIncompleteLength: 8, maximumLength: 4_096) { data, _, _, _ in
                    if let data, state.openings[bareTag] == nil { state.openings[bareTag] = data }
                }
            } else {
                readHead(connection, buffer: Data(), proxied: proxied, state: state)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak listener] update in
                switch update {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    continuation.resume(returning: listener?.port?.rawValue ?? 0)
                case .failed(let error), .waiting(let error):
                    listener?.stateUpdateHandler = nil
                    listener?.cancel()
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private static func readHead(_ connection: NWConnection, buffer: Data, proxied: Bool, state: State) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                respond(String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection, proxied: proxied, state: state)
            } else if done || error != nil || buffer.count > 65_536 {
                connection.cancel()
            } else {
                readHead(connection, buffer: buffer, proxied: proxied, state: state)
            }
        }
    }

    private static func respond(_ head: String, on connection: NWConnection, proxied: Bool, state: State) {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ").map(String.init)
        guard request.count >= 2 else { return connection.cancel() }
        let path = request[1].components(separatedBy: "?")[0]
        let agent = lines.first { $0.lowercased().hasPrefix("user-agent:") }?.dropFirst("user-agent:".count).trimmingCharacters(in: .whitespaces) ?? ""
        state.hits.append(Hit(tag: ((path as NSString).lastPathComponent as NSString).deletingPathExtension, proxied: proxied, agent: agent))
        if let line = lines.first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") }) {
            let key = line.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces)
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            connection.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in })
            return
        }
        let reply = state.routes[path] ?? Reply(type: contentType(of: path), body: Data("ok".utf8))
        var headers = [
            "HTTP/1.1 \(reply.status)", "Content-Type: \(reply.type)", "Content-Length: \(reply.body.count)", "Connection: close",
            "Cache-Control: no-store", "Access-Control-Allow-Origin: *", "Access-Control-Allow-Headers: *",
        ]
        headers += reply.headers
        connection.send(content: Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8) + reply.body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func contentType(of path: String) -> String {
        switch (path as NSString).pathExtension {
        case "js": return "text/javascript"
        case "css": return "text/css"
        case "html": return "text/html"
        case "png": return "image/png"
        case "woff2": return "font/woff2"
        case "mp4": return "video/mp4"
        case "mp3": return "audio/mpeg"
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "ts": return "video/mp2t"
        case "vtt": return "text/vtt"
        case "pdf": return "application/pdf"
        case "json": return "application/json"
        case "es": return "text/event-stream"
        case "bin": return "application/octet-stream"
        default: return "text/plain"
        }
    }
}

/// A throwaway certificate authority and a server certificate that points at an issuer URL and an OCSP responder.
enum LeakCertificate {
    struct Made {
        let identity: SecIdentity
        /// The authority's certificate, DER.
        let issuer: Data
    }

    static func make(names: [String], issuerURL: String, ocspURL: String) throws -> Made {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("leak-certificate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let extensions = """
        basicConstraints=CA:FALSE
        keyUsage=digitalSignature,keyEncipherment
        extendedKeyUsage=serverAuth
        subjectAltName=\(names.map { "DNS:\($0)" }.joined(separator: ","))
        authorityInfoAccess=caIssuers;URI:\(issuerURL),OCSP;URI:\(ocspURL)
        """
        try Data((extensions + "\n").utf8).write(to: directory.appendingPathComponent("leaf.cnf"))
        for arguments in [
            ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-out", "ca.pem", "-days", "30", "-subj", "/CN=Safarier Leak Test CA"],
            ["x509", "-in", "ca.pem", "-outform", "der", "-out", "ca.der"],
            ["req", "-newkey", "rsa:2048", "-nodes", "-keyout", "leaf.key", "-out", "leaf.csr", "-subj", "/CN=Safarier Leak Test"],
            ["x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial", "-days", "30", "-extfile", "leaf.cnf", "-out", "leaf.pem"],
            ["pkcs12", "-export", "-inkey", "leaf.key", "-in", "leaf.pem", "-out", "leaf.p12", "-passout", "pass:leak"],
        ] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = directory
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw LeakProbeError("openssl \(arguments[0]) failed") }
        }
        var options: [String: Any] = [kSecImportExportPassphrase as String: "leak"]
        // Never touches the user's keychain.
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: directory.appendingPathComponent("leaf.p12")) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first, let value = first[kSecImportItemIdentity as String] else {
            throw LeakProbeError("SecPKCS12Import: \(status)")
        }
        return Made(identity: value as! SecIdentity, issuer: try Data(contentsOf: directory.appendingPathComponent("ca.der")))
    }
}

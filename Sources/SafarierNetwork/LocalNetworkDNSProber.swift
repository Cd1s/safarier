import Foundation
import Darwin

/// 候选 DNS 探活结果。
public struct LocalNetworkDNSSelection: Equatable, Sendable {
    /// 最终写入 sing-box 的唯一生效 DNS。
    public let server: String
    /// 是否由 ≤250ms UDP 探活真实确认响应；false 表示全部候选超时后的 Fail-Closed 首项兜底。
    public let probed: Bool
    /// 参与本轮排序与探活的去重合法候选 DNS 列表。
    public let candidates: [String]

    public init(server: String, probed: Bool, candidates: [String]) {
        self.server = server
        self.probed = probed
        self.candidates = candidates
    }
}

/// 绑定指定物理网卡的 DNS 可达性探活闭包，便于离线单测注入。
public typealias DNSReachabilityProbe = @Sendable (_ server: String, _ interfaceName: String, _ timeout: TimeInterval) -> Bool

/// Runner 启动 sing-box 前对候选 DNS 执行绑定目标网卡（`IP_BOUND_IF` / `IPV6_BOUND_IF`）的快速 UDP 探活。
public enum LocalNetworkDNSProber {
    public static let defaultProbeTimeout: TimeInterval = 0.25
    public static let minProbeTimeout: TimeInterval = 0.01
    public static let maxProbeTimeout: TimeInterval = 60.0

    /// 按候选列表优先级逐个探活，选中首个真实响应者立即短路返回；
    /// 若全部候选在超时窗口内均未响应，则回退选用候选列表首项并标记 `probed == false`（不破坏 `bind_interface` Fail-Closed）。
    public static func selectActiveDNS(
        candidates: [String],
        interfaceName: String,
        timeout: TimeInterval = defaultProbeTimeout,
        probe: DNSReachabilityProbe = { server, interfaceName, timeout in
            LocalNetworkDNSProber.probeUDP(server: server, interfaceName: interfaceName, timeout: timeout)
        }
    ) throws -> LocalNetworkDNSSelection {
        let trimmedInterface = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInterface.isEmpty else {
            throw LocalNetworkDirectError.invalidInterfaceName(interfaceName)
        }

        let valid = LocalNetworkInterfaceResolver.deduplicatedDirectDNSServers(candidates)
        guard let firstCandidate = valid.first else {
            throw LocalNetworkDirectError.noUsableDNSServer
        }

        let effectiveTimeout = clampedTimeout(timeout)
        for candidate in valid {
            if probe(candidate, trimmedInterface, effectiveTimeout) {
                return LocalNetworkDNSSelection(server: candidate, probed: true, candidates: valid)
            }
        }
        return LocalNetworkDNSSelection(server: firstCandidate, probed: false, candidates: valid)
    }

    /// 将任意超时安全钳制到有限区间，防止 `.nan` / `.infinity` / 极大值在纳秒换算中触发陷阱或溢出。
    static func clampedTimeout(_ raw: TimeInterval) -> TimeInterval {
        guard raw.isFinite else { return defaultProbeTimeout }
        return min(maxProbeTimeout, max(minProbeTimeout, raw))
    }

    /// 构造 17 字节最小标准 RFC 1035 根域 NS 查询（不暴露任何业务域名，标准递归/转发 DNS 均响应）。
    static func buildRootNSQuery(transactionID: UInt16) -> [UInt8] {
        [
            UInt8(transactionID >> 8), UInt8(transactionID & 0xFF),
            0x01, 0x00, // Standard query, RD=1
            0x00, 0x01, // QDCOUNT = 1
            0x00, 0x00, // ANCOUNT = 0
            0x00, 0x00, // NSCOUNT = 0
            0x00, 0x00, // ARCOUNT = 0
            0x00,       // QNAME = "." (root)
            0x00, 0x02, // QTYPE = NS
            0x00, 0x01, // QCLASS = IN
        ]
    }

    /// 校验 DNS 响应头部：
    /// - `valid`：事务 ID 一致、QR=1 且 RCODE 为 NOERROR(0) 或 NXDOMAIN(3)
    /// - `rejected`：事务 ID 一致、QR=1 但 RCODE 为 SERVFAIL/REFUSED 等错误（立即短路切下一候选，不空等 250ms）
    /// - `ignored`：长度不足、非响应包或事务 ID 不匹配（忽略并继续等待剩余窗口）
    enum ResponseVerdict: Equatable {
        case valid
        case rejected
        case ignored
    }

    static func classifyDNSResponse(_ packet: [UInt8], expectedTransactionID: UInt16) -> ResponseVerdict {
        guard packet.count >= 12 else { return .ignored }
        let txid = (UInt16(packet[0]) << 8) | UInt16(packet[1])
        guard txid == expectedTransactionID else { return .ignored }
        let flags = (UInt16(packet[2]) << 8) | UInt16(packet[3])
        let isResponse = (flags & 0x8000) != 0
        guard isResponse else { return .ignored }
        let rcode = flags & 0x000F
        return (rcode == 0 || rcode == 3) ? .valid : .rejected
    }

    static func isValidDNSResponse(_ packet: [UInt8], expectedTransactionID: UInt16) -> Bool {
        classifyDNSResponse(packet, expectedTransactionID: expectedTransactionID) == .valid
    }

    /// 通过 `IP_BOUND_IF` / `IPV6_BOUND_IF` 将 UDP 套接字严格绑定到目标物理网卡，向 `server:53` 发包探活。
    public static func probeUDP(
        server: String,
        interfaceName: String,
        timeout: TimeInterval = defaultProbeTimeout
    ) -> Bool {
        let trimmedServer = server.trimmingCharacters(in: .whitespacesAndNewlines).withoutIPv6Brackets
        let trimmedInterface = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedServer.isEmpty, !trimmedInterface.isEmpty else { return false }

        let ifIndex = if_nametoindex(trimmedInterface)
        guard ifIndex != 0 else { return false }

        var addr4 = in_addr()
        if inet_pton(AF_INET, trimmedServer, &addr4) == 1 {
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = in_port_t(UInt16(53).bigEndian)
            dest.sin_addr = addr4
            return withBoundUDPSocket(family: AF_INET, level: IPPROTO_IP, option: IP_BOUND_IF, ifIndex: ifIndex, destination: &dest) { fd in
                exchangeQuery(on: fd, timeout: timeout)
            }
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, trimmedServer, &addr6) == 1 {
            var dest = sockaddr_in6()
            dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            dest.sin6_family = sa_family_t(AF_INET6)
            dest.sin6_port = in_port_t(UInt16(53).bigEndian)
            dest.sin6_addr = addr6
            return withBoundUDPSocket(family: AF_INET6, level: IPPROTO_IPV6, option: IPV6_BOUND_IF, ifIndex: ifIndex, destination: &dest) { fd in
                exchangeQuery(on: fd, timeout: timeout)
            }
        }

        return false
    }

    private static func withBoundUDPSocket<Address>(
        family: Int32,
        level: Int32,
        option: Int32,
        ifIndex: UInt32,
        destination: inout Address,
        body: (Int32) -> Bool
    ) -> Bool {
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var boundIndex = ifIndex
        guard setsockopt(fd, level, option, &boundIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return false
        }
        let connected = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<Address>.size)) == 0
            }
        }
        guard connected else { return false }
        return body(fd)
    }

    private static func exchangeQuery(on fd: Int32, timeout: TimeInterval) -> Bool {
        let txid = UInt16.random(in: 1...UInt16.max)
        let query = buildRootNSQuery(transactionID: txid)
        let sent = query.withUnsafeBytes { ptr in
            send(fd, ptr.baseAddress, ptr.count, 0)
        }
        guard sent == query.count else { return false }

        let safeTimeoutMs = UInt64((clampedTimeout(timeout) * 1000.0).rounded(.up))
        let timeoutNs = safeTimeoutMs * 1_000_000
        let nowStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let (deadline, overflow) = nowStart.addingReportingOverflow(timeoutNs)
        let effectiveDeadline = overflow ? UInt64.max : deadline
        var buffer = [UInt8](repeating: 0, count: 512)

        while true {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard now < effectiveDeadline else { return false }
            let remainingMs = Int32(min(UInt64(Int32.max), (effectiveDeadline - now + 999_999) / 1_000_000))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, max(1, remainingMs))
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 { return false }
            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { return false }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                // 使用 MSG_DONTWAIT 防止内核因校验和丢包导致 poll 假唤醒后阻塞突破 250ms 超时。
                let received = buffer.withUnsafeMutableBytes { ptr in
                    recv(fd, ptr.baseAddress, ptr.count, MSG_DONTWAIT)
                }
                if received < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                    return false
                }
                if received == 0 { return false }
                switch classifyDNSResponse(Array(buffer.prefix(received)), expectedTransactionID: txid) {
                case .valid:
                    return true
                case .rejected:
                    return false
                case .ignored:
                    continue
                }
            }
        }
    }
}

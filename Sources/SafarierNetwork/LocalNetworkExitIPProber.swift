import Foundation
import Darwin

/// 绑定指定物理网卡探测到的公网出口 IP 结果。
public struct LocalNetworkExitIPResult: Equatable, Sendable {
    public let exitIP: String
    public let sourceHost: String

    public init(exitIP: String, sourceHost: String) {
        self.exitIP = exitIP
        self.sourceHost = sourceHost
    }
}

/// 不启动 `sing-box`、直接通过 `IP_BOUND_IF` / `IPV6_BOUND_IF` 绑定物理网卡探测该网卡真实公网出口 IPv4。
///
/// 之所以不走系统 `URLSession` 或 `curl --interface`：
/// 当本机开启 Clash TUN / 系统代理时，系统 DNS 会返回 Fake-IP（`198.18.0.0/15`），且默认路由指向虚拟网卡。
/// 本探测器先经目标物理网卡直连 DNS 发起标准 UDP `A` 记录查询并剔除非公网地址，再创建绑定 `IP_BOUND_IF` 的非阻塞 TCP 套接字直连回显端点，
/// 从而确保在宿主机开启代理/TUN 时仍毫秒级拿到该物理网卡的真实公网出口 IP。
public enum LocalNetworkExitIPProber {
    public enum ResponseFormat: Equatable, Sendable {
        case jsonIP
        case plainText
        case cloudflareTrace
    }

    public struct Endpoint: Equatable, Sendable {
        public let host: String
        public let path: String
        public let port: UInt16
        public let format: ResponseFormat

        public init(host: String, path: String, port: UInt16 = 80, format: ResponseFormat) {
            self.host = host
            self.path = path
            self.port = port
            self.format = format
        }
    }

    /// 国际通用优先顺序（与 `ProxyGeoResolver` / `ProxyConnectionTester` 一致，避免海外用户首跳绕路）。
    public static let internationalEndpoints: [Endpoint] = [
        Endpoint(host: "api.ip.sb", path: "/ip", format: .plainText),
        Endpoint(host: "www.cloudflare.com", path: "/cdn-cgi/trace", format: .cloudflareTrace),
        Endpoint(host: "myip.ipip.net", path: "/ip", format: .jsonIP),
    ]

    /// 中国大陆直连优先顺序（本地运营商直连低延迟，失败自动回退国际端点）。
    public static let mainlandChinaEndpoints: [Endpoint] = [
        Endpoint(host: "myip.ipip.net", path: "/ip", format: .jsonIP),
        Endpoint(host: "api.ip.sb", path: "/ip", format: .plainText),
        Endpoint(host: "www.cloudflare.com", path: "/cdn-cgi/trace", format: .cloudflareTrace),
    ]

    private static let mainlandChinaTimeZones: Set<String> = [
        "Asia/Shanghai", "Asia/Chongqing", "Asia/Harbin", "Asia/Urumqi",
    ]

    /// 按系统区域或时区选择最优探测顺序：海外优先 `api.ip.sb` / Cloudflare，中国大陆优先 `myip.ipip.net`。
    public static func preferredEndpoints(
        regionCode: String? = Locale.current.region?.identifier,
        timeZoneIdentifier: String = TimeZone.current.identifier
    ) -> [Endpoint] {
        if regionCode?.uppercased() == "CN" || mainlandChinaTimeZones.contains(timeZoneIdentifier) {
            return mainlandChinaEndpoints
        }
        return internationalEndpoints
    }

    public static var defaultEndpoints: [Endpoint] {
        preferredEndpoints()
    }

    public static let defaultDNSTimeout: TimeInterval = 0.6
    public static let defaultEndpointTimeout: TimeInterval = 2.0
    public static let minTimeout: TimeInterval = 0.05
    public static let maxTimeout: TimeInterval = 15.0
    private static let maxHTTPResponseBytes = 16 * 1024

    /// 经指定物理网卡和直连 DNS 查询域名的真实公网 IPv4（A 记录），便于离线单测注入。
    public typealias DNSARecordLookup = @Sendable (
        _ host: String,
        _ dnsServer: String,
        _ interfaceName: String,
        _ timeout: TimeInterval
    ) -> [String]

    /// 经指定物理网卡直连目标 IPv4:port 执行 HTTP GET 并返回完整原始响应文本，便于离线单测注入。
    public typealias BoundHTTPFetch = @Sendable (
        _ ipAddress: String,
        _ port: UInt16,
        _ host: String,
        _ path: String,
        _ interfaceName: String,
        _ timeout: TimeInterval
    ) -> String?

    /// 探测在线物理网卡的真实公网出口 IPv4；任一端点成功即立即返回，离线/虚拟网卡/全失败返回 `nil`。
    public static func probe(
        for service: NetworkServiceState,
        endpoints: [Endpoint] = defaultEndpoints,
        dnsTimeout: TimeInterval = defaultDNSTimeout,
        endpointTimeout: TimeInterval = defaultEndpointTimeout,
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled },
        dnsLookup: DNSARecordLookup? = nil,
        httpFetch: BoundHTTPFetch? = nil
    ) -> LocalNetworkExitIPResult? {
        let interfaceName = service.interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard service.isOnline,
              !service.isInactive,
              !interfaceName.isEmpty,
              !LocalNetworkInterfaceResolver.isVirtualInterface(interfaceName) else {
            return nil
        }

        let dnsCandidates = LocalNetworkInterfaceResolver.candidateDNSServers(for: service)
        guard !dnsCandidates.isEmpty else { return nil }

        let safeDNSTimeout = clampedTimeout(dnsTimeout, fallback: defaultDNSTimeout)
        let safeEndpointTimeout = clampedTimeout(endpointTimeout, fallback: defaultEndpointTimeout)
        let resolvedDNSLookup: DNSARecordLookup = dnsLookup ?? { host, dnsServer, interfaceName, timeout in
            LocalNetworkExitIPProber.queryARecordsUDP(
                host: host,
                dnsServer: dnsServer,
                interfaceName: interfaceName,
                timeout: timeout,
                isCancelled: isCancelled
            )
        }
        let resolvedHTTPFetch: BoundHTTPFetch = httpFetch ?? { ip, port, host, path, interfaceName, timeout in
            LocalNetworkExitIPProber.httpGetBoundIPv4(
                ipAddress: ip,
                port: port,
                host: host,
                path: path,
                interfaceName: interfaceName,
                timeout: timeout,
                isCancelled: isCancelled
            )
        }
        // 记住首个成功解析出 A 记录的直连 DNS，后续端点若需回退直接复用，避免重复等待坏 DNS。
        var preferredDNSOrder = dnsCandidates

        for endpoint in endpoints {
            if isCancelled() { return nil }
            var resolvedIP: String?
            for (index, server) in preferredDNSOrder.enumerated() {
                if isCancelled() { return nil }
                let addresses = resolvedDNSLookup(endpoint.host, server, interfaceName, safeDNSTimeout)
                if let candidateIP = addresses.first(where: { isPublicIPv4($0) }) {
                    resolvedIP = candidateIP
                    if index > 0 {
                        let working = preferredDNSOrder.remove(at: index)
                        preferredDNSOrder.insert(working, at: 0)
                    }
                    break
                }
            }
            guard let targetIP = resolvedIP else { continue }
            if isCancelled() { return nil }
            guard let rawResponse = resolvedHTTPFetch(
                targetIP,
                endpoint.port,
                endpoint.host,
                endpoint.path,
                interfaceName,
                safeEndpointTimeout
            ) else {
                continue
            }
            if let exitIP = parseHTTPResponse(rawResponse, format: endpoint.format) {
                return LocalNetworkExitIPResult(exitIP: exitIP, sourceHost: endpoint.host)
            }
        }
        return nil
    }

    static func clampedTimeout(_ raw: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        guard raw.isFinite else { return fallback }
        return min(maxTimeout, max(minTimeout, raw))
    }

    // MARK: - 公网 IPv4 校验与 HTTP 响应解析

    /// 校验是否为标准公网 IPv4（排除私网、回环、链路本地、CGNAT、Clash Fake-IP `198.18.0.0/15`、组播及保留段）。
    public static func isPublicIPv4(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var addr = in_addr()
        guard inet_pton(AF_INET, trimmed, &addr) == 1 else { return false }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        let a = (hostOrder >> 24) & 0xFF
        let b = (hostOrder >> 16) & 0xFF

        if a == 0 { return false }                         // 0.0.0.0/8 未指定
        if a == 10 { return false }                        // 10.0.0.0/8 私网
        if a == 100 && (b & 0xC0) == 64 { return false }   // 100.64.0.0/10 CGNAT
        if a == 127 { return false }                       // 127.0.0.0/8 回环
        if a == 169 && b == 254 { return false }           // 169.254.0.0/16 链路本地
        if a == 172 && (b & 0xF0) == 16 { return false }   // 172.16.0.0/12 私网
        if a == 192 && b == 168 { return false }           // 192.168.0.0/16 私网
        if a == 198 && (b == 18 || b == 19) { return false } // 198.18.0.0/15 Fake-IP/基准测试
        if a >= 224 { return false }                       // 组播与保留段
        return true
    }

    /// 校验 HTTP 2xx 响应头、解包可选 chunked 编码，并按端点格式提取公网 IPv4。
    static func parseHTTPResponse(_ rawResponse: String, format: ResponseFormat) -> String? {
        let headerPart: String
        let bodyPart: String
        if let range = rawResponse.range(of: "\r\n\r\n") {
            headerPart = String(rawResponse[..<range.lowerBound])
            bodyPart = String(rawResponse[range.upperBound...])
        } else if let range = rawResponse.range(of: "\n\n") {
            headerPart = String(rawResponse[..<range.lowerBound])
            bodyPart = String(rawResponse[range.upperBound...])
        } else {
            return nil
        }

        let headerLines = headerPart.components(separatedBy: .newlines)
        guard let statusLine = headerLines.first else { return nil }
        let statusParts = statusLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard statusParts.count >= 2,
              statusParts[0].uppercased().hasPrefix("HTTP/"),
              let statusCode = Int(statusParts[1]),
              (200...299).contains(statusCode) else {
            return nil
        }

        let isChunked = headerLines.dropFirst().contains { line in
            let lowered = line.lowercased()
            return lowered.hasPrefix("transfer-encoding:") && lowered.contains("chunked")
        }
        let decodedBody = isChunked ? (decodeChunkedBody(bodyPart) ?? bodyPart) : bodyPart
        return extractPublicIP(fromBody: decodedBody, format: format)
    }

    static func decodeChunkedBody(_ body: String) -> String? {
        let bytes = Array(body.utf8)
        var output = Data()
        var offset = 0

        while offset < bytes.count {
            guard let lineEnd = bytes[offset...].firstIndex(of: 0x0A) else { return nil }
            let headerEnd = (lineEnd > offset && bytes[lineEnd - 1] == 0x0D) ? (lineEnd - 1) : lineEnd
            let headerSlice = String(decoding: bytes[offset..<headerEnd], as: UTF8.self)
            let sizeToken = headerSlice
                .split(separator: ";", maxSplits: 1)
                .first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            // 仅接受无符号十六进制数字，拒绝 "-1" / "+4" 等带符号字符串防止负数越界崩溃。
            guard !sizeToken.isEmpty,
                  sizeToken.allSatisfy({ $0.isHexDigit }),
                  let chunkSize = Int(sizeToken, radix: 16),
                  chunkSize >= 0 else {
                return nil
            }
            offset = lineEnd + 1
            if chunkSize == 0 {
                return String(data: output, encoding: .utf8)
            }
            guard chunkSize <= bytes.count - offset else { return nil }
            output.append(contentsOf: bytes[offset..<(offset + chunkSize)])
            offset += chunkSize
            if offset + 1 < bytes.count, bytes[offset] == 0x0D, bytes[offset + 1] == 0x0A {
                offset += 2
            } else if offset < bytes.count, bytes[offset] == 0x0A {
                offset += 1
            } else {
                return nil
            }
        }
        return nil
    }

    static func extractPublicIP(fromBody body: String, format: ResponseFormat) -> String? {
        switch format {
        case .jsonIP:
            guard let data = body.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ip = object["ip"] as? String else {
                return nil
            }
            let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            return isPublicIPv4(trimmed) ? trimmed : nil

        case .plainText:
            for line in body.split(whereSeparator: \.isNewline) {
                let candidate = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.isEmpty { continue }
                return isPublicIPv4(candidate) ? candidate : nil
            }
            return nil

        case .cloudflareTrace:
            for line in body.split(whereSeparator: \.isNewline) where line.hasPrefix("ip=") {
                let candidate = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                if isPublicIPv4(candidate) { return candidate }
            }
            return nil
        }
    }

    // MARK: - RFC 1035 A 记录编解码（绑定物理网卡直连 DNS）

    static func buildARecordQuery(host: String, transactionID: UInt16) -> [UInt8]? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let labels = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard !trimmed.isEmpty, !labels.isEmpty else { return nil }

        var packet: [UInt8] = [
            UInt8(transactionID >> 8), UInt8(transactionID & 0xFF),
            0x01, 0x00, // Standard query, RD=1
            0x00, 0x01, // QDCOUNT = 1
            0x00, 0x00, // ANCOUNT = 0
            0x00, 0x00, // NSCOUNT = 0
            0x00, 0x00, // ARCOUNT = 0
        ]
        for label in labels {
            let bytes = Array(label.utf8)
            guard !bytes.isEmpty, bytes.count <= 63 else { return nil }
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0x00)
        packet.append(contentsOf: [0x00, 0x01, 0x00, 0x01]) // QTYPE = A(1), QCLASS = IN(1)
        return packet
    }

    /// 解析 DNS 响应中的所有合法 `A` 记录 IPv4（自动跳过 Question、压缩指针与 CNAME 等非 A 记录）。
    static func parseARecords(from packet: [UInt8], expectedTransactionID: UInt16) -> [String] {
        guard packet.count >= 12 else { return [] }
        let txid = (UInt16(packet[0]) << 8) | UInt16(packet[1])
        guard txid == expectedTransactionID else { return [] }
        let flags = (UInt16(packet[2]) << 8) | UInt16(packet[3])
        guard (flags & 0x8000) != 0, (flags & 0x000F) == 0 else { return [] }

        let qdCount = Int((UInt16(packet[4]) << 8) | UInt16(packet[5]))
        let anCount = Int((UInt16(packet[6]) << 8) | UInt16(packet[7]))
        guard anCount > 0 else { return [] }

        var offset = 12
        for _ in 0..<qdCount {
            guard let next = skipDNSName(in: packet, from: offset), next + 4 <= packet.count else {
                return []
            }
            offset = next + 4 // QTYPE + QCLASS
        }

        var addresses: [String] = []
        for _ in 0..<anCount {
            guard let nameEnd = skipDNSName(in: packet, from: offset), nameEnd + 10 <= packet.count else {
                break
            }
            let rType = (UInt16(packet[nameEnd]) << 8) | UInt16(packet[nameEnd + 1])
            let rClass = (UInt16(packet[nameEnd + 2]) << 8) | UInt16(packet[nameEnd + 3])
            let rdLength = Int((UInt16(packet[nameEnd + 8]) << 8) | UInt16(packet[nameEnd + 9]))
            let rDataStart = nameEnd + 10
            let rDataEnd = rDataStart + rdLength
            guard rDataEnd <= packet.count else { break }

            if rType == 1, rClass == 1, rdLength == 4 {
                let ip = "\(packet[rDataStart]).\(packet[rDataStart + 1]).\(packet[rDataStart + 2]).\(packet[rDataStart + 3])"
                addresses.append(ip)
            }
            offset = rDataEnd
        }
        return addresses
    }

    private static func skipDNSName(in packet: [UInt8], from start: Int) -> Int? {
        var offset = start
        var steps = 0
        while offset < packet.count {
            steps += 1
            if steps > 128 { return nil }
            let length = packet[offset]
            if length == 0 {
                return offset + 1
            }
            if (length & 0xC0) == 0xC0 {
                return offset + 2 <= packet.count ? offset + 2 : nil
            }
            if (length & 0xC0) != 0 {
                return nil
            }
            offset += 1 + Int(length)
        }
        return nil
    }

    /// 绑定目标物理网卡（`IP_BOUND_IF` / `IPV6_BOUND_IF`）向直连 DNS 发起 UDP `A` 记录查询。
    public static func queryARecordsUDP(
        host: String,
        dnsServer: String,
        interfaceName: String,
        timeout: TimeInterval = defaultDNSTimeout,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled }
    ) -> [String] {
        let trimmedServer = dnsServer.trimmingCharacters(in: .whitespacesAndNewlines).withoutIPv6Brackets
        let trimmedInterface = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedServer.isEmpty, !trimmedInterface.isEmpty else { return [] }
        let ifIndex = if_nametoindex(trimmedInterface)
        guard ifIndex != 0 else { return [] }

        let txid = UInt16.random(in: 1...UInt16.max)
        guard let query = buildARecordQuery(host: host, transactionID: txid) else { return [] }
        let deadline = makeDeadline(timeout: clampedTimeout(timeout, fallback: defaultDNSTimeout))

        var addr4 = in_addr()
        if inet_pton(AF_INET, trimmedServer, &addr4) == 1 {
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = in_port_t(UInt16(53).bigEndian)
            dest.sin_addr = addr4
            return exchangeUDPQuery(
                family: AF_INET,
                level: IPPROTO_IP,
                option: IP_BOUND_IF,
                ifIndex: ifIndex,
                destination: &dest,
                query: query,
                txid: txid,
                deadline: deadline,
                isCancelled: isCancelled
            )
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, trimmedServer, &addr6) == 1 {
            var dest = sockaddr_in6()
            dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            dest.sin6_family = sa_family_t(AF_INET6)
            dest.sin6_port = in_port_t(UInt16(53).bigEndian)
            dest.sin6_addr = addr6
            return exchangeUDPQuery(
                family: AF_INET6,
                level: IPPROTO_IPV6,
                option: IPV6_BOUND_IF,
                ifIndex: ifIndex,
                destination: &dest,
                query: query,
                txid: txid,
                deadline: deadline,
                isCancelled: isCancelled
            )
        }
        return []
    }

    private static func exchangeUDPQuery<Address>(
        family: Int32,
        level: Int32,
        option: Int32,
        ifIndex: UInt32,
        destination: inout Address,
        query: [UInt8],
        txid: UInt16,
        deadline: UInt64,
        isCancelled: () -> Bool
    ) -> [String] {
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var boundIndex = ifIndex
        guard setsockopt(fd, level, option, &boundIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return []
        }
        let connected = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<Address>.size)) == 0
            }
        }
        guard connected else { return [] }

        let sent = query.withUnsafeBytes { ptr in
            send(fd, ptr.baseAddress, ptr.count, 0)
        }
        guard sent == query.count else { return [] }

        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            if isCancelled() { return [] }
            guard let remainingMs = remainingMilliseconds(until: deadline) else { return [] }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, min(remainingMs, 100))
            if ready < 0 {
                if errno == EINTR { continue }
                return []
            }
            if ready == 0 { continue }
            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { return [] }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let received = buffer.withUnsafeMutableBytes { ptr in
                    recv(fd, ptr.baseAddress, ptr.count, MSG_DONTWAIT)
                }
                if received < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                    return []
                }
                if received < 12 { continue }
                let packet = Array(buffer.prefix(received))
                let packetTxID = (UInt16(packet[0]) << 8) | UInt16(packet[1])
                let flags = (UInt16(packet[2]) << 8) | UInt16(packet[3])
                if packetTxID != txid || (flags & 0x8000) == 0 { continue }
                return parseARecords(from: packet, expectedTransactionID: txid)
            }
        }
    }

    // MARK: - 绑定物理网卡的非阻塞 TCP HTTP/1.0 GET

    /// 创建绑定 `IP_BOUND_IF` 的非阻塞 TCP 套接字直连 `ipAddress:port` 执行最小 HTTP/1.0 GET。
    public static func httpGetBoundIPv4(
        ipAddress: String,
        port: UInt16 = 80,
        host: String,
        path: String,
        interfaceName: String,
        timeout: TimeInterval = defaultEndpointTimeout,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled }
    ) -> String? {
        let trimmedIP = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInterface = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIP.isEmpty, !trimmedInterface.isEmpty else { return nil }

        let ifIndex = if_nametoindex(trimmedInterface)
        guard ifIndex != 0 else { return nil }

        var addr4 = in_addr()
        guard inet_pton(AF_INET, trimmedIP, &addr4) == 1 else { return nil }

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var boundIndex = ifIndex
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &boundIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return nil
        }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return nil
        }

        let deadline = makeDeadline(timeout: clampedTimeout(timeout, fallback: defaultEndpointTimeout))

        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = in_port_t(port.bigEndian)
        dest.sin_addr = addr4

        let connectResult = withUnsafePointer(to: &dest) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult != 0 {
            guard errno == EINPROGRESS else { return nil }
            guard waitForSocketReady(fd: fd, events: Int16(POLLOUT), deadline: deadline, isCancelled: isCancelled) else { return nil }
            var soError: Int32 = 0
            var soErrorLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soErrorLen) == 0, soError == 0 else {
                return nil
            }
        }

        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        let request = "GET \(normalizedPath) HTTP/1.0\r\nHost: \(host)\r\nUser-Agent: Safarier/1.0\r\nAccept: */*\r\nConnection: close\r\n\r\n"
        let requestBytes = Array(request.utf8)
        var totalSent = 0
        while totalSent < requestBytes.count {
            if isCancelled() { return nil }
            let n = requestBytes.withUnsafeBytes { ptr in
                send(fd, ptr.baseAddress!.advanced(by: totalSent), requestBytes.count - totalSent, 0)
            }
            if n > 0 {
                totalSent += n
                continue
            }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                guard waitForSocketReady(fd: fd, events: Int16(POLLOUT), deadline: deadline, isCancelled: isCancelled) else { return nil }
                continue
            }
            return nil
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        var reachedEOF = false
        while responseData.count < maxHTTPResponseBytes {
            if isCancelled() { return nil }
            guard waitForSocketReady(fd: fd, events: Int16(POLLIN), deadline: deadline, isCancelled: isCancelled) else {
                return nil
            }
            let received = chunk.withUnsafeMutableBytes { ptr in
                recv(fd, ptr.baseAddress, ptr.count, MSG_DONTWAIT)
            }
            if received > 0 {
                let allowed = min(received, maxHTTPResponseBytes - responseData.count)
                responseData.append(contentsOf: chunk.prefix(allowed))
                continue
            }
            if received == 0 {
                reachedEOF = true
                break
            }
            if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                continue
            }
            return nil
        }

        // 仅接受对端正常关闭（EOF）的完整响应，超时/取消/超长半包一律丢弃，避免截断的 IP 被误解析并缓存。
        guard reachedEOF, !responseData.isEmpty else { return nil }
        return String(data: responseData, encoding: .utf8) ?? String(decoding: responseData, as: UTF8.self)
    }

    private static func waitForSocketReady(
        fd: Int32,
        events: Int16,
        deadline: UInt64,
        isCancelled: () -> Bool
    ) -> Bool {
        while true {
            if isCancelled() { return false }
            guard let remainingMs = remainingMilliseconds(until: deadline) else { return false }
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let ready = poll(&pfd, 1, min(remainingMs, 100))
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 { continue }
            if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { return false }
            if (pfd.revents & (events | Int16(POLLHUP))) != 0 { return true }
        }
    }

    private static func makeDeadline(timeout: TimeInterval) -> UInt64 {
        let timeoutMs = UInt64((timeout * 1000.0).rounded(.up))
        let timeoutNs = timeoutMs * 1_000_000
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let (deadline, overflow) = now.addingReportingOverflow(timeoutNs)
        return overflow ? UInt64.max : deadline
    }

    private static func remainingMilliseconds(until deadline: UInt64) -> Int32? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard now < deadline else { return nil }
        return Int32(max(1, min(UInt64(Int32.max), (deadline - now + 999_999) / 1_000_000)))
    }
}

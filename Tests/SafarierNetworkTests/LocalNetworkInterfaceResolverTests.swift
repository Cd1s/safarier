import XCTest
import SafarierCore
@testable import SafarierNetwork

final class LocalNetworkInterfaceResolverTests: XCTestCase {
    func testPrefersPhysicalInterfaceOverClashUTUNWhenPrimaryIsTunnel() throws {
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "utun1024",
            primaryServiceID: "clash-tun",
            serviceOrder: ["clash-tun", "wifi-service"],
            services: [
                NetworkServiceState(
                    id: "clash-tun",
                    interfaceName: "utun1024",
                    ipv4Addresses: ["198.18.0.1"],
                    router: nil,
                    dnsServers: ["198.18.0.2"]
                ),
                NetworkServiceState(
                    id: "wifi-service",
                    interfaceName: "en0",
                    ipv4Addresses: ["192.0.2.25"],
                    router: "192.0.2.1",
                    dnsServers: ["198.51.100.53"]
                ),
            ]
        )

        let target = try LocalNetworkInterfaceResolver.resolve(from: snapshot)
        XCTAssertEqual(target.interfaceName, "en0")
        XCTAssertEqual(target.dnsServers, ["198.51.100.53"])
    }

    func testFiltersFakeIPAndLoopbackDNSAndFallsBackToRouter() throws {
        let withMixedDNS = NetworkStateSnapshot(
            primaryInterface: "en0",
            primaryServiceID: "wifi",
            services: [
                NetworkServiceState(
                    id: "wifi",
                    interfaceName: "en0",
                    ipv4Addresses: ["198.51.100.50"],
                    router: "198.51.100.1",
                    dnsServers: ["2001:db8::53", "198.18.0.2", "127.0.0.1", "203.0.113.53", "203.0.113.53"]
                )
            ]
        )
        XCTAssertEqual(
            try LocalNetworkInterfaceResolver.resolve(from: withMixedDNS).dnsServers,
            ["203.0.113.53", "2001:db8::53"]
        )

        let fakeOnlyDNS = NetworkStateSnapshot(
            primaryInterface: "en0",
            primaryServiceID: "wifi",
            services: [
                NetworkServiceState(
                    id: "wifi",
                    interfaceName: "en0",
                    ipv4Addresses: ["192.0.2.25"],
                    router: "192.0.2.1",
                    dnsServers: ["198.18.0.2", "127.0.0.1"]
                )
            ]
        )
        XCTAssertEqual(try LocalNetworkInterfaceResolver.resolve(from: fakeOnlyDNS).dnsServers, ["192.0.2.1"])
    }

    func testFallsBackToPublicDirectDNSWhenBothDHCPAndRouterAreMissing() throws {
        let snapshot = NetworkStateSnapshot(
            services: [
                NetworkServiceState(
                    id: "usb-lan",
                    interfaceName: "en5",
                    ipv4Addresses: ["203.0.113.12"],
                    router: nil,
                    dnsServers: []
                )
            ]
        )
        let target = try LocalNetworkInterfaceResolver.resolve(from: snapshot)
        XCTAssertEqual(target.interfaceName, "en5")
        XCTAssertEqual(target.dnsServers, LocalNetworkInterfaceResolver.fallbackDirectDNSServers)
    }

    func testThrowsWhenOnlyVirtualOrLoopbackInterfacesExist() {
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "utun1024",
            services: [
                NetworkServiceState(id: "lo", interfaceName: "lo0", ipv4Addresses: ["127.0.0.1"]),
                NetworkServiceState(id: "tun", interfaceName: "utun1024", ipv4Addresses: ["198.18.0.1"]),
                NetworkServiceState(id: "awdl", interfaceName: "awdl0", ipv4Addresses: ["169.254.1.2"]),
            ]
        )
        XCTAssertThrowsError(try LocalNetworkInterfaceResolver.resolve(from: snapshot)) { error in
            XCTAssertEqual(error as? LocalNetworkDirectError, .noPhysicalInterface)
        }
    }

    func testErrorDescriptionMatchesStringInterpolation() {
        XCTAssertTrue("\(LocalNetworkDirectError.noPhysicalInterface)".contains("找不到可用的本地物理网络"))
        XCTAssertTrue("\(LocalNetworkDirectError.invalidInterfaceName(" "))".contains("本地物理网络接口名无效"))
        XCTAssertTrue("\(LocalNetworkDirectError.noUsableDNSServer)".contains("找不到可用的本地 DNS 服务器"))
        XCTAssertTrue("\(LocalNetworkDirectError.pinnedInterfaceUnavailable(displayName: "Wi-Fi", interfaceName: "en0"))".contains("Wi-Fi"))
        XCTAssertTrue("\(LocalNetworkDirectError.virtualInterfaceNotAllowed("vmnet8"))".contains("vmnet8"))
    }

    func testFiltersExtendedVirtualInterfacePrefixesAndHiddenInactiveAdapters() {
        for name in [
            "utun4", "tun0", "tap0", "ppp0", "ipsec0", "lo0", "bridge0",
            "awdl0", "llw0", "gif0", "stf0", "anpi0", "ap1", "vmenet0", "feth0", "pktap0", "xhc20",
            "vmnet8", "vboxnet0", "zt0", "wg0", "tailscale0", "vnic0", "  ",
        ] {
            XCTAssertTrue(LocalNetworkInterfaceResolver.isVirtualInterface(name), "应过滤虚拟接口：\(name)")
        }
        for name in ["en0", "en5", "en7"] {
            XCTAssertFalse(LocalNetworkInterfaceResolver.isVirtualInterface(name), "物理接口不应被过滤：\(name)")
        }

        let snapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi", "svc-hidden", "svc-iphone"],
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB 10/100/1000 LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1"),
                NetworkServiceState(id: "svc-wifi", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: ["172.20.10.2"], router: "172.20.10.1"),
                NetworkServiceState(id: "svc-hidden", interfaceName: "en4", displayName: "Ethernet Adapter (en4)", kind: .ethernet, ipv4Addresses: [], isHidden: true),
                NetworkServiceState(id: "svc-iphone", interfaceName: "en7", displayName: "iPhone USB", kind: .usb, ipv4Addresses: []),
                NetworkServiceState(id: "svc-vmnet", interfaceName: "vmnet8", displayName: "VMware", ipv4Addresses: ["192.168.99.1"]),
                NetworkServiceState(id: "svc-tailscale", interfaceName: "tailscale0", displayName: "Tailscale", ipv4Addresses: ["100.64.0.1"]),
            ]
        )

        XCTAssertEqual(snapshot.physicalServices.map(\.id), ["svc-eth", "svc-wifi", "svc-iphone"])
    }

    func testPinnedInterfaceMatchesByServiceIDAndTracksRenamedBSDInterface() throws {
        // 即使存在同名服务、且该服务 BSD 接口名从 en0 变成 en6，也按 serviceID 精确命中，不受主网 en5 干扰。
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi-1", "svc-wifi-2"],
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1", dnsServers: ["192.168.1.1"]),
                NetworkServiceState(id: "svc-wifi-1", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: ["10.0.0.2"], router: "10.0.0.1", dnsServers: ["10.0.0.1"]),
                NetworkServiceState(id: "svc-wifi-2", interfaceName: "en6", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: ["172.20.10.2"], router: "172.20.10.1", dnsServers: ["172.20.10.1"]),
            ]
        )
        let pin = LocalNetworkInterfacePin(serviceID: "svc-wifi-2", displayName: "Wi-Fi", interfaceName: "en0")
        let target = try LocalNetworkInterfaceResolver.resolve(from: snapshot, pinned: pin)
        XCTAssertEqual(target.serviceID, "svc-wifi-2")
        XCTAssertEqual(target.interfaceName, "en6")
        XCTAssertEqual(target.displayName, "Wi-Fi")
        XCTAssertEqual(target.kind, .wifi)
        XCTAssertEqual(target.candidateDNSServers, ["172.20.10.1", "223.5.5.5", "1.1.1.1"])
    }

    func testPinnedInterfaceFailClosedWhenOfflineDeletedOrVirtual() {
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1"),
                NetworkServiceState(id: "svc-wifi", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: []),
            ]
        )

        // 1. 锁定网卡已断开 -> 绝不回退到在线主网 en5
        XCTAssertThrowsError(try LocalNetworkInterfaceResolver.resolve(
            from: snapshot,
            pinned: LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "Wi-Fi", interfaceName: "en0")
        )) { error in
            XCTAssertEqual(error as? LocalNetworkDirectError, .pinnedInterfaceUnavailable(displayName: "Wi-Fi", interfaceName: "en0"))
        }

        // 2. 锁定服务 ID 已被系统删除 -> 绝不回退到在线主网 en5
        XCTAssertThrowsError(try LocalNetworkInterfaceResolver.resolve(
            from: snapshot,
            pinned: LocalNetworkInterfacePin(serviceID: "svc-deleted", displayName: "热点网卡", interfaceName: "en9")
        )) { error in
            XCTAssertEqual(error as? LocalNetworkDirectError, .pinnedInterfaceUnavailable(displayName: "热点网卡", interfaceName: "en9"))
        }

        // 3. 配置文件被篡改为虚拟网卡 -> 直接拒绝
        XCTAssertThrowsError(try LocalNetworkInterfaceResolver.resolve(
            from: snapshot,
            pinned: LocalNetworkInterfacePin(serviceID: "svc-tun", displayName: "Clash", interfaceName: "utun4")
        )) { error in
            XCTAssertEqual(error as? LocalNetworkDirectError, .virtualInterfaceNotAllowed("utun4"))
        }
    }

    func testCandidateDNSOrderAndUDPProbeSelectionAndFallback() throws {
        let service = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["172.20.10.2"],
            router: "172.20.10.1",
            dnsServers: ["198.18.0.2", "127.0.0.1", "172.20.10.53", "172.20.10.1", "172.20.10.53"]
        )
        let candidates = LocalNetworkInterfaceResolver.candidateDNSServers(for: service)
        XCTAssertEqual(candidates, ["172.20.10.53", "172.20.10.1", "223.5.5.5", "1.1.1.1"])

        // 1. 首个超时、第二个真实响应 -> 短路选中第二个，不再探活 223.5.5.5 / 1.1.1.1
        final class ProbeRecorder: @unchecked Sendable {
            var order: [String] = []
        }
        let recorder = ProbeRecorder()
        let secondHit = try LocalNetworkDNSProber.selectActiveDNS(
            candidates: candidates,
            interfaceName: "en0",
            timeout: 0.25
        ) { server, iface, timeout in
            XCTAssertEqual(iface, "en0")
            XCTAssertEqual(timeout, 0.25)
            recorder.order.append(server)
            return server == "172.20.10.1"
        }
        XCTAssertEqual(secondHit.server, "172.20.10.1")
        XCTAssertTrue(secondHit.probed)
        XCTAssertEqual(recorder.order, ["172.20.10.53", "172.20.10.1"])

        // 2. 全部候选 250ms 超时 -> 回退候选首项并标记 probed == false（不破 Fail-Closed）
        let exhausted = try LocalNetworkDNSProber.selectActiveDNS(
            candidates: candidates,
            interfaceName: "en0",
            timeout: 0.25
        ) { _, _, _ in false }
        XCTAssertEqual(exhausted.server, "172.20.10.53")
        XCTAssertFalse(exhausted.probed)
        XCTAssertEqual(exhausted.candidates, candidates)

        // 3. 候选全非法 -> 抛 noUsableDNSServer
        XCTAssertThrowsError(try LocalNetworkDNSProber.selectActiveDNS(
            candidates: ["198.18.0.2", "127.0.0.1"],
            interfaceName: "en0"
        ) { _, _, _ in true }) { error in
            XCTAssertEqual(error as? LocalNetworkDirectError, .noUsableDNSServer)
        }
    }

    func testDNSResponseValidationAcceptsNoErrorAndNXDomainAndRejectsServfailOrRefused() {
        let txid: UInt16 = 0xABCD
        let query = LocalNetworkDNSProber.buildRootNSQuery(transactionID: txid)
        XCTAssertEqual(query.count, 17)

        func makeHeader(id: UInt16, flags: UInt16) -> [UInt8] {
            [UInt8(id >> 8), UInt8(id & 0xFF), UInt8(flags >> 8), UInt8(flags & 0xFF), 0, 1, 0, 0, 0, 0, 0, 0]
        }
        // QR=1, NOERROR(0)
        XCTAssertTrue(LocalNetworkDNSProber.isValidDNSResponse(makeHeader(id: txid, flags: 0x8180), expectedTransactionID: txid))
        // QR=1, NXDOMAIN(3)
        XCTAssertTrue(LocalNetworkDNSProber.isValidDNSResponse(makeHeader(id: txid, flags: 0x8183), expectedTransactionID: txid))
        // QR=1, SERVFAIL(2) -> 立即拒绝（不空等剩余 250ms）
        XCTAssertEqual(LocalNetworkDNSProber.classifyDNSResponse(makeHeader(id: txid, flags: 0x8182), expectedTransactionID: txid), .rejected)
        XCTAssertFalse(LocalNetworkDNSProber.isValidDNSResponse(makeHeader(id: txid, flags: 0x8182), expectedTransactionID: txid))
        // QR=1, REFUSED(5) -> 立即拒绝
        XCTAssertEqual(LocalNetworkDNSProber.classifyDNSResponse(makeHeader(id: txid, flags: 0x8185), expectedTransactionID: txid), .rejected)
        XCTAssertFalse(LocalNetworkDNSProber.isValidDNSResponse(makeHeader(id: txid, flags: 0x8185), expectedTransactionID: txid))
        // QR=0 (请求包而非响应) -> 忽略
        XCTAssertEqual(LocalNetworkDNSProber.classifyDNSResponse(makeHeader(id: txid, flags: 0x0100), expectedTransactionID: txid), .ignored)
        XCTAssertFalse(LocalNetworkDNSProber.isValidDNSResponse(makeHeader(id: txid, flags: 0x0100), expectedTransactionID: txid))
        // txid 不匹配 -> 忽略
        XCTAssertEqual(LocalNetworkDNSProber.classifyDNSResponse(makeHeader(id: 0x1234, flags: 0x8180), expectedTransactionID: txid), .ignored)
        XCTAssertFalse(LocalNetworkDNSProber.isValidDNSResponse(makeHeader(id: 0x1234, flags: 0x8180), expectedTransactionID: txid))
        // 截断短包 -> 拒绝
        XCTAssertFalse(LocalNetworkDNSProber.isValidDNSResponse([0xAB, 0xCD, 0x81, 0x80], expectedTransactionID: txid))
    }

    func testEvaluateUnifiesWhitespaceInactiveVirtualTamperAndRouterSanitization() {
        let wifi = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["172.20.10.2"],
            router: "198.18.0.1", // Fake-IP 网关应被 validRouter 丢弃
            dnsServers: ["2001:DB8::53", "2001:db8::53"]
        )
        let disabled = NetworkServiceState(
            id: "svc-disabled",
            interfaceName: "en6",
            displayName: "停用有线",
            kind: .ethernet,
            ipv4Addresses: ["192.168.1.9"],
            router: "   ",
            isInactive: true
        )
        let eth = NetworkServiceState(
            id: "svc-eth",
            interfaceName: "en5",
            displayName: "USB LAN",
            kind: .ethernet,
            ipv4Addresses: ["192.168.1.42"],
            router: "192.168.1.1"
        )
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi", "svc-disabled"],
            services: [eth, wifi, disabled]
        )

        // 缺陷 #6：Fake-IP / 空白网关过滤 + IPv6 大小写去重
        XCTAssertNil(wifi.validRouter)
        XCTAssertNil(disabled.validRouter)
        XCTAssertEqual(eth.validRouter, "192.168.1.1")
        XCTAssertEqual(LocalNetworkInterfaceResolver.candidateDNSServers(for: wifi), ["2001:db8::53", "223.5.5.5", "1.1.1.1"])

        // 缺陷 #1A：前后空白 serviceID 在 evaluate 与 resolve 下结论完全一致
        let paddedPin = LocalNetworkInterfacePin(serviceID: " svc-wifi ", displayName: " ", interfaceName: " en0 ")
        XCTAssertEqual(
            LocalNetworkInterfaceResolver.evaluate(from: snapshot, pinned: paddedPin),
            .pinnedOnline(service: wifi, primaryService: eth)
        )
        XCTAssertEqual(try? LocalNetworkInterfaceResolver.resolve(from: snapshot, pinned: paddedPin).interfaceName, "en0")

        // 缺陷 #1B：停用服务（isInactive）与 physicalServices 保持一致，返回 .pinnedMissing
        let inactivePin = LocalNetworkInterfacePin(serviceID: "svc-disabled", displayName: "停用有线", interfaceName: "en6")
        XCTAssertEqual(
            LocalNetworkInterfaceResolver.evaluate(from: snapshot, pinned: inactivePin),
            .pinnedMissing(pin: inactivePin)
        )

        // 缺陷 #1C：篡改虚拟接口名但保留在线 serviceID -> 返回 .pinnedInvalid 而非 .pinnedOffline
        let tamperedPin = LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "Wi-Fi", interfaceName: "utun4")
        XCTAssertEqual(
            LocalNetworkInterfaceResolver.evaluate(from: snapshot, pinned: tamperedPin),
            .pinnedInvalid(.virtualInterfaceNotAllowed("utun4"))
        )

        // 缺陷 #2 / 3A：拼错的普通展示名（如 "Apple LAN"、"Local Ethernet"）归入 .notFound，仅真实虚拟接口名归 .virtualNotAllowed
        XCTAssertEqual(snapshot.matchPhysicalService("Apple LAN"), .notFound(available: [eth, wifi]))
        XCTAssertEqual(snapshot.matchPhysicalService("Local Ethernet"), .notFound(available: [eth, wifi]))
        XCTAssertEqual(snapshot.matchPhysicalService("utun4"), .virtualNotAllowed("utun4"))
        XCTAssertEqual(snapshot.matchPhysicalService("vmnet8"), .virtualNotAllowed("vmnet8"))

        // 缺陷 #4：VPN/PPP/IPSec 识别为非物理配置类型
        XCTAssertTrue(LocalNetworkInterfaceResolver.isNonPhysicalSetupType("VPN"))
        XCTAssertTrue(LocalNetworkInterfaceResolver.isNonPhysicalSetupType("ppp"))
        XCTAssertFalse(LocalNetworkInterfaceResolver.isNonPhysicalSetupType("Ethernet"))
    }

    func testDNSProberSafelyClampsNonFiniteTimeoutAndTrimsInterfaceName() {
        // 缺陷 #5：非有限 timeout 绝不触发 Int 转换崩溃，且 probeUDP 对 interfaceName 去空白
        XCTAssertEqual(LocalNetworkDNSProber.clampedTimeout(.infinity), LocalNetworkDNSProber.defaultProbeTimeout)
        XCTAssertEqual(LocalNetworkDNSProber.clampedTimeout(.nan), LocalNetworkDNSProber.defaultProbeTimeout)
        XCTAssertEqual(LocalNetworkDNSProber.clampedTimeout(-1), LocalNetworkDNSProber.minProbeTimeout)
        XCTAssertEqual(LocalNetworkDNSProber.clampedTimeout(9999), LocalNetworkDNSProber.maxProbeTimeout)

        XCTAssertFalse(LocalNetworkDNSProber.probeUDP(server: "1.1.1.1", interfaceName: "  nonexistent_if99  ", timeout: .infinity))
        XCTAssertFalse(LocalNetworkDNSProber.probeUDP(server: "1.1.1.1", interfaceName: "   ", timeout: .nan))
    }

    func testExitIPProberPublicIPv4ValidationAndResponseParsing() {
        XCTAssertTrue(LocalNetworkExitIPProber.isPublicIPv4("198.51.100.42"))
        XCTAssertTrue(LocalNetworkExitIPProber.isPublicIPv4("203.0.113.88"))
        for nonPublic in [
            "", "not-an-ip", "0.0.0.0", "10.0.0.1", "100.64.0.1", "127.0.0.1",
            "169.254.1.1", "172.16.0.86", "172.20.10.2", "192.168.1.1",
            "198.18.0.5", "198.19.255.1", "224.0.0.1", "255.255.255.255",
        ] {
            XCTAssertFalse(LocalNetworkExitIPProber.isPublicIPv4(nonPublic), "应拦截非公网地址：\(nonPublic)")
        }

        let jsonResp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"ip\":\"198.51.100.42\"}"
        XCTAssertEqual(LocalNetworkExitIPProber.parseHTTPResponse(jsonResp, format: .jsonIP), "198.51.100.42")

        let chunkedPlainResp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nD\r\n198.51.100.42\r\n0\r\n\r\n"
        XCTAssertEqual(LocalNetworkExitIPProber.parseHTTPResponse(chunkedPlainResp, format: .plainText), "198.51.100.42")

        // 含 \r\n 的多行 chunk 负载按原始 UTF-8 字节计数必须正确解包
        let chunkedPayload = "fl=1\r\nip=203.0.113.88\r\n"
        let chunkedHexLen = String(chunkedPayload.utf8.count, radix: 16)
        let chunkedCFResp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\(chunkedHexLen)\r\n\(chunkedPayload)\r\n0\r\n\r\n"
        XCTAssertEqual(LocalNetworkExitIPProber.parseHTTPResponse(chunkedCFResp, format: .cloudflareTrace), "203.0.113.88")

        // 畸形负数 / 带符号块长绝不能触发 String 索引越界崩溃
        XCTAssertNil(LocalNetworkExitIPProber.decodeChunkedBody("-1\r\n198.51.100.42\r\n0\r\n\r\n"))
        XCTAssertNil(LocalNetworkExitIPProber.decodeChunkedBody("+D\r\n198.51.100.42\r\n0\r\n\r\n"))
        XCTAssertNil(LocalNetworkExitIPProber.parseHTTPResponse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-1\r\n198.51.100.42\r\n0\r\n\r\n", format: .plainText))

        let cfResp = "HTTP/1.1 200 OK\r\n\r\nfl=123\nh=www.cloudflare.com\nip=203.0.113.88\nloc=US\n"
        XCTAssertEqual(LocalNetworkExitIPProber.parseHTTPResponse(cfResp, format: .cloudflareTrace), "203.0.113.88")

        // 非 2xx 或被劫持返回私网/Fake-IP 必须拒绝
        XCTAssertNil(LocalNetworkExitIPProber.parseHTTPResponse("HTTP/1.1 502 Bad Gateway\r\n\r\n198.51.100.42", format: .plainText))
        XCTAssertNil(LocalNetworkExitIPProber.parseHTTPResponse("HTTP/1.1 200 OK\r\n\r\n{\"ip\":\"172.20.10.2\"}", format: .jsonIP))
        XCTAssertNil(LocalNetworkExitIPProber.parseHTTPResponse("HTTP/1.1 200 OK\r\n\r\nip=198.18.0.12\n", format: .cloudflareTrace))

        // 按区域/时区自动选序：海外优先国际端点，中国大陆优先低延迟直连端点
        XCTAssertEqual(
            LocalNetworkExitIPProber.preferredEndpoints(regionCode: "US", timeZoneIdentifier: "America/Los_Angeles").map(\.host),
            ["api.ip.sb", "www.cloudflare.com", "myip.ipip.net"]
        )
        XCTAssertEqual(
            LocalNetworkExitIPProber.preferredEndpoints(regionCode: "CN", timeZoneIdentifier: "UTC").map(\.host),
            ["myip.ipip.net", "api.ip.sb", "www.cloudflare.com"]
        )
        XCTAssertEqual(
            LocalNetworkExitIPProber.preferredEndpoints(regionCode: nil, timeZoneIdentifier: "Asia/Shanghai").map(\.host),
            ["myip.ipip.net", "api.ip.sb", "www.cloudflare.com"]
        )
    }

    func testExitIPProberDNSARecordCodecAndMultiEndpointFallback() {
        let txid: UInt16 = 0x4242
        let query = LocalNetworkExitIPProber.buildARecordQuery(host: "ip.example.com", transactionID: txid)
        XCTAssertNotNil(query)
        XCTAssertNil(LocalNetworkExitIPProber.buildARecordQuery(host: "", transactionID: txid))

        // 构造含 1 条 CNAME + 1 条压缩指针 A 记录 (192.0.2.53) 的标准 RFC 1035 响应
        var response: [UInt8] = [
            0x42, 0x42, 0x81, 0x80,
            0x00, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00,
            // Question: ip.example.com IN A
            2, 105, 112, 7, 101, 120, 97, 109, 112, 108, 101, 3, 99, 111, 109, 0,
            0x00, 0x01, 0x00, 0x01,
            // Answer 1: CNAME (跳过)
            0xC0, 0x0C, 0x00, 0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x02, 0xC0, 0x0C,
            // Answer 2: A 192.0.2.53
            0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, 192, 0, 2, 53,
        ]
        XCTAssertEqual(LocalNetworkExitIPProber.parseARecords(from: response, expectedTransactionID: txid), ["192.0.2.53"])
        XCTAssertEqual(LocalNetworkExitIPProber.parseARecords(from: response, expectedTransactionID: 0x1111), [])
        response[3] = 0x82 // SERVFAIL
        XCTAssertEqual(LocalNetworkExitIPProber.parseARecords(from: response, expectedTransactionID: txid), [])

        let wifi = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["172.20.10.2"],
            router: "172.20.10.1",
            dnsServers: ["172.20.10.1"]
        )
        final class Recorder: @unchecked Sendable {
            var dnsCalls: [(String, String)] = []
            var httpCalls: [(String, String)] = []
        }
        let recorder = Recorder()
        let testEndpoints: [LocalNetworkExitIPProber.Endpoint] = [
            .init(host: "first.example.com", path: "/ip", format: .jsonIP),
            .init(host: "second.example.com", path: "/ip", format: .plainText),
        ]

        let result = LocalNetworkExitIPProber.probe(
            for: wifi,
            endpoints: testEndpoints,
            dnsLookup: { host, dnsServer, interfaceName, _ in
                XCTAssertEqual(interfaceName, "en0")
                recorder.dnsCalls.append((host, dnsServer))
                // 模拟首个 DNS 返回 Clash Fake-IP，必须跳过并切到下一个候选 DNS 223.5.5.5
                if dnsServer == "172.20.10.1" { return ["198.18.0.10"] }
                return host == "first.example.com" ? ["192.0.2.53"] : ["192.0.2.31"]
            },
            httpFetch: { ip, _, host, _, interfaceName, _ in
                XCTAssertEqual(interfaceName, "en0")
                recorder.httpCalls.append((host, ip))
                if host == "first.example.com" { return nil } // 第 1 端点超时，应自动回退第 2 端点
                return "HTTP/1.1 200 OK\r\n\r\n198.51.100.42\n"
            }
        )

        XCTAssertEqual(result, LocalNetworkExitIPResult(exitIP: "198.51.100.42", sourceHost: "second.example.com"))
        // 第二个端点应直接优先复用已验证可用的 223.5.5.5，不再重复查 172.20.10.1
        XCTAssertEqual(recorder.dnsCalls.map(\.1), ["172.20.10.1", "223.5.5.5", "223.5.5.5"])
        XCTAssertEqual(recorder.httpCalls.map(\.0), ["first.example.com", "second.example.com"])

        // 离线网卡与虚拟网卡必须短路，不发任何探测请求
        let offline = NetworkServiceState(id: "svc-off", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: [])
        let virtual = NetworkServiceState(id: "svc-tun", interfaceName: "utun4", displayName: "Clash", kind: .other, ipv4Addresses: ["198.18.0.1"])
        XCTAssertNil(LocalNetworkExitIPProber.probe(for: offline, dnsLookup: { _, _, _, _ in XCTFail("离线不应探测"); return [] }))
        XCTAssertNil(LocalNetworkExitIPProber.probe(for: virtual, dnsLookup: { _, _, _, _ in XCTFail("虚拟网卡不应探测"); return [] }))
    }
}

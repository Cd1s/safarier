import Network
import XCTest
import SafarierCore
@testable import SafarierNetwork

/// 跟随代理：GeoIP 接口解析、节点名推断、探测顺序和回退、国家 → 语言 / 时区表、重启时带过去的结果。
/// 全部用假的 fetch，不访问网络。
final class ProxyGeoResolverTests: XCTestCase {
    private let proxy = ProxySettings(name: "edge", kind: .socks5, host: "127.0.0.1", port: 1080)

    /// 记录 fetch 收到的 URL，按 URL 返回预设正文（fetch 闭包是 @Sendable）。
    private final class FakeFetch: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [String] = []
        let bodies: [String: String]

        init(_ bodies: [String: String]) { self.bodies = bodies }

        var urls: [String] { lock.lock(); defer { lock.unlock() }; return _urls }

        var fetch: ProxyGeoResolver.Fetch {
            { [self] url, _, _, _ in
                lock.lock(); _urls.append(url); lock.unlock()
                return bodies[url]
            }
        }
    }

    private static let ipwhois = "https://ipwho.is/"
    private static let ipsb = "https://api.ip.sb/geoip"
    private static let trace = "https://www.cloudflare.com/cdn-cgi/trace"

    // MARK: - 接口解析

    func testParseIPWhoIs() throws {
        let body = #"{"ip":"203.0.113.7","success":true,"country_code":"JP","timezone":{"id":"Asia/Tokyo","utc":"+09:00"}}"#
        let parsed = try XCTUnwrap(ProxyGeoResolver.parse(body, kind: .ipwhois))
        XCTAssertEqual(parsed.country, "JP")
        XCTAssertEqual(parsed.timeZone, "Asia/Tokyo")
        XCTAssertNil(ProxyGeoResolver.parse(#"{"success":false,"message":"Reserved range"}"#, kind: .ipwhois))
        XCTAssertNil(ProxyGeoResolver.parse("<html>blocked</html>", kind: .ipwhois))
    }

    func testParseIPSB() throws {
        let body = #"{"ip":"198.51.100.2","country_code":"us","timezone":"America/New_York","organization":"Example"}"#
        let parsed = try XCTUnwrap(ProxyGeoResolver.parse(body, kind: .ipsb))
        XCTAssertEqual(parsed.country, "US")
        XCTAssertEqual(parsed.timeZone, "America/New_York")
        XCTAssertNil(ProxyGeoResolver.parse(#"{"country_code":"USA"}"#, kind: .ipsb))
    }

    func testParseCloudflareTrace() throws {
        let body = "fl=123f45\nh=www.cloudflare.com\nip=192.0.2.9\nloc=SG\ntls=TLSv1.3\n"
        let parsed = try XCTUnwrap(ProxyGeoResolver.parse(body, kind: .cloudflareTrace))
        XCTAssertEqual(parsed.country, "SG")
        XCTAssertNil(parsed.timeZone)
        XCTAssertNil(ProxyGeoResolver.parse("loc=XX\n", kind: .cloudflareTrace), "XX 是未知")
        XCTAssertNil(ProxyGeoResolver.parse("loc=T1\n", kind: .cloudflareTrace), "T1 是 Tor")
        XCTAssertNil(ProxyGeoResolver.parse("ip=192.0.2.9\n", kind: .cloudflareTrace))
    }

    // MARK: - 探测顺序与回退

    func testLookupSuccessStopsAtFirstEndpoint() throws {
        let fake = FakeFetch([Self.ipwhois: #"{"success":true,"country_code":"TH","timezone":{"id":"Asia/Bangkok"}}"#])
        let result = try XCTUnwrap(ProxyGeoResolver.resolve(proxy: proxy, password: nil, nodeHint: "🇯🇵 Tokyo", fetch: fake.fetch))
        XCTAssertEqual(result.countryCode, "TH")
        XCTAssertEqual(result.languages, ["th-TH", "th"])
        XCTAssertEqual(result.timeZoneIdentifier, "Asia/Bangkok")
        XCTAssertEqual(result.source, .lookup(Self.ipwhois))
        XCTAssertEqual(fake.urls, [Self.ipwhois], "出口 IP 查到了就不看节点名，也不请求后面的接口")
    }

    func testFallsBackToNextEndpointAndPrefersLookupTimeZone() throws {
        let fake = FakeFetch([Self.ipsb: #"{"country_code":"US","timezone":"America/New_York"}"#])
        let result = try XCTUnwrap(ProxyGeoResolver.resolve(proxy: proxy, password: nil, nodeHint: nil, fetch: fake.fetch))
        XCTAssertEqual(result.countryCode, "US")
        XCTAssertEqual(result.languages, ["en-US", "en"])
        XCTAssertEqual(result.timeZoneIdentifier, "America/New_York", "接口给了合法时区就用接口的，不用表里的默认")
        XCTAssertEqual(result.source, .lookup(Self.ipsb))
        XCTAssertEqual(fake.urls, [Self.ipwhois, Self.ipsb])
    }

    func testTraceOnlyGivesCountrySoTimeZoneComesFromTable() throws {
        let fake = FakeFetch([Self.trace: "loc=GB\n"])
        let result = try XCTUnwrap(ProxyGeoResolver.resolve(proxy: proxy, password: nil, nodeHint: nil, fetch: fake.fetch))
        XCTAssertEqual(result.countryCode, "GB")
        XCTAssertEqual(result.languages, ["en-GB", "en"])
        XCTAssertEqual(result.timeZoneIdentifier, "Europe/London")
        XCTAssertEqual(fake.urls, ProxyGeoResolver.endpoints.map(\.url))
    }

    func testInvalidLookupTimeZoneFallsBackToTable() throws {
        let fake = FakeFetch([Self.ipwhois: #"{"success":true,"country_code":"JP","timezone":{"id":"Mars/Olympus"}}"#])
        let result = try XCTUnwrap(ProxyGeoResolver.resolve(proxy: proxy, password: nil, nodeHint: nil, fetch: fake.fetch))
        XCTAssertEqual(result.timeZoneIdentifier, "Asia/Tokyo")
    }

    func testAllLookupsFailFallsBackToNodeName() throws {
        let fake = FakeFetch([Self.ipwhois: "garbage", Self.trace: "loc=XX\n"])
        let result = try XCTUnwrap(ProxyGeoResolver.resolve(proxy: proxy, password: nil, nodeHint: "🇯🇵 东京 IEPL 01", fetch: fake.fetch))
        XCTAssertEqual(result.countryCode, "JP")
        XCTAssertEqual(result.languages, ["ja-JP", "ja"])
        XCTAssertEqual(result.timeZoneIdentifier, "Asia/Tokyo")
        XCTAssertEqual(result.source, .nameHint)
        XCTAssertEqual(fake.urls.count, ProxyGeoResolver.endpoints.count)
    }

    func testFallsBackToProxyNameWhenNodeHintHasNoClue() throws {
        let named = ProxySettings(name: "Singapore residential", kind: .httpConnect, host: "127.0.0.1", port: 8080)
        let fake = FakeFetch([:])
        let result = try XCTUnwrap(ProxyGeoResolver.resolve(proxy: named, password: nil, nodeHint: "node-07", fetch: fake.fetch))
        XCTAssertEqual(result.countryCode, "SG")
        XCTAssertEqual(result.source, .nameHint)
    }

    func testNoProxyNeverLooksUp() throws {
        let fake = FakeFetch([Self.ipwhois: #"{"success":true,"country_code":"DE"}"#])
        let result = try XCTUnwrap(ProxyGeoResolver.resolve(proxy: nil, password: nil, nodeHint: "🇰🇷 Seoul", fetch: fake.fetch))
        XCTAssertEqual(result.countryCode, "KR")
        XCTAssertTrue(fake.urls.isEmpty, "没有代理就不探测，避免用直连暴露真实 IP")
        XCTAssertNil(ProxyGeoResolver.resolve(proxy: nil, password: nil, nodeHint: nil, fetch: fake.fetch))
        XCTAssertNil(ProxyGeoResolver.resolve(proxy: nil, password: nil, nodeHint: "node-07", fetch: fake.fetch))
        XCTAssertTrue(fake.urls.isEmpty)
    }

    func testResolveSystemDirectMapsJapanExitToJapaneseAndTokyo() throws {
        let result = try XCTUnwrap(ProxyGeoResolver.resolveSystemDirect { url, _ in
            if url == Self.ipwhois {
                return #"{"success":true,"country_code":"JP","timezone":{"id":"Asia/Tokyo"}}"#
            }
            return nil
        })
        XCTAssertEqual(result.countryCode, "JP")
        XCTAssertEqual(result.languages, ["ja-JP", "ja"])
        XCTAssertEqual(result.timeZoneIdentifier, "Asia/Tokyo")
        XCTAssertEqual(result.source, .lookup(Self.ipwhois))
    }

    func testResolveSystemDirectAbortsPromptlyOnCancellation() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func bump() -> Int {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count
            }
        }
        let counter = Counter()
        let result = ProxyGeoResolver.resolveSystemDirect(
            timeout: 5,
            isCancelled: { counter.count >= 1 },
            fetch: { _, _, _ in
                _ = counter.bump()
                return nil
            }
        )
        XCTAssertNil(result)
        XCTAssertEqual(counter.count, 1, "取消后不得继续请求后续端点")
    }

    func testSystemDirectFetchCancelsOversizedStream() throws {
        let serverFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { close(serverFD) }

        var yes: Int32 = 1
        setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        XCTAssertEqual(listen(serverFD, 4), 0)

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(serverFD, $0, &len)
            }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        let served = expectation(description: "served oversized stream")
        DispatchQueue.global(qos: .userInitiated).async {
            defer { served.fulfill() }
            let clientFD = accept(serverFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { close(clientFD) }
            var reqBuf = [UInt8](repeating: 0, count: 1024)
            _ = read(clientFD, &reqBuf, reqBuf.count)
            // 不带 Content-Length，分块连续写入超过 64 KiB 以验证流式截断
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n"
            _ = header.withCString { write(clientFD, $0, strlen($0)) }
            let chunk = [UInt8](repeating: UInt8(ascii: "A"), count: 16_384)
            for _ in 0..<8 {
                let written = chunk.withUnsafeBytes { write(clientFD, $0.baseAddress, $0.count) }
                if written <= 0 { break }
            }
        }

        let started = DispatchTime.now()
        let body = ProxyGeoResolver.cancellableSystemDirectFetch(
            "http://127.0.0.1:\(port)/oversized",
            5,
            { false }
        )
        let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
        wait(for: [served], timeout: 3)
        XCTAssertNil(body, "超过 64 KiB 上限的流式响应必须被截断丢弃")
        XCTAssertLessThan(elapsedSeconds, 2.0, "超限流应立刻取消而非等到超时")
    }

    /// 真的跑一次 curl：代理端口没人监听，应当很快返回 nil，不挂住。
    func testCurlFetchToClosedProxyReturnsNil() {
        let closed = ProxySettings(name: "closed", kind: .socks5, host: "127.0.0.1", port: 9)
        let started = Date()
        XCTAssertNil(ProxyGeoResolver.curlFetch("https://ipwho.is/", closed, nil, 2))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testCurlEscape() {
        XCTAssertEqual(ProxyGeoResolver.curlEscape(#"a"b\c"#), #"a\"b\\c"#)
        XCTAssertEqual(ProxyGeoResolver.curlEscape("plain"), "plain")
        XCTAssertEqual(ProxyGeoResolver.curlEscape("a\nb\rc"), #"a\nb\rc"#, "换行和回车转义成 \\n、\\r")
        XCTAssertFalse(ProxyGeoResolver.curlEscape("x\"\nproxy = \"http://evil.invalid\"\r\n").contains(where: \.isNewline))
    }

    // MARK: - curl 的配置、参数和环境

    /// 用户名 / 密码里的引号和换行注入不了新的配置行：配置固定是 url、proxy、noproxy、proxy-user 四行。
    func testCurlConfigCannotBeInjected() {
        let proxy = ProxySettings(name: "p", kind: .socks5, host: "2001:db8::1", port: 1080, username: "al\"ice\nurl = \"http://evil.invalid/\"")
        let config = ProxyGeoResolver.curlConfig(url: "https://ipwho.is/", proxy: proxy, password: "pw\r\nproxy = \"http://evil.invalid:1\"")
        let lines = config.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines.count, 5, config)
        XCTAssertEqual(lines[0], #"url = "https://ipwho.is/""#)
        XCTAssertEqual(lines[1], #"proxy = "socks5h://[2001:db8::1]:1080""#, "IPv6 加方括号，socks5h 让 DNS 也走代理")
        XCTAssertEqual(lines[2], #"noproxy = """#, "不让任何主机绕过代理")
        XCTAssertEqual(lines[3], #"proxy-user = "al\"ice\nurl = \"http://evil.invalid/\":pw\r\nproxy = \"http://evil.invalid:1\"""#)
        XCTAssertEqual(lines[4], "")

        let http = ProxySettings(name: "h", kind: .httpConnect, host: "127.0.0.1", port: 8080)
        XCTAssertEqual(ProxyGeoResolver.curlConfig(url: "https://api.ip.sb/geoip", proxy: http, password: "ignored"),
                       "url = \"https://api.ip.sb/geoip\"\nproxy = \"http://127.0.0.1:8080\"\nnoproxy = \"\"\n", "没有用户名时不写 proxy-user")
    }

    func testCurlArgumentsAndEnvironmentAreIsolated() {
        let arguments = ProxyGeoResolver.curlArguments(timeout: 4)
        XCTAssertEqual(arguments.first, "-q", "-q 必须是第一个参数才会跳过 ~/.curlrc")
        XCTAssertEqual(
            arguments,
            ["-q", "-fsS", "--max-filesize", "65536", "--connect-timeout", "4", "--max-time", "4", "-K", "-"]
        )
        XCTAssertEqual(
            ProxyGeoResolver.curlArguments(timeout: 2.5),
            ["-q", "-fsS", "--max-filesize", "65536", "--connect-timeout", "2.5", "--max-time", "2.5", "-K", "-"],
            "默认 2.5 秒小数超时不得被截断为整数"
        )
        XCTAssertEqual(
            ProxyGeoResolver.curlArguments(timeout: 0.02),
            ["-q", "-fsS", "--max-filesize", "65536", "--connect-timeout", "0.1", "--max-time", "0.1", "-K", "-"],
            "极小超时夹紧至至少 0.1 秒"
        )
        XCTAssertFalse(arguments.contains { $0.contains("proxy") || $0.contains("@") }, "代理和账号不出现在进程参数里")

        let environment = ProxyGeoResolver.curlEnvironment
        XCTAssertEqual(Set(environment.keys), ["PATH", "LC_ALL"])
        XCTAssertFalse(environment.keys.contains { $0.lowercased().contains("proxy") || $0 == "HOME" || $0 == "CURL_HOME" })
    }

    func testResolveDefaultsTo2500msTimeout() throws {
        final class RecordedTimeout: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [TimeInterval] = []
            func append(_ value: TimeInterval) { lock.withLock { values.append(value) } }
            var all: [TimeInterval] { lock.withLock { values } }
        }
        let recorded = RecordedTimeout()
        let result = ProxyGeoResolver.resolve(proxy: proxy, password: nil, nodeHint: nil) { _, _, _, timeout in
            recorded.append(timeout)
            return #"{"success":true,"country_code":"SG"}"#
        }
        XCTAssertEqual(result?.countryCode, "SG")
        XCTAssertEqual(recorded.all, [2.5])
    }

    /// S4：首跳返回超过 128KB（256KB）chunked 劫持 HTML 响应时，立即截断强杀返回 nil，不死锁、不超时挂死，并顺延命中下一正常端点。
    func testS4OversizedChunkedHijackResponseAbortsQuicklyAndFallsBackToNextEndpoint() throws {
        let proxyServer = try StreamingHTTPProxy { rawRequest in
            let firstLine = rawRequest.components(separatedBy: "\r\n").first ?? ""
            if firstLine.contains("ipwho.is") {
                return .chunkedOverflow(chunkCount: 16, chunkSize: 16 * 1024) // 256KB 劫持响应
            }
            if firstLine.contains("api.ip.sb") {
                return .plain(#"{"country_code":"JP","timezone":"Asia/Tokyo"}"#)
            }
            return .plain("")
        }
        defer { proxyServer.stop() }

        let localProxy = ProxySettings(name: "hijack-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(proxyServer.port))

        // 1. 直接调用 curlFetch 请求返回 256KB chunked HTML 的端点，应在远短于超时的时间内截断返回 nil。
        let fetchStarted = Date()
        let directBody = ProxyGeoResolver.curlFetch("http://ipwho.is/", localProxy, nil, 2.5)
        XCTAssertNil(directBody, "超过 65536 字节的劫持响应必须被截断强杀并返回 nil")
        XCTAssertLessThan(Date().timeIntervalSince(fetchStarted), 2.0, "不能等待超时才退出")

        // 2. 在 resolve 顺序探测中，首跳超限被拒后顺延命中下一端点 api.ip.sb。
        let localFetch: ProxyGeoResolver.Fetch = { url, proxy, password, timeout in
            let plainURL = url.replacingOccurrences(of: "https://", with: "http://")
            return ProxyGeoResolver.curlFetch(plainURL, proxy, password, timeout)
        }
        let resolveStarted = Date()
        let geo = try XCTUnwrap(ProxyGeoResolver.resolve(proxy: localProxy, password: nil, nodeHint: nil, fetch: localFetch))
        XCTAssertEqual(geo.countryCode, "JP")
        XCTAssertEqual(geo.timeZoneIdentifier, "Asia/Tokyo")
        XCTAssertEqual(geo.source, .lookup(Self.ipsb))
        XCTAssertLessThan(Date().timeIntervalSince(resolveStarted), 2.5)
        XCTAssertEqual(proxyServer.requests.count, 3, "direct curlFetch(1) + resolve 首跳(1) + resolve 次跳(1)")
    }

    /// 验证共享管道执行器面对持续灌入 256KB stdout 的子进程时，边读边排空并在超限瞬间强杀回收，绝不发生 64KB 管道死锁。
    func testBoundedPipeSubprocessRunnerKillsOversizedStdoutWithoutDeadlock() {
        let started = Date()
        let data = BoundedPipeSubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "dd if=/dev/zero bs=16384 count=16 2>/dev/null"],
            maxBytes: 65_536,
            timeout: 5.0
        )
        XCTAssertNil(data)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0, "必须立即截断并强杀，不能等满 5 秒超时")
    }

    /// 验证可取消版 resolve 在请求挂起时能够立即通过 isCancelled 强杀子进程并退出。
    func testCancellableResolveAbortsPromptly() throws {
        let slowProxy = try StreamingHTTPProxy { _ in .stall(seconds: 5) }
        defer { slowProxy.stop() }
        let localProxy = ProxySettings(name: "slow-proxy", kind: .httpConnect, host: "127.0.0.1", port: Int(slowProxy.port))
        let flag = AtomicCancellationFlag()
        let deadline = Date().addingTimeInterval(0.15)

        let started = Date()
        let result = ProxyGeoResolver.resolve(
            proxy: localProxy,
            password: nil,
            nodeHint: nil,
            timeout: 2.5,
            isCancelled: {
                if !flag.isCancelled && Date() >= deadline {
                    flag.cancel()
                }
                return flag.isCancelled
            },
            fetch: { url, proxy, password, timeout, isCancelled in
                ProxyGeoResolver.cancellableCurlFetch(
                    url.replacingOccurrences(of: "https://", with: "http://"),
                    proxy,
                    password,
                    timeout,
                    isCancelled
                )
            }
        )
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
    }

    /// curl 提前退出（管道没有读端）时写配置不能触发 SIGPIPE 把整个进程杀掉（没有 F_SETNOSIGPIPE 时这个测试进程会直接退出）。
    func testWritingConfigToClosedPipeDoesNotKillProcess() throws {
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        XCTAssertFalse(ProxyGeoResolver.writeConfig(Data(repeating: 0x41, count: 4096), to: pipe.fileHandleForWriting))

        let open = Pipe()
        XCTAssertTrue(ProxyGeoResolver.writeConfig(Data("url = \"x\"\n".utf8), to: open.fileHandleForWriting))
        XCTAssertEqual(open.fileHandleForReading.readDataToEndOfFile(), Data("url = \"x\"\n".utf8), "写完会关掉写端（curl 读到 EOF）")
    }

    /// 端到端：真的跑 /usr/bin/curl 经本机一次性 HTTP 代理请求。带引号、反斜杠、换行的密码原样送达（注入的 url 不生效），
    /// 父进程设了 NO_PROXY=* / http_proxy 也照样走这个代理（子进程不继承环境变量，noproxy 为空）。
    func testCurlFetchGoesThroughProxyWithLiteralCredentials() throws {
        let server = try OneShotHTTPProxy()
        defer { server.stop() }
        let saved = ["NO_PROXY", "no_proxy", "http_proxy", "ALL_PROXY"].map { ($0, ProcessInfo.processInfo.environment[$0]) }
        setenv("NO_PROXY", "*", 1)
        setenv("no_proxy", "*", 1)
        setenv("http_proxy", "http://127.0.0.1:9", 1)
        setenv("ALL_PROXY", "socks5h://127.0.0.1:9", 1)
        defer {
            for (key, value) in saved {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        let password = "pa\"ss\\\nurl = \"http://evil.invalid/\"\r!"
        let proxy = ProxySettings(name: "local", kind: .httpConnect, host: "127.0.0.1", port: Int(server.port), username: "alice")
        let body = ProxyGeoResolver.curlFetch("http://example.invalid/geo", proxy, password, 5)
        XCTAssertEqual(body, "ok")

        let requests = server.requests
        XCTAssertEqual(requests.count, 1, "只发了一个请求（注入的 url 没生效）")
        let lines = requests.first?.components(separatedBy: "\r\n") ?? []
        XCTAssertEqual(lines.first, "GET http://example.invalid/geo HTTP/1.1")
        let expected = "Proxy-Authorization: Basic " + Data("alice:\(password)".utf8).base64EncodedString()
        XCTAssertTrue(lines.contains(expected), "账号要原样送达：\(lines)")
    }

    // MARK: - 节点名推断

    func testInferCountryFromFlags() {
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "🇺🇸 美西 01"), "US")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "IPLC 🇭🇰 02"), "HK")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "🇬🇧 London"), "GB")
    }

    func testInferCountryFromNames() {
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "日本 东京 BGP"), "JP")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "香港-HKT-03"), "HK")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "泰国曼谷 AIS"), "TH")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "los angeles cn2 gia"), "US", "地名不区分大小写")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "São Paulo 1"), "BR")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "台北 HiNet"), "TW")
    }

    func testInferCountryFromCodes() {
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "SG-01"), "SG")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "node_JP_2"), "JP")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "UK 03"), "GB")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "USA premium"), "US")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "LAX-2"), "US")
    }

    func testInferCountryAvoidsFalsePositives() {
        XCTAssertNil(ProxyGeoResolver.inferCountry(from: "node-07"))
        XCTAssertNil(ProxyGeoResolver.inferCountry(from: "us-east plus"), "两字母代码区分大小写")
        XCTAssertNil(ProxyGeoResolver.inferCountry(from: "PLUS BONUS"), "代码前后不能是字母")
        XCTAssertNil(ProxyGeoResolver.inferCountry(from: "UUID-ABCDEF"))
        XCTAssertNil(ProxyGeoResolver.inferCountry(from: ""))
    }

    func testInferCountryPrefersEarliestClue() {
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "日本 中转 美国"), "JP", "没有箭头时取最靠前的线索")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "🇸🇬 via Hong Kong"), "SG")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "HK 转 SG"), "HK")
    }

    // MARK: - Round 3：中转、港台澳、繁体、机场代码、代码边界

    /// 中转线路（入口 → 落地）按最后一段判断；最后一段看不出来再看整个名字。
    func testRelayArrowsUseLandingSegment() {
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "🇭🇰 香港 → 🇯🇵 日本 IEPL"), "JP")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "SG -> US 01"), "US")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "上海 => 香港"), "HK")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "Tokyo » 🇺🇸 LA"), "US")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "HK ➡️ JP"), "JP")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "广州 ➜ 新加坡"), "SG")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "日本 → 美国 → 德国"), "DE", "多段取最后一段")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "Tokyo → node-07"), "JP", "落地段看不出来时看整个名字")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "Tokyo →"), "JP")
    }

    /// 「中国香港」「中国台湾」「中国澳门」不是中国大陆。
    func testChinaPrefixBeforeSpecialRegions() {
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "中国香港 01"), "HK")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "中国台湾 01"), "TW")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "中国台灣 HiNet"), "TW")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "中国澳门"), "MO")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "China Hong Kong 02"), "HK")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "🇨🇳 中国 → 🇭🇰 香港"), "HK")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "中国 上海 01"), "CN", "真的是大陆时照常")
    }

    func testTraditionalChineseKeywords() {
        let cases: [(String, String)] = [
            ("美國 洛杉磯", "US"), ("台灣 01", "TW"), ("倫敦", "GB"), ("法蘭克福 Hetzner", "DE"),
            ("矽谷", "US"), ("西雅圖", "US"), ("獅城", "SG"), ("雪梨", "AU"),
        ]
        for (text, code) in cases { XCTAssertEqual(ProxyGeoResolver.inferCountry(from: text), code, text) }
    }

    func testAirportCodes() {
        let cases: [(String, String)] = [
            ("HKG-01", "HK"), ("SIN 02", "SG"), ("NRT", "JP"), ("KIX-3", "JP"), ("ICN", "KR"), ("TPE 1", "TW"),
            ("BKK", "TH"), ("LHR", "GB"), ("FRA-x", "DE"), ("AMS", "NL"), ("SFO", "US"), ("SEA-01", "US"),
        ]
        for (text, code) in cases { XCTAssertEqual(ProxyGeoResolver.inferCountry(from: text), code, text) }
    }

    /// 代码前面不能是字母或数字（「5TH」不是泰国），后面可以跟数字（「HK01」照常识别）。
    func testCodeBoundaries() {
        XCTAssertNil(ProxyGeoResolver.inferCountry(from: "5TH Avenue"))
        XCTAssertNil(ProxyGeoResolver.inferCountry(from: "x5HK"))
        XCTAssertNil(ProxyGeoResolver.inferCountry(from: "THX"))
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "HK01"), "HK")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "JP2"), "JP")
        XCTAssertEqual(ProxyGeoResolver.inferCountry(from: "[SG]02"), "SG")
    }

    // MARK: - 国家表

    func testCountryTableCoversCommonCountriesWithValidZones() {
        XCTAssertGreaterThanOrEqual(CountryLocaleTable.entries.count, 60)
        let tagPattern = "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$"
        for (code, entry) in CountryLocaleTable.entries {
            XCTAssertEqual(code.count, 2, code)
            XCTAssertEqual(code, code.uppercased(), code)
            XCTAssertNotNil(TimeZone(identifier: entry.timeZoneIdentifier), "\(code): \(entry.timeZoneIdentifier)")
            XCTAssertFalse(entry.languages.isEmpty, code)
            for tag in entry.languages {
                XCTAssertNotNil(tag.range(of: tagPattern, options: .regularExpression), "\(code): \(tag) 过不了 Profile 的语言标签校验")
            }
        }
    }

    func testCountryTableKeyEntries() throws {
        let us = try XCTUnwrap(CountryLocaleTable.locale(for: "US"))
        XCTAssertEqual(us.languages, ["en-US", "en"])
        XCTAssertEqual(us.timeZoneIdentifier, "America/Los_Angeles")
        XCTAssertEqual(CountryLocaleTable.locale(for: "jp")?.languages, ["ja-JP", "ja"], "代码不区分大小写")
        XCTAssertEqual(CountryLocaleTable.locale(for: "TH")?.timeZoneIdentifier, "Asia/Bangkok")
        XCTAssertEqual(CountryLocaleTable.locale(for: "HK")?.languages.first, "zh-HK")
        XCTAssertEqual(CountryLocaleTable.locale(for: "TW")?.languages, ["zh-TW", "zh-Hant"])
        XCTAssertEqual(CountryLocaleTable.locale(for: "TW")?.name, "Taiwan")
        XCTAssertEqual(CountryLocaleTable.locale(for: "CN")?.timeZoneIdentifier, "Asia/Shanghai")
    }

    func testUnlistedCountryUsesLikelySubtagsWithLookupTimeZone() throws {
        XCTAssertNil(CountryLocaleTable.entries["EC"], "测试前提：厄瓜多尔不在表里")
        let ecuador = try XCTUnwrap(CountryLocaleTable.locale(for: "EC", fallbackTimeZone: "America/Guayaquil"))
        XCTAssertEqual(ecuador.languages, ["es-EC", "es"])
        XCTAssertEqual(ecuador.timeZoneIdentifier, "America/Guayaquil")
        XCTAssertNil(CountryLocaleTable.locale(for: "EC"), "表里没有又没有时区时不猜")
        XCTAssertNil(CountryLocaleTable.locale(for: "EC", fallbackTimeZone: "Mars/Olympus"))
        XCTAssertNil(CountryLocaleTable.locale(for: "E1", fallbackTimeZone: "America/Guayaquil"))
        XCTAssertNil(CountryLocaleTable.locale(for: "ECU", fallbackTimeZone: "America/Guayaquil"))
    }

    // MARK: - 重启时带过去

    func testRelaunchEnvironmentRoundTrip() throws {
        for source in [ProxyGeoResult.Source.lookup(Self.ipsb), .nameHint] {
            let result = ProxyGeoResult(countryCode: "HK", languages: ["zh-HK", "zh-Hant", "en"], timeZoneIdentifier: "Asia/Hong_Kong", source: source)
            let environment = result.relaunchEnvironment
            XCTAssertEqual(environment[ProxyGeoResult.relaunchFlag], "1")
            XCTAssertEqual(ProxyGeoResult(relaunchedFrom: environment), result)
        }
    }

    func testRelaunchEnvironmentRejectsIncompleteValues() {
        let environment = ProxyGeoResult(countryCode: "JP", languages: ["ja-JP", "ja"], timeZoneIdentifier: "Asia/Tokyo", source: .nameHint)
            .relaunchEnvironment
        XCTAssertNil(ProxyGeoResult(relaunchedFrom: [:]))
        var noFlag = environment
        noFlag[ProxyGeoResult.relaunchFlag] = nil
        XCTAssertNil(ProxyGeoResult(relaunchedFrom: noFlag))
        var badZone = environment
        badZone["SAFARIER_GEO_TIMEZONE"] = "Mars/Olympus"
        XCTAssertNil(ProxyGeoResult(relaunchedFrom: badZone))
        var noLanguages = environment
        noLanguages["SAFARIER_GEO_LANGUAGES"] = ""
        XCTAssertNil(ProxyGeoResult(relaunchedFrom: noLanguages))
    }
}

/// 测试用的本机 HTTP 代理：监听 127.0.0.1 的随机端口，记下每个请求头，回 `200 ok`。
final class OneShotHTTPProxy: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var recorded: [String] = []

    var requests: [String] { lock.lock(); defer { lock.unlock() }; return recorded }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        listener = fd
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while !(String(data: data, encoding: .utf8) ?? "").contains("\r\n\r\n") {
                let count = read(client, &buffer, buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            lock.lock()
            recorded.append(String(data: data, encoding: .utf8) ?? "")
            lock.unlock()
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
            _ = response.withCString { write(client, $0, strlen($0)) }
            close(client)
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }
}

/// 支持返回普通 JSON、超大 chunked HTML 流或阻塞响应的本地测试 HTTP 代理。
private final class StreamingHTTPProxy: @unchecked Sendable {
    enum ResponseMode: Sendable {
        case plain(String)
        case chunkedOverflow(chunkCount: Int, chunkSize: Int)
        case stall(seconds: TimeInterval)
    }

    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var recorded: [String] = []
    private let handler: @Sendable (String) -> ResponseMode

    var requests: [String] { lock.withLock { recorded } }

    init(handler: @escaping @Sendable (String) -> ResponseMode) throws {
        self.handler = handler
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        self.listener = fd
        self.port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            Thread.detachNewThread { [self] in handleClient(client) }
        }
    }

    private func handleClient(_ client: Int32) {
        _ = fcntl(client, F_SETNOSIGPIPE, 1)
        defer { close(client) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !(String(data: data, encoding: .utf8) ?? "").contains("\r\n\r\n") {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        let rawRequest = String(data: data, encoding: .utf8) ?? ""
        lock.withLock { recorded.append(rawRequest) }

        switch handler(rawRequest) {
        case .plain(let body):
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            _ = writeAll(client: client, bytes: Array((header + body).utf8))
        case .chunkedOverflow(let chunkCount, let chunkSize):
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            guard writeAll(client: client, bytes: Array(header.utf8)) else { return }
            let prefix = "<html><body>"
            let payload = prefix + String(repeating: "H", count: max(0, chunkSize - prefix.utf8.count))
            let chunkHeader = "\(String(payload.utf8.count, radix: 16))\r\n"
            let chunkFrame = Array((chunkHeader + payload + "\r\n").utf8)
            for _ in 0..<chunkCount {
                guard writeAll(client: client, bytes: chunkFrame) else { return }
                usleep(2_000)
            }
            _ = writeAll(client: client, bytes: Array("0\r\n\r\n".utf8))
        case .stall(let seconds):
            Thread.sleep(forTimeInterval: seconds)
        }
    }

    private func writeAll(client: Int32, bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < rawBuf.count {
                let written = write(client, base.advanced(by: offset), rawBuf.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }
}

import Foundation
import SafarierCore

/// 保留网络模块原有的公开类型名，地区映射由 Core 与 Runner 共用。
public typealias CountryLocale = SafarierCore.CountryLocale
public typealias CountryLocaleTable = SafarierCore.CountryLocaleTable

/// 跟随代理时解析出的语言和时区。
public struct ProxyGeoResult: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// 经代理请求 GeoIP 接口得到（参数是接口地址）。
        case lookup(String)
        /// 探测失败时按节点名 / 代理名里的国家线索推断。
        case nameHint
    }

    public let countryCode: String
    public let languages: [String]
    public let timeZoneIdentifier: String
    public let source: Source

    public init(countryCode: String, languages: [String], timeZoneIdentifier: String, source: Source) {
        self.countryCode = countryCode
        self.languages = languages
        self.timeZoneIdentifier = timeZoneIdentifier
        self.source = source
    }

    /// 语言跟随代理时 Runner 要带着新的 `-AppleLanguages` 重新启动自己；解析结果经环境变量带过去，
    /// 重新启动后直接用，不再探测一次（也不会再重启）。
    public static let relaunchFlag = "SAFARIER_GEO_RELAUNCHED"
    static let countryKey = "SAFARIER_GEO_COUNTRY", languagesKey = "SAFARIER_GEO_LANGUAGES"
    static let timeZoneKey = "SAFARIER_GEO_TIMEZONE", sourceKey = "SAFARIER_GEO_SOURCE"

    public var relaunchEnvironment: [String: String] {
        let sourceValue: String
        switch source {
        case .lookup(let url): sourceValue = "lookup:" + url
        case .nameHint: sourceValue = "name"
        }
        return [
            Self.relaunchFlag: "1", Self.countryKey: countryCode, Self.languagesKey: languages.joined(separator: ","),
            Self.timeZoneKey: timeZoneIdentifier, Self.sourceKey: sourceValue,
        ]
    }

    public init?(relaunchedFrom environment: [String: String]) {
        guard environment[Self.relaunchFlag] == "1",
              let country = environment[Self.countryKey], !country.isEmpty,
              let languages = environment[Self.languagesKey]?.split(separator: ",").map(String.init), !languages.isEmpty,
              let timeZone = environment[Self.timeZoneKey], TimeZone(identifier: timeZone) != nil
        else { return nil }
        let raw = environment[Self.sourceKey] ?? ""
        let source: Source = raw.hasPrefix("lookup:") ? .lookup(String(raw.dropFirst(7))) : .nameHint
        self.init(countryCode: country, languages: languages, timeZoneIdentifier: timeZone, source: source)
    }
}

/// 按出口 IP 推断国家，再给出语言和时区。
///
/// 配置了代理的环境：探测一律经代理（`resolve`，socks5h 让 DNS 也在代理那端解析），不会退回直连。
/// 直连环境（`resolveDirect`）：和它的网页一样走系统的路由和系统代理设置，跟上系统级 VPN 的出口。
/// 依次请求 ipwho.is、api.ip.sb、Cloudflare trace，每个最多 `timeout` 秒，有一个成功就停。
/// 都失败时按节点名里的国家线索（国旗、国家/城市名、两字母代码）推断；还不行返回 nil，调用方沿用系统设置。
public enum ProxyGeoResolver {
    public enum EndpointKind: Sendable { case ipwhois, ipsb, cloudflareTrace }

    public static let endpoints: [(url: String, kind: EndpointKind)] = [
        ("https://ipwho.is/", .ipwhois),
        ("https://api.ip.sb/geoip", .ipsb),
        ("https://www.cloudflare.com/cdn-cgi/trace", .cloudflareTrace),
    ]

    /// 直连系统网络（含本机 TUN / 系统代理）取一个 URL 的正文；失败返回 nil。测试里可替换成假的。
    public typealias DirectFetch = @Sendable (_ url: String, _ timeout: TimeInterval) -> String?
    /// 支持协作式取消的直连系统网络取正文回调；供 GUI 等需要提前中断请求的调用方使用。
    public typealias CancellableDirectFetch = @Sendable (
        _ url: String,
        _ timeout: TimeInterval,
        _ isCancelled: @escaping @Sendable () -> Bool
    ) -> String?

    /// 经代理取一个 URL 的正文；失败返回 nil。测试里替换成假的。
    public typealias Fetch = @Sendable (_ url: String, _ proxy: ProxySettings, _ password: String?, _ timeout: TimeInterval) -> String?
    /// 支持协作式取消的经代理取正文回调；供 GUI 等需要提前中断子进程的调用方使用。
    public typealias CancellableFetch = @Sendable (
        _ url: String,
        _ proxy: ProxySettings,
        _ password: String?,
        _ timeout: TimeInterval,
        _ isCancelled: @escaping @Sendable () -> Bool
    ) -> String?

    /// 仅用于普通直连（未配置代理且未开启「强制使用本机网络」）：按当前系统网络 / TUN 出口探测国家并映射语言与时区。
    /// 配置了代理或开启本机物理网卡隔离时严禁调用本方法，须走 `resolve(proxy:...)` 保持 Fail-Closed。
    public static func resolveSystemDirect(
        timeout: TimeInterval = 2.5,
        fetch: DirectFetch = systemDirectFetch
    ) -> ProxyGeoResult? {
        resolveSystemDirectImpl(
            timeout: timeout,
            isCancelled: { Task.isCancelled },
            fetch: { url, timeout, _ in fetch(url, timeout) }
        )
    }

    /// 可取消版本：`isCancelled` 不设默认值以避免与 `resolveSystemDirect(timeout:fetch:)` 产生重载二义性。
    public static func resolveSystemDirect(
        timeout: TimeInterval = 2.5,
        isCancelled: @escaping @Sendable () -> Bool,
        fetch: CancellableDirectFetch = cancellableSystemDirectFetch
    ) -> ProxyGeoResult? {
        resolveSystemDirectImpl(
            timeout: timeout,
            isCancelled: isCancelled,
            fetch: fetch
        )
    }

    private static func resolveSystemDirectImpl(
        timeout: TimeInterval,
        isCancelled: @escaping @Sendable () -> Bool,
        fetch: CancellableDirectFetch
    ) -> ProxyGeoResult? {
        for endpoint in endpoints {
            if isCancelled() { return nil }
            guard let body = fetch(endpoint.url, timeout, isCancelled),
                  let parsed = parse(body, kind: endpoint.kind),
                  let result = result(country: parsed.country, timeZone: parsed.timeZone, source: .lookup(endpoint.url))
            else { continue }
            return result
        }
        return nil
    }

    public static func resolve(
        proxy: ProxySettings?,
        password: String?,
        nodeHint: String?,
        timeout: TimeInterval = 2.5,
        fetch: Fetch = curlFetch
    ) -> ProxyGeoResult? {
        resolveImpl(
            proxy: proxy,
            password: password,
            nodeHint: nodeHint,
            timeout: timeout,
            isCancelled: { Task.isCancelled },
            fetch: { url, proxy, password, timeout, _ in
                fetch(url, proxy, password, timeout)
            }
        )
    }

    /// 可取消版本：`isCancelled` 不设默认值以避免与 `resolve(proxy:password:nodeHint:timeout:fetch:)` 产生重载二义性。
    public static func resolve(
        proxy: ProxySettings?,
        password: String?,
        nodeHint: String?,
        timeout: TimeInterval = 2.5,
        isCancelled: @escaping @Sendable () -> Bool,
        fetch: CancellableFetch = cancellableCurlFetch
    ) -> ProxyGeoResult? {
        resolveImpl(
            proxy: proxy,
            password: password,
            nodeHint: nodeHint,
            timeout: timeout,
            isCancelled: isCancelled,
            fetch: fetch
        )
    }

    private static func resolveImpl(
        proxy: ProxySettings?,
        password: String?,
        nodeHint: String?,
        timeout: TimeInterval,
        isCancelled: @escaping @Sendable () -> Bool,
        fetch: CancellableFetch
    ) -> ProxyGeoResult? {
        if let proxy {
            for endpoint in endpoints {
                if isCancelled() { return nil }
                guard let body = fetch(endpoint.url, proxy, password, timeout, isCancelled),
                      let parsed = parse(body, kind: endpoint.kind),
                      let result = result(country: parsed.country, timeZone: parsed.timeZone, source: .lookup(endpoint.url))
                else { continue }
                return result
            }
        }
        if isCancelled() { return nil }
        for hint in [nodeHint, proxy?.name].compactMap({ $0 }) {
            if let code = inferCountry(from: hint), let result = result(country: code, timeZone: nil, source: .nameHint) {
                return result
            }
        }
        return nil
    }

    /// 按系统的网络设置取一个 URL 的正文；失败返回 nil。测试里替换成假的。
    public typealias DirectFetch = @Sendable (_ url: String, _ timeout: TimeInterval) -> String?

    /// 直连环境的出口探测。只给出站为「直连」的环境用；配置了代理的环境永远走 `resolve`，不会退回直连探测。
    /// 没有节点名可推断：全部失败返回 nil，调用方沿用系统设置。
    public static func resolveDirect(timeout: TimeInterval = 4, fetch: DirectFetch = systemFetch) -> ProxyGeoResult? {
        for endpoint in endpoints {
            guard let body = fetch(endpoint.url, timeout),
                  let parsed = parse(body, kind: endpoint.kind),
                  let result = result(country: parsed.country, timeZone: parsed.timeZone, source: .lookup(endpoint.url))
            else { continue }
            return result
        }
        return nil
    }

    static func result(country: String, timeZone: String?, source: ProxyGeoResult.Source) -> ProxyGeoResult? {
        let validTimeZone = timeZone.flatMap { TimeZone(identifier: $0) != nil ? $0 : nil }
        guard let locale = CountryLocaleTable.locale(for: country, fallbackTimeZone: validTimeZone) else { return nil }
        return ProxyGeoResult(
            countryCode: country.uppercased(),
            languages: locale.languages,
            timeZoneIdentifier: validTimeZone ?? locale.timeZoneIdentifier,
            source: source
        )
    }

    /// 解析接口正文，得到国家代码和（可能有的）时区。
    public static func parse(_ body: String, kind: EndpointKind) -> (country: String, timeZone: String?)? {
        switch kind {
        case .ipwhois:
            guard let json = jsonObject(body), (json["success"] as? Bool) != false,
                  let country = json["country_code"] as? String, country.count == 2 else { return nil }
            return (country.uppercased(), (json["timezone"] as? [String: Any])?["id"] as? String)
        case .ipsb:
            guard let json = jsonObject(body), let country = json["country_code"] as? String, country.count == 2 else { return nil }
            return (country.uppercased(), json["timezone"] as? String)
        case .cloudflareTrace:
            for line in body.split(whereSeparator: \.isNewline) where line.hasPrefix("loc=") {
                let country = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                if country.count == 2, country != "XX", country != "T1" { return (country.uppercased(), nil) }
            }
            return nil
        }
    }

    private static func jsonObject(_ body: String) -> [String: Any]? {
        guard let data = body.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: - 名字里的国家线索

    /// 国家/城市名（不区分大小写的子串）和中文名。两字母代码另按整词匹配（区分大小写，避免把英文单词当成代码）。
    static let nameKeywords: [(code: String, words: [String])] = [
        ("US", ["United States", "America", "Los Angeles", "New York", "San Jose", "Silicon Valley", "Seattle", "Chicago", "Dallas", "Miami", "Ashburn", "美国", "美國", "洛杉矶", "纽约", "硅谷", "矽谷", "西雅图", "西雅圖", "芝加哥"]),
        ("JP", ["Japan", "Tokyo", "Osaka", "日本", "东京", "東京", "大阪"]),
        ("SG", ["Singapore", "新加坡", "狮城", "獅城"]),
        ("TH", ["Thailand", "Bangkok", "泰国", "泰國", "曼谷"]),
        ("HK", ["Hong Kong", "HongKong", "香港"]),
        ("TW", ["Taiwan", "Taipei", "台湾", "台灣", "臺灣", "台北", "臺北"]),
        ("KR", ["Korea", "Seoul", "韩国", "韓國", "首尔", "首爾"]),
        ("GB", ["United Kingdom", "Britain", "England", "London", "英国", "英國", "伦敦", "倫敦"]),
        ("DE", ["Germany", "Frankfurt", "Berlin", "德国", "德國", "法兰克福", "法蘭克福"]),
        ("FR", ["France", "Paris", "法国", "法國", "巴黎"]),
        ("AU", ["Australia", "Sydney", "Melbourne", "澳洲", "澳大利亚", "悉尼", "雪梨"]),
        ("CA", ["Canada", "Toronto", "Vancouver", "Montreal", "加拿大", "多伦多", "温哥华"]),
        ("NL", ["Netherlands", "Amsterdam", "荷兰"]),
        ("IN", ["India", "Mumbai", "印度", "孟买"]),
        ("MY", ["Malaysia", "Kuala Lumpur", "马来西亚"]),
        ("VN", ["Vietnam", "Viet Nam", "Hanoi", "Ho Chi Minh", "越南"]),
        ("PH", ["Philippines", "Manila", "菲律宾"]),
        ("ID", ["Indonesia", "Jakarta", "印尼", "印度尼西亚"]),
        ("RU", ["Russia", "Moscow", "俄罗斯", "莫斯科"]),
        ("TR", ["Turkey", "Türkiye", "Istanbul", "土耳其"]),
        ("BR", ["Brazil", "Sao Paulo", "São Paulo", "巴西"]),
        ("IT", ["Italy", "Milan", "意大利"]),
        ("ES", ["Spain", "Madrid", "西班牙"]),
        ("CN", ["China", "Shanghai", "Beijing", "中国", "上海", "北京"]),
        ("MO", ["Macau", "Macao", "澳门", "澳門"]),
        ("AE", ["United Arab Emirates", "Dubai", "迪拜", "阿联酋"]),
    ]

    static let nameCodes: Set<String> = ["US", "USA", "JP", "SG", "TH", "HK", "TW", "KR", "UK", "GB", "DE", "FR", "AU", "CA", "NL", "MY", "VN", "PH", "ID", "RU", "TR", "BR", "IT", "ES", "MO", "AE", "LA", "NYC", "SJC", "LAX"]

    /// 中转节点名里的箭头（`入口 → 落地`）：真正的出口是最后一段。
    static let relayArrows = ["→", "➜", "➡️", "➡", "->", "=>", "»"]
    /// 名字里写了这些地区时，「中国 / China」只是前缀（「中国香港」「中国台湾」），不算中国大陆。
    static let specialRegionMarkers = ["香港", "台湾", "台灣", "臺灣", "澳门", "澳門", "Hong Kong", "HongKong", "Taiwan", "Macau", "Macao"]
    /// 节点名里常见的机场三字码 → 国家。
    static let airportCodes: [String: String] = [
        "HKG": "HK", "SIN": "SG", "NRT": "JP", "KIX": "JP", "ICN": "KR", "TPE": "TW",
        "BKK": "TH", "LHR": "GB", "FRA": "DE", "AMS": "NL", "SFO": "US", "SEA": "US",
    ]

    /// 推断节点名里的国家。中转线路（带箭头）先看最后一段（落地），看不出来再看整个名字。
    public static func inferCountry(from text: String) -> String? {
        if let arrow = relayArrows.compactMap({ text.range(of: $0, options: .backwards) }).max(by: { $0.lowerBound < $1.lowerBound }),
           let landing = inferCountryIgnoringRelay(from: String(text[arrow.upperBound...])) {
            return landing
        }
        return inferCountryIgnoringRelay(from: text)
    }

    /// 按出现位置最靠前的线索推断国家（位置统一用原文的 UTF-16 偏移）。
    static func inferCountryIgnoringRelay(from text: String) -> String? {
        let ns = text as NSString
        let mainlandIsPrefix = specialRegionMarkers.contains { ns.range(of: $0, options: .caseInsensitive).location != NSNotFound }
        var best: (position: Int, code: String)?
        func consider(_ position: Int, _ code: String) {
            if mainlandIsPrefix, code == "CN" { return }
            if best == nil || position < best!.position { best = (position, code) }
        }
        // 国旗：两个连续的 Regional Indicator Symbol。
        var offset = 0
        var previous: UInt32?
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if let first = previous, (0x1F1E6...0x1F1FF).contains(value) {
                let code = String(UnicodeScalar(first - 0x1F1E6 + 65)!) + String(UnicodeScalar(value - 0x1F1E6 + 65)!)
                consider(offset - 2, code == "UK" ? "GB" : code)
                previous = nil
            } else {
                previous = (0x1F1E6...0x1F1FF).contains(value) ? value : nil
            }
            offset += scalar.utf16.count
        }
        for (code, words) in nameKeywords {
            for word in words {
                let range = ns.range(of: word, options: [.caseInsensitive, .diacriticInsensitive])
                if range.location != NSNotFound { consider(range.location, code) }
            }
        }
        // 两字母国家代码、常见三字母城市 / 机场代码：区分大小写；前面不能是字母或数字（「5TH」不算泰国），
        // 后面不能是字母（「HK01」这种带编号的照常识别）。
        let codes = nameCodes.union(airportCodes.keys)
        let pattern = "(?<![A-Za-z0-9])(" + codes.sorted { $0.count > $1.count }.joined(separator: "|") + ")(?![A-Za-z])"
        if let regex = try? NSRegularExpression(pattern: pattern) {
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let token = ns.substring(with: match.range(at: 1))
                if let country = airportCodes[token] {
                    consider(match.range.location, country)
                    continue
                }
                switch token {
                case "USA", "LA", "NYC", "SJC", "LAX": consider(match.range.location, "US")
                case "UK": consider(match.range.location, "GB")
                default: consider(match.range.location, token)
                }
            }
        }
        return best?.code
    }

    // MARK: - 按系统设置请求

    /// Not `curl`: it ignores the system's proxy settings, which is all that many VPN apps change. WebKit follows them, so
    /// the lookup would see another exit than the pages.
    public static let systemFetch: DirectFetch = { url, timeout in
        guard let url = URL(string: url) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        // The default one names this app. The services know the other lookups as curl.
        configuration.httpAdditionalHeaders = ["User-Agent": "curl/8.7.1"]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        final class Box: @unchecked Sendable { var body: String? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        session.dataTask(with: url) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { box.body = data.flatMap { String(data: $0, encoding: .utf8) } }
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + timeout + 1) == .success else { return nil }
        return box.body
    }

    // MARK: - 经代理请求

    static let maxResponseBytes = 65_536

    /// 经系统网络（原生继承 macOS 系统代理与 TUN 路由，与普通直连 WKWebView 一致）获取 GeoIP 正文。
    public static let systemDirectFetch: DirectFetch = { urlString, timeout in
        performSystemDirectFetch(urlString: urlString, timeout: timeout, isCancelled: { Task.isCancelled })
    }

    public static let cancellableSystemDirectFetch: CancellableDirectFetch = { urlString, timeout, isCancelled in
        performSystemDirectFetch(urlString: urlString, timeout: timeout, isCancelled: isCancelled)
    }

    private final class BoundedDirectFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let maxBytes: Int
        let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var buffer = Data()
        private var rejected = false
        private var finished = false

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        func resultData() -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return rejected ? nil : buffer
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  response.expectedContentLength <= Int64(maxBytes) else {
                markRejected()
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            let overflow = rejected || buffer.count + data.count > maxBytes
            if overflow {
                rejected = true
                buffer.removeAll(keepingCapacity: false)
            } else {
                buffer.append(data)
            }
            lock.unlock()
            if overflow {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if error != nil {
                markRejected()
            }
            lock.lock()
            let shouldSignal = !finished
            finished = true
            lock.unlock()
            if shouldSignal {
                semaphore.signal()
            }
        }

        private func markRejected() {
            lock.lock()
            rejected = true
            buffer.removeAll(keepingCapacity: false)
            lock.unlock()
        }
    }

    private static func performSystemDirectFetch(
        urlString: String,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) -> String? {
        if isCancelled() { return nil }
        guard let url = URL(string: urlString) else { return nil }
        let safeTimeout = clampedTimeout(timeout)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = safeTimeout
        config.timeoutIntervalForResource = safeTimeout
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let delegate = BoundedDirectFetchDelegate(maxBytes: maxResponseBytes)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: safeTimeout)
        request.httpMethod = "GET"
        let task = session.dataTask(with: request)
        task.resume()

        let deadline = DispatchTime.now() + safeTimeout + 0.5
        while true {
            if isCancelled() {
                task.cancel()
                return nil
            }
            let now = DispatchTime.now()
            if now >= deadline {
                task.cancel()
                return nil
            }
            let step = min(deadline, now + .milliseconds(50))
            if delegate.semaphore.wait(timeout: step) == .success {
                break
            }
        }
        if isCancelled() { return nil }
        return delegate.resultData().flatMap { String(data: $0, encoding: .utf8) }
    }

    /// 用系统自带的 /usr/bin/curl 经代理请求：socks5h（DNS 也走代理）或 HTTP CONNECT。
    /// 代理地址和账号经标准输入的配置传给 curl（`-K -`），不出现在进程参数里。
    /// 不读 ~/.curlrc（`-q`）、不继承环境变量（http_proxy / NO_PROXY 等都不生效）、`noproxy` 置空，保证一定走这个代理。
    public static let curlFetch: Fetch = { url, proxy, password, timeout in
        performCurlFetch(url: url, proxy: proxy, password: password, timeout: timeout, isCancelled: { Task.isCancelled })
    }

    public static let cancellableCurlFetch: CancellableFetch = { url, proxy, password, timeout, isCancelled in
        performCurlFetch(url: url, proxy: proxy, password: password, timeout: timeout, isCancelled: isCancelled)
    }

    private static func performCurlFetch(
        url: String,
        proxy: ProxySettings,
        password: String?,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) -> String? {
        let safeTimeout = clampedTimeout(timeout)
        let configData = Data(curlConfig(url: url, proxy: proxy, password: password).utf8)
        guard let data = BoundedPipeSubprocessRunner.run(
            arguments: curlArguments(timeout: safeTimeout),
            environment: curlEnvironment,
            stdinData: configData,
            maxBytes: maxResponseBytes,
            timeout: safeTimeout + 0.5,
            isCancelled: isCancelled
        ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// curl 的子进程环境：只有 PATH 和 LC_ALL，没有任何 *_proxy、CURL_HOME、HOME。
    static let curlEnvironment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]

    /// `-q` 必须是第一个参数才会跳过 ~/.curlrc。
    static func curlArguments(timeout: TimeInterval) -> [String] {
        let formattedTimeout = formatTimeout(timeout)
        return [
            "-q",
            "-fsS",
            "--max-filesize", "\(maxResponseBytes)",
            "--connect-timeout", formattedTimeout,
            "--max-time", formattedTimeout,
            "-K", "-",
        ]
    }

    private static func clampedTimeout(_ timeout: TimeInterval) -> TimeInterval {
        timeout.isFinite ? max(0.1, timeout) : 2.5
    }

    private static func formatTimeout(_ timeout: TimeInterval) -> String {
        var text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), clampedTimeout(timeout))
        if text.contains(".") {
            while text.last == "0" { text.removeLast() }
            if text.last == "." { text.removeLast() }
        }
        return text
    }

    /// 经标准输入交给 curl 的配置：每行一条，值都在引号里并转义，用户名 / 密码里的引号、换行注入不了新的配置行。
    static func curlConfig(url: String, proxy: ProxySettings, password: String?) -> String {
        let rawHost = proxy.host.withoutIPv6Brackets
        let host = rawHost.contains(":") ? "[\(rawHost)]" : rawHost
        let scheme = proxy.kind == .socks5 ? "socks5h" : "http"
        var config = "url = \"\(curlEscape(url))\"\nproxy = \"\(curlEscape("\(scheme)://\(host):\(proxy.port)"))\"\nnoproxy = \"\"\n"
        if let username = proxy.username, !username.isEmpty {
            config += "proxy-user = \"\(curlEscape(username)):\(curlEscape(password ?? ""))\"\n"
        }
        return config
    }

    /// 写配置并关掉 curl 的标准输入。curl 提前退出（管道没有读端）时，写入默认会触发 SIGPIPE 直接杀掉整个进程，
    /// `write(contentsOf:)` 的抛错接不住；先给这个管道设 F_SETNOSIGPIPE，写失败就只是返回 false。
    static func writeConfig(_ data: Data, to handle: FileHandle) -> Bool {
        BoundedPipeSubprocessRunner.writePipeDataAndClose(data, to: handle)
    }

    static func curlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }
}

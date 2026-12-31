import CryptoKit
import Foundation
import WebKit

/// 拦截网页和扩展对本机、局域网地址的请求，用 WebKit 原生内容拦截规则实现，不向网页注入脚本。
///
/// 系统网络层不给回环和私网地址走环境代理。公网网页可以用 https:// 或 wss:// 连本机和局域网端口，
/// 按失败耗时判断端口是否开着，从而识别本机代理、远程桌面等软件和局域网设备，并把同一台 Mac 上的环境关联起来。
/// 顶层文档本身是本地地址（用户直接打开的路由器后台、本机开发服务器）或本地文件时放行。
///
/// 只能按 URL 里的主机判断：解析到本地地址的公网域名在直连环境里拦不住；走代理的环境由代理在远端解析域名，连不到本机。
public enum LocalNetworkGuard {
    /// URL 中主机部分之前的内容：协议和可选的用户信息。
    private static let prefix = "^[a-z]+://([^/?#@]*@)?"
    private static let octet = "[0-9]+"

    /// 主机部分的正则。WebKit 的拦截规则正则不支持 `|`，每种地址各一条。WebKit 匹配的是规范化后的 URL：
    /// IPv4 的十进制、十六进制等写法都会变成点分十进制，IPv6 小写并压缩。
    static let hostPatterns: [String] = {
        func ipv4(_ head: String, octets: Int) -> String {
            head + Array(repeating: octet, count: octets).joined(separator: "\\.") + "[:/]"
        }
        return [
            ipv4("127\\.", octets: 3),            // 回环 127.0.0.0/8
            ipv4("0\\.", octets: 3),              // 0.0.0.0/8，连接时等同本机
            ipv4("10\\.", octets: 3),             // 私网 10.0.0.0/8
            ipv4("172\\.1[6-9]\\.", octets: 2),   // 私网 172.16.0.0/12
            ipv4("172\\.2[0-9]\\.", octets: 2),
            ipv4("172\\.3[01]\\.", octets: 2),
            ipv4("192\\.168\\.", octets: 2),      // 私网 192.168.0.0/16
            ipv4("169\\.254\\.", octets: 2),      // 链路本地 169.254.0.0/16
            ipv4("100\\.6[4-9]\\.", octets: 2),   // 运营商级 NAT 100.64.0.0/10（Tailscale 等组网也用它）
            ipv4("100\\.[7-9][0-9]\\.", octets: 2),
            ipv4("100\\.1[01][0-9]\\.", octets: 2),
            ipv4("100\\.12[0-7]\\.", octets: 2),
            "\\[::1?\\][:/]",                     // IPv6 回环 ::1 和未指定地址 ::
            "\\[::ffff:",                         // IPv4 映射地址，统一拦截
            "\\[fe[89ab][0-9a-f]:",               // IPv6 链路本地 fe80::/10
            "\\[f[cd][0-9a-f][0-9a-f]:",          // IPv6 唯一本地 fc00::/7
            "([^/?#@:]*\\.)?localhost\\.?[:/]",
            "[^/?#@:]+\\.local\\.?[:/]",          // mDNS（Bonjour）
            "([^/?#@:]*\\.)?home\\.arpa\\.?[:/]", // RFC 8375 家庭网络保留域
        ]
    }()

    static var urlPatterns: [String] { hostPatterns.map { prefix + $0 } }

    /// 顶层文档是这些地址时整页放行。
    static var trustedTopURLPatterns: [String] { urlPatterns + ["^file:"] }

    private static let localExpressions: [NSRegularExpression] = urlPatterns.map {
        try! NSRegularExpression(pattern: $0, options: .caseInsensitive)
    }

    /// URL 的主机是本机、局域网地址或本地名字（和拦截规则同一套正则）。WebKit 交来的 URL 已经规范化。
    public static func isLocal(_ url: URL) -> Bool {
        let normalized: String
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           components.host != nil,
           components.percentEncodedPath.isEmpty {
            // URL 含主机但无路径（含 `http://127.0.0.1`、`http://127.0.0.1?probe=1`、`http://[::1]#x`）时
            // 统一规范补 `/`，确保与以 `[:/]` 结尾的主机正则完全一致。
            components.percentEncodedPath = "/"
            normalized = components.url?.absoluteString ?? url.absoluteString
        } else {
            normalized = url.absoluteString
        }
        return localExpressions.contains {
            $0.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) != nil
        }
    }

    /// The same rule for a bare host name or IP address, as `UserScriptHost.canonical` writes it.
    public static func isLocal(host: String) -> Bool {
        // An address the system reports may name its interface (`fe80::1%en0`).
        let name = host.prefix { $0 != "%" }
        return URL(string: name.contains(":") ? "http://[\(name)]/" : "http://\(name)/").map { isLocal($0) } ?? true
    }

    /// 从这里发起的导航可以去本地地址：本身就在本地地址上的网页，或本地文件。
    public static func isTrustedSource(_ url: URL) -> Bool {
        url.isFileURL || isLocal(url)
    }

    /// 顶层导航（标签、弹窗的主框架）能不能去 `url`。内容拦截规则按顶层 URL 放行本地页面，
    /// 所以网页、扩展把标签或弹窗跳到本地地址时要在这里按发起方判断。放行：
    /// - 浏览器自己发起的载入（地址栏、历史、启动页签、Agent、刷新按钮）及其在同一地址内的重定向；
    /// - 后退、前进到这个标签历史里已有的页面：历史里的本地页面打开时都经过同样的判断，
    ///   网页借历史遍历只能回到这些固定地址，选不了别的端口；
    /// - 本身在本地地址上的网页或本地文件发起的跳转。
    public static func allowsTopLevelNavigation(to url: URL, from source: URL?, browserInitiated: Bool, revisitsHistory: Bool) -> Bool {
        guard isLocal(url) else { return true }
        if browserInitiated || revisitsHistory { return true }
        return source.map(isTrustedSource) ?? false
    }

    /// 写进环境日志的拦截原因。不带网址：本机应用的授权回调等网址里可能有授权码。
    public static let blockedNavigationLog = "[local-network] 拦截了网页或扩展发起的本地地址导航\n"
    public static let blockedWindowLog = "[local-network] 拦截了网页打开的本地地址窗口\n"

    /// `url` 还在 `loading` 这次载入的地址上：协议、主机、端口相同，路径不管（地址栏补全的网址和 WebKit 规范化后的网址
    /// 可能差一个末尾的 `/`）。另外只放行一个方向的协议升级：同一主机从 http 默认端口到 https 默认端口
    /// （路由器、NAS 常把 http:// 重定向到 https://）；降级和其它端口组合都不算。
    public static func continues(loading: URL, at url: URL) -> Bool {
        func endpoint(_ url: URL) -> (scheme: String, host: String, port: Int)? {
            guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
                  let port = url.port ?? ["http": 80, "ws": 80, "https": 443, "wss": 443][scheme] else { return nil }
            return (scheme, host, port)
        }
        guard let from = endpoint(loading), let to = endpoint(url), from.host == to.host else { return false }
        if from.scheme == to.scheme { return from.port == to.port }
        return from.scheme == "http" && from.port == 80 && to.scheme == "https" && to.port == 443
    }

    /// 内容拦截规则 JSON：每种本地地址一条 block 规则，顶层文档本身是本地地址时不生效。不限资源类型，
    /// 包括 fetch、WebSocket、图片、子框架和 ping。
    public static let encodedRules: String = {
        let rules: [[String: Any]] = urlPatterns.map { pattern in
            ["trigger": ["url-filter": pattern, "unless-top-url": trustedTopURLPatterns], "action": ["type": "block"]]
        }
        let data = try! JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }()

    /// 规则内容决定的标识符：规则改了就换一个，编译缓存不会沿用旧规则。
    public static let identifier: String = {
        let digest = SHA256.hash(data: Data(encodedRules.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "sh.safarier.local-network-guard.\(digest)"
    }()

    public enum LoadError: Error, Equatable {
        case storeUnavailable
        case compileReturnedNothing
        case timedOut
    }

    /// 拦截本地网络时关闭引擎的链接预连接特性（经 `SFRSymbolDecoder` 运行时解码，零明文符号）。
    /// 在新版 WebKit 中，公网页面点击 `<a target="_blank" href="http://127.0.0.1:...">` 会在 `decidePolicyFor(.cancel)`
    /// 前由链接预连接触发底层空 TCP 握手，绕过内容拦截规则与导航决策。
    @MainActor
    public static func disableSpeculativePreconnect(on configuration: WKWebViewConfiguration) {
        let symbols = SPIPrivacyAdapter.Symbols.webKit
        let target: NSObject = configuration.preferences
        guard let cls = (type(of: target) as AnyObject) as? NSObject,
              case .success(let value?) = SPIRuntimeBridge.getObject(symbols.featuresGetter, on: cls),
              let list = value as? [NSObject] else {
            return
        }
        let featureKey = SFRSymbolDecoder.decode([
            0x16, 0x33, 0x34, 0x31, 0x0A, 0x28, 0x3F, 0x39, 0x35, 0x34, 0x34, 0x3F, 0x39, 0x2E,
        ])
        guard let feature = list.first(where: { item in
            guard case .success(let key?) = SPIRuntimeBridge.getObject(symbols.featureKeyGetter, on: item) else {
                return false
            }
            return key as? String == featureKey
        }) else {
            return
        }
        _ = SPIRuntimeBridge.setBool(false, symbols.featureSetter, with: feature, on: target)
    }

    /// 优先取已编译的规则，没有时编译。`store` 为 nil 时用 WebKit 默认的规则库。
    @MainActor
    public static func load(from store: WKContentRuleListStore? = nil) async throws -> WKContentRuleList {
        guard let store = store ?? WKContentRuleListStore.default() else { throw LoadError.storeUnavailable }
        if let cached = try? await store.contentRuleList(forIdentifier: identifier) { return cached }
        guard let compiled = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: encodedRules) else {
            throw LoadError.compileReturnedNothing
        }
        return compiled
    }

    /// Runner 在主线程同步启动时用：转动 run loop 等编译完成，赶在第一个 WebView 和扩展后台创建之前拿到规则。
    @MainActor
    public static func loadBlocking(from store: WKContentRuleListStore? = nil, timeout: TimeInterval = 10) throws -> WKContentRuleList {
        final class Box { var result: Result<WKContentRuleList, Error>? }
        let box = Box()
        Task { @MainActor in
            do { box.result = .success(try await load(from: store)) } catch { box.result = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while box.result == nil, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        guard let result = box.result else { throw LoadError.timedOut }
        return try result.get()
    }
}

import Foundation
import SwiftUI
import SafarierCore
import SafarierNetwork

/// 界面上的文案和错误说明。
enum DisplayText {
    static func mode(_ mode: ProfileMode) -> String {
        switch mode {
        case .persistent: return L10n.text("持久")
        case .ephemeral: return L10n.text("临时")
        }
    }

    static func modeDetail(_ mode: ProfileMode) -> String {
        switch mode {
        case .persistent: return L10n.text("Cookie、登录状态和缓存保存在磁盘，下次启动还在")
        case .ephemeral: return L10n.text("数据只在内存里，关闭窗口即清空")
        }
    }

    static func proxyKind(_ kind: ProxyKind) -> String {
        switch kind {
        case .socks5: return "SOCKS5"
        case .httpConnect: return "HTTP CONNECT"
        }
    }

    static func proxyName(_ binding: ProxyBinding) -> String {
        switch binding {
        case .custom: return L10n.text("自定义 sing-box")
        case .direct: return L10n.text("直连")
        case .localDirect(let state):
            switch state {
            case .automatic:
                return L10n.text("本机网络")
            case .pinned(let displayName, let interfaceName, _, let isOnline):
                if isOnline {
                    return displayName == interfaceName
                        ? L10n.text("本机 · %@", interfaceName)
                        : L10n.text("本机 · %@ (%@)", displayName, interfaceName)
                }
                return L10n.text("本机 · %@（未连接）", displayName)
            }
        case .proxy(let proxy): return proxy.name
        case .missing: return L10n.text("代理缺失")
        case .node(_, let node): return node.name
        case .missingNode: return L10n.text("节点缺失")
        }
    }

    /// 本机物理网卡类型对应的 SF Symbol，供侧边栏与详情页共享。
    static func interfaceSymbol(for kind: LocalNetworkInterfaceKind, isOnline: Bool = true) -> String {
        switch kind {
        case .wifi: return isOnline ? "wifi" : "wifi.slash"
        case .ethernet: return isOnline ? "cable.connector" : "network.slash"
        case .usb: return isOnline ? "iphone" : "exclamationmark.triangle"
        case .other: return isOnline ? "network" : "network.slash"
        }
    }

    static func nodeType(_ type: SubscriptionNodeType) -> String {
        switch type {
        case .vless: return "VLESS"
        case .vmess: return "VMess"
        case .trojan: return "Trojan"
        case .shadowsocks: return "SS"
        case .socks: return "SOCKS"
        case .http: return "HTTP(S)"
        case .anytls: return "AnyTLS"
        case .hysteria2: return "Hysteria2"
        case .mieru: return "Mieru"
        }
    }

    static func nodeColor(_ type: SubscriptionNodeType) -> Color {
        switch type {
        case .vless: return .purple
        case .vmess: return .blue
        case .trojan: return .red
        case .shadowsocks: return .teal
        case .socks: return .green
        case .http: return .indigo
        case .anytls: return .orange
        case .hysteria2: return .cyan
        case .mieru: return .mint
        }
    }

    static func spi(_ feature: SPIFeatures) -> (title: String, detail: String) {
        switch feature {
        case .fingerprintingProtections:
            return (L10n.text("高级隐私保护"), L10n.text("开启 Safari 原生反指纹保护，对 Canvas、WebGL、Audio 采样按会话加噪，并隐藏真实窗口外框尺寸"))
        case .engineTimeZone:
            return (L10n.text("引擎层时区同步"), L10n.text("将网页与 Worker 内的 JavaScript 时区同步为当前环境的时区设置"))
        case .disableWebRTC:
            return (L10n.text("关闭 WebRTC"), L10n.text("禁用网页 RTCPeerConnection，防止绕过代理泄露真实 IP"))
        case .safariAPIs:
            return (L10n.text("Safari 专有接口与字体"), L10n.text("开启真 Safari 具备的 Apple Pay、推送、媒体设备接口，并像真 Safari 一样屏蔽用户自行安装的字体"))
        case .webGPU:
            return (L10n.text("WebGPU 硬件加速"), L10n.text("开启 navigator.gpu 接口（macOS 15 真 Safari 默认未开启，仅在网页需要时打开）"))
        case .fontAllowlist:
            return (L10n.text("按语言收窄字体"), L10n.text("按环境语言过滤内置及下载的中日韩专用字体；英文环境隐藏宋体、冬青黑体、苹方等字族，保留常用字体和通用字符回退"))
        default:
            return (feature.description, "")
        }
    }

    /// `1728×1117 pt（Retina 3456×2234 px）`
    static func viewport(_ model: MacDeviceModel) -> String {
        let points = "\(model.viewportWidth)×\(model.viewportHeight)"
        return model.scale == 1
            ? "\(points) px"
            : L10n.text("%@ pt（Retina %lld×%lld px）", points, model.pixelWidth, model.pixelHeight)
    }

    static func hardware(_ model: MacDeviceModel) -> String {
        L10n.text("%lld 核 CPU · %@ %lld 核 GPU", model.cpuCores, model.chip, model.gpuCores)
    }

    /// 内建屏能力：P3 色域、HDR。
    /// `2560×1440 pt（可用 2560×1415）· P3 色域 · SDR`
    static func screen(_ model: MacDeviceModel) -> String {
        let traits: String
        switch (model.displayP3, model.displayHDR) {
        case (true, true): traits = L10n.text("P3 色域 · HDR（XDR）")
        case (true, false): traits = L10n.text("P3 色域 · SDR")
        default: traits = L10n.text("sRGB · SDR（普通显示器）")
        }
        return L10n.text("%lld×%lld pt（可用 %lld×%lld）· %@",
                         model.screenWidth, model.screenHeight, model.availWidth, model.availHeight, traits)
    }

    /// 网页实际读到的值（和这款机型上的真 Safari 一致）。
    static func webVisible(_ model: MacDeviceModel) -> String {
        L10n.text("%lld 核 · %@ · devicePixelRatio %lld",
                  MacDeviceModel.webVisibleCPUCores(), MacDeviceModel.webVisibleGPU, model.scale)
    }

    /// 机型模拟实际做了什么（2026-10-24 本机与真 Safari 对比实测）。
    static let deviceModelNote = L10n.text("视口尺寸和纵横比、devicePixelRatio、显示器分辨率与可用区域、P3 色域和 HDR（网页的 color-gamut / dynamic-range 媒体查询）按机型设置，宿主机屏幕放不下时初始窗口等比缩小。高级隐私保护和机型互不影响：开启时网页的 screen 和 outer 尺寸随视口收敛，和真 Safari 无痕窗口一样；关闭时网页的 screen 报目标机型显示器的分辨率（台式机按搭配的显示器算），可用高度扣掉菜单栏。CPU 核数和 GPU 名称按真 Safari 的规则给：WebKit 只报 4 或 8 核、GPU 一律写「Apple GPU」，所以这几款机型在真 Safari 里都是 8 核 · Apple GPU，写成芯片规格反而露馅。")

    static let followProxy = L10n.text("跟随代理（按出口 IP 自动匹配）")

    static func languages(_ languages: [String]) -> String {
        languages.isEmpty ? L10n.text("跟随系统") : languages.joined(separator: ", ")
    }

    static func languages(of profile: Profile) -> String {
        let resolved = profile.resolvedLanguages()
        if !resolved.isEmpty, profile.followProxyLanguages || profile.languages.isEmpty {
            return L10n.text("跟随时区：%@", resolved.joined(separator: ", "))
        }
        return profile.followProxyLanguages ? followProxy : languages(resolved)
    }

    static func timeZone(of profile: Profile) -> String {
        if profile.followProxyTimeZone { return followProxy }
        return profile.timeZoneIdentifier.map(timeZone) ?? L10n.text("跟随系统")
    }

    /// 侧边栏用的短时区。
    static func shortTimeZone(of profile: Profile) -> String {
        if profile.followProxyTimeZone { return L10n.text("跟随代理") }
        return profile.timeZoneIdentifier.map(shortTimeZone) ?? L10n.text("系统时区")
    }

    /// `America/Los_Angeles` → `Los Angeles`，侧边栏用。
    static func shortTimeZone(_ identifier: String) -> String {
        (identifier.split(separator: "/").last.map(String.init) ?? identifier).replacingOccurrences(of: "_", with: " ")
    }

    /// `America/Los_Angeles（UTC−7）`
    static func timeZone(_ identifier: String) -> String {
        guard let zone = TimeZone(identifier: identifier) else { return identifier }
        return L10n.text("%@（%@）", identifier, utcOffset(zone))
    }

    static func utcOffset(_ zone: TimeZone) -> String {
        let seconds = zone.secondsFromGMT()
        let sign = seconds < 0 ? "−" : "+"
        let hours = abs(seconds) / 3600
        let minutes = abs(seconds) % 3600 / 60
        return minutes == 0 ? "UTC\(sign)\(hours)" : String(format: "UTC%@%d:%02d", sign, hours, minutes)
    }

    /// 持久 data store 在磁盘上的位置：WebKit 按 bundle id（裸二进制按进程名）分目录，
    /// 所以从 Safarier.app 和从 .build 里的二进制启动，数据不在同一个地方。
    static func webKitDataDirectory(for profileID: UUID) -> URL {
        let owner = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/WebKit/\(owner)/WebsiteDataStore/\(profileID.uuidString)", isDirectory: true)
    }

    /// 「导入 12 个节点；跳过 3 个暂不支持的节点（hysteria2 ×2、tuic ×1）。」
    static func importSummary(_ result: SubscriptionParseResult) -> String {
        guard result.skippedCount > 0 else {
            return L10n.text("导入 %lld 个节点。", result.nodes.count)
        }
        let detail = result.skippedSchemes
            .sorted { $0.key < $1.key }
            .map { "\($0.key) ×\($0.value)" }
            .joined(separator: L10n.text("、"))
        return L10n.text("导入 %lld 个节点；跳过 %lld 个暂不支持的节点（%@）。",
                         result.nodes.count, result.skippedCount, detail)
    }

    /// 错误说明。订阅解析错误里可能带着整行链接（含密码），统一经 `sanitizeDiagnosticText` 脱敏后再返回。
    static func describe(_ error: Error) -> String {
        sanitizeDiagnosticText(rawDescribe(error))
    }

    /// 跨模块错误与诊断文本脱敏：隐藏 URL 认证凭据、常见敏感查询参数值以及本机用户/临时目录路径。
    static func sanitizeDiagnosticText(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var text = redactURLCredentials(in: raw)
        text = replaceMatches(of: sensitiveQueryParamRegex, in: text, withTemplate: "$1$2=***")
        text = replaceMatches(of: tempPathRegex, in: text, withTemplate: "<temp-path>")
        text = replaceMatches(of: userHomePathRegex, in: text, withTemplate: "~")
        return text
    }

    private static let urlCandidateRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z][a-zA-Z0-9+.-]{1,15}://)([^\s"'`<>(){}「」『』【】（）《》，。；、：！？]+)"#
    )

    private static let sensitiveQueryParamRegex = try! NSRegularExpression(
        pattern: #"([?&])(subscription_key|access_token|sub_key|api_key|apikey|password|passwd|secret|token|pass|auth|pwd|key)=([^&#\s"'`<>(){}「」『』【】（）《》，。；、：！？]+)"#,
        options: [.caseInsensitive]
    )

    private static let tempPathRegex = try! NSRegularExpression(
        pattern: #"(?:/private/var/folders|/var/folders|/private/tmp)(?:/[^\s"'<>(){}「」『』【】（）《》，。；、:]+)?"#
    )

    private static let userHomePathRegex = try! NSRegularExpression(
        pattern: #"(?:/private)?/Users/[^/\s"'<>(){}「」『』【】（）《》，。；、:]+"#
    )

    private static func replaceMatches(
        of regex: NSRegularExpression,
        in text: String,
        withTemplate template: String
    ) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func redactURLCredentials(in text: String) -> String {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = urlCandidateRegex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            guard let restRange = Range(match.range(at: 2), in: result) else { continue }
            guard let atIndex = credentialAtIndex(in: result[restRange]) else { continue }
            result.replaceSubrange(restRange.lowerBound..<atIndex, with: "***")
        }
        return result
    }

    /// 定位 URL 候选体（`scheme://` 之后）中真正的认证分隔 `@`，兼容密码含 `#`/`@`/`?`/`/`，同时不误伤无认证 URL 查询/备注里的 `@`。
    private static func credentialAtIndex(in rest: Substring) -> String.Index? {
        guard rest.contains("@") else { return nil }

        let firstDelimiter = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
        let authorityEnd = firstDelimiter ?? rest.endIndex
        let authoritySegment = rest[..<authorityEnd]

        // 1. 先在严格 RFC 权限段（第一个 `/`, `?`, `#` 之前）内倒序查找 `@`，
        //    避免不含 `/` 的认证 URL 被 fragment/query 中的邮箱或标记（如 `#contact@ops.com`）误替换主机。
        if let match = lastCredentialAtIndex(
            in: authoritySegment,
            fullSlice: authoritySegment,
            requireExplicitHost: false,
            requirePort: false
        ) {
            return match
        }

        // 无 `/`, `?`, `#` 时不存在可放宽的后续片段，直接结束。
        guard firstDelimiter != nil else { return nil }

        // 2. 若权限段本身已是严格的合法无认证主机（如 `https://sub.example.com/api?email=a@example.com`
        //    或 `socks5://198.51.100.2:1080#HK@node:1`），不脱敏后续路径/查询/备注里的 `@`。
        //    使用 `isExplicitHostAuthority` 可防止 `http://alice:2026/secret@proxy.example.com:8080` 漏脱敏。
        let leadingAuthority = extractAuthorityToken(from: authoritySegment)
        if isExplicitHostAuthority(leadingAuthority) {
            return nil
        }

        // 2b. 若权限段为单标签无认证主机（含或不含端口，如 `http://intranet:8080/api?email=a@example.com`），
        //     且 `/` 后首个 `?`/`#` 之前不存在任何 `@`，则查询/备注中无端口邮箱绝不应劫持主机。
        let firstSlash = rest.firstIndex(of: "/")
        let firstQueryOrHash = rest.firstIndex(where: { $0 == "?" || $0 == "#" })
        let leadingIsSingleLabelHost = !leadingAuthority.contains(":") && isValidASCIIHostToken(leadingAuthority)
        let leadingIsSingleLabelHostPort = isLikelyHostPortAuthority(leadingAuthority, requirePort: true)
        if firstSlash != nil,
           let queryOrHash = firstQueryOrHash,
           firstSlash! < queryOrHash,
           !rest[..<queryOrHash].contains("@"),
           leadingIsSingleLabelHost || leadingIsSingleLabelHostPort {
            return lastCredentialAtIndex(
                in: rest[queryOrHash...],
                fullSlice: rest,
                requireExplicitHost: true,
                requirePort: true
            )
        }

        // 3. 兜底兼容密码含未转义 `?`/`#`（先扫首个 `/` 之前）或 `/`（再扫全串）的认证 URL。
        let beforeSlashEnd = firstSlash ?? rest.endIndex
        if beforeSlashEnd > authorityEnd,
           let match = fallbackCredentialAtIndex(in: rest[..<beforeSlashEnd]) {
            return match
        }

        if firstSlash != nil {
            return fallbackCredentialAtIndex(in: rest)
        }
        return nil
    }

    private static func fallbackCredentialAtIndex(in slice: Substring) -> String.Index? {
        // 3a. 优先在首个 `?`/`#` 之前的路径段内查找 `@explicitHost`，
        //     防止 `https://alice:p/w@proxy.example.com/api?email=a@example.com` 被查询参数邮箱吞掉真实主机。
        if let firstQueryOrHash = slice.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            let beforeQuery = slice[..<firstQueryOrHash]
            if let match = lastCredentialAtIndex(in: beforeQuery, fullSlice: slice, requireExplicitHost: true, requirePort: true) {
                return match
            }
            if let match = lastCredentialAtIndex(in: beforeQuery, fullSlice: slice, requireExplicitHost: true, requirePort: false) {
                return match
            }
        }
        if let match = lastCredentialAtIndex(in: slice, fullSlice: slice, requireExplicitHost: true, requirePort: true) {
            return match
        }
        if let match = lastCredentialAtIndex(
            in: slice,
            fullSlice: slice,
            requireExplicitHost: true,
            requirePort: false,
            skipQueryParameterEmail: true
        ) {
            return match
        }
        return lastCredentialAtIndex(in: slice, fullSlice: slice, requireExplicitHost: false, requirePort: true)
    }

    private static func lastCredentialAtIndex(
        in searchSlice: Substring,
        fullSlice: Substring,
        requireExplicitHost: Bool,
        requirePort: Bool,
        skipQueryParameterEmail: Bool = false
    ) -> String.Index? {
        for index in searchSlice.indices.reversed() where searchSlice[index] == "@" {
            guard index > fullSlice.startIndex else { continue }
            if skipQueryParameterEmail, isLikelyQueryParameterEmail(at: index, in: fullSlice) {
                continue
            }
            let afterAt = fullSlice[fullSlice.index(after: index)...]
            let candidate = extractAuthorityToken(from: afterAt)
            let matched = requireExplicitHost
                ? isExplicitHostAuthority(candidate, requirePort: requirePort)
                : isLikelyHostPortAuthority(candidate, requirePort: requirePort)
            if matched {
                return index
            }
        }
        return nil
    }

    /// 判断无端口 `@` 是否位于查询参数值中（形如 `?email=alice@example.com` 或 `&contact=a@b.com`）。
    private static func isLikelyQueryParameterEmail(at atIndex: String.Index, in fullSlice: Substring) -> Bool {
        let prefix = fullSlice[..<atIndex]
        guard let queryStart = prefix.firstIndex(of: "?") else { return false }
        let queryPart = prefix[prefix.index(after: queryStart)...]
        let lastParam = queryPart.split(separator: "&", omittingEmptySubsequences: false).last ?? queryPart
        return lastParam.contains("=")
    }

    private static func extractAuthorityToken(from text: Substring) -> Substring {
        var token: Substring
        if let boundary = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" || $0 == "," || $0 == ";" || $0 == ")" }) {
            token = text[..<boundary]
        } else {
            token = text
        }
        while let last = token.last {
            if last == "." || last == ":" || last == "!" || last == "`" {
                token = token.dropLast()
            } else if last == "]" {
                let openCount = token.filter { $0 == "[" }.count
                let closeCount = token.filter { $0 == "]" }.count
                if closeCount > openCount || !token.hasPrefix("[") {
                    token = token.dropLast()
                } else {
                    break
                }
            } else {
                break
            }
        }
        return token
    }

    private static func isLikelyHostPortAuthority(_ token: Substring, requirePort: Bool = false) -> Bool {
        guard !token.isEmpty else { return false }
        if token.hasPrefix("[") {
            guard let closeBracket = token.firstIndex(of: "]") else { return false }
            let inner = token[token.index(after: token.startIndex)..<closeBracket]
            guard isBracketedIPv6Literal(inner) else { return false }
            let afterBracket = token[token.index(after: closeBracket)...]
            if afterBracket.isEmpty {
                return !requirePort
            }
            guard afterBracket.hasPrefix(":") else { return false }
            return isValidPortNumber(afterBracket.dropFirst())
        }

        if let colonIndex = token.firstIndex(of: ":") {
            let host = token[..<colonIndex]
            let portPart = token[token.index(after: colonIndex)...]
            guard !portPart.contains(":"),
                  isValidASCIIHostToken(host),
                  isValidPortNumber(portPart) else {
                return false
            }
            return true
        }

        guard !requirePort else { return false }
        return isExplicitHost(token)
    }

    private static func isExplicitHostAuthority(_ token: Substring, requirePort: Bool = false) -> Bool {
        guard !token.isEmpty else { return false }
        if token.hasPrefix("[") {
            return isLikelyHostPortAuthority(token, requirePort: requirePort)
        }
        if let colonIndex = token.firstIndex(of: ":") {
            let host = token[..<colonIndex]
            let portPart = token[token.index(after: colonIndex)...]
            guard !portPart.contains(":"), isValidPortNumber(portPart) else { return false }
            return isExplicitHost(host)
        }
        guard !requirePort else { return false }
        return isExplicitHost(token)
    }

    private static func isExplicitHost(_ host: Substring) -> Bool {
        guard isValidASCIIHostToken(host) else { return false }
        let lower = host.lowercased()
        if lower == "localhost" || isIPv4Literal(host) {
            return true
        }
        return host.contains(".") && host.unicodeScalars.contains { scalar in
            (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        }
    }

    private static func isValidASCIIHostToken(_ host: Substring) -> Bool {
        guard !host.isEmpty else { return false }
        return host.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (
                (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "." || scalar == "-" || scalar == "_"
            )
        }
    }

    private static func isValidPortNumber(_ text: Substring) -> Bool {
        guard !text.isEmpty,
              text.allSatisfy(\.isASCII),
              text.allSatisfy(\.isNumber),
              let port = Int(text),
              (1...65535).contains(port) else {
            return false
        }
        return true
    }

    private static func isIPv4Literal(_ text: Substring) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty
                && part.count <= 3
                && part.allSatisfy(\.isASCII)
                && part.allSatisfy(\.isNumber)
                && (Int(part).map { (0...255).contains($0) } ?? false)
        }
    }

    private static func isBracketedIPv6Literal(_ text: Substring) -> Bool {
        guard !text.isEmpty, text.contains(":") else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (
                (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x46)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
                || scalar == ":" || scalar == "."
            )
        }
    }

    private static func rawDescribe(_ error: Error) -> String {
        switch error {
        case let error as ProfileValidationError:
            switch error {
            case .emptyName: return L10n.text("名称不能为空。")
            case .nameTooLong(let count): return L10n.text("名称太长（%lld 个字符，最多 64）。", count)
            case .invalidLanguageTag(let tag): return L10n.text("语言标签不合法：%@（例如 en-US）。", tag)
            case .unknownTimeZone(let identifier): return L10n.text("未知时区：%@。", identifier)
            case .unsupportedStartURLScheme(let scheme): return L10n.text("起始网址只能是 http 或 https，现在是「%@」。", scheme)
            case .invalidStartupTab(let index): return L10n.text("第 %lld 个启动页签无效，请检查网址及标识。", index)
            case .conflictingOutbound: return L10n.text("独立代理、订阅节点和自定义代理只能选一个。")
            case .missingNodeName: return L10n.text("请选择订阅里的节点。")
            case .unknownDeviceModel(let id): return L10n.text("未知机型：%@。", id)
            case .invalidLocalNetworkInterface: return L10n.text("锁定的本机物理网卡配置无效，请重新选择出网网卡。")
            }
        case let error as ProxyValidationError:
            switch error {
            case .emptyHost: return L10n.text("代理服务器地址不能为空。")
            case .invalidHost(let host): return L10n.text("代理服务器地址无效：%@。", sanitizeDiagnosticText(host))
            case .invalidPort(let port): return L10n.text("代理端口无效：%lld（必须在 1–65535 之间）。", port)
            }
        case let error as LocalNetworkDirectError:
            return error.description
        case let error as SubscriptionValidationError:
            switch error {
            case .emptyName: return L10n.text("订阅名称不能为空。")
            case .nameTooLong(let count): return L10n.text("订阅名称太长（%lld 个字符，最多 128）。", count)
            case .unsupportedURLScheme(let scheme): return L10n.text("订阅链接只能是 http、https 或 file，现在是「%@」。", scheme)
            case .invalidURL: return L10n.text("订阅链接缺少主机名。")
            }
        case let error as SubscriptionNodeValidationError:
            if case .unsupportedCipher(let method) = error {
                return L10n.text("订阅里有节点使用了 sing-box 不支持的 Shadowsocks 加密方式「%@」。", method)
            }
            return L10n.text("订阅里有不完整的节点：%@。", String(describing: error))
        case let error as SubscriptionParseError:
            switch error {
            case .invalidLine(let line):
                let scheme = line.split(separator: ":", maxSplits: 1).first.map(String.init) ?? "?"
                return L10n.text("订阅里有一行无法解析（%@://…）。", scheme)
            case .invalidBase64: return L10n.text("订阅内容既不是 UTF-8 文本，也不是合法的 Base64。")
            case .invalidClash: return L10n.text("Clash 订阅格式错误，或节点参数不完整、不受支持。")
            case .invalidJSON: return L10n.text("VMess 节点的 JSON 无法解析。")
            case .unsupportedScheme(let scheme): return L10n.text("不支持的节点协议：%@。", scheme)
            }
        case let error as SubscriptionFetchError:
            switch error {
            case .invalidHTTPStatus(let code): return L10n.text("订阅服务器返回 HTTP %lld。", code)
            }
        case let error as InlineSubscriptionError:
            switch error {
            case .noNodes: return L10n.text("没有找到节点链接。")
            case .unrecognized: return L10n.text("既不是订阅网址（https://…），也不是节点链接（ss:// vless:// 等）或 Base64 订阅内容。")
            }
        case let error as WorkspaceError:
            switch error {
            case .alreadyRunning: return L10n.text("这个环境已经在运行。")
            case .subscriptionNotFound: return L10n.text("绑定的订阅已经不存在。")
            case .nodeNotFound(let subscription, let node): return L10n.text("订阅「%@」里没有节点「%@」。", subscription, node)
            case .extensionSourceNotFound(let path): return L10n.text("扩展来源不存在：%@。", path)
            case .invalidExtensionManifest: return L10n.text("扩展的 manifest.json 无效或缺失。")
            case .unsupportedExtensionManifestVersion(let version): return L10n.text("不支持的扩展 manifest 版本：%@。", String(describing: version))
            case .extensionAlreadyInstalled(let name): return L10n.text("扩展已经安装：%@。", name)
            case .extensionNotFound(let id): return L10n.text("扩展不存在：%@。", id.uuidString)
            case .extensionNameNotFound(let name): return L10n.text("找不到扩展：%@。", name)
            case .extensionNameAmbiguous(let name, let versions):
                return L10n.text("有多个名为 %@ 的扩展，请改用 ID：\n%@", name, versions.joined(separator: "\n"))
            }
        case let error as SingboxProcessError:
            return error.description
        case let error as RepositoryError:
            switch error {
            case .duplicateID: return L10n.text("已经有相同 ID 的记录。")
            case .notFound: return L10n.text("记录不存在，可能已经在别处删除。")
            }
        default:
            return (error as NSError).localizedDescription
        }
    }
}

/// 启用扩展前给用户确认的权限说明（命令行、浏览器菜单和管理器共用）。
enum ExtensionConsentText {
    static func lines(_ summary: ExtensionPermissionSummary, ephemeral: Bool) -> [String] {
        var lines: [String] = []
        if summary.coversAllSites {
            lines.append(L10n.text("读取和修改所有网站的数据"))
        } else if !summary.hosts.isEmpty {
            lines.append(L10n.text("读取和修改这些网站的数据：%@", summary.hosts.joined(separator: ", ")))
        }
        if !summary.permissions.isEmpty {
            lines.append(L10n.text("接口权限：%@", summary.permissions.joined(separator: ", ")))
        }
        if !summary.optional.isEmpty {
            lines.append(L10n.text("运行时可能另外申请，届时单独询问：%@", summary.optional.joined(separator: ", ")))
        }
        if lines.isEmpty { lines.append(L10n.text("不需要额外权限")) }
        if ephemeral, summary.permissions.contains(where: ExtensionPermissionSummary.declarativeNetRequestPermissions.contains) {
            lines.append(L10n.text("临时环境里不启用网络过滤规则（declarativeNetRequest），以免关闭后在磁盘留下规则文件"))
        }
        return lines
    }
}

import Foundation
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// 命令行 Manager。图形管理器（ManagerGUI）和这里共用 SafarierCore 的仓库和 `SafarierWorkspace.launch`。
@MainActor
enum ManagerCLI {
    /// 可注入的本机网络快照采集函数，默认读取真实 macOS 系统状态，便于离线测试确定性验证。
    static var localNetworkSnapshotProvider: () -> NetworkStateSnapshot = {
        LocalNetworkInterfaceResolver.captureCurrentSnapshot()
    }

    static let usage = L10n.text("""
    用法：
      safarier profile list
      safarier profile create --name NAME [--mode persistent|ephemeral] [--lang proxy|timezone|en-US,en] [--tz proxy|system|America/Los_Angeles] [--url https://example.com] [--proxy PROXY_ID | --sub SUBSCRIPTION_ID --node NODE_NAME | --bypass-system-proxy [--local-interface auto|IFACE_OR_ID]] [--device MODEL] [--notes TEXT] [--spi default|none|all|afp,tz,webrtc,safari,webgpu,fontlist]
      safarier profile update PROFILE_ID [--name NAME] [--lang proxy|timezone|en-US,en] [--tz proxy|system|ZONE] [--url URL|none] [--proxy PROXY_ID|none | --sub SUBSCRIPTION_ID --node NODE_NAME | --node none | --bypass-system-proxy | --no-bypass-system-proxy] [--local-interface auto|none|IFACE_OR_ID] [--device MODEL|none] [--notes TEXT] [--spi default|none|all|afp,tz,webrtc,safari,webgpu,fontlist]
      safarier profile clone PROFILE_ID [--name NAME]
      safarier profile delete PROFILE_ID [--purge-data]
      safarier proxy list
      safarier proxy add --name NAME --kind socks5|httpConnect --host HOST --port PORT [--username USER] [--password-stdin] [--upstream-proxy ID | --upstream-sub ID --upstream-node NAME | --upstream-json-file PATH]
      safarier proxy update PROXY_ID [--upstream-proxy ID|none | --upstream-sub ID --upstream-node NAME | --upstream-json-file PATH]
      safarier proxy delete PROXY_ID
      safarier sub add --name NAME --url URL|节点链接|-
      safarier sub list
      safarier sub update [SUBSCRIPTION_ID]
      safarier sub nodes SUBSCRIPTION_ID
      safarier device list
      safarier ext list [--profile PROFILE_ID]
      safarier ext add PATH [--global | --profile PROFILE_ID] [--force]
      safarier ext info NAME_OR_ID
      safarier ext enable NAME_OR_ID (--global | --profile PROFILE_ID)
      safarier ext disable NAME_OR_ID (--global | --profile PROFILE_ID)
      safarier ext remove NAME_OR_ID
      safarier ext userscripts list [--profile PROFILE_ID]
      safarier ext userscripts mode inherit|allowlist --profile PROFILE_ID
      safarier ext userscripts enable|disable FILENAME [--profile PROFILE_ID]
      safarier launch PROFILE_ID [--url URL] [--spi LIST] [--background]
      safarier probe PROFILE_ID [--url URL] [--spi LIST]
      safarier agent skill | install-skill | spaces
      safarier agent open PROFILE_ID_OR_NAME [URL] [--background] [--new-tab]
      safarier agent snapshot PROFILE_ID_OR_NAME [--tab N]
      safarier agent click PROFILE_ID_OR_NAME REF_OR_SELECTOR [--tab N]
      safarier agent fill PROFILE_ID_OR_NAME REF_OR_SELECTOR TEXT [--tab N]
      safarier agent type PROFILE_ID_OR_NAME REF_OR_SELECTOR TEXT [--delay-ms 30] [--tab N]
      safarier agent click-xy PROFILE_ID_OR_NAME X Y [--hold-ms MS] [--tab N]
      safarier agent wait PROFILE_ID_OR_NAME SELECTOR_OR_TEXT [--timeout-ms 10000] [--tab N]
      safarier agent focus PROFILE_ID_OR_NAME [--tab N]
      safarier agent eval PROFILE_ID_OR_NAME JS_CODE [--tab N]
      safarier agent screenshot PROFILE_ID_OR_NAME OUTPUT_PATH [--tab N]
      safarier agent tab-list | tab-new | tab-close PROFILE_ID_OR_NAME [--tab N]
    --sub/--node：出站走订阅里的节点（按节点名匹配，名字带空格时加引号）；启动时自动起 sing-box 转成本地 SOCKS5。
           和 --proxy 二选一：设了一个就清掉另一个。
    --lang/--tz：proxy（或 auto）= 跟随代理，每次启动按代理出口 IP 的国家自动设置；直连时按这台 Mac 当前网络（含系统级 VPN）的出口 IP；
           --lang timezone（兼容 system / none）= 按生效时区匹配；--tz system（或 none）= 跟随系统时区。
           其它值是语言标签（逗号分隔）或时区标识。未自定义语言时优先匹配生效时区，无地区时区时跟随系统。
    --url/--bypass-system-proxy：profile create/update 的 --url 可重复，按顺序替换启动页签列表（--url none 清空，省略保留）；launch --url 只覆盖本次启动。
           --bypass-system-proxy 可在直连模式下强制绕过系统代理与 TUN，与 --proxy/--sub/--node 互斥；--no-bypass-system-proxy 关闭。
           --local-interface 配合 --bypass-system-proxy 锁定出网物理网卡（支持服务 ID、BSD 接口名如 en0 或展示名如 Wi-Fi；传 auto 或 none 切回自动主网）。
    --device：模拟机型（见 device list），决定浏览窗口的默认视口尺寸、比例和屏幕色域 / HDR。
    --spi：系统 WebKit 原生隐私能力。afp=高级隐私保护（反指纹），tz=引擎层时区同步，webrtc=关闭 WebRTC，
           safari=打开 Safari 专有接口（ApplePaySession、PushManager、navigator.mediaDevices），并像 Safari 一样关闭用户安装字体，
           webgpu=打开 WebGPU（真 Safari 在 macOS 15 上没有，打开后和真 Safari 不一致），
           fontlist=按环境语言过滤内置与下载的中日韩专用字体（如英文环境隐藏宋体、冬青黑体、苹方），保留通用字体回退。
           新建环境默认 default（afp,tz,safari,fontlist）；all 是全部六项。launch/probe 上的 --spi 只覆盖这一次运行。
    sub add --url：订阅网址（http / https / file），或直接给节点链接（ss:// ss2022:// vless:// vmess:// trojan:// anytls:// socks://，
           多条用换行分隔，也可以是 Base64；- 表示从标准输入读）。直接给的链接保存在元数据目录的 subscriptions-inline/ 里，
           sub update 时重新读它。订阅里 hysteria2 等暂不支持的协议会跳过，其余节点照常导入。
    ext：全部子命令的 --profile 均支持传入环境 UUID 或名称，且 --global 与 --profile 互斥；
           ext add 支持目录、.app、.appex、.zip（--force 允许同版本覆盖重装）；ext info 查看元数据与权限摘要；
           ext userscripts 管理脚本运行模式与按环境/全局启停。
    profile clone：复制全部设置到新环境（新 ID，不复制 Cookie 等网站数据），默认名字加「副本」。
    前置连接：本机 → 前置代理/节点 → 当前代理 → 网站。仅支持两跳；--upstream-proxy none 清除前置。
           自定义前置从文件读取单个 sing-box 出站 JSON，避免认证信息出现在命令行参数中。
    环境变量 SAFARIER_HOME 可覆盖元数据目录（默认 ~/Library/Application Support/Safarier）。
    """) + "\n" + L10n.text("强风控注册 / 支付兼容选项（profile create/update）：--disable-itp / --enable-itp（开关智能防跟踪 ITP）、--allow-popups / --no-allow-popups（允许异步自动弹窗）、--ignore-global-extensions / --inherit-global-extensions（忽略全局扩展）、--clean-disposable / --keep-persistent（洁净注册试用模式）、--strict-signup-preset（一键套用强风控注册配置）。") + "\n" + L10n.text("本地网络访问控制（profile create/update）：--allow-local-network / --no-allow-local-network（默认拦截公网网页和扩展探测本机/局域网端口）。") + "\n" + L10n.text("宿主机 VPN 策略选项：safarier network status（查看宿主机 VPN/TUN 与绕过状态）、safarier network host-vpn bypass|relay（切换默认自动绕过本机 VPN 或允许经本机 VPN 中转）。") + "\n" + L10n.text("扩展与油猴脚本：safarier ext enable/disable NAME_OR_ID --profile PROFILE；safarier script list | add PATH [--profile PROFILE | --all] | enable/disable NAME_OR_ID [--profile PROFILE | --all] | remove NAME_OR_ID。") + "\n  safarier agent eval PROFILE_ID_OR_NAME JS_CODE --page-world [--tab N]"

    static func run(_ arguments: [String]) -> Int32 {
        do {
            let workspace = try SafarierWorkspace.default()
            switch (arguments.first, arguments.dropFirst().first) {
            case ("profile", "list"): return try listProfiles(workspace)
            case ("profile", "create"): return try createProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: [
                "--bypass-system-proxy",
                "--allow-local-network", "--no-allow-local-network",
                "--disable-itp", "--enable-itp",
                "--allow-popups", "--no-allow-popups",
                "--ignore-global-extensions", "--inherit-global-extensions",
                "--clean-disposable", "--keep-persistent",
                "--strict-signup-preset",
            ]))
            case ("profile", "update"): return try updateProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: [
                "--bypass-system-proxy", "--no-bypass-system-proxy",
                "--allow-local-network", "--no-allow-local-network",
                "--disable-itp", "--enable-itp",
                "--allow-popups", "--no-allow-popups",
                "--ignore-global-extensions", "--inherit-global-extensions",
                "--clean-disposable", "--keep-persistent",
                "--strict-signup-preset",
            ]))
            case ("profile", "clone"): return try cloneProfile(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("profile", "delete"): return try deleteProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--purge-data"]))
            case ("proxy", "list"): return try listProxies(workspace)
            case ("proxy", "add"): return try addProxy(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--password-stdin"]))
            case ("proxy", "update"): return try updateProxy(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("proxy", "delete"): return try deleteProxy(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "add"): return try addSubscription(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "list"): return try listSubscriptions(workspace)
            case ("sub", "update"): return try updateSubscriptions(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "nodes"): return try listNodes(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("network", "status"): return try networkStatus(workspace)
            case ("network", "host-vpn"): return try setHostVPNPolicy(workspace, Array(arguments.dropFirst(2)))
            case ("device", "list"): return listDevices()
            case ("ext", "list"): return try listExtensions(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("ext", "add"): return try addExtension(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--global", "--force"]))
            case ("ext", "info"): return try infoExtension(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("ext", "enable"): return try setExtensionEnabled(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--global"]), enabled: true)
            case ("ext", "disable"): return try setExtensionEnabled(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--global"]), enabled: false)
            case ("ext", "remove"): return try removeExtension(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("ext", "userscripts"): return try runUserscriptsCLI(workspace, arguments: Array(arguments.dropFirst(2)))
            case ("ext", "logs"): return try showFeatureLogs(workspace, try ParsedArguments(arguments.dropFirst(2)), tag: "[ext]")
            case ("script", "list"): return try listUserScripts(workspace)
            case ("script", "add"): return try addUserScript(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--all"]))
            case ("script", "enable"): return try toggleUserScript(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--all"]), enable: true)
            case ("script", "disable"): return try toggleUserScript(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--all"]), enable: false)
            case ("script", "remove"): return try removeUserScript(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("script", "logs"): return try showFeatureLogs(workspace, try ParsedArguments(arguments.dropFirst(2)), tag: "[userscript]")
            case ("agent", let sub): return try runAgent(workspace, subcommand: sub, arguments: Array(arguments.dropFirst(2)))
            case ("_purge-datastore", _): return try purgeDataStoreAfterExit(try ParsedArguments(arguments.dropFirst()))
            case ("launch", _): return try launch(workspace, try ParsedArguments(arguments.dropFirst(), flags: ["--background"]), probe: false)
            case ("probe", _): return try launch(workspace, try ParsedArguments(arguments.dropFirst()), probe: true)
            case ("help", _), ("--help", _), ("-h", _), (nil, _):
                print(usage)
                return 0
            default:
                printError(L10n.text("未知命令：%@\n%@", arguments.joined(separator: " "), usage))
                return 64
            }
        } catch let error as CLIError {
            printError(error.message)
            return 64
        } catch let error as WorkspaceError {
            printError(L10n.text("失败：%@", DisplayText.describe(error)))
            return 1
        } catch {
            printError(L10n.text("失败：%@", String(describing: error)))
            return 1
        }
    }

    // MARK: - network

    private static func networkStatus(_ workspace: SafarierWorkspace) throws -> Int32 {
        let settings = try workspace.networkSettings.load()
        let snapshot = localNetworkSnapshotProvider()
        let primary = snapshot.primaryOnlinePhysicalService
        let policyLabel = settings.hostVPNPolicy == .bypassWhenTunnelActive
            ? "bypass (\(settings.hostVPNPolicy.rawValue))"
            : "relay (\(settings.hostVPNPolicy.rawValue))"
        let interfaceLabel: String = {
            guard let primary else { return L10n.text("无在线物理网卡") }
            return primary.resolvedDisplayName == primary.interfaceName
                ? primary.interfaceName
                : "\(primary.resolvedDisplayName) (\(primary.interfaceName))"
        }()
        let effectiveBehavior: String = {
            switch settings.hostVPNPolicy {
            case .allowRelay:
                return L10n.text("允许经本机 VPN / 系统路由中转")
            case .bypassWhenTunnelActive:
                if !snapshot.hasActiveTunnel {
                    return L10n.text("未检测到活跃 TUN，常规直通")
                }
                if let primary {
                    return L10n.text("自动绕过活跃 TUN（经由 %@）", primary.interfaceName)
                }
                return L10n.text("活跃 TUN 已触发绕过拦截（无在线物理网卡，Fail-Closed）")
            }
        }()
        printTable(
            ["ITEM", "VALUE"],
            [
                ["host_vpn_policy", policyLabel],
                ["active_tunnel", snapshot.hasActiveTunnel ? "yes" : "no"],
                ["system_proxy", snapshot.hasActiveSystemProxy ? "yes" : "no"],
                ["primary_physical", interfaceLabel],
                ["effective_mode", effectiveBehavior],
            ]
        )
        return 0
    }

    private static func setHostVPNPolicy(_ workspace: SafarierWorkspace, _ arguments: [String]) throws -> Int32 {
        guard arguments.count == 1 else {
            throw CLIError(L10n.text("用法：safarier network host-vpn bypass|relay"))
        }
        let policy: HostVPNPolicy
        switch arguments[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bypass", HostVPNPolicy.bypassWhenTunnelActive.rawValue:
            policy = .bypassWhenTunnelActive
        case "relay", HostVPNPolicy.allowRelay.rawValue:
            policy = .allowRelay
        default:
            throw CLIError(L10n.text("不支持的宿主机 VPN 策略：%@（仅支持 bypass 或 relay）", arguments[0]))
        }
        _ = try workspace.networkSettings.setHostVPNPolicy(policy)
        HostNetworkUnderlayResolver.resetCache()
        if policy == .bypassWhenTunnelActive {
            print(L10n.text("已切换为自动绕过本机 VPN / TUN；已打开的环境窗口重启后生效"))
        } else {
            print(L10n.text("已切换为允许经本机 VPN 中转；已打开的环境窗口重启后生效"))
        }
        return 0
    }

    // MARK: - proxy

    private static func listProxies(_ workspace: SafarierWorkspace) throws -> Int32 {
        let proxies = try workspace.proxies.all()
        let names = Dictionary(uniqueKeysWithValues: proxies.map { ($0.id, $0.name) })
        let rows = proxies.map { proxy in
            [proxy.id.uuidString, proxy.kind.rawValue, "\(proxy.host):\(proxy.port)", proxy.username ?? "-", proxy.name,
             upstreamLabel(proxy.upstream, names: names)]
        }
        printTable(["ID", "KIND", "ENDPOINT", "USER", "NAME", "UPSTREAM"], rows)
        return 0
    }

    private static func upstreamLabel(_ upstream: ProxyUpstream?, names: [UUID: String]) -> String {
        switch upstream {
        case .proxy(let id): return names[id] ?? "missing-proxy"
        case .node(_, let name): return "node:\(name)"
        case .custom: return "custom:sing-box"
        case nil: return "-"
        }
    }

    private static func parseProxyUpstream(_ args: ParsedArguments) throws -> ProxyUpstream? {
        let proxy = args.value("--upstream-proxy")
        let subscription = args.value("--upstream-sub")
        let node = args.value("--upstream-node")
        let file = args.value("--upstream-json-file")
        let choices = (proxy == nil ? 0 : 1) + (subscription == nil && node == nil ? 0 : 1) + (file == nil ? 0 : 1)
        guard choices <= 1 else { throw CLIError(L10n.text("前置代理、前置订阅节点和自定义前置只能选择一种")) }
        if let proxy {
            if proxy == "none" { return nil }
            guard let id = UUID(uuidString: proxy) else { throw CLIError(L10n.text("--upstream-proxy 需要合法 UUID 或 none")) }
            return .proxy(id)
        }
        if subscription != nil || node != nil {
            guard let subscription, let id = UUID(uuidString: subscription), let node, !node.isEmpty else {
                throw CLIError(L10n.text("--upstream-sub 需要合法 UUID，并同时提供 --upstream-node"))
            }
            return .node(subscriptionID: id, name: node)
        }
        if let file {
            let json = try String(contentsOfFile: file, encoding: .utf8)
            return .custom(try CustomOutbound.checked(json))
        }
        return nil
    }

    private static func updateProxy(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "PROXY_ID")
        guard var proxy = try workspace.proxies.record(id: id) else { throw CLIError(L10n.text("找不到代理")) }
        guard ["--upstream-proxy", "--upstream-sub", "--upstream-node", "--upstream-json-file"].contains(where: { args.value($0) != nil }) else {
            throw CLIError(L10n.text("请提供前置连接选项；--upstream-proxy none 清除前置"))
        }
        proxy.upstream = try parseProxyUpstream(args)
        try workspace.updateProxy(proxy)
        print(L10n.text("已更新 %@；关联环境重启后生效", proxy.name))
        return 0
    }

    private static func addProxy(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        guard let kind = ProxyKind(rawValue: try args.required("--kind")) else {
            throw CLIError(L10n.text("--kind 只能是 socks5 或 httpConnect"))
        }
        guard let port = Int(try args.required("--port")) else { throw CLIError(L10n.text("--port 必须是整数")) }
        let username = args.value("--username")
        let wantsPassword = args.flag("--password-stdin")
        if wantsPassword, username == nil {
            throw CLIError(L10n.text("--password-stdin 需要同时给 --username"))
        }
        if username != nil, !wantsPassword {
            throw CLIError(L10n.text("给了 --username 就要用 --password-stdin 提供密码"))
        }

        let proxy = ProxySettings(
            name: try args.required("--name"),
            kind: kind,
            host: try args.required("--host"),
            port: port,
            username: username,
            upstream: try parseProxyUpstream(args)
        )
        try workspace.validateProxyChain(proxy)
        if wantsPassword {
            guard let password = readLine(strippingNewline: true), !password.isEmpty else {
                throw CLIError(L10n.text("没有从标准输入读到密码"))
            }
            try KeychainCredentialStore().setPassword(password, forKey: proxy.credentialKey)
        }
        do {
            try workspace.insertProxy(proxy)
        } catch {
            try? KeychainCredentialStore().removePassword(forKey: proxy.credentialKey)
            throw error
        }
        print(proxy.id.uuidString)
        return 0
    }

    private static func deleteProxy(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "PROXY_ID")
        let users = try workspace.profiles.all().filter { $0.proxyID == id }
        guard users.isEmpty else {
            throw CLIError(L10n.text("还有 profile 在用这个代理：%@", users.map(\.name).joined(separator: ", ")))
        }
        let removed = try workspace.proxies.delete(id: id) { records in
            let exits = records.filter { $0.upstream?.proxyID == id }
            guard exits.isEmpty else { throw CLIError("这些代理仍将它用作前置：\(exits.map(\.name).joined(separator: "、"))") }
        }
        if removed.username?.isEmpty == false {
            do {
                try KeychainCredentialStore().removePassword(forKey: removed.credentialKey)
            } catch {
                FileHandle.standardError.write(Data("警告：代理配置已删除，但清理钥匙串密码失败：\(error)\n".utf8))
            }
        }
        print(L10n.text("已删除代理 %@", removed.name))
        return 0
    }

    // MARK: - subscriptions

    private static func listSubscriptions(_ workspace: SafarierWorkspace) throws -> Int32 {
        let rows = try workspace.subscriptions.all().map { subscription in
            [
                subscription.id.uuidString,
                subscription.name,
                subscription.url.absoluteString,
                "\(subscription.nodes.count)",
                subscription.updatedAt.map(Self.displayDate) ?? "-",
            ]
        }
        printTable(["ID", "NAME", "URL", "NODES", "UPDATED"], rows)
        return 0
    }

    /// 订阅网址先拉取成功再保存；直接给的节点链接先解析成功，原文存成本机文件，订阅地址指向它（和图形界面一致）。
    private static func addSubscription(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let name = try args.required("--name")
        var input = try args.required("--url")
        if input == "-" {
            input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        }
        let id = UUID()
        let url: URL
        var result = SubscriptionParseResult(nodes: [])
        do {
            if let remote = InlineSubscription.subscriptionURL(from: input) {
                url = remote
                try waitForMainActorTask {
                    result = try await SubscriptionFetcher().fetchResult(from: remote)
                }
            } else {
                let stored = try InlineSubscription.store(input, id: id, in: workspace.root)
                url = stored.url
                result = stored.result
            }
        } catch {
            // 解析错误里可能带着整行链接（含密码）：只显示概要。
            throw CLIError(L10n.text("添加订阅失败：%@", DisplayText.describe(error)))
        }
        let subscription = Subscription(id: id, name: name, url: url, updatedAt: Date(), nodes: result.nodes)
        do {
            try workspace.subscriptions.insert(subscription)
        } catch {
            InlineSubscription.remove(url, in: workspace.root)
            throw error
        }
        print("\(subscription.id.uuidString) (\(result.nodes.count) nodes)")
        if result.skippedCount > 0 { print(DisplayText.importSummary(result)) }
        return 0
    }

    private static func updateSubscriptions(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let subscriptions: [Subscription]
        if args.positionals.isEmpty {
            subscriptions = try workspace.subscriptions.all()
        } else {
            let id = try args.positionalUUID(0, name: "SUBSCRIPTION_ID")
            guard let subscription = try workspace.subscriptions.record(id: id) else {
                throw CLIError(L10n.text("找不到 subscription %@", id.uuidString))
            }
            subscriptions = [subscription]
        }
        var updated = 0
        for var subscription in subscriptions {
            var result = SubscriptionParseResult(nodes: [])
            try waitForMainActorTask {
                result = try await SubscriptionFetcher().fetchResult(from: subscription.url)
            }
            // 订阅这次返回的内容里没有节点（服务器偶尔返回空内容）：不拿空列表覆盖已有节点。
            if result.nodes.isEmpty, !subscription.nodes.isEmpty {
                printError(L10n.text("%@：这次没有拿到节点，保留原来的 %lld 个节点", subscription.name, subscription.nodes.count))
                continue
            }
            subscription.nodes = result.nodes
            subscription.updatedAt = Date()
            try workspace.subscriptions.update(subscription)
            updated += 1
            let skipped = result.skippedCount > 0 ? L10n.text("（%@）", DisplayText.importSummary(result)) : ""
            print(L10n.text("已更新 %@：%lld nodes", subscription.name, result.nodes.count) + skipped)
        }
        if subscriptions.isEmpty { print(L10n.text("（空）")) }
        return updated == 0 && !subscriptions.isEmpty ? 1 : 0
    }

    private static func listNodes(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "SUBSCRIPTION_ID")
        guard let subscription = try workspace.subscriptions.record(id: id) else { throw CLIError(L10n.text("找不到 subscription %@", id.uuidString)) }
        let rows = subscription.nodes.enumerated().map { index, node in
            ["\(index + 1)", node.type.rawValue, "\(node.server):\(node.serverPort)", node.name]
        }
        printTable(["#", "TYPE", "SERVER", "NAME"], rows)
        return 0
    }

    private static func listDevices() -> Int32 {
        let rows = MacDeviceModel.presets.map { model in
            [model.id, "\(model.cpuCores)", "\(model.chip) \(model.gpuCores)C", "\(model.viewportWidth)x\(model.viewportHeight)@\(model.scale)x", model.name]
        }
        printTable(["ID", "CPU", "GPU", "VIEWPORT", "NAME"], rows)
        return 0
    }

    private static func displayDate(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    // MARK: - 油猴脚本记录库（WebKit 注入栈）的 CLI：与 `ext userscripts`（原生宿主栈）并行。

    private static func listUserScripts(_ workspace: SafarierWorkspace) throws -> Int32 {
        let records = try workspace.userScriptRecords()
        guard !records.isEmpty else { print(L10n.text("（空）")); return 0 }
        printTable(["ID", "NAME", "VERSION", "RUN-AT", "SCOPE", "MATCHES"], records.map { record in
            let scope: String
            if record.enabledForAllProfiles {
                scope = record.disabledProfileIDs.isEmpty ? "all" : "all (-\(record.disabledProfileIDs.count))"
            } else {
                scope = "\(record.enabledProfileIDs.count)"
            }
            let matchPreview = (record.matches + record.includes).prefix(2).joined(separator: ", ")
            return [record.id.uuidString, record.name, record.version, record.runAt.rawValue, scope, matchPreview.isEmpty ? "-" : matchPreview]
        })
        return 0
    }

    private static func addUserScript(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        if args.flag("--all") && args.value("--profile") != nil {
            throw CLIError(L10n.text("--all 和 --profile 不能同时使用"))
        }
        let path = try args.positional(0, name: "PATH")
        let targetProfile = try args.value("--profile").map { try resolveProfile(workspace, $0) }

        let result = try workspace.importUserScriptWithReport(from: URL(fileURLWithPath: path))
        let record = result.record
        var affectedProfileIDs = result.affectedProfileIDs

        if args.flag("--all") {
            try workspace.setUserScriptGlobal(record.id, enabled: true)
            if let updatedRecord = try? workspace.resolveUserScript(record.id.uuidString) {
                affectedProfileIDs.formUnion(workspace.affectedProfileIDs(for: updatedRecord))
            }
        } else if let profile = targetProfile {
            try workspace.enableUserScript(record.id, for: profile.id)
            affectedProfileIDs.insert(profile.id)
        }

        if result.replacedExisting {
            if let prev = result.previousVersion, prev != record.version {
                print(L10n.text("已原地更新油猴脚本 %@（%@ → %@，%@）", record.name, prev, record.version, record.id.uuidString))
            } else {
                print(L10n.text("已原地更新油猴脚本 %@ %@（%@）", record.name, record.version, record.id.uuidString))
            }
            if !affectedProfileIDs.isEmpty {
                let profileNames = Dictionary(uniqueKeysWithValues: ((try? workspace.profiles.all()) ?? []).map { ($0.id, $0.name) })
                let sortedIDs = affectedProfileIDs.sorted { $0.uuidString < $1.uuidString }
                let labels = sortedIDs.map { profileNames[$0] ?? $0.uuidString }
                print(L10n.text("此次原地更新影响 %lld 个已启用环境：%@", sortedIDs.count, labels.joined(separator: "、")))
            }
        } else {
            print(L10n.text("已安装油猴脚本 %@ %@（%@）", record.name, record.version, record.id.uuidString))
        }

        notifyRunningProfilesToReloadScripts(workspace, profileIDs: affectedProfileIDs)
        return 0
    }

    private static func toggleUserScript(_ workspace: SafarierWorkspace, _ args: ParsedArguments, enable: Bool) throws -> Int32 {
        if args.flag("--all") && args.value("--profile") != nil {
            throw CLIError(L10n.text("--all 和 --profile 不能同时使用"))
        }
        let identifier = try args.positional(0, name: "NAME_OR_ID")
        let record = try workspace.resolveUserScript(identifier)
        if args.flag("--all") {
            try workspace.setUserScriptGlobal(record.id, enabled: enable)
            print(enable
                  ? L10n.text("已全局启用油猴脚本 %@", record.name)
                  : L10n.text("已关闭油猴脚本 %@ 的全局启用", record.name))
            return 0
        }
        let profile = try resolveProfile(workspace, try args.required("--profile"))
        if enable {
            try workspace.enableUserScript(record.id, for: profile.id)
            print(L10n.text("已为环境「%@」启用油猴脚本 %@", profile.name, record.name))
        } else {
            try workspace.disableUserScript(record.id, for: profile.id)
            print(L10n.text("已为环境「%@」停用油猴脚本 %@", profile.name, record.name))
        }
        return 0
    }

    private static func removeUserScript(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let identifier = try args.positional(0, name: "NAME_OR_ID")
        let record = try workspace.removeUserScript(identifier)
        print(L10n.text("已删除油猴脚本 %@", record.name))
        return 0
    }

    /// 导入/启停影响到的运行中环境，经 Agent IPC 热重载脚本；没在跑的留给下次启动。
    private static func notifyRunningProfilesToReloadScripts(_ workspace: SafarierWorkspace, profileIDs: Set<UUID>) {
        guard !profileIDs.isEmpty else { return }
        let profileNames = Dictionary(uniqueKeysWithValues: ((try? workspace.profiles.all()) ?? []).map { ($0.id, $0.name) })
        let sortedIDs = profileIDs.sorted { $0.uuidString < $1.uuidString }
        var reloaded: [String] = []
        var failed: [String] = []
        for profileID in sortedIDs where workspace.isRunning(profileID) {
            let label = profileNames[profileID] ?? profileID.uuidString
            let socketURL = workspace.agentSocketURL(for: profileID)
            do {
                let response = try AgentIPCClient.send(AgentRequest(action: .reloadScripts), to: socketURL, timeout: 5)
                if response.ok {
                    reloaded.append(label)
                } else {
                    failed.append("\(label)(\(response.error ?? "error"))")
                }
            } catch {
                failed.append("\(label)(\(error.localizedDescription))")
            }
        }
        if !reloaded.isEmpty {
            print(L10n.text("已通知 %lld 个运行中环境重载脚本：%@", reloaded.count, reloaded.joined(separator: "、")))
        }
        if !failed.isEmpty {
            printError(L10n.text("警告：以下运行中环境重载脚本失败，请手动执行 reload-scripts：%@", failed.joined(separator: "、")))
        }
    }

    private static func showFeatureLogs(_ workspace: SafarierWorkspace, _ args: ParsedArguments, tag: String) throws -> Int32 {
        let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
        let limit: Int
        if let rawLines = args.value("--lines") {
            guard let parsed = Int(rawLines), (1...2000).contains(parsed) else {
                throw CLIError(L10n.text("--lines 必须是 1 到 2000 之间的整数"))
            }
            limit = parsed
        } else {
            limit = 50
        }
        let logURL = workspace.runnerLogURL(for: profile.id)
        guard let content = try? String(contentsOf: logURL, encoding: .utf8) else {
            print(L10n.text("（暂无日志：%@）", logURL.path))
            return 0
        }
        let matched = content
            .components(separatedBy: .newlines)
            .filter { $0.contains(tag) || $0.contains("[capability]") }
        if matched.isEmpty {
            print(L10n.text("（暂无相关日志）"))
        } else {
            for line in matched.suffix(limit) {
                print(line)
            }
        }
        return 0
    }

    // MARK: - launch / probe

    private static func launch(_ workspace: SafarierWorkspace, _ args: ParsedArguments, probe: Bool) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "PROFILE_ID")
        guard let profile = try workspace.profiles.record(id: id) else { throw CLIError(L10n.text("找不到 profile %@", id.uuidString)) }
        guard !workspace.isRunning(id) else { throw CLIError(L10n.text("profile %@ 已经在运行", profile.name)) }
        let url = try args.value("--url").map(parseURL)
        let spiOverride = try args.spi()

        if probe {
            return try runProbe(workspace.runnerSpec(for: profile, url: url, probe: true, spiOverride: spiOverride))
        }
        let pid = try workspace.launch(profile, url: url, spiOverride: spiOverride, background: args.flag("--background"))
        print(L10n.text("已启动 %@，pid %d，日志 %@", profile.name, pid, workspace.runnerLogURL(for: profile.id).path))
        return 0
    }

    /// 探针要等结果，所以直接起子进程并转发它的 stdout/stderr。
    private static func runProbe(_ spec: RunnerLaunchSpec) throws -> Int32 {
        let process = Process()
        process.executableURL = RunnerLauncher.currentExecutableURL()
        process.arguments = spec.arguments()
        process.environment = spec.environment(inheriting: ProcessInfo.processInfo.environment)
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    // MARK: - helpers

    /// 统一按 UUID 或环境名称（自动裁剪空白，带重名歧义保护）查找已存在环境，供 `ext` 与 `agent` 共用。
    static func resolveProfile(
        _ workspace: SafarierWorkspace,
        _ identifierOrName: String,
        emptyError: String? = nil
    ) throws -> Profile {
        let trimmed = identifierOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError(emptyError ?? L10n.text("缺少 %@", "PROFILE_ID_OR_NAME"))
        }
        if let profileID = UUID(uuidString: trimmed) {
            guard let profile = try workspace.profiles.record(id: profileID) else {
                throw CLIError(L10n.text("找不到 profile %@", trimmed))
            }
            return profile
        }
        let all = try workspace.profiles.all()
        let exactMatches = all.filter { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed }
        if exactMatches.count == 1 {
            return exactMatches[0]
        }
        if exactMatches.count > 1 {
            let candidates = exactMatches.map { "\($0.name) (\($0.id.uuidString))" }.joined(separator: "\n  ")
            throw CLIError(L10n.text("找到多个同名环境「%@」，请改用 UUID 指定：\n  %@", trimmed, candidates))
        }
        let ciMatches = all.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmed) == .orderedSame
        }
        if ciMatches.count == 1 {
            return ciMatches[0]
        }
        if ciMatches.count > 1 {
            let candidates = ciMatches.map { "\($0.name) (\($0.id.uuidString))" }.joined(separator: "\n  ")
            throw CLIError(L10n.text("找到多个同名环境「%@」，请改用 UUID 指定：\n  %@", trimmed, candidates))
        }
        throw CLIError(L10n.text("找不到环境「%@」（可传 Profile UUID 或环境名称）", trimmed))
    }

    static func parseURL(_ raw: String) throws -> URL {
        guard let url = URL(string: raw), url.scheme != nil else {
            throw CLIError(L10n.text("--url 不是合法 URL：%@", raw))
        }
        return url
    }

    /// CLI 不跑 NSApplication，所以手动转主 RunLoop，等 @MainActor 异步任务结束。
    static func waitForMainActorTask(_ body: @escaping @MainActor () async throws -> Void) throws {
        final class Box: @unchecked Sendable { var result: Result<Void, Error>? }
        let box = Box()
        Task { @MainActor in
            do {
                try await body()
                box.result = .success(())
            } catch {
                box.result = .failure(error)
            }
        }
        while box.result == nil {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        try box.result?.get()
    }

    static func printTable(_ header: [String], _ rows: [[String]]) {
        guard !rows.isEmpty else {
            print(L10n.text("（空）"))
            return
        }
        let all = [header] + rows
        let widths = header.indices.map { column in all.map { $0[column].count }.max() ?? 0 }
        for row in all {
            let padded = row.enumerated().map { index, value in
                value + String(repeating: " ", count: max(0, widths[index] - value.count))
            }
            print(padded.joined(separator: "  ").trimmingCharacters(in: .whitespaces))
        }
    }

    /// 内部延迟清理入口：由洁净环境 Runner 在退出前拉起，等 Runner 进程彻底结束释放 WebKit 网络进程后删除持久数据存储。
    static func purgeDataStoreAfterExit(_ args: ParsedArguments) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "PROFILE_ID")
        if let rawPID = args.value("--after-pid") {
            guard let pid = pid_t(rawPID), pid > 0 else {
                throw CLIError("--after-pid must be a positive integer")
            }
            let deadline = DispatchTime.now() + .seconds(10)
            while kill(pid, 0) == 0 || errno == EPERM {
                if DispatchTime.now() >= deadline { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        try waitForMainActorTask {
            try await DataStoreManager().removePersistentData(for: id)
        }
        return 0
    }

    static func printError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

struct CLIError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// `--key value` 选项、无值开关（flags）和位置参数。
struct ParsedArguments {
    private(set) var positionals: [String] = []
    private var options: [String: [String]] = [:]
    private var flags: Set<String> = []

    init<S: Sequence>(_ arguments: S, flags knownFlags: Set<String> = []) throws where S.Element == String {
        var iterator = arguments.makeIterator()
        while let arg = iterator.next() {
            if knownFlags.contains(arg) {
                flags.insert(arg)
            } else if arg.hasPrefix("--") {
                guard let value = iterator.next() else { throw CLIError(L10n.text("%@ 缺少参数值", arg)) }
                options[arg, default: []].append(value)
            } else {
                positionals.append(arg)
            }
        }
    }

    func value(_ key: String) -> String? { options[key]?.last }
    func values(_ key: String) -> [String] { options[key] ?? [] }
    func flag(_ key: String) -> Bool { flags.contains(key) }

    func required(_ key: String) throws -> String {
        guard let value = value(key), !value.isEmpty else { throw CLIError(L10n.text("缺少 %@", key)) }
        return value
    }

    /// `--spi` 没给时返回 nil。
    func spi() throws -> SPIFeatures? {
        guard let raw = value("--spi") else { return nil }
        do {
            return try SPIFeatures(parsing: raw)
        } catch {
            throw CLIError(L10n.text("--spi 只能是 default、none、all，或 afp、tz、webrtc、safari、webgpu、fontlist 的逗号组合：%@", raw))
        }
    }

    func positionalUUID(_ index: Int, name: String) throws -> UUID {
        guard positionals.indices.contains(index) else { throw CLIError(L10n.text("缺少 %@", name)) }
        guard let id = UUID(uuidString: positionals[index]) else {
            throw CLIError(L10n.text("%@ 不是合法 UUID：%@", name, positionals[index]))
        }
        return id
    }

    func positional(_ index: Int, name: String) throws -> String {
        guard positionals.indices.contains(index), !positionals[index].isEmpty else {
            throw CLIError(L10n.text("缺少 %@", name))
        }
        return positionals[index]
    }
}

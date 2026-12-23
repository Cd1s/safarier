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
      safarier profile create --name NAME [--mode persistent|ephemeral] [--lang proxy|timezone|en-US,en] [--tz proxy|system|America/Los_Angeles] [--url https://example.com] [--proxy PROXY_ID | --sub SUBSCRIPTION_ID --node NODE_NAME] [--device MODEL] [--notes TEXT] [--spi default|none|all|afp,tz,webrtc,safari,webgpu,fontlist]
      safarier profile update PROFILE_ID [--name NAME] [--lang proxy|timezone|en-US,en] [--tz proxy|system|ZONE] [--url URL|none] [--proxy PROXY_ID|none | --sub SUBSCRIPTION_ID --node NODE_NAME | --node none] [--device MODEL|none] [--notes TEXT] [--spi default|none|all|afp,tz,webrtc,safari,webgpu,fontlist]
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
      safarier ext list
      safarier ext safari
      safarier ext add PATH [--profile PROFILE_ID --yes]
      safarier ext enable NAME_OR_ID --profile PROFILE_ID --yes
      safarier ext disable NAME_OR_ID --profile PROFILE_ID
      safarier ext remove NAME_OR_ID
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
    --lang/--tz：proxy（或 auto）= 跟随代理，每次启动按代理出口 IP 的国家自动设置；
           --lang timezone（兼容 system / none）= 按生效时区匹配；--tz system（或 none）= 跟随系统时区。
           其它值是语言标签（逗号分隔）或时区标识。未自定义语言时优先匹配生效时区，无地区时区时跟随系统。
    --device：模拟机型（见 device list），决定浏览窗口的默认视口尺寸、比例和屏幕色域 / HDR。
    --spi：系统 WebKit 原生隐私能力。afp=高级隐私保护（反指纹），tz=引擎层时区同步，webrtc=关闭 WebRTC，
           safari=打开 Safari 专有接口（ApplePaySession、PushManager、navigator.mediaDevices），并像 Safari 一样关闭用户安装字体，
           webgpu=打开 WebGPU（真 Safari 在 macOS 15 上没有，打开后和真 Safari 不一致），
           fontlist=按环境语言过滤内置与下载的中日韩专用字体（如英文环境隐藏宋体、冬青黑体、苹方），保留通用字体回退。
           新建环境默认 default（afp,tz,safari,fontlist）；all 是全部六项。launch/probe 上的 --spi 只覆盖这一次运行。
    sub add --url：订阅网址（http / https / file），或直接给节点链接（ss:// ss2022:// vless:// vmess:// trojan:// anytls:// tuic:// hysteria:// hysteria2:// ssh:// socks://，
           多条用换行分隔，也可以是 Base64；- 表示从标准输入读）。直接给的链接保存在元数据目录的 subscriptions-inline/ 里，
           sub update 时重新读它。订阅里 ssr 等暂不支持的协议会跳过，其余节点照常导入。
    profile clone：复制全部设置到新环境（新 ID，不复制 Cookie 等网站数据），默认名字加「副本」。
    前置连接：本机 → 前置代理/节点 → 当前代理 → 网站。仅支持两跳；--upstream-proxy none 清除前置。
           自定义前置从文件读取单个 sing-box 出站 JSON，避免认证信息出现在命令行参数中。
    环境变量 SAFARIER_HOME 可覆盖元数据目录（默认 ~/Library/Application Support/Safarier）。
    """) + "\n" + L10n.text("profile create/update 的 --url 可重复，按顺序替换启动页签列表；--url none 清空列表，省略时保留原配置。launch --url 只覆盖本次启动。") + "\n" + L10n.text("profile create/update 的 --bypass-system-proxy 可在直连模式下强制使用本机网络（绕过系统代理与 TUN），与 --proxy/--sub/--node 互斥；--no-bypass-system-proxy 关闭该选项。") + "\n" + L10n.text("profile create/update 的 --local-interface 配合 --bypass-system-proxy 锁定出网物理网卡（支持服务 ID、BSD 接口名如 en0 或展示名如 Wi-Fi；传 auto 或 none 切回自动主网）。") + "\n" + L10n.text("扩展与油猴脚本：safarier ext enable/disable NAME_OR_ID --profile PROFILE；safarier script list | add PATH [--profile PROFILE | --all] | enable/disable NAME_OR_ID [--profile PROFILE | --all] | remove NAME_OR_ID。") + "\n  safarier agent eval PROFILE_ID_OR_NAME JS_CODE [--page-world] [--timeout-ms 15000] [--frame NAME] [--tab N]"
        + "\n" + L10n.text("agent click/fill/type/wait/eval 可加 --frame NAME 指定快照里的内嵌框架（如 f1；main 为主框架）。")
        + "\n  safarier agent snapshot PROFILE_ID_OR_NAME [--max-chars 20000] [--tab N]"
        + "\n  safarier agent status PROFILE_ID_OR_NAME"
        + "\n  safarier agent upload PROFILE_ID_OR_NAME REF_OR_SELECTOR FILE… [--frame NAME] [--tab N]"
        + "\n  safarier agent wait PROFILE_ID_OR_NAME [SELECTOR_OR_TEXT [--gone | --enabled] | --load | --url PATTERN | --network-idle] [--timeout-ms 10000] [--frame NAME] [--tab N]"
        + "\n  safarier agent downloads PROFILE_ID_OR_NAME [NUMBER] [--wait [--timeout-ms 60000]] [--tab N]"
        + "\n" + L10n.text("agent downloads 默认针对整个环境的下载；加 --tab N 只看从该标签页开始的下载。")
        + "\n  safarier agent dialog PROFILE_ID_OR_NAME [accept [TEXT] | dismiss] [--tab N]"
        + "\n" + L10n.text("agent dialog 查看或回答网页的对话框（alert、confirm、prompt、离开确认）；权限、登录和打开外部应用只能由用户本人同意。")
        + "\n" + organizeUsage

    static func run(_ arguments: [String]) -> Int32 {
        do {
            let workspace = try SafarierWorkspace.default()
            switch (arguments.first, arguments.dropFirst().first) {
            case ("profile", "list"): return try listProfiles(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--json"]))
            case ("profile", "create"): return try createProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--bypass-system-proxy", "--allow-local-network", "--pin"]))
            case ("profile", "update"): return try updateProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--bypass-system-proxy", "--no-bypass-system-proxy", "--allow-local-network", "--no-allow-local-network", "--pin", "--no-pin"]))
            case ("profile", "clone"): return try cloneProfile(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("profile", "delete"): return try deleteProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--purge-data"]))
            case ("group", "list"): return try listGroups(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--json"]))
            case ("group", "create"): return try createGroup(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("group", "update"): return try updateGroup(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("group", "delete"): return try deleteGroup(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("proxy", "list"): return try listProxies(workspace)
            case ("proxy", "add"): return try addProxy(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--password-stdin"]))
            case ("proxy", "update"): return try updateProxy(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("proxy", "delete"): return try deleteProxy(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "add"): return try addSubscription(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "list"): return try listSubscriptions(workspace)
            case ("sub", "update"): return try updateSubscriptions(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "nodes"): return try listNodes(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("device", "list"): return listDevices()
            case ("ext", "list"): return try listExtensions(workspace)
            case ("ext", "safari"): return try listSafariExtensions(workspace)
            case ("ext", "add"): return try addExtension(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--replace", "--yes"]))
            case ("ext", "enable"): return try toggleExtension(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--yes"]), enable: true)
            case ("ext", "disable"): return try toggleExtension(workspace, try ParsedArguments(arguments.dropFirst(2)), enable: false)
            case ("ext", "remove"): return try removeExtension(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("ext", "logs"): return try showFeatureLogs(workspace, try ParsedArguments(arguments.dropFirst(2)), tag: "[ext]")
            case ("script", "list"): return try listUserScripts(workspace)
            case ("script", "add"): return try addUserScript(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--all"]))
            case ("script", "enable"): return try toggleUserScript(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--all"]), enable: true)
            case ("script", "disable"): return try toggleUserScript(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--all"]), enable: false)
            case ("script", "remove"): return try removeUserScript(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("script", "logs"): return try showFeatureLogs(workspace, try ParsedArguments(arguments.dropFirst(2)), tag: "[userscript]")
            case ("agent", let sub): return try runAgent(workspace, subcommand: sub, arguments: Array(arguments.dropFirst(2)))
            case ("launch", _): return try launch(workspace, try ParsedArguments(arguments.dropFirst(), flags: ["--background"]), probe: false)
            case ("probe", _): return try launch(workspace, try ParsedArguments(arguments.dropFirst()), probe: true)
            case ("help", _), ("--help", _), ("-h", _), (nil, _):
                print(usage)
                return 0
            default:
                // Not the options: a password may be among them.
                printError(L10n.text("未知命令：%@\n%@", arguments.prefix(2).joined(separator: " "), usage))
                return 64
            }
        } catch let error as CLIError {
            printError(error.message)
            return 64
        } catch let error as ProfileGroupError {
            printError(DisplayText.describe(error))
            return 64
        } catch let error as WorkspaceError {
            if case .extensionNameAmbiguous = error {
                printError(DisplayText.describe(error))
                return 64
            }
            printError(L10n.text("失败：%@", DisplayText.describeForLog(error)))
            return 1
        } catch {
            printError(L10n.text("失败：%@", DisplayText.describeForLog(error)))
            return 1
        }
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
            let json = try BoundedFile.readText(URL(fileURLWithPath: file), megabytes: 1)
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
        try KeychainCredentialStore().removePassword(forKey: removed.credentialKey)
        print(L10n.text("已删除代理 %@", removed.name))
        return 0
    }

    // MARK: - subscriptions

    private static func listSubscriptions(_ workspace: SafarierWorkspace) throws -> Int32 {
        let rows = try workspace.subscriptions.all().map { subscription in
            [
                subscription.id.uuidString,
                subscription.name,
                DisplayText.withoutSecrets(subscription.url),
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
        if result.isIncomplete { print(DisplayText.importSummary(result, limit: .max)) }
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
        for subscription in subscriptions {
            var result = SubscriptionParseResult(nodes: [])
            try waitForMainActorTask {
                result = try await SubscriptionFetcher().fetchResult(from: subscription.url)
            }
            // 订阅这次返回的内容里没有节点（服务器偶尔返回空内容）：不拿空列表覆盖已有节点。
            if result.nodes.isEmpty, !subscription.nodes.isEmpty {
                printError(L10n.text("%@：这次没有拿到节点，保留原来的 %lld 个节点", subscription.name, subscription.nodes.count))
                continue
            }
            let changes = try workspace.saveRefreshedNodes(result.nodes, for: subscription.id)
            updated += 1
            let skipped = result.isIncomplete ? L10n.text("（%@）", DisplayText.importSummary(result, limit: .max)) : ""
            print(L10n.text("已更新 %@：%lld nodes", subscription.name, result.nodes.count) + skipped)
            for change in changes { print(DisplayText.nodeReferenceChange(change)) }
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

    // MARK: - launch / probe

    private static func listExtensions(_ workspace: SafarierWorkspace) throws -> Int32 {
        let records = try workspace.extensionRecords()
        guard !records.isEmpty else { print(L10n.text("（空）")); return 0 }
        let profiles = Set(try workspace.profiles.all().map(\.id))
        printTable(["ID", "NAME", "VERSION", "MANIFEST", "PROFILES", "PENDING"], records.map { record in
            let counts = extensionCounts(record, in: workspace, existing: profiles)
            return [record.id.uuidString, record.name, record.version, String(record.manifestVersion), String(counts.enabled), String(counts.pending)]
        })
        return 0
    }

    nonisolated(unsafe) static var safariExtensionRoots = SafariExtensionCatalog.defaultSearchRoots

    private static func listSafariExtensions(_ workspace: SafarierWorkspace) throws -> Int32 {
        let found = SafariExtensionCatalog.installed(in: safariExtensionRoots)
        guard !found.isEmpty else { print(L10n.text("（空）")); return 0 }
        let records = try workspace.extensionRecords()
        printTable(["NAME", "VERSION", "APP", "INSTALLED", "PATH"], found.map { item in
            [item.name, item.version, item.appName, workspace.isInstalled(item, among: records) ? "*" : "", item.bundleURL.path]
        })
        return 0
    }

    static func extensionCounts(_ record: SafarierExtensionRecord, in workspace: SafarierWorkspace, existing profiles: Set<UUID>) -> (enabled: Int, pending: Int) {
        let linked = record.enabledProfileIDs.intersection(profiles)
        let effective = linked.filter { workspace.isExtensionEnabled(record, for: $0) }.count
        return (effective, linked.count - effective)
    }

    private static func addExtension(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let path = try args.positional(0, name: "PATH")
        // Checked first, so a mistyped environment does not leave an extension installed but not enabled.
        let profile = try args.value("--profile").map { try resolveProfile(workspace, $0) }
        let record = try workspace.importExtension(from: URL(fileURLWithPath: path), replaceExisting: args.flag("--replace"))
        print(L10n.text("已安装扩展 %@ %@（%@）", record.name, record.version, record.id.uuidString))
        // Replaced files reach running environments now; those where the permissions changed turn it off.
        if args.flag("--replace") { syncExtensions(workspace, in: record.enabledProfileIDs.subtracting([profile?.id].compactMap { $0 })) }
        guard let profile else { return 0 }
        return try enable(record, in: profile, workspace: workspace, confirmed: args.flag("--yes"))
    }

    private static func toggleExtension(_ workspace: SafarierWorkspace, _ args: ParsedArguments, enable: Bool) throws -> Int32 {
        let record = try workspace.extensionRecord(matching: try args.positional(0, name: "NAME_OR_ID"))
        let profile = try resolveProfile(workspace, try args.required("--profile"))
        if enable { return try self.enable(record, in: profile, workspace: workspace, confirmed: args.flag("--yes")) }
        try workspace.disableExtension(record.id, for: profile.id)
        print(L10n.text("已在「%@」停用扩展 %@", profile.name, record.name))
        syncExtensions(workspace, in: [profile.id])
        return 0
    }

    /// Lists what the extension asks for, and enables it only with --yes. All of it is granted in that environment.
    private static func enable(_ record: SafarierExtensionRecord, in profile: Profile, workspace: SafarierWorkspace, confirmed: Bool) throws -> Int32 {
        let summary = try workspace.extensionPermissions(for: record)
        print(L10n.text("「%@」在环境「%@」里将获得：", record.name, profile.name))
        for line in ExtensionConsentText.lines(summary, ephemeral: profile.mode == .ephemeral) { print("  " + line) }
        guard confirmed else {
            fflush(stdout)
            throw CLIError(L10n.text("没有启用。确认以上权限后加上 --yes 重新运行：safarier ext enable %@ --profile %@ --yes", record.id.uuidString, profile.id.uuidString))
        }
        try workspace.enableExtension(record.id, for: profile.id, consentedTo: summary)
        print(L10n.text("已在「%@」启用扩展 %@。扩展数据只保存在这个环境里。", profile.name, record.name))
        syncExtensions(workspace, in: [profile.id])
        return 0
    }

    private static func removeExtension(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let target = try workspace.extensionRecord(matching: try args.positional(0, name: "NAME_OR_ID"))
        let record = try workspace.removeExtension(id: target.id)
        print(L10n.text("已删除扩展 %@", record.name))
        syncExtensions(workspace, in: record.enabledProfileIDs)
        return 0
    }

    /// Applies a stored change to the environments that are running, and says so when one of them did not take it.
    private static func syncExtensions(_ workspace: SafarierWorkspace, in profileIDs: Set<UUID>) {
        let names = Dictionary(uniqueKeysWithValues: ((try? workspace.profiles.all()) ?? []).map { ($0.id, $0.name) })
        for id in profileIDs.sorted(by: { $0.uuidString < $1.uuidString }) where workspace.isRunning(id) {
            let name = names[id] ?? id.uuidString
            do {
                let response = try AgentIPCClient.send(AgentRequest(action: .reloadExtensions), to: workspace.agentSocketURL(for: id), timeout: 10)
                if response.ok {
                    print(L10n.text("已在运行中的「%@」生效，已打开的网页刷新后更新。", name))
                } else {
                    printError(L10n.text("「%@」正在运行但没有同步，重新启动这个环境后生效：%@", name, response.error ?? ""))
                }
            } catch {
                printError(L10n.text("「%@」正在运行但没有同步，重新启动这个环境后生效：%@", name, DisplayText.describe(error)))
            }
        }
    }

    // MARK: - userscripts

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

    // MARK: - agent

    private static func runAgent(_ workspace: SafarierWorkspace, subcommand: String?, arguments: [String]) throws -> Int32 {
        switch subcommand {
        case "skill":
            print(AgentSkillGuide.markdown)
            return 0
        case "install-skill":
            for target in try AgentSkillGuide.install() { print(L10n.text("已安装 Skill：%@", target.path)) }
            return 0
        case "spaces":
            return try listAgentSpaces(workspace)
        case "open":
            let args = try ParsedArguments(arguments, flags: ["--background", "--new-tab"])
            return try agentOpen(workspace, args)
        case "snapshot":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .snapshot, tab: try parseTabOption(args), limit: try args.value("--max-chars").map { _ in
                    Int(try numericOption(args, name: "--max-chars", defaultValue: 20000, range: 1000...1_000_000))
                })
            )
            if let formatted = response.snapshot?.formatted {
                print(formatted)
            }
            return 0
        case "click":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let target = try args.positional(1, name: "REF_OR_SELECTOR")
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .click, tab: try parseTabOption(args), target: target, frame: args.value("--frame"))
            )
            print(response.message ?? "clicked \(target)")
            return 0
        case "fill":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let target = try args.positional(1, name: "REF_OR_SELECTOR")
            let text = try args.positional(2, name: "TEXT")
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .fill, tab: try parseTabOption(args), target: target, value: text, frame: args.value("--frame"))
            )
            print(response.message ?? "filled \(target)")
            return 0
        case "type", "wait", "click-xy", "focus":
            let args = try ParsedArguments(arguments, flags: subcommand == "wait" ? ["--gone", "--enabled", "--load", "--network-idle"] : [])
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            var request = AgentRequest(action: .focus, tab: try parseTabOption(args))
            switch subcommand {
            case "type":
                request.action = .type
                request.target = try args.positional(1, name: "REF_OR_SELECTOR")
                request.value = try args.positional(2, name: "TEXT")
                request.delayMs = try numericOption(args, name: "--delay-ms", defaultValue: 30, range: 0...1000)
            case "wait":
                request.action = .wait
                var conditions = ["gone", "enabled", "load", "network-idle"].filter { args.flag("--" + $0) }
                if let pattern = args.value("--url") {
                    conditions.append("url")
                    request.target = pattern
                }
                guard conditions.count <= 1 else { throw CLIError(L10n.text("wait 一次只能等待一个条件：%@", conditions.joined(separator: ", "))) }
                request.condition = conditions.first
                if ["load", "url", "network-idle"].contains(request.condition) {
                    guard args.positionals.count == 1 else { throw CLIError(L10n.text("等待这个条件时不要再写选择器或文字：%@", args.positionals[1])) }
                } else {
                    request.target = try args.positional(1, name: "SELECTOR_OR_TEXT")
                }
                request.timeoutMs = try numericOption(args, name: "--timeout-ms", defaultValue: 10000, range: 0...60000)
            case "click-xy":
                request.action = .clickXY
                guard let x = Double(try args.positional(1, name: "X")), x.isFinite,
                      let y = Double(try args.positional(2, name: "Y")), y.isFinite else {
                    throw CLIError(L10n.text("X / Y 必须是有限数字（网页视口坐标）"))
                }
                request.x = x
                request.y = y
                request.delayMs = try numericOption(args, name: "--hold-ms", defaultValue: 0, range: 0...15000)
            default: break
            }
            if subcommand == "type" || subcommand == "wait" { request.frame = args.value("--frame") }
            let response = try sendAgentRequest(workspace, profile: profile, request: request)
            print(response.evalResultJSON ?? response.message ?? "ok")
            return 0
        case "eval":
            let args = try ParsedArguments(arguments, flags: ["--page-world"])
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let code = try args.positional(1, name: "JS_CODE")
            let action: AgentCommandAction = args.flag("--page-world") ? .evalPage : .eval
            let limit = try numericOption(args, name: "--timeout-ms", defaultValue: 15000, range: 1...600_000)
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: action, tab: try parseTabOption(args), script: code, timeoutMs: limit, frame: args.value("--frame"))
            )
            print(response.evalResultJSON ?? "null")
            return 0
        case "screenshot":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let outputPath = URL(fileURLWithPath: try args.positional(1, name: "OUTPUT_PATH")).standardizedFileURL.path
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .screenshot, tab: try parseTabOption(args), outputPath: outputPath)
            )
            print(response.screenshotPath ?? outputPath)
            return 0
        case "tab-list", "status":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let response = try sendAgentRequest(workspace, profile: profile, request: AgentRequest(action: subcommand == "status" ? .status : .tabs))
            printAgentTabs(response.tabs ?? [])
            return 0
        case "upload":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let target = try args.positional(1, name: "REF_OR_SELECTOR")
            _ = try args.positional(2, name: "FILE")
            // The app runs in another folder, so a relative path has to be resolved here.
            let files = args.positionals.dropFirst(2).map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            let response = try sendAgentRequest(workspace, profile: profile, request: AgentRequest(
                action: .upload, tab: try parseTabOption(args), target: target, frame: args.value("--frame"), files: files
            ))
            print(response.message ?? "ok")
            return 0
        case "downloads":
            let args = try ParsedArguments(arguments, flags: ["--wait"])
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            var request = AgentRequest(action: .downloads, tab: try parseTabOption(args), waits: args.flag("--wait"))
            if args.positionals.count > 1 {
                guard let number = Int(args.positionals[1]) else { throw CLIError(L10n.text("下载编号必须是整数：%@", args.positionals[1])) }
                request.download = number
            }
            request.timeoutMs = try numericOption(args, name: "--timeout-ms", defaultValue: 60000, range: 0...600_000)
            let downloads = try sendAgentRequest(workspace, profile: profile, request: request).downloads ?? []
            print(downloads.isEmpty ? L10n.text("没有下载") : downloads.map(\.summary).joined(separator: "\n"))
            return 0
        case "dialog":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            var request = AgentRequest(action: .dialog, tab: try parseTabOption(args))
            if args.positionals.count > 1 { request.answer = args.positionals[1] }
            if args.positionals.count > 2 { request.value = args.positionals[2] }
            print(try sendAgentRequest(workspace, profile: profile, request: request).message ?? "ok")
            return 0
        case "tab-new":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let url = args.positionals.count > 1 ? args.positionals[1] : args.value("--url")
            let response = try sendAgentRequest(workspace, profile: profile, request: AgentRequest(action: .tabNew, url: url))
            printAgentTabs(response.tabs ?? [])
            return 0
        case "tab-close":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let tab = try parseTabOption(args) ?? (args.positionals.count > 1 ? Int(args.positionals[1]) : nil)
            let response = try sendAgentRequest(workspace, profile: profile, request: AgentRequest(action: .tabClose, tab: tab))
            printAgentTabs(response.tabs ?? [])
            return 0
        case "reload-scripts":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let response = try sendAgentRequest(workspace, profile: profile, request: AgentRequest(action: .reloadScripts))
            print(response.message ?? "reloaded")
            return 0
        case "reload-extensions":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .reloadExtensions)
            )
            print(response.message ?? "reloaded extensions")
            return 0
        default:
            throw CLIError(L10n.text(
                "未知 agent 子命令：%@（可用 skill、install-skill、spaces、open、snapshot、click、fill、type、click-xy、wait、focus、eval、screenshot、status、dialog、upload、downloads、tab-list、tab-new、tab-close）",
                subcommand ?? L10n.text("(空)")
            ))
        }
    }

    private static func numericOption(_ args: ParsedArguments, name: String, defaultValue: Double, range: ClosedRange<Double>) throws -> Double {
        guard let raw = args.value(name) else { return defaultValue }
        guard let value = Double(raw), value.isFinite, range.contains(value) else {
            throw CLIError(L10n.text("%@ 必须在 %lf...%lf 之间", name, range.lowerBound, range.upperBound))
        }
        return value
    }

    private static func listAgentSpaces(_ workspace: SafarierWorkspace) throws -> Int32 {
        let rows = try workspace.profiles.all().map { profile -> [String] in
            let running = workspace.isRunning(profile.id)
            var tabsSummary = "-"
            if running,
               let response = try? AgentIPCClient.send(AgentRequest(action: .tabs), to: workspace.agentSocketURL(for: profile.id), timeout: 1.5),
               let tabs = response.tabs {
                let activeTitle = tabs.first(where: \.isActive)?.title ?? tabs.first?.title ?? ""
                tabsSummary = "\(tabs.count) tabs" + (activeTitle.isEmpty ? "" : " (\(activeTitle))")
            }
            return [
                profile.id.uuidString,
                profile.name,
                profile.mode.rawValue,
                running ? "running" : "stopped",
                tabsSummary,
            ]
        }
        printTable(["ID", "NAME", "MODE", "STATE", "TABS"], rows)
        return 0
    }

    private static func agentOpen(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
        let urlString = args.positionals.count > 1 ? args.positionals[1] : args.value("--url")
        let socketURL = workspace.agentSocketURL(for: profile.id)
        if !workspace.isRunning(profile.id) {
            let startURL = try urlString.map(parseURL)
            _ = try workspace.launch(profile, url: startURL, background: true)
            _ = try AgentIPCClient.waitUntilReady(socketURL: socketURL, timeout: 12)
            print(L10n.text("已在后台启动环境「%@」（%@）", profile.name, profile.id.uuidString))
            return 0
        }
        let response = try sendAgentRequest(
            workspace,
            profile: profile,
            request: AgentRequest(action: .open, url: urlString, newTab: args.flag("--new-tab"))
        )
        print(response.message ?? "opened")
        return 0
    }

    private static func resolveProfile(_ workspace: SafarierWorkspace, _ identifierOrName: String) throws -> Profile {
        if let id = UUID(uuidString: identifierOrName), let profile = try workspace.profiles.record(id: id) {
            return profile
        }
        let all = try workspace.profiles.all()
        if let exact = all.first(where: { $0.name == identifierOrName }) {
            return exact
        }
        if let insensitive = all.first(where: { $0.name.caseInsensitiveCompare(identifierOrName) == .orderedSame }) {
            return insensitive
        }
        throw CLIError(L10n.text("找不到环境「%@」（可传 Profile UUID 或环境名称）", identifierOrName))
    }

    private static func parseTabOption(_ args: ParsedArguments) throws -> Int? {
        guard let raw = args.value("--tab") else { return nil }
        guard let tab = Int(raw), tab >= 1 else { throw CLIError(L10n.text("--tab 必须是大于等于 1 的整数：%@", raw)) }
        return tab
    }

    private static func sendAgentRequest(_ workspace: SafarierWorkspace, profile: Profile, request: AgentRequest, timeout: TimeInterval? = nil) throws -> AgentResponse {
        let socketURL = workspace.agentSocketURL(for: profile.id)
        try AgentIPCClient.checkSupport(for: request, at: socketURL)
        let response = try AgentIPCClient.send(request, to: socketURL, timeout: timeout ?? (request.timeLimit ?? 10) + 5)
        guard response.ok else {
            throw CLIError(response.error ?? L10n.text("Agent 请求执行失败"))
        }
        return response
    }

    private static func printAgentTabs(_ tabs: [AgentTabInfo]) {
        let rows = tabs.map { tab in
            ["\(tab.index)", tab.isActive ? "*" : "", tab.title, tab.url]
        }
        printTable(["TAB", "ACTIVE", "TITLE", "URL"], rows)
        for tab in tabs {
            if let dialog = tab.dialog { print("dialog on tab \(tab.index): \(dialog.summary)") }
        }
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

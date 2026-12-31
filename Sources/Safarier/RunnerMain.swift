import AppKit
import WebKit
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// Runner 进程入口：一个进程只服务一个 profile。
@MainActor
enum RunnerMain {
    /// 进程存活期间一直持有，退出（含崩溃）时内核自动释放。
    private static var lock: ProfileLock?
    private static var controller: AnyObject?
    private static var signalSources: [DispatchSourceSignal] = []
    /// 绑定订阅节点时由这个 Runner 拉起的 sing-box。atexit 和信号处理里要用，所以不隔离到主线程。
    nonisolated(unsafe) private static var singbox: (manager: SingboxProcessManager, profileID: UUID)?

    static func start(arguments: [String]) -> Never {
        // Manager 把 stdout 重定向到日志文件；改成行缓冲，否则进程被结束时最后的输出会丢。
        setvbuf(stdout, nil, _IOLBF, 0)
        do {
            let spec = try RunnerLaunchSpec.parse(arguments, environment: ProcessInfo.processInfo.environment)
            let workspace = try SafarierWorkspace.default()
            guard let profile = try workspace.profiles.record(id: spec.profileID) else {
                fail(L10n.text("找不到 profile %@", spec.profileID.uuidString))
            }
            try profile.validate()
            lock = try ProfileLock.acquire(profileID: profile.id, in: workspace.locksDirectory)
            installTerminationCleanup()
            let diagnostics = SPIDiagnostics.standardError()

            // 屏幕能力是进程级的，要赶在 WebKit 第一次收集屏幕属性（第一个 WKWebView 创建）之前装好。
            let displayState = profile.deviceModel.flatMap(MacDeviceModel.preset)
                .map { DeviceSimulation.installDisplayOverride(for: $0, diagnostics: diagnostics) }

            // 出站：统一按 profile.outbound 分派；代理/节点/本机直连分别经 WebKit 或环境专属 sing-box 通道出网。
            let hostVPNPolicy = workspace.hostVPNPolicy
            var effectiveProfile = profile
            var proxy: ProxySettings?
            var outbound: [String: Any] = ["kind": "direct"]
            var outboundDescription = L10n.text("直连")
            var nodeHint: String?

            switch profile.outbound {
            case .direct(let bypassSystemProxy, let pinnedInterface):
                if bypassSystemProxy {
                    let relaunchedGeo = ProxyGeoResult(relaunchedFrom: ProcessInfo.processInfo.environment)
                    let effectiveLanguagesForDNS = profile.resolvedLanguages(
                        proxyLanguages: relaunchedGeo?.languages,
                        proxyTimeZone: relaunchedGeo?.timeZoneIdentifier
                    )
                    let effectiveTimeZoneForDNS: String? = {
                        if profile.followProxyTimeZone {
                            if let tz = relaunchedGeo?.timeZoneIdentifier ?? profile.timeZoneIdentifier {
                                return tz
                            }
                            // 仅当既未拿到出口/自定义时区，也未显式指定语言时，才参考宿主机时区避免覆盖用户语言设置。
                            return effectiveLanguagesForDNS.isEmpty ? TimeZone.current.identifier : nil
                        }
                        return profile.timeZoneIdentifier
                    }()
                    let preferOverseasDNS = LocalNetworkInterfaceResolver.shouldPreferOverseasFallbackDNS(
                        languages: effectiveLanguagesForDNS,
                        timeZoneIdentifier: effectiveTimeZoneForDNS
                    )
                    let target = try LocalNetworkInterfaceResolver.resolveCurrent(
                        pinned: pinnedInterface,
                        preferOverseasFallback: preferOverseasDNS
                    )
                    let dnsSelection = try LocalNetworkDNSProber.selectActiveDNS(
                        candidates: target.candidateDNSServers,
                        interfaceName: target.interfaceName
                    )
                    if !dnsSelection.probed {
                        FileHandle.standardError.write(Data("[proxy] local-direct dns probe exhausted on \(target.interfaceName), fallback=\(dnsSelection.server) candidates=\(dnsSelection.candidates.joined(separator: ","))\n".utf8))
                    }
                    let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                        try $0.startLocalDirect(profileID: profile.id, target: target.withSelectedDNS(dnsSelection))
                    }
                    effectiveProfile.setOutbound(.proxy(local.proxy.id))
                    proxy = local.proxy
                    outbound = [
                        "kind": "localDirect",
                        "interface": target.interfaceName,
                        "serviceID": target.serviceID as Any? ?? NSNull(),
                        "displayName": target.displayName as Any? ?? NSNull(),
                        "pinned": pinnedInterface != nil,
                        "dns": [dnsSelection.server],
                        "dnsCandidates": dnsSelection.candidates,
                        "dnsProbed": dnsSelection.probed,
                        "singboxPID": local.pid,
                        "localProxy": "\(local.proxy.host):\(local.proxy.port)",
                    ]
                    let displayLabel = target.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !displayLabel.isEmpty && displayLabel != target.interfaceName {
                        outboundDescription = L10n.text("本机网络 · %@ (%@) · DNS %@", displayLabel, target.interfaceName, dnsSelection.server)
                    } else {
                        outboundDescription = L10n.text("本机网络（%@） · DNS %@", target.interfaceName, dnsSelection.server)
                    }
                    FileHandle.standardError.write(Data("[proxy] local-direct interface=\(target.interfaceName) serviceID=\(target.serviceID ?? "-") pinned=\(pinnedInterface != nil) dns=\(dnsSelection.server) probed=\(dnsSelection.probed)\n".utf8))
                }

            case .proxy(let proxyID):
                proxy = try workspace.proxies.record(id: proxyID)
                if let saved = proxy {
                    let credentials = KeychainCredentialStore()
                    if let chain = try ProxyChainBuilder.resolve(saved, in: workspace, credentials: credentials) {
                        let plan = try HostVPNUnderlayPlanner.plan(forChain: chain, policy: hostVPNPolicy)
                        let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                            try $0.start(profileID: profile.id, chain: chain, underlay: plan.underlay)
                        }
                        effectiveProfile.proxyID = local.proxy.id
                        proxy = local.proxy
                        outbound = [
                            "kind": "proxyChain", "entry": chain.entryName, "exit": chain.exitName,
                            "singboxPID": local.pid, "localProxy": "\(local.proxy.host):\(local.proxy.port)",
                        ]
                        HostVPNUnderlayPlanner.applyMetadata(plan, policy: hostVPNPolicy, to: &outbound)
                        if let underlay = plan.underlay {
                            outboundDescription = L10n.text("%@ → %@（链式代理 · 绕过本机 VPN：%@）", chain.entryName, chain.exitName, underlay.interfaceName)
                            FileHandle.standardError.write(Data("[proxy] host-vpn-bypass proxyChain interface=\(underlay.interfaceName) dns=\(underlay.dnsServer)\n".utf8))
                        } else if plan.mieruLimitationActive {
                            outboundDescription = L10n.text("%@ → %@（链式代理 · Mieru 暂不支持自动绕过本机 VPN）", chain.entryName, chain.exitName)
                        } else {
                            outboundDescription = L10n.text("%@ → %@（链式代理）", chain.entryName, chain.exitName)
                        }
                    } else {
                        let plan = try HostVPNUnderlayPlanner.plan(forSingleHopProxy: saved, policy: hostVPNPolicy)
                        if let underlay = plan.underlay {
                            let password: String?
                            if saved.username?.isEmpty == false {
                                password = try credentials.password(forKey: saved.credentialKey)
                                if password == nil { throw ProxyConnectionError.missingPassword }
                            } else {
                                password = nil
                            }
                            let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                                try $0.start(profileID: profile.id, proxy: saved, password: password, underlay: underlay)
                            }
                            effectiveProfile.proxyID = local.proxy.id
                            proxy = local.proxy
                            outbound = [
                                "kind": "proxy",
                                "name": saved.name,
                                "managedBySingbox": true,
                                "singboxPID": local.pid,
                                "localProxy": "\(local.proxy.host):\(local.proxy.port)",
                            ]
                            HostVPNUnderlayPlanner.applyMetadata(plan, policy: hostVPNPolicy, to: &outbound)
                            outboundDescription = L10n.text("代理「%@」（%@ %@:%lld · 绕过本机 VPN：%@）", saved.name, saved.kind.rawValue, saved.host, saved.port, underlay.interfaceName)
                            FileHandle.standardError.write(Data("[proxy] host-vpn-bypass single-hop-proxy name=\(saved.name) interface=\(underlay.interfaceName) dns=\(underlay.dnsServer)\n".utf8))
                        } else {
                            outbound = ["kind": "proxy", "name": saved.name]
                            HostVPNUnderlayPlanner.applyMetadata(plan, policy: hostVPNPolicy, to: &outbound)
                            outboundDescription = L10n.text("代理「%@」（%@ %@:%lld）", saved.name, saved.kind.rawValue, saved.host, saved.port)
                        }
                    }
                }

            case .customSingbox(let json):
                let plan = try HostVPNUnderlayPlanner.plan(forCustomOutboundJSON: json, policy: hostVPNPolicy)
                let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                    try $0.start(profileID: profile.id, outboundJSON: json, underlay: plan.underlay)
                }
                effectiveProfile.customOutboundJSON = nil
                effectiveProfile.proxyID = local.proxy.id
                proxy = local.proxy
                outbound = ["kind": "customSingbox", "singboxPID": local.pid, "localProxy": "\(local.proxy.host):\(local.proxy.port)"]
                HostVPNUnderlayPlanner.applyMetadata(plan, policy: hostVPNPolicy, to: &outbound)
                if let underlay = plan.underlay {
                    outboundDescription = L10n.text("自定义代理（经 sing-box · 绕过本机 VPN：%@）", underlay.interfaceName)
                    FileHandle.standardError.write(Data("[proxy] host-vpn-bypass customSingbox interface=\(underlay.interfaceName) dns=\(underlay.dnsServer)\n".utf8))
                } else {
                    outboundDescription = L10n.text("自定义代理（经 sing-box）")
                }

            case .subscriptionNode:
                if let bound = try workspace.boundNode(for: profile) {
                    nodeHint = bound.node.name
                    let plan = try HostVPNUnderlayPlanner.plan(forNode: bound.node, policy: hostVPNPolicy)
                    let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                        try $0.start(profileID: profile.id, node: bound.node, underlay: plan.underlay)
                    }
                    effectiveProfile.proxyID = local.proxy.id
                    proxy = local.proxy
                    outbound = [
                        "kind": "subscriptionNode",
                        "subscription": bound.subscription.name,
                        "node": bound.node.name,
                        "protocol": bound.node.type.rawValue,
                        "singboxPID": local.pid,
                        "localProxy": "\(local.proxy.host):\(local.proxy.port)",
                    ]
                    HostVPNUnderlayPlanner.applyMetadata(plan, policy: hostVPNPolicy, to: &outbound)
                    if bound.node.type == .mieru {
                        if plan.mieruLimitationActive {
                            outboundDescription = L10n.text("订阅「%@」节点「%@」（经 Mieru · 暂不支持自动绕过本机 VPN）", bound.subscription.name, bound.node.name)
                            FileHandle.standardError.write(Data("[proxy] mieru node cannot auto-bypass host TUN; proxy env vars stripped\n".utf8))
                        } else {
                            outboundDescription = L10n.text("订阅「%@」节点「%@」（经 Mieru）", bound.subscription.name, bound.node.name)
                        }
                    } else if let underlay = plan.underlay {
                        outboundDescription = L10n.text("订阅「%@」节点「%@」（经 sing-box · 绕过本机 VPN：%@）", bound.subscription.name, bound.node.name, underlay.interfaceName)
                        FileHandle.standardError.write(Data("[proxy] host-vpn-bypass subscriptionNode interface=\(underlay.interfaceName) dns=\(underlay.dnsServer)\n".utf8))
                    } else {
                        outboundDescription = L10n.text("订阅「%@」节点「%@」（经 sing-box）", bound.subscription.name, bound.node.name)
                    }
                }
            }

            // 原生引擎接口只在 profile（或本次 --spi）显式开启时才碰；公开适配器先写结论，SPI 适配器再覆盖。
            var spiFeatures = spec.spiOverride ?? profile.spi

            // 语言 / 时区跟随代理：按出口 IP 的国家定下语言和时区，再交给工厂。
            var resolvedGeo: ProxyGeoResult?
            if profile.followProxyLanguages || profile.followProxyTimeZone {
                // 重新启动过的 Runner 直接使用上一次的解析结果，用完清掉环境变量，不再传给子进程。
                let allowSystemDirect = !profile.hasOutboundProxy && !profile.bypassSystemProxy
                let resolved = resolveFollowProxy(proxy: proxy, nodeHint: nodeHint, allowSystemDirect: allowSystemDirect)
                resolvedGeo = resolved
                for key in ProcessInfo.processInfo.environment.keys where key.hasPrefix("SAFARIER_GEO_") { unsetenv(key) }
                if let resolved {
                    outbound["geo"] = [
                        "country": resolved.countryCode, "languages": resolved.languages,
                        "timeZone": resolved.timeZoneIdentifier, "source": "\(resolved.source)",
                    ]
                    if profile.followProxyTimeZone {
                        effectiveProfile.timeZoneIdentifier = resolved.timeZoneIdentifier
                        setenv("TZ", resolved.timeZoneIdentifier, 1)
                        tzset()
                        NSTimeZone.resetSystemTimeZone()
                        spiFeatures.insert(.engineTimeZone)
                    }
                } else {
                    if profile.followProxyTimeZone { effectiveProfile.timeZoneIdentifier = nil }
                    FileHandle.standardError.write(Data("[geo] 跟随出口没能确定出口国家，未解析的区域设置沿用系统\n".utf8))
                }
            }
            effectiveProfile.languages = profile.resolvedLanguages(
                proxyLanguages: resolvedGeo?.languages, proxyTimeZone: resolvedGeo?.timeZoneIdentifier
            )
            // 语言必须在进程启动时生效，包括手动 run 和「只跟随代理时区」的入口。
            // 参数已经是目标值时不再重试，由工厂报告实际 AppleLanguages 是否生效。
            let currentLanguages = UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? []
            if !effectiveProfile.languages.isEmpty, currentLanguages != effectiveProfile.languages,
               spec.languages != effectiveProfile.languages {
                relaunch(arguments: arguments, languages: effectiveProfile.languages,
                         timeZoneIdentifier: effectiveProfile.timeZoneIdentifier, resolved: resolvedGeo)
            }
            let privacy = privacyAdapter(features: spiFeatures, diagnostics: diagnostics)
            // 本地网络拦截规则必须在第一个 WebView 和扩展后台创建前就位；拿不到规则时不启动，不在无防护状态下打开网页。
            let localNetworkRules = effectiveProfile.allowsLocalNetworkAccess ? nil : try LocalNetworkGuard.loadBlocking()
            let factory = WebViewConfigurationFactory(
                credentials: KeychainCredentialStore(),
                privacy: privacy,
                extensionWorkspace: workspace,
                localNetworkRules: localNetworkRules
            )
            var output = try factory.make(profile: effectiveProfile, proxy: proxy)
            // 代理环境在引擎仍存在可绕过代理的功能时绝不启动，避免在无保护状态下打开任何页面。
            if let reason = ProxyBypassGuard.reasonNotToStart(output.report) {
                fail(L10n.text("有会绕过代理的功能没能关掉，环境没有启动：%@", reason))
            }
            if let displayState { output.report.set(displayState, for: .displayCapabilities) }

            let app = NSApplication.shared
            if spec.probe {
                app.setActivationPolicy(.prohibited)
                let probe = ProbeController(
                    profile: effectiveProfile,
                    spec: spec,
                    output: output,
                    adapter: factory.privacy.identifier,
                    spiFeatures: spiFeatures,
                    diagnostics: diagnostics,
                    outbound: outbound
                )
                controller = probe
                probe.start()
            } else {
                app.setActivationPolicy(.regular)
                app.mainMenu = BrowserMenu.make()
                let session = BrowserSession(profile: effectiveProfile, output: output, outboundDescription: outboundDescription, diagnostics: diagnostics, workspace: workspace)
                controller = session
                app.delegate = session
                // 统一交由会话在启动握手完成后等待扩展后台就绪（最多 extensionStartupTimeout 秒），再打开首批页签并启动 Agent 桥接。
                session.scheduleStart(urls: spec.startURLs, background: spec.background)
            }
            app.run()
            exit(0)
        } catch {
            fail(L10n.text("Runner 启动失败：%@", String(describing: error)))
        }
    }

    static func privacyAdapter(features: SPIFeatures, diagnostics: SPIDiagnostics) -> CompositePrivacyAdapter {
        CompositePrivacyAdapter([PublicAPIPrivacyAdapter(), SPIPrivacyAdapter(features: features, diagnostics: diagnostics)])
    }

    /// 跟随出口：重新启动过的 Runner 直接用带过来的结果；配置了代理或本机物理网卡隔离时严格经代理探测（失败按节点名推断），
    /// 普通直连走系统网络/TUN 时按系统网络出口探测。
    private static func resolveFollowProxy(proxy: ProxySettings?, nodeHint: String?, allowSystemDirect: Bool) -> ProxyGeoResult? {
        let environment = ProcessInfo.processInfo.environment
        if let carried = ProxyGeoResult(relaunchedFrom: environment) { return carried }
        let resolved: ProxyGeoResult?
        if let proxy {
            let password: String? = {
                guard proxy.username?.isEmpty == false else { return nil }
                return try? KeychainCredentialStore().password(forKey: proxy.credentialKey)
            }()
            resolved = ProxyGeoResolver.resolve(proxy: proxy, password: password, nodeHint: nodeHint)
        } else if allowSystemDirect {
            resolved = ProxyGeoResolver.resolveSystemDirect()
        } else {
            resolved = nil
        }
        if let resolved {
            FileHandle.standardError.write(Data("[geo] 出口 \(resolved.countryCode)：语言 \(resolved.languages)，时区 \(resolved.timeZoneIdentifier)（\(resolved.source)）\n".utf8))
        }
        return resolved
    }

    /// 带上新的 `-AppleLanguages`（和跟随代理的 TZ）重新执行自己：先停 sing-box、释放 profile 锁，
    /// 进程号不变，管理器的进程跟踪不受影响。重新启动后的进程从头开始，再起 sing-box、再拿锁。
    private static func relaunch(arguments: [String], languages: [String], timeZoneIdentifier: String?, resolved: ProxyGeoResult?) -> Never {
        stopSingbox()
        lock?.release()
        lock = nil
        if let resolved {
            for (key, value) in resolved.relaunchEnvironment { setenv(key, value, 1) }
        }
        if let timeZoneIdentifier { setenv("TZ", timeZoneIdentifier, 1) }
        let executable = RunnerLauncher.currentExecutableURL().path
        let argv = [executable] + RunnerLaunchSpec.replacingAppleLanguages(languages, in: arguments)
        FileHandle.standardError.write(Data("[geo] 带上 -AppleLanguages \(languages) 重新启动 Runner\n".utf8))
        var cArguments = argv.map { strdup($0) } + [nil]
        execv(executable, &cArguments)
        fail(L10n.text("重新启动 Runner 失败（errno %d）", errno))
    }

    /// 起 sing-box 并等它的本地端口可用。stdout/stderr 进 Runner 自己的日志（级别 warn，不记访问的域名）。
    private static func startSingbox(
        profileID: UUID,
        workspace: SafarierWorkspace,
        start: (SingboxProcessManager) throws -> Int32
    ) throws -> (proxy: ProxySettings, pid: Int32) {
        let manager = SingboxProcessManager(stateDirectory: workspace.singboxDirectory, logHandle: FileHandle.standardError)
        singbox = (manager, profileID)
        let pid = try start(manager)
        let port = try manager.waitUntilReady(profileID: profileID)
        // 写 stderr：探针模式下 stdout 只能有 JSON。
        let executable = manager.runningExecutableURL(for: profileID) ?? manager.executableURL
        FileHandle.standardError.write(Data("[proxy] \(executable.path) pid \(pid) → 127.0.0.1:\(port)\n".utf8))
        let proxy = ProxySettings(name: "sing-box", kind: .socks5, host: SingboxConfigBuilder.defaultInboundAddress, port: port)
        return (proxy, pid)
    }

    /// 结束本 Runner 拉起的 sing-box。会被调用多次（applicationWillTerminate、atexit、信号），只有第一次生效。
    nonisolated static func stopSingbox() {
        guard let (manager, profileID) = singbox else { return }
        singbox = nil
        try? manager.stop(profileID: profileID)
    }

    /// 所有退出路径都要带走 sing-box：exit()（含 NSApp.terminate 和 fail）走 atexit，
    /// SIGTERM/SIGINT/SIGHUP 先清理再按原信号退出（管理器据此区分"被结束"和"出错"）。
    /// SIGKILL 和崩溃拦不住，留下的进程由下次启动或图形管理器按 pid 文件清理。
    private static func installTerminationCleanup() {
        atexit { RunnerMain.stopSingbox() }
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                RunnerMain.stopSingbox()
                signal(signalNumber, SIG_DFL)
                raise(signalNumber)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

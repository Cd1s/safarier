import Foundation
import WebKit
import SafarierCore

public enum WebViewConfigurationError: Error, Equatable {
    case proxyNotFound(UUID)
    case proxyMismatch(expected: UUID, got: UUID)
}

/// 把一个 profile 组装成 WKWebViewConfiguration，并如实记录每项能力的落实情况。
/// 只用公开 API；私有开关全部交给 `PrivacyProtectionAdapter`。
@MainActor
public struct WebViewConfigurationFactory {
    public struct Output {
        /// 当前环境生效的出口代理配置与凭据，供非 WebView 网络链路严格复用同一代理。
        public struct EffectiveOutboundProxy: Equatable, Sendable {
            public let proxy: ProxySettings
            public let password: String?

            public init(proxy: ProxySettings, password: String? = nil) {
                self.proxy = proxy
                self.password = password
            }
        }

        public let configuration: WKWebViewConfiguration
        public let extensionRuntime: (any WebExtensionRuntimeProtocol)?
        public let userScriptRuntime: UserScriptRuntime?
        /// Runner 在创建 WebView 之后还会补上每个 WebView 上才能设置的项（机型像素比）。
        public var report: PrivacyCapabilityReport
        /// 网页打开的弹窗建 WebView 之前调用：用这次 make 实际生效的隐私适配器（含 --spi 覆盖）在 WebKit 交来的
        /// configuration 上补齐页面级设置，返回弹窗上的落实情况。不替换进程池和网站数据存储。
        public let preparePopup: @MainActor (WKWebViewConfiguration) -> PrivacyCapabilityReport
        /// 4 参数导航决策回调放行前调用：同一个隐私适配器在单次导航的 WKWebpagePreferences 上确保高级隐私保护位。
        public let prepareNavigationPreferences: @MainActor (WKWebpagePreferences) -> Void
        /// 当前环境生效的出口代理（未配置代理时为 `nil`）。
        public let effectiveOutboundProxy: EffectiveOutboundProxy?

        public init(
            configuration: WKWebViewConfiguration,
            extensionRuntime: (any WebExtensionRuntimeProtocol)?,
            userScriptRuntime: UserScriptRuntime? = nil,
            report: PrivacyCapabilityReport,
            preparePopup: @escaping @MainActor (WKWebViewConfiguration) -> PrivacyCapabilityReport,
            prepareNavigationPreferences: @escaping @MainActor (WKWebpagePreferences) -> Void,
            effectiveOutboundProxy: EffectiveOutboundProxy? = nil
        ) {
            self.configuration = configuration
            self.extensionRuntime = extensionRuntime
            self.userScriptRuntime = userScriptRuntime
            self.report = report
            self.preparePopup = preparePopup
            self.prepareNavigationPreferences = prepareNavigationPreferences
            self.effectiveOutboundProxy = effectiveOutboundProxy
        }
    }

    public let dataStores: DataStoreManager
    public let credentials: any CredentialStore
    public let privacy: any PrivacyProtectionAdapter
    public let safariApplicationName: String?
    /// UA 里的 Safari 版本是怎么选出来的；nil 表示调用方直接给了 `safariApplicationName`。
    public let userAgentVersion: SafarierWebKitInfo.UserAgentVersion?
    public let engineBaseline: EngineBaselineDiagnostic
    public let extensionWorkspace: SafarierWorkspace?
    /// `LocalNetworkGuard` 编译好的规则；Profile 没有允许访问本地网络时装到页面和扩展上。
    public let localNetworkRules: WKContentRuleList?

    /// `dataStores`、`privacy` 传 nil 时用默认实现（默认参数里不能直接调 @MainActor 初始化器）。
    public init(
        dataStores: DataStoreManager? = nil,
        credentials: any CredentialStore,
        privacy: (any PrivacyProtectionAdapter)? = nil,
        userAgentVersion: SafarierWebKitInfo.UserAgentVersion? = SafarierWebKitInfo.userAgentSafariVersion(),
        engineBaseline: EngineBaselineDiagnostic = SafarierWebKitInfo.engineBaseline(),
        extensionWorkspace: SafarierWorkspace? = nil,
        localNetworkRules: WKContentRuleList? = nil
    ) {
        self.init(
            dataStores: dataStores,
            credentials: credentials,
            privacy: privacy,
            safariApplicationName: userAgentVersion.flatMap { SafarierWebKitInfo.safariApplicationNameForUserAgent(safariVersion: $0.version) },
            userAgentVersion: userAgentVersion,
            engineBaseline: engineBaseline,
            extensionWorkspace: extensionWorkspace,
            localNetworkRules: localNetworkRules
        )
    }

    public init(
        dataStores: DataStoreManager? = nil,
        credentials: any CredentialStore,
        privacy: (any PrivacyProtectionAdapter)? = nil,
        safariApplicationName: String?,
        userAgentVersion: SafarierWebKitInfo.UserAgentVersion? = nil,
        engineBaseline: EngineBaselineDiagnostic = SafarierWebKitInfo.engineBaseline(),
        extensionWorkspace: SafarierWorkspace? = nil,
        localNetworkRules: WKContentRuleList? = nil
    ) {
        self.dataStores = dataStores ?? DataStoreManager()
        self.credentials = credentials
        self.privacy = privacy ?? PublicAPIPrivacyAdapter()
        self.safariApplicationName = safariApplicationName
        self.userAgentVersion = userAgentVersion
        self.engineBaseline = engineBaseline
        self.extensionWorkspace = extensionWorkspace
        self.localNetworkRules = localNetworkRules
    }

    /// - Parameters:
    ///   - proxy: profile.proxyID 指向的代理；profile 没配代理时传 nil。
    ///   - processLanguages: Runner 进程实际生效的 AppleLanguages，用来判断 `-AppleLanguages` 有没有带进来。
    public func make(
        profile: Profile,
        proxy: ProxySettings?,
        processLanguages: [String] = UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? []
    ) throws -> Output {
        var profile = profile
        if profile.languages.isEmpty { profile.languages = profile.resolvedLanguages() }
        var report = PrivacyCapabilityReport(engineBaseline: engineBaseline)
        let baselineState: CapabilityState
        if engineBaseline.loadedWebKit == nil {
            baselineState = .unavailable(engineBaseline.note)
        } else if !engineBaseline.matchesEngine || engineBaseline.relationship == .unverified {
            baselineState = .unverified(engineBaseline.note)
        } else if engineBaseline.hasStagedEngineMismatch {
            baselineState = .degraded(engineBaseline.note)
        } else {
            baselineState = .active(engineBaseline.note)
        }
        report.set(baselineState, for: .engineBaseline)
        report.set(.unverified(PrivacyCapabilityReport.webAuthenticationBoundary), for: .webAuthentication)
        report.set(.notRequested, for: .legacyDOMEvents)
        let configuration = WKWebViewConfiguration()

        // 开着 Safari 专有接口时照 Safari 建数据存储（无痕配置、智能防跟踪）；否则只用公开 API。
        let store: WKWebsiteDataStore
        if privacy.appliesSafariDataStoreDefaults {
            let created = dataStores.safariDataStore(for: profile)
            store = created.store
            report.set(created.state, for: .dataIsolation)
        } else {
            store = dataStores.dataStore(for: profile)
            let baseNote: String
            switch profile.mode {
            case .persistent:
                baseNote = "WKWebsiteDataStore(forIdentifier: \(profile.id.uuidString))"
            case .ephemeral:
                baseNote = L10n.text("WKWebsiteDataStore.nonPersistent()，窗口关闭即销毁")
            }
            if profile.disableTrackingPrevention {
                report.set(dataStores.applyTrackingPreventionDisabled(on: store, baseNote: baseNote), for: .dataIsolation)
            } else {
                report.set(.active(baseNote), for: .dataIsolation)
            }
        }

        let effectiveOutboundProxy: Output.EffectiveOutboundProxy?
        if let proxyID = profile.proxyID {
            guard let proxy else { throw WebViewConfigurationError.proxyNotFound(proxyID) }
            guard proxy.id == proxyID else { throw WebViewConfigurationError.proxyMismatch(expected: proxyID, got: proxy.id) }
            let password = proxy.username == nil ? nil : try credentials.password(forKey: proxy.credentialKey)
            try ProxyConfigurationBuilder.apply(proxy, password: password, to: store)
            effectiveOutboundProxy = Output.EffectiveOutboundProxy(proxy: proxy, password: password)
            report.set(
                .active("\(proxy.kind.rawValue) \(proxy.host):\(proxy.port)"),
                for: .proxy
            )
        } else {
            ProxyConfigurationBuilder.applyNone(to: store)
            effectiveOutboundProxy = nil
            report.set(.notRequested, for: .proxy)
        }
        configuration.websiteDataStore = store

        let userScriptMount: (runtime: UserScriptRuntime?, state: CapabilityState)
        if let extensionWorkspace {
            userScriptMount = try UserScriptSupport.attach(
                profile: profile,
                workspace: extensionWorkspace,
                to: configuration,
                proxy: effectiveOutboundProxy?.proxy,
                proxyPassword: effectiveOutboundProxy?.password
            )
        } else {
            userScriptMount = (nil, .notRequested)
        }
        report.set(userScriptMount.state, for: .userScripts)

        // 和 Safari 默认一致的公开设置（WKWebView 默认不同，网页查得出来）：元素全屏（document.fullscreenEnabled）、
        // 有声媒体要用户操作才自动播放（Safari「停止播放有声媒体」）、已知支持 HTTPS 的网站自动升级。
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = profile.allowAutomaticPopups
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.upgradeKnownHostsToHTTPS = true

        if profile.languages.isEmpty {
            report.set(.notRequested, for: .languages)
        } else if processLanguages == profile.languages {
            // M0-1（2026-10-24，macOS 15.7.3 / WebKit 20621.3.11）：主线程、Worker 的 navigator.language 和 Accept-Language 都生效。
            report.set(.active(L10n.text("-AppleLanguages 进程参数（navigator.language 和 Accept-Language 已实测生效）")), for: .languages)
        } else {
            report.set(.unavailable(L10n.text("Runner 进程的 AppleLanguages 是 %@，不是 %@",
                                              processLanguages.joined(separator: ", "),
                                              profile.languages.joined(separator: ", "))), for: .languages)
        }

        if profile.timeZoneIdentifier != nil {
            // M0-2（2026-10-24 实测）：TZ 只改 Runner 进程，WebContent 进程仍是系统时区。
            // 开启 --spi tz 时由 SPIPrivacyAdapter 用引擎层覆盖改写这一项（M0-8 已实测生效）。
            report.set(.unavailable(L10n.text("TZ 传不到 WebContent，网页仍是系统时区；开启 --spi tz 使用引擎层覆盖")), for: .timeZone)
        } else {
            report.set(.notRequested, for: .timeZone)
        }

        if let safariApplicationName {
            configuration.applicationNameForUserAgent = safariApplicationName
            let note = userAgentVersion.map { L10n.text("；%@", $0.note) } ?? ""
            let text = "applicationNameForUserAgent = \(safariApplicationName)\(note)"
            report.set(userAgentVersion?.matchesEngine == false ? .degraded(text) : .active(text), for: .safariUserAgent)
        } else {
            report.set(.unavailable(L10n.text("找不到 /Applications/Safari.app，保持 WebKit 默认 UA")), for: .safariUserAgent)
        }

        report.set(
            profile.deviceModel == nil ? .notRequested : .unverified(L10n.text("像素比要在 WebView 创建后设置")),
            for: .deviceModel
        )
        report.set(
            profile.deviceModel == nil ? .notRequested : .unverified(L10n.text("屏幕能力由 Runner 在创建 WebView 前安装")),
            for: .displayCapabilities
        )
        privacy.apply(to: configuration, for: profile, report: &report)

        // 任何启用代理的环境（含本地物理网卡直连/两跳链 sing-box 入口）一律关闭会绕过代理的 WebKit 特性。
        let bypassGuard: ProxyBypassGuard? = effectiveOutboundProxy == nil ? nil : ProxyBypassGuard()
        report.set(bypassGuard?.apply(to: configuration) ?? .notRequested, for: .proxyBypassGuard)

        let effectiveLocalNetworkRules: WKContentRuleList?
        if profile.allowsLocalNetworkAccess {
            effectiveLocalNetworkRules = nil
            report.set(.notRequested, for: .localNetworkGuard)
        } else if let localNetworkRules {
            effectiveLocalNetworkRules = localNetworkRules
            // 网页打开的弹窗沿用这份配置的 userContentController，一并受规则约束。
            configuration.userContentController.add(localNetworkRules)
            LocalNetworkGuard.disableSpeculativePreconnect(on: configuration)
            report.set(.active(L10n.text("内容拦截规则 %@：公网网页和扩展不能访问本机、局域网地址", LocalNetworkGuard.identifier)), for: .localNetworkGuard)
        } else {
            effectiveLocalNetworkRules = nil
            report.set(.unavailable(L10n.text("本地网络拦截规则没有加载")), for: .localNetworkGuard)
        }

        // 在数据存储、代理（含 Fail-Closed 校验）、公开偏好设置、UA、本地网络规则与隐私适配器（可能替换进程池）全部生效后再挂载扩展控制器，
        // 确保扩展后台与页面共享同一隔离存储、进程池、代理链路与本地网络防护。
        let extensionMount: (runtime: (any WebExtensionRuntimeProtocol)?, state: CapabilityState)
        if let extensionWorkspace {
            extensionMount = WebExtensionSupport.attach(
                profile: profile,
                workspace: extensionWorkspace,
                store: store,
                localNetworkRules: effectiveLocalNetworkRules,
                to: configuration,
                report: &report
            )
        } else {
            extensionMount = (nil, .notRequested)
        }
        report.set(extensionMount.state, for: .webExtensions)

        let privacy = privacy
        let safariApplicationName = safariApplicationName
        return Output(
            configuration: configuration,
            extensionRuntime: extensionMount.runtime,
            userScriptRuntime: userScriptMount.runtime,
            report: report,
            preparePopup: { popup in
                popup.preferences.isElementFullscreenEnabled = true
                popup.preferences.javaScriptCanOpenWindowsAutomatically = profile.allowAutomaticPopups
                if let safariApplicationName, popup.applicationNameForUserAgent?.isEmpty != false {
                    popup.applicationNameForUserAgent = safariApplicationName
                }
                var popupReport = PrivacyCapabilityReport()
                privacy.applyToPopup(popup, for: profile, report: &popupReport)
                popupReport.set(bypassGuard?.apply(to: popup) ?? .notRequested, for: .proxyBypassGuard)
                if effectiveLocalNetworkRules != nil {
                    LocalNetworkGuard.disableSpeculativePreconnect(on: popup)
                }
                return popupReport
            },
            prepareNavigationPreferences: { preferences in
                privacy.alignNavigationPreferences(preferences)
            },
            effectiveOutboundProxy: effectiveOutboundProxy
        )
    }
}

extension ProxyConfigurationBuilder {
    /// 显式清空，避免沿用 data store 上残留的配置。
    @MainActor
    static func applyNone(to store: WKWebsiteDataStore) {
        store.proxyConfigurations = []
    }
}

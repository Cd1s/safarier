import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

private final class ManagedAtomicFlag: @unchecked Sendable {
    private var value = false
    private let lock = NSLock()
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}

/// 一个 Runner 进程 = 一个环境的浏览会话。所有窗口和标签共用同一个 WKWebViewConfiguration：
/// 同一个网站数据存储、同一个代理（或 sing-box）、同样的原生引擎接口设置和机型模拟。
@MainActor
final class BrowserSession: NSObject, NSApplicationDelegate, BrowserActions {
    static let defaultContentSize = NSSize(width: 1280, height: 800)

    private(set) var profile: Profile
    let workspace: SafarierWorkspace
    let outboundDescription: String
    let configuration: WKWebViewConfiguration
    /// 当前环境生效的出口代理与凭据，供扩展原生消息等非 WebView 链路严格复用同一代理。
    let effectiveOutboundProxy: WebViewConfigurationFactory.Output.EffectiveOutboundProxy?
    let extensionRuntime: (any WebExtensionRuntimeProtocol)?
    var extensionBridgeStorage: AnyObject?
    @available(macOS 15.4, *)
    var extensionBridge: BrowserExtensionBridge? { extensionBridgeStorage as? BrowserExtensionBridge }
    /// 描述新建窗口或标签承载的 WebView 内容来源，替代分散配置判断与魔法 `alignPopup` 组合。
    enum WebViewContentSource {
        case standard(URL?)
        case webPopup(WKWebViewConfiguration)
        case extensionPage(WKWebViewConfiguration, contextID: String)
        case extensionPopup(WKWebViewConfiguration, contextID: String)
    }

    private struct WebViewLaunchPlan {
        let configuration: WKWebViewConfiguration?
        let alignPopup: Bool
        let isPopup: Bool
        let extensionContextID: String?
        let loadURL: URL?
        let webKitLoadsContent: Bool
    }

    /// 规则装上且环境没有放开本地网络访问时为真；测试里未传规则时为假。
    var blocksLocalNetwork: Bool {
        if case .active = report[.localNetworkGuard] { return !profile.allowsLocalNetworkAccess }
        return false
    }

    /// 跨进程扩展变更观察者令牌（用于响应管理器/CLI 的增删改启停，实现双向实时热同步）。
    var extensionsSyncObserver: NSObjectProtocol?
    /// 已同步加载到当前运行时的扩展版本/修订快照，用于增量检测原地升级或修订变化。
    var syncedExtensionSnapshots: [UUID: (version: String, revision: String?)] = [:]
    /// 正在执行增量同步的串行防重入标记，防止短时间连续通知并发踩踏。
    var isReconcilingExtensions = false
    var needsAnotherExtensionReconcile = false
    /// 记录各多标签组的最近已知标签顺序，用于 `windowDidMove` 判断标签组/顺序是否真实变化，避免每像素全量对齐。
    private var lastSyncedTabOrderByGroup: [ObjectIdentifier: [ObjectIdentifier]] = [:]
    let device: MacDeviceModel?
    let isPrivate: Bool
    let accent: NSColor
    let startPageDetails: [String]
    let downloads = DownloadsController()
    private(set) var report: PrivacyCapabilityReport
    private let preparePopup: @MainActor (WKWebViewConfiguration) -> PrivacyCapabilityReport
    private let prepareNavigationPreferences: @MainActor (WKWebpagePreferences) -> Void
    private(set) var lastPopupReport: PrivacyCapabilityReport?
    /// 刚刚由 `admitsPopup` 校验并准备好的弹窗配置，避免打开视图时重复准备。
    private weak var admittedPopup: WKWebViewConfiguration?
    let deviceSimulation: DeviceSimulation?
    /// 第一次给 WebView 套机型模拟的结果；和 `viewportFit` 合起来决定能力报告里的 deviceModel。
    private var deviceSimulationState: CapabilityState?
    /// 选了机型时，最近一次新窗口的目标视口和实际视口（屏幕放不下时等比缩小）。
    private(set) var viewportFit: ViewportFit?
    private var controllers: [BrowserWindowController] = []
    private var sourceWindows: [PageSourceWindowController] = []
    private(set) var agentBridge: AgentBridgeServer?
    private var reportPrinted = false
    private var didFinishLaunching = false
    private var pendingStartup: (urls: [URL], background: Bool)?
    /// 启动页签需等待已启用扩展及其后台脚本就绪后再打开（最多等 `extensionStartupTimeout` 秒），见 `start(urls:background:)`。
    private var waitedForExtensions = false
    static let extensionStartupTimeout: TimeInterval = 5.0
    /// 默认关闭：普通浏览时不向系统登记可远程检查的调试目标。「开发 → 允许检查网页元素」打开，
    /// ⌥⌘I / ⌥⌘C 打开检查器时也会自动打开（之后新开的窗口、网页弹窗都跟着这个值）。网页读不到它。
    private(set) var inspectable = false
    /// 最近关闭的窗口或标签栈，⌘Z / ⇧⌘T 按后进先出顺序恢复。
    private var closedHistory = ClosedItemStack()
    /// 正在整窗批量关闭中的标签控制器，防止 windowWillClose 拆散重复记入关闭栈。
    private var closingWindowBatch: Set<ObjectIdentifier> = []
    /// 正在整窗批量关闭中的标签控制器集合（供扩展事件准确上报 `windowIsClosing`）。
    private var closingExtensionWindowBatch: Set<ObjectIdentifier> = []
    var closedItems: [ClosedItem] { closedHistory.items }
    /// 兼容视图：按关闭顺序展开的可恢复网址列表（供诊断与既有测试使用）。
    var closedTabURLs: [URL] { closedHistory.allURLs }
    var lastClosedItem: ClosedItem? { closedHistory.last }
    static let closedTabLimit = ClosedItemStack.defaultLimit
    /// 本环境的浏览历史：持久环境落盘（history/<PROFILE_ID>.json），临时环境只在内存里。
    let history: BrowsingHistoryStore
    /// 「关闭窗口前询问」等浏览器偏好（测试换成独立的 suite）。
    let preferences: UserDefaults
    static let confirmBeforeCloseKey = "SafarierConfirmBeforeClosingWindows"
    static let allowExtensionNewTabOverrideKey = "SafarierAllowExtensionNewTabOverride"
    static let unpinnedExtensionsKeyPrefix = "SafarierUnpinnedExtensions."
    var replyToTermination: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    var onProfilesDidChange: (String) -> Void = { ProfilesSyncNotification.post(scope: $0) }
    var onExtensionsDidChange: (String) -> Void = { ExtensionsSyncNotification.post(scope: $0) }
    /// 可注入的持久网站数据清理钩子（默认走单次 `DataStoreManager().removePersistentData`，重试由本类统一控制避免嵌套叠加）。
    var removePersistentWebsiteData: @MainActor (UUID) async throws -> Void = { profileID in
        try await DataStoreManager().removePersistentData(for: profileID, maxAttempts: 1)
    }
    /// 当同进程内 WebKit 网络进程尚未释放目录句柄时，交由独立短命子进程在当前 Runner 退出后移除空存储目录。
    var scheduleDeferredDataStoreRemoval: @MainActor (UUID) -> Void = { profileID in
        BrowserSession.spawnDeferredDataStoreRemovalProcess(for: profileID)
    }
    /// 同进程内删除持久数据存储的重试间隔（毫秒），默认 150ms，单测可缩短。
    var disposableRemovalRetryDelayMilliseconds: Int = 150
    /// 用户在洁净试用环境关闭确认中选择了「销毁环境与数据」后置真，阻止退出阶段再次写入历史或会话文件。
    private(set) var destroyedDisposableProfile = false
    /// 正在异步释放 WebView 并销毁洁净试用环境数据时的防重入与防提前退出守卫。
    private(set) var isDestroyingDisposableProfile = false
    /// 窗口关闭触发的洁净环境销毁全部完成后，若当前会话作为真实 Runner 进程主代理且已无窗口则退出进程。
    var onTerminateAfterDisposableDestroy: @MainActor () -> Void = {}

    /// 和管理器里环境头像一样的配色（按 id 固定），方便认出窗口属于哪个环境。
    private static let palette: [NSColor] = [.systemBlue, .systemPurple, .systemPink, .systemOrange, .systemTeal, .systemGreen, .systemIndigo, .systemMint, .systemBrown]

    init(
        profile: Profile, output: WebViewConfigurationFactory.Output, outboundDescription: String,
        diagnostics: SPIDiagnostics, workspace: SafarierWorkspace? = nil,
        history: BrowsingHistoryStore? = nil, preferences: UserDefaults = .standard
    ) {
        self.profile = profile
        let workspace = workspace ?? (try! SafarierWorkspace.default())
        self.workspace = workspace
        self.history = history ?? BrowsingHistoryStore.store(for: profile, in: workspace)
        self.preferences = preferences
        self.outboundDescription = outboundDescription
        self.configuration = output.configuration
        self.effectiveOutboundProxy = output.effectiveOutboundProxy
        self.extensionRuntime = output.extensionRuntime
        self.userScriptRuntime = output.userScriptRuntime
        self.report = output.report
        self.preparePopup = output.preparePopup
        self.prepareNavigationPreferences = output.prepareNavigationPreferences
        self.device = profile.deviceModel.flatMap(MacDeviceModel.preset)
        self.isPrivate = profile.mode == .ephemeral
        self.accent = Self.palette[Int(profile.id.uuid.0) % Self.palette.count]
        self.deviceSimulation = device.map { DeviceSimulation(model: $0, diagnostics: diagnostics) }
        var details = [
            isPrivate ? L10n.text("临时环境 · 关闭窗口后不留任何网站数据") : L10n.text("持久环境 · 网站数据保存在这个环境里"),
            L10n.text("出站：") + outboundDescription,
        ]
        if let device { details.append(L10n.text("机型：") + device.name) }
        // 跟随代理时 profile 里已经是按出口 IP 解析出的语言和时区（RunnerMain 传进来的 effectiveProfile）。
        let region = [
            profile.languages.isEmpty ? nil : L10n.text("语言：") + profile.languages.joined(separator: ", "),
            profile.timeZoneIdentifier.map { L10n.text("时区：") + $0 },
        ].compactMap { $0 }
        if !region.isEmpty {
            let source = profile.followProxyLanguages || profile.followProxyTimeZone ? L10n.text("（跟随出口 IP）") : ""
            details.append(region.joined(separator: " · ") + source)
        }
        self.startPageDetails = details
        super.init()
        self.onTerminateAfterDisposableDestroy = { [weak self] in
            guard let self, NSApp.delegate === self else { return }
            NSApp.terminate(nil)
        }
        bootstrapExtensionSupport()
        downloads.onChange = { [weak self] in self?.controllers.forEach { $0.downloadsChanged() } }
        self.userScriptRuntime?.onOpenTab = { [weak self] url, active, source in
            guard let self else { return }
            // A userscript acts for the page it runs in, not for the user.
            self.openTab(in: self.frontmostController, url: url, background: !active, initiator: .content(source: source))
        }
        self.userScriptRuntime?.onConnectRequest = { [weak self] request, answer in
            guard let self, let host = self.controllers.first(where: { $0.webView === request.webView }) else { return answer(.dismissed) }
            UserScriptPrompts.askToConnect(request, profileName: self.profile.name, in: host.window, answer: answer)
        }
        self.userScriptRuntime?.onScriptsChanged = { [weak self] in
            guard let self else { return }
            // Open pages were loaded without the script that is ready now.
            self.userScriptReloadGeneration &+= 1
            self.refreshOpenUserScriptsPopovers()
        }
        self.userScriptRuntime?.onRefusal = { [weak self] in self?.refreshOpenUserScriptsPopovers() }
        if #available(macOS 15.4, *), let runtime = self.extensionRuntime as? WebExtensionRuntime {
            self.extensionHooks = WebExtensionBridge(session: self, runtime: runtime)
        }
        startObservingProfilesSync()
    }

    deinit {
        if let profilesSyncObserver {
            DistributedNotificationCenter.default().removeObserver(profilesSyncObserver)
        }
    }

    func startObservingProfilesSync() {
        stopObservingProfilesSync()
        profilesSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: ProfilesSyncNotification.notificationName,
            object: ProfilesSyncNotification.workspaceScope(for: workspace.root),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleExtensionSyncFromDisk()
            }
        }
    }

    func stopObservingProfilesSync() {
        if let profilesSyncObserver {
            DistributedNotificationCenter.default().removeObserver(profilesSyncObserver)
            self.profilesSyncObserver = nil
        }
    }

    private func scheduleExtensionSyncFromDisk() {
        let previous = scheduledExtensionSyncTask
        scheduledExtensionSyncTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                _ = try await self.syncExtensionsFromDisk()
            } catch {
                self.refreshOpenUserScriptsPopovers()
            }
        }
    }

    /// 从磁盘重新读取当前 profile 启用扩展列表并真实同步运行中的扩展上下文（含卸载已禁用扩展与重载无痕权限变更），
    /// 同步完成后再刷新打开的面板 UI。
    @discardableResult
    func syncExtensionsFromDisk(forceReload: Bool = false) async throws -> WebExtensionSyncReport? {
        while let pending = activeExtensionSyncTask {
            _ = await pending.value
        }
        guard let runtime = extensionRuntime else {
            refreshOpenUserScriptsPopovers()
            return nil
        }
        let targetRecords = try workspace.enabledExtensions(for: profile.id)
        let task = Task { @MainActor in
            await runtime.syncExtensions(targetRecords, forceReload: forceReload)
        }
        activeExtensionSyncTask = task
        let syncReport = await task.value
        if activeExtensionSyncTask == task {
            activeExtensionSyncTask = nil
        }
        refreshOpenUserScriptsPopovers()
        return syncReport
    }

    @discardableResult
    func reloadUserScripts() -> [SafarierUserScriptRecord] {
        let loaded = userScriptRuntime?.reload() ?? []
        userScriptReloadGeneration &+= 1
        refreshOpenUserScriptsPopovers()
        return loaded
    }

    /// Runs after scripts or extensions changed: the toolbar button and the open panels show the new state.
    func refreshOpenUserScriptsPopovers() {
        for controller in controllers {
            controller.updateExtensionsButton()
            controller.refreshUserScriptsPopoverIfShown()
        }
    }

    deinit {
        if let observer = extensionsSyncObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    // MARK: - 窗口与标签

    /// 谁让标签打开网址。本地网络拦截只信任浏览器自己的操作。
    enum NavigationInitiator {
        /// 用户在浏览器里的操作：地址栏、历史、启动页签、Agent。
        case browser
        /// 网页（⌘点按、中键点按链接开新标签）、油猴脚本或扩展；`source` 是发起它的网页地址，扩展为 nil。
        case content(source: URL?)
    }

    @discardableResult
    func startAgentBridge() throws -> AgentBridgeServer {
        if let existing = agentBridge { return existing }
        let server = AgentBridgeServer(session: self, socketURL: workspace.agentSocketURL(for: profile.id))
        try server.start()
        agentBridge = server
        return server
    }

    func stopAgentBridge() {
        agentBridge?.stop()
        agentBridge = nil
    }

    /// 等待 `ready` 完成或达到 `timeout` 秒后，严格只执行一次 `action`（竞速先到者胜出并取消另一侧）。
    static func runOnce(
        after ready: @escaping @MainActor () async -> Void,
        timeout: TimeInterval,
        _ action: @escaping @MainActor () -> Void
    ) {
        @MainActor
        final class OnceGate {
            var finished = false
            var readyTask: Task<Void, Never>?
            var timeoutTask: Task<Void, Never>?

            func fire(_ action: @MainActor () -> Void) {
                guard !finished else { return }
                finished = true
                readyTask?.cancel()
                timeoutTask?.cancel()
                readyTask = nil
                timeoutTask = nil
                action()
            }
        }

        let gate = OnceGate()
        let clampedTimeout = max(0, timeout)
        gate.readyTask = Task { @MainActor in
            await ready()
            gate.fire(action)
        }
        gate.timeoutTask = Task { @MainActor in
            if clampedTimeout > 0 {
                try? await Task.sleep(nanoseconds: UInt64(clampedTimeout * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            gate.fire(action)
        }
    }

    func start(url: URL?, background: Bool = false) {
        start(urls: url.map { [$0] } ?? [], background: background)
    }

    /// 启动页签共用一个窗口，全部挂好后再统一选中第一项并决定前后台显示，避免中途切页和窗口闪烁。
    func start(urls: [URL], background: Bool = false) {
        // 扩展后台脚本尚未完成监听器注册时，启动页签里内容脚本发出的消息可能丢失：
        // 先等待扩展后台就绪（最多 `extensionStartupTimeout` 秒），再打开启动页签并开放 Agent 桥接。
        // 没有启用扩展时 runtime.states 为空，无需等待，同步立即开窗。
        if let runtime = extensionRuntime, !runtime.states.isEmpty, !waitedForExtensions {
            waitedForExtensions = true
            Self.runOnce(
                after: { _ = await runtime.waitUntilBackgroundReady(timeout: Self.extensionStartupTimeout) },
                timeout: Self.extensionStartupTimeout
            ) { [weak self] in
                self?.start(urls: urls, background: background)
            }
            return
        }
        let first = openWindow(url: urls.first, background: true)
        first.window.center()
        var anchor = first
        for url in urls.dropFirst() {
            anchor = appendStartupTab(after: anchor, url: url)
        }
        first.window.tabGroup?.selectedWindow = first.window
        if !background {
            TestWindowPresentation.activateApp(ignoringOtherApps: true)
            first.window.makeKeyAndOrderFront(nil)
        }
        // 启动页签全部建好并选中后再开放 Agent socket：一旦应答，Agent 就会认为启动页签已就位。
        _ = try? startAgentBridge()
    }

    /// Runner 入口在 `app.run()` 之前调这里：等 `applicationDidFinishLaunching` 完成再建窗并激活，
    /// 避免窗口在 AppKit 尚未完成启动握手前抢先订到前台而偶发无法响应点击。
    func scheduleStart(urls: [URL], background: Bool = false) {
        if didFinishLaunching {
            start(urls: urls, background: background)
        } else {
            pendingStartup = (urls, background)
        }
    }

    /// 仅供启动阶段批量挂入后续页签，不修改当前选中页签或窗口层级。
    private func appendStartupTab(after host: BrowserWindowController, url: URL?) -> BrowserWindowController {
        let plan = resolveLaunchPlan(for: .standard(url), url: nil, isPopup: false)
        let controller = makeController(plan: plan, contentSize: host.window.contentLayoutRect.size)
        attachTab(controller, after: host)
        show(controller, plan: plan, background: true)
        notifyExtensionTabOpened(controller, inWindowOf: host, active: false)
        return controller
    }

    /// 把 `child` 挂进 `parent` 所在窗口并统一同步同组全部成员的标签组记忆。
    private func attachTab(_ child: BrowserWindowController, after parent: BrowserWindowController) {
        parent.window.addTabbedWindow(child.window, ordered: .above)
        syncTabGroupMembers(for: parent.window)
    }

    /// 仅对真正包含多个标签的窗口把同组所有成员同步到同一 tabGroup 引用，不对单标签窗口提前触碰 tabGroup。
    /// 返回是否检测到标签组归属或标签顺序变化（供 `windowDidMove` 过滤每像素无变更拖拽）。
    @discardableResult
    func syncTabGroupMembers(for window: NSWindow) -> Bool {
        var changed = false
        if let tabbed = window.tabbedWindows, tabbed.count > 1, let group = window.tabGroup {
            let orderedIDs = tabbed.map(ObjectIdentifier.init)
            let groupID = ObjectIdentifier(group)
            if lastSyncedTabOrderByGroup[groupID] != orderedIDs {
                lastSyncedTabOrderByGroup[groupID] = orderedIDs
                changed = true
            }
            let ids = Set(orderedIDs)
            for controller in controllers where ids.contains(ObjectIdentifier(controller.window)) {
                if controller.knownTabGroup !== group {
                    controller.updateKnownTabGroup(group)
                    changed = true
                }
            }
        } else if let controller = controllers.first(where: { $0.window === window }),
                  let previousGroup = controller.knownTabGroup {
            controller.updateKnownTabGroup(nil)
            lastSyncedTabOrderByGroup.removeValue(forKey: ObjectIdentifier(previousGroup))
            changed = true
        }
        return changed
    }

    private func resolveLaunchPlan(for source: WebViewContentSource, url overrideURL: URL?, isPopup: Bool?) -> WebViewLaunchPlan {
        switch source {
        case .standard(let targetURL):
            let effectiveURL = targetURL ?? overrideURL
            let resolved = resolvedWebViewConfiguration(for: effectiveURL)
            return WebViewLaunchPlan(configuration: resolved.configuration, alignPopup: false, isPopup: isPopup ?? false, extensionContextID: resolved.extensionContextID, loadURL: effectiveURL, webKitLoadsContent: false)
        case .webPopup(let popupConfig):
            return WebViewLaunchPlan(configuration: popupConfig, alignPopup: true, isPopup: isPopup ?? true, extensionContextID: nil, loadURL: overrideURL, webKitLoadsContent: true)
        case .extensionPage(let extConfig, let contextID):
            return WebViewLaunchPlan(configuration: extConfig, alignPopup: false, isPopup: isPopup ?? false, extensionContextID: contextID.isEmpty ? nil : contextID, loadURL: overrideURL, webKitLoadsContent: false)
        case .extensionPopup(let extConfig, let contextID):
            return WebViewLaunchPlan(configuration: extConfig, alignPopup: false, isPopup: isPopup ?? true, extensionContextID: contextID.isEmpty ? nil : contextID, loadURL: nil, webKitLoadsContent: true)
        }
    }

    /// 按显式内容来源打开独立新窗口（消除魔法 `alignPopup` 布尔组合）。
    @discardableResult
    func openWindow(
        source: WebViewContentSource,
        url: URL? = nil,
        contentSize: NSSize? = nil,
        isPopup: Bool? = nil,
        background: Bool = false,
        initiator: BrowserWindowController.NavigationInitiator = .browser
    ) -> BrowserWindowController {
        let anchor = (keyController ?? frontmostController)?.window
        let plan = resolveLaunchPlan(for: source, url: url, isPopup: isPopup)
        let controller = makeController(plan: plan, contentSize: contentSize ?? newWindowContentSize())
        if let anchor {
            controller.window.setFrameTopLeftPoint(anchor.cascadeTopLeft(from: NSPoint(x: anchor.frame.minX, y: anchor.frame.maxY)))
        } else {
            controller.window.center()
        }
        // 先向扩展控制器登记新窗口与标签，再激活窗口，避免 windowDidBecomeKey 抢先触发造成事件乱序或孤儿窗口。
        notifyExtensionWindowOpened(controller)
        // 系统设置「首选标签页打开文稿」为「始终」时，显示前临时禁止合并，显示后恢复，确保 ⌘N 永远是独立窗口。
        controller.window.tabbingMode = .disallowed
        if background { controller.window.orderBack(nil) } else { controller.window.makeKeyAndOrderFront(nil) }
        controller.window.tabbingMode = .automatic
        show(controller, plan: plan, background: background, initiator: initiator)
        if !background && controller.window.isKeyWindow { notifyExtensionControllerFocused(controller) }
        return controller
    }

    /// 兼容常规调用的新窗口入口：`popupConfiguration` 来自网页 `window.open` 时走 `.webPopup`，否则按 `.standard(url)` 解析。
    @discardableResult
    func openWindow(
        url: URL?,
        configuration popupConfiguration: WKWebViewConfiguration? = nil,
        contentSize: NSSize? = nil,
        isPopup: Bool? = nil,
        background: Bool = false,
        initiator: BrowserWindowController.NavigationInitiator = .browser
    ) -> BrowserWindowController {
        let source: WebViewContentSource = popupConfiguration.map { .webPopup($0) } ?? .standard(url)
        return openWindow(source: source, url: url, contentSize: contentSize, isPopup: isPopup, background: background, initiator: initiator)
    }

    /// 按显式内容来源在 `host` 所在窗口新增标签页；`host` 为空时自动回退独立新窗口。
    @discardableResult
    func openTab(
        in host: BrowserWindowController?,
        source: WebViewContentSource,
        url: URL? = nil,
        isPopup: Bool? = nil,
        background: Bool = false,
        initiator: BrowserWindowController.NavigationInitiator = .browser
    ) -> BrowserWindowController {
        guard let host else {
            return openWindow(source: source, url: url, contentSize: nil, isPopup: isPopup, background: background, initiator: initiator)
        }
        let plan = resolveLaunchPlan(for: source, url: url, isPopup: isPopup)
        let controller = makeController(plan: plan, contentSize: host.window.contentLayoutRect.size)
        attachTab(controller, after: host)
        // 先登记新标签再切换窗口焦点，确保 didOpenTab 严格先于 didActivateTab / didFocusWindow。
        notifyExtensionTabOpened(controller, inWindowOf: host, active: !background)
        host.window.tabGroup?.selectedWindow = background ? host.window : controller.window
        if background {
            if host.window.isKeyWindow { host.window.makeKeyAndOrderFront(nil) } else { host.window.orderBack(nil) }
        } else {
            controller.window.makeKeyAndOrderFront(nil)
        }
        show(controller, plan: plan, background: background, initiator: initiator)
        return controller
    }

    /// 在 `host` 所在窗口里加一个标签。`background` 为 true 时不切过去（⌘点按链接）。
    @discardableResult
    func openTab(
        in host: BrowserWindowController?,
        url: URL?,
        configuration popupConfiguration: WKWebViewConfiguration? = nil,
        isPopup: Bool? = nil,
        background: Bool = false,
        initiator: BrowserWindowController.NavigationInitiator = .browser
    ) -> BrowserWindowController {
        let source: WebViewContentSource = popupConfiguration.map { .webPopup($0) } ?? .standard(url)
        return openTab(in: host, source: source, url: url, isPopup: isPopup, background: background, initiator: initiator)
    }

    private func show(
        _ controller: BrowserWindowController,
        plan: WebViewLaunchPlan,
        background: Bool,
        initiator: BrowserWindowController.NavigationInitiator = .browser
    ) {
        guard plan.webKitLoadsContent else {
            _ = controller.load(plan.loadURL, initiator: initiator)
            return
        }
        controller.updateState()
        if !background { controller.window.makeFirstResponder(controller.webView) }
    }

    private func makeController(plan: WebViewLaunchPlan, contentSize: NSSize) -> BrowserWindowController {
        let webView = makeWebView(configuration: plan.configuration, alignPopup: plan.alignPopup)
        let controller = BrowserWindowController(session: self, webView: webView, contentSize: contentSize, isPopup: plan.isPopup, extensionContextID: plan.extensionContextID)
        if let deviceSimulation {
            let state = deviceSimulation.apply(to: webView)
            if deviceSimulationState == nil {
                deviceSimulationState = state
                refreshDeviceModelState()
            }
        }
        if !reportPrinted {
            reportPrinted = true
            for line in report.lines() { print("[capability] \(line)") }
        }
        controllers.append(controller)
        if !downloads.items.isEmpty { controller.downloadsChanged() }
        return controller
    }

    func makeWebView(configuration customConfiguration: WKWebViewConfiguration?, alignPopup: Bool = true) -> BrowserWebView {
        // 网页打开的视图必须原样用 WebKit 交来的配置（window.opener 在里面），只在它上面补齐页面级设置。
        // createWebViewWith 已通过 admitsPopup 准备过；这里兜底直接携带配置建窗的调用方。
        if alignPopup, let customConfiguration, customConfiguration !== admittedPopup {
            alignPopupConfiguration(customConfiguration)
        }
        admittedPopup = nil
        let webView = BrowserWebView(frame: NSRect(origin: .zero, size: Self.defaultContentSize), configuration: customConfiguration ?? configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        // 重按链接触发的系统预览面板会脱离本环境代理自行加载目标页面，代理环境下必须禁用。
        if report[.proxy].name == "active" {
            webView.allowsLinkPreview = false
        }
        webView.isInspectable = inspectable
        WebViewSPI.setDeveloperExtrasEnabled(inspectable, on: webView.configuration.preferences)
        return webView
    }

    @discardableResult
    func applyDeviceSimulation(to webView: WKWebView) -> Bool {
        guard let deviceSimulation else { return false }
        _ = deviceSimulation.apply(to: webView)
        return true
    }

    /// 4 参数导航决策回调放行前调用，见 `WebViewConfigurationFactory.Output.prepareNavigationPreferences`。
    func alignNavigationPreferences(_ preferences: WKWebpagePreferences) {
        prepareNavigationPreferences(preferences)
    }

    /// 准备并校验网页请求的弹窗配置：若其中仍存在可绕过当前环境代理的通道则返回 false，拒绝打开弹窗。
    func admitsPopup(_ popupConfiguration: WKWebViewConfiguration) -> Bool {
        alignPopupConfiguration(popupConfiguration)
        var popup = lastPopupReport ?? PrivacyCapabilityReport()
        popup.set(report[.proxy], for: .proxy)
        guard let reason = ProxyBypassGuard.reasonNotToStart(popup) else {
            admittedPopup = popupConfiguration
            return true
        }
        FileHandle.standardError.write(Data("[proxy] pop-up refused: \(reason)\n".utf8))
        return false
    }

    /// 本会话里生效的项，在弹窗上没生效就记一行日志（逐项明细不打，每个弹窗都会走一遍）。
    private func alignPopupConfiguration(_ popupConfiguration: WKWebViewConfiguration) {
        let popup = preparePopup(popupConfiguration)
        lastPopupReport = popup
        for feature in [PrivacyFeature.advancedPrivacyProtections, .webRTCDisabled, .safariAPIs, .webGPU, .proxyBypassGuard]
        where report[feature].name == "active" && popup[feature].name != "active" {
            FileHandle.standardError.write(Data("[spi] popup：\(feature.rawValue) \(popup[feature].summary)\n".utf8))
        }
    }

    /// 新窗口内容区大小：选了机型就按机型视口（屏幕放不下等比缩小），否则沿用当前窗口或默认大小。
    private func newWindowContentSize() -> NSSize {
        if let device {
            let host = DeviceSimulation.hostVisibleFrame.size
            let screen = host.width > 0 && host.height > 0 ? host : device.viewportSize
            // 统一工具栏 52pt：和 Safari 实测一致（outerHeight − innerHeight = 52，单标签）。
            let available = CGSize(width: screen.width, height: screen.height - BrowserWindowController.chromeHeight)
            let viewport = device.viewport(fitting: available)
            let scaled = viewport == device.viewportSize ? "" : "（屏幕放不下，按比例缩小）"
            print("[device] \(device.name)：视口 \(Int(viewport.width))×\(Int(viewport.height))\(scaled)")
            recordViewportFit(ViewportFit(target: device.viewportSize, actual: viewport))
            return viewport
        }
        if let key = NSApp.keyWindow, let controller = controllers.first(where: { $0.window === key }) {
            return controller.window.contentLayoutRect.size
        }
        return Self.defaultContentSize
    }

    // MARK: - 机型视口

    struct ViewportFit: Equatable {
        var target: CGSize
        var actual: CGSize
        var isScaled: Bool { actual != target }
    }

    /// 记下新窗口实际用的视口，并立刻更新能力报告：缩小过就把 deviceModel 标成 degraded，
    /// 报告已经打印过时再补打一行，日志不会停在旧结论上。
    func recordViewportFit(_ fit: ViewportFit) {
        viewportFit = fit
        refreshDeviceModelState()
    }

    private func refreshDeviceModelState() {
        guard device != nil, let state = Self.deviceModelState(simulation: deviceSimulationState, fit: viewportFit),
              report[.deviceModel] != state else { return }
        report.set(state, for: .deviceModel)
        if reportPrinted { print("[capability] \(PrivacyFeature.deviceModel.rawValue): \(state.summary)") }
    }

    /// 机型模拟本身的结论 + 视口缩放：没缩放时原样返回；缩放过时 active 降为 degraded，并写明目标与实际视口。
    static func deviceModelState(simulation: CapabilityState?, fit: ViewportFit?) -> CapabilityState? {
        guard let fit, fit.isScaled else { return simulation }
        let scaling = L10n.text(
            "目标视口 %lld×%lld，屏幕放不下，实际视口缩小为 %lld×%lld",
            Int(fit.target.width), Int(fit.target.height), Int(fit.actual.width), Int(fit.actual.height)
        )
        switch simulation {
        case .unavailable(let text)?: return .unavailable("\(text)；\(scaling)")
        case .active(let text)?, .degraded(let text)?, .unverified(let text)?: return .degraded("\(text)；\(scaling)")
        case .notRequested?, nil: return .degraded(scaling)
        }
    }

    /// 还开着的标签（测试和诊断用）。
    var openControllers: [BrowserWindowController] { controllers }

    func controllerClosed(_ controller: BrowserWindowController) {
        // 先从活跃控制器列表移除，再通知扩展桥接清理，防止 reconcileWindows() 把正在关闭的标签重新复活。
        controllers.removeAll { $0 === controller }
        if let group = controller.knownTabGroup {
            lastSyncedTabOrderByGroup.removeValue(forKey: ObjectIdentifier(group))
        }
        let batchClosing = closingExtensionWindowBatch.remove(ObjectIdentifier(controller)) != nil
        if #available(macOS 15.4, *) {
            extensionBridge?.willCloseController(controller, batchWindowClosing: batchClosing)
        }
        if controllers.isEmpty {
            shutdownExtensionConsentPresenterIfLoaded()
        }
    }

    // MARK: - 最近关闭的窗口与标签

    /// 单个标签关闭时记下它的网址（起始页、about: 不记）。
    func recordClosedTab(_ url: URL?) {
        closedHistory.pushTab(url)
    }

    /// 整窗批量关闭：原子打包记录 1 条整窗快照并屏蔽子标签在 windowWillClose 中拆散重复记录。
    func closeWindowGroup(_ group: [BrowserWindowController], hostWindow: NSWindow, savingSession: Bool) {
        if savingSession { saveLastSession(openTabURLs) }
        let selectedWindow = hostWindow.tabGroup?.selectedWindow ?? hostWindow
        let activeIndex = group.firstIndex { $0.window === selectedWindow } ?? 0
        if let snapshot = ClosedItemStack.makeWindowSnapshot(urls: group.map(\.closableURL), selectedIndex: activeIndex, frame: hostWindow.frame) {
            closedHistory.pushWindow(snapshot)
        }
        let batchIDs = group.map(ObjectIdentifier.init)
        closingWindowBatch.formUnion(batchIDs)
        closingExtensionWindowBatch.formUnion(batchIDs)
        defer {
            closingWindowBatch.subtract(batchIDs)
            closingExtensionWindowBatch.subtract(batchIDs)
        }
        for controller in group where controller.window !== hostWindow { controller.window.close() }
        hostWindow.close()
    }

    /// 单个控制器即将关闭时统一由会话判定记为「单标签」还是「单标签独立窗口」。
    func recordClosingController(_ controller: BrowserWindowController) {
        guard closingWindowBatch.remove(ObjectIdentifier(controller)) == nil,
              let url = controller.closableURL else { return }
        let knownGroup = controller.knownTabGroup
        let currentGroup: NSWindowTabGroup? = (controller.window.tabbedWindows?.count ?? 0) > 1 ? controller.window.tabGroup : nil
        let hasSiblingInSameWindow = (knownGroup != nil || currentGroup != nil) && controllers.contains { other in
            guard other !== controller, other.knownTabGroup != nil || (other.window.tabbedWindows?.count ?? 0) > 1 else { return false }
            let otherGroup = other.window.tabGroup
            return (currentGroup != nil && otherGroup === currentGroup) || (knownGroup != nil && otherGroup === knownGroup)
        }
        if hasSiblingInSameWindow {
            closedHistory.pushTab(url)
        } else {
            closedHistory.pushWindow(ClosedWindow(urls: [url], selectedIndex: 0, frame: controller.window.frame))
        }
    }

    /// ⌘Z / ⇧⌘T：按栈顶类型恢复最近关闭的独立窗口或标签页。
    @discardableResult
    func reopenLastClosed(in host: BrowserWindowController?) -> BrowserWindowController? {
        guard let item = closedHistory.popLast() else { return nil }
        switch item {
        case .tab(let url):
            if let host = host ?? keyController ?? frontmostController { return openTab(in: host, url: url) }
            return openWindow(url: url)
        case .window(let closedWindow):
            return restoreClosedWindow(closedWindow)
        }
    }

    /// 恢复整个独立窗口：优先立即加载关闭前选中的前台标签，其余后台标签采用惰性延迟加载。
    private func restoreClosedWindow(_ closedWindow: ClosedWindow) -> BrowserWindowController? {
        guard !closedWindow.urls.isEmpty else { return nil }
        let anchor = (keyController ?? frontmostController)?.window
        let restoredFrame = ClosedItemStack.resolvedRestoredFrame(closedWindow.frame, visibleFrames: NSScreen.screens.map(\.visibleFrame))
        let blankPlan = resolveLaunchPlan(for: .standard(nil), url: nil, isPopup: false)
        let first = makeController(plan: blankPlan, contentSize: newWindowContentSize())
        if let restoredFrame {
            first.window.setFrame(restoredFrame, display: false)
        } else if let anchor {
            first.window.setFrameTopLeftPoint(anchor.cascadeTopLeft(from: NSPoint(x: anchor.frame.minX, y: anchor.frame.maxY)))
        } else {
            first.window.center()
        }

        // 先临时禁止自动合并为标签，确保恢复出的是独立窗口。
        first.window.tabbingMode = .disallowed
        first.window.orderBack(nil)
        first.window.tabbingMode = .automatic

        var restored: [BrowserWindowController] = [first]
        var tail = first
        for _ in closedWindow.urls.dropFirst() {
            let next = makeController(plan: blankPlan, contentSize: first.window.contentLayoutRect.size)
            attachTab(next, after: tail)
            restored.append(next)
            tail = next
        }

        let selectedIndex = min(max(0, closedWindow.selectedIndex), restored.count - 1)
        for (index, controller) in restored.enumerated() where index != selectedIndex {
            controller.prepareDeferredLoad(closedWindow.urls[index])
        }

        let active = restored[selectedIndex]
        if restored.count > 1 { first.window.tabGroup?.selectedWindow = active.window }
        notifyExtensionWindowOpened(first)
        for next in restored.dropFirst() { notifyExtensionTabOpened(next, inWindowOf: first, active: next === active) }
        active.window.makeKeyAndOrderFront(nil)
        active.load(closedWindow.urls[selectedIndex])
        notifyExtensionControllerFocused(active)
        return active
    }

    // MARK: - 历史记录与上次会话

    /// 所有开着的标签要恢复的网址：按窗口、窗口里按标签顺序；起始页和非网页不算。
    var openTabURLs: [URL] {
        var seen = Set<ObjectIdentifier>()
        var urls: [URL] = []
        for controller in controllers {
            for window in controller.tabs where seen.insert(ObjectIdentifier(window)).inserted {
                if let url = controllers.first(where: { $0.window === window })?.sessionURL { urls.append(url) }
            }
        }
        return urls
    }

    /// 环境关闭时记下开着的标签，下次「重新打开上次会话的所有标签页」用。临时环境或已销毁的洁净试用环境不留。
    func saveLastSession(_ urls: [URL]) {
        guard !isPrivate, !destroyedDisposableProfile else { return }
        history.setLastSessionTabURLs(urls)
        history.flush()
    }

    /// 在 `host` 所在窗口（没有就是当前窗口，再没有就新建窗口）恢复上次会话的标签。
    /// 当前标签还是空白起始页时第一个网址就开在它里面。
    @discardableResult
    func restoreLastSession(in host: BrowserWindowController?) -> [BrowserWindowController] {
        let urls = history.lastSessionTabURLs
        guard let first = urls.first else { return [] }
        var opened: [BrowserWindowController] = []
        var anchor: BrowserWindowController
        if let host = host ?? keyController ?? frontmostController {
            if host.isBlankStartPage {
                host.openURL(first)
                opened.append(host)
            } else {
                opened.append(openTab(in: host, url: first))
            }
            anchor = host
        } else {
            anchor = openWindow(url: first)
            opened.append(anchor)
        }
        for url in urls.dropFirst() {
            let tab = openTab(in: anchor, url: url, background: true)
            opened.append(tab)
            anchor = tab
        }
        return opened
    }

    /// 「清除历史记录…」的确认框。
    func makeClearHistoryAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L10n.text("确定要清除环境「%@」的所有历史记录吗？", profile.name)
        alert.informativeText = L10n.text("浏览记录和上次会话的标签页都会删除，网站数据和登录状态不受影响。")
        alert.addButton(withTitle: L10n.text("清除历史记录"))
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        return alert
    }

    // MARK: - 关闭前确认

    /// 「关闭窗口前询问」，默认开启。
    var confirmsBeforeClose: Bool {
        get { preferences.object(forKey: Self.confirmBeforeCloseKey) as? Bool ?? true }
        set { preferences.set(newValue, forKey: Self.confirmBeforeCloseKey) }
    }

    /// 用户主动关窗口 / 退出时要不要先确认：开关打开时，关掉的是环境的最后一个窗口（或 ⌘Q），
    /// 或窗口里有多个标签，或正在浏览网页（不是空白起始页）就问；只关多标签窗口里的一个标签不问（和 Safari 一样）。
    static func shouldConfirmBeforeClose(enabled: Bool, tabCount: Int, browsingPage: Bool, closesEnvironment: Bool) -> Bool {
        guard enabled, tabCount > 0 else { return false }
        return closesEnvironment || tabCount > 1 || browsingPage
    }

    /// 确认框的标题和说明。
    static func closeConfirmationText(profileName: String, isPrivate: Bool, tabCount: Int, closesEnvironment: Bool) -> (message: String, informative: String) {
        var lines: [String] = []
        if tabCount > 1 { lines.append(L10n.text("当前共有 %lld 个打开的标签页。", tabCount)) }
        switch (closesEnvironment, isPrivate) {
        case (true, false): lines.append(L10n.text("已自动保存当前打开的标签页与登录状态，下次可在「历史记录」中一键恢复。"))
        case (true, true): lines.append(L10n.text("这是临时无痕环境，关闭后所有网站数据将立即销毁。"))
        case (false, false): lines.append(L10n.text("网站数据和登录状态保留在这个环境里，关掉的网页可在「历史记录」中找到。"))
        case (false, true): lines.append(L10n.text("环境的其他窗口还开着，网站数据保留到环境关闭为止。"))
        }
        return (L10n.text("确认关闭环境「%@」的浏览窗口吗？", profileName), lines.joined(separator: "\n"))
    }

    /// Safari 风格的确认框：「关闭」是默认按钮（回车），「取消」接 Esc，附「不再询问（直接关闭）」。
    func makeCloseConfirmationAlert(tabCount: Int, closesEnvironment: Bool) -> NSAlert {
        let text = Self.closeConfirmationText(profileName: profile.name, isPrivate: isPrivate, tabCount: tabCount, closesEnvironment: closesEnvironment)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.message
        alert.informativeText = text.informative
        alert.addButton(withTitle: L10n.text("关闭"))
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L10n.text("不再询问（直接关闭）")
        return alert
    }

    /// 当前环境关闭全部窗口或退出时，是否必须弹出「保留为正式环境 / 销毁环境与数据」决策。
    /// 实时核对磁盘上的最新配置，避免管理器或 CLI 已将运行中环境转正后，关闭窗口仍误弹销毁弹窗。
    var requiresDisposableCloseDecision: Bool {
        guard !destroyedDisposableProfile, !isDestroyingDisposableProfile else { return false }
        guard profile.isCleanDisposablePersistent else { return false }
        if let persisted = try? workspace.profiles.record(id: profile.id) {
            if !persisted.isCleanDisposablePersistent {
                profile.cleanDisposable = false
                return false
            }
            return true
        }
        // 磁盘记录已不存在时不再询问销毁；读盘异常由上层保守处理。
        if let all = try? workspace.profiles.all(), !all.contains(where: { $0.id == profile.id }) {
            profile.cleanDisposable = false
            return false
        }
        return true
    }

    enum DisposableCloseDecision: Equatable {
        case keepAsPersistent
        case destroyProfileAndData
        case cancel
    }

    /// 洁净一次性持久环境关闭时的三选一确认框（不受「不再询问」抑制，避免未做保留/销毁决定就默默关闭）。
    func makeDisposableCloseAlert(tabCount: Int) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("环境「%@」是洁净注册环境，要保留还是销毁？", profile.name)
        var lines: [String] = []
        if tabCount > 1 { lines.append(L10n.text("当前共有 %lld 个打开的标签页。", tabCount)) }
        lines.append(L10n.text("如果注册成功，选择「保留为正式环境」可长期留存登录态与可信设备 Cookie；如果注册失败，选择「销毁环境与数据」将立即清除全部网站数据并删除此环境。"))
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: L10n.text("保留为正式环境"))
        let destroyButton = alert.addButton(withTitle: L10n.text("销毁环境与数据"))
        destroyButton.hasDestructiveAction = true
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        return alert
    }

    static func disposableCloseDecision(for response: NSApplication.ModalResponse) -> DisposableCloseDecision {
        switch response {
        case .alertFirstButtonReturn: return .keepAsPersistent
        case .alertSecondButtonReturn: return .destroyProfileAndData
        default: return .cancel
        }
    }

    /// 将当前洁净试用环境转正为常规持久环境并同步通知管理器刷新。
    func keepDisposableProfileAsPersistent() throws {
        try workspace.profiles.mutate(id: profile.id) { persisted in
            persisted.cleanDisposable = false
        }
        profile.cleanDisposable = false
        onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
    }

    /// 彻底销毁当前洁净试用环境：先在独立作用域内清空并释放所有持有该数据存储的 WebView/扩展/进程池引用，
    /// 再以短退避重试删除底层持久化网站数据；若 WebKit 网络进程仍占用空目录句柄，交由退出后子进程清理，
    /// 最后删环境记录与运行产物，避免无窗口僵尸进程或孤儿数据。
    func destroyDisposableProfileAndData() async throws {
        guard !isDestroyingDisposableProfile else { return }
        isDestroyingDisposableProfile = true
        defer { isDestroyingDisposableProfile = false }

        // 1. 在独立作用域内主动清空全部 Cookie / Storage / Cache，返回后立即释放局部存储引用。
        await clearActiveWebsiteData()
        destroyedDisposableProfile = true

        // 2. 在独立作用域内释放全部强持有当前 WKWebsiteDataStore 的窗口 WebView、扩展桥接与进程池引用。
        closeAllWindowsAndDetachDataStore()
        await Task.yield()

        // 3. 短退避重试删除底层持久化数据存储（仅针对网络进程占用错误重试，非占用错误立即上抛）。
        var lastError: Error?
        var removed = false
        let maxAttempts = 6
        let delayMs = max(0, disposableRemovalRetryDelayMilliseconds)
        for attempt in 0..<maxAttempts {
            do {
                try await removePersistentWebsiteData(profile.id)
                removed = true
                break
            } catch {
                lastError = error
                guard DataStoreManager.isDataStoreInUseError(error) else {
                    break
                }
                if attempt + 1 < maxAttempts, delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
            }
        }
        var needsDeferredRemoval = false
        if !removed {
            if let lastError, DataStoreManager.isDataStoreInUseError(lastError) {
                // 网站数据已在第 1 步清空；删完环境记录后再交由独立子进程在当前 Runner 退出后移除底层空目录。
                needsDeferredRemoval = true
            } else {
                destroyedDisposableProfile = false
                throw lastError ?? CocoaError(.fileWriteUnknown)
            }
        }

        try workspace.profiles.delete(id: profile.id)
        workspace.removeRunnerArtifacts(for: profile.id)
        profile.cleanDisposable = false
        if needsDeferredRemoval {
            scheduleDeferredDataStoreRemoval(profile.id)
        }
        onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
    }

    private func clearActiveWebsiteData() async {
        await configuration.websiteDataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        )
    }

    private func closeAllWindowsAndDetachDataStore() {
        removeExtensionsSyncObserver()
        shutdownExtensionConsentPresenterIfLoaded()
        if #available(macOS 15.4, *) {
            extensionBridge?.shutdown()
            extensionBridgeStorage = nil
        }
        let openSnapshot = controllers
        for controller in openSnapshot {
            controller.webView.stopLoading()
            controller.webView.removeFromSuperview()
            controller.window.close()
        }
        configuration.websiteDataStore = .nonPersistent()
    }

    /// 拉起独立短命后台子进程，待当前 Runner 退出释放 WebKit 网络进程后移除指定 UUID 的持久数据存储。
    private static func spawnDeferredDataStoreRemovalProcess(for profileID: UUID) {
        guard let executableURL = Bundle.main.executableURL else { return }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = [
            "_purge-datastore",
            profileID.uuidString,
            "--after-pid",
            String(ProcessInfo.processInfo.processIdentifier),
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    /// 确认框的结果：选了「关闭」返回 true；同时勾了「不再询问」就关掉开关。
    func acceptCloseConfirmation(_ alert: NSAlert, response: NSApplication.ModalResponse) -> Bool {
        guard response == .alertFirstButtonReturn else { return false }
        if alert.suppressionButton?.state == .on { confirmsBeforeClose = false }
        return true
    }

    @objc func toggleConfirmBeforeClose(_ sender: Any?) { confirmsBeforeClose.toggle() }

    // 浏览器（Runner）进程严禁直连 GitHub API（绕过环境代理会泄露真实 IP），检查更新一律只打开 Releases 网页。
    @objc func showAbout(_ sender: Any?) { AboutAndUpdateController.showAbout { AboutAndUpdateController.openReleases() } }
    @objc func checkForUpdates(_ sender: Any?) { AboutAndUpdateController.openReleases() }
    @objc func openGitHub(_ sender: Any?) { AboutAndUpdateController.openGitHub() }

    private var keyController: BrowserWindowController? {
        guard let key = NSApp.keyWindow else { return nil }
        return controllers.first { $0.window === key }
    }

    /// 最前面的浏览窗口（当前 key window 是源代码窗口等非浏览窗口时用它）；都不在屏幕上时取最后打开的。
    var frontmostController: BrowserWindowController? {
        for window in NSApp.orderedWindows {
            let active = window.tabGroup?.selectedWindow ?? window
            if let controller = controllers.first(where: { $0.window === active }) { return controller }
            if let controller = controllers.first(where: { $0.window === window }) { return controller }
        }
        return controllers.last
    }

    // MARK: - 循环显示窗口

    /// 本环境可见的窗口组，从前到后。
    func windowGroups() -> [NSWindow] {
        // 源代码窗口也算本环境的窗口，⌘` 可以在它和浏览窗口之间切换。
        let mine = Set(controllers.map { ObjectIdentifier($0.window) } + sourceWindows.map { ObjectIdentifier($0.window) })
        return WindowCycler.groups(NSApp.orderedWindows.filter { mine.contains(ObjectIdentifier($0)) && $0.isVisible })
    }

    /// ⌘` / ⌘·：本环境有两个以上窗口时在它们之间轮换，否则切到别的 Safarier 进程（其它环境或管理器）。
    func cycleWindows(forward: Bool) {
        let groups = windowGroups()
        if let target = WindowCycler.target(in: groups, forward: forward) {
            if !forward { groups.first?.orderBack(nil) }
            target.makeKeyAndOrderFront(nil)
        } else if !WindowCycler.activateOtherSafarier(forward: forward) {
            NSSound.beep()
        }
    }

    // MARK: - 页面源代码

    func showSource(_ source: String, title: String, url: URL?, relativeTo parent: NSWindow?) {
        let controller = PageSourceWindowController(source: source, title: title, url: url)
        controller.onClose = { [weak self] closed in self?.sourceWindows.removeAll { $0 === closed } }
        sourceWindows.append(controller)
        controller.show(relativeTo: parent)
    }

    // MARK: - 没有窗口时的菜单动作

    @objc func newWindow(_ sender: Any?) { openWindow(url: nil) }
    /// 当前是源代码窗口时，⌘T / ⌘L 交给最前面的浏览窗口；一个浏览窗口都没有才新建窗口。
    @objc func newTab(_ sender: Any?) { openTab(in: frontmostController, url: extensionOverrideNewTabPageURL()) }
    @objc func focusLocation(_ sender: Any?) {
        guard let host = frontmostController else { openWindow(url: nil); return }
        host.window.makeKeyAndOrderFront(nil)
        host.focusLocation(sender)
    }
    @objc func reopenClosedTab(_ sender: Any?) { reopenLastClosed(in: nil) }
    @objc func performUndo(_ sender: Any?) { reopenLastClosed(in: nil) }
    @objc func restoreLastSession(_ sender: Any?) { restoreLastSession(in: nil) }
    /// 没有浏览窗口时：⌘Y 新开一个窗口显示历史记录，最近访问在新窗口里打开。
    @objc func showHistory(_ sender: Any?) { (frontmostController ?? openWindow(url: nil)).displayHistory() }
    @objc func openHistoryEntry(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        if let host = frontmostController { host.openURL(url) } else { openWindow(url: url) }
    }
    @objc func clearHistory(_ sender: Any?) {
        if let host = frontmostController { return host.clearHistory(sender) }
        if makeClearHistoryAlert().runModal() == .alertFirstButtonReturn { history.clear() }
    }
    @objc func cycleWindowsForward(_ sender: Any?) { cycleWindows(forward: true) }
    @objc func cycleWindowsBackward(_ sender: Any?) { cycleWindows(forward: false) }
    @objc func openManager(_ sender: Any?) { ManagerLauncher.openOrWakeManager(workspace: workspace) }

    /// 可注入的快速切换器请求钩子（默认走 `ManagerLauncher.openOrWakeManager(..., request: .showQuickSwitcher)`，单测可替换）。
    var onRequestQuickSwitcher: @MainActor (SafarierWorkspace) -> Void = { workspace in
        ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher)
    }

    /// ⌥⌘K：由管理器展示快速切换面板，统一掌握各环境运行状态并在启动时执行全量检查。
    @objc func quickSwitchEnvironment(_ sender: Any?) {
        onRequestQuickSwitcher(workspace)
    }

    // MARK: - ⌘D 启动页签写入与撤销

    /// 读取当前环境在磁盘上的最新启动页签；读取失败时回落到内存快照。
    func latestStartupTabs() -> [StartupTab] {
        (try? workspace.profiles.record(id: profile.id))?.startupTabs ?? profile.startupTabs
    }

    /// 在跨进程文件锁内原子添加或重新启用启动页签，同步会话首页状态并通知环境管理器实时刷新。
    @discardableResult
    func addOrReenableStartupTab(url: URL, position: StartupTabInsertionPosition, reenableTabID: UUID? = nil) throws -> StartupTabSaveResult {
        let result = try mutateStartupTabs { persisted -> StartupTabSaveResult in
            if let reenableTabID,
               let existingIndex = persisted.startupTabs.firstIndex(where: { $0.id == reenableTabID && !$0.isEnabled }) {
                var tab = persisted.startupTabs[existingIndex]
                tab.isEnabled = true
                if position == .home && existingIndex != 0 {
                    persisted.startupTabs.remove(at: existingIndex)
                    persisted.startupTabs.insert(tab, at: 0)
                } else {
                    persisted.startupTabs[existingIndex] = tab
                }
                return StartupTabSaveResult(undoToken: .reenabled(tabID: tab.id, previousIndex: existingIndex), totalCount: persisted.startupTabs.count, wasReenabled: true, setAsHome: position == .home, updatedTabs: persisted.startupTabs)
            }
            let newTab = StartupTab(url: url, isEnabled: true)
            if position == .home { persisted.startupTabs.insert(newTab, at: 0) } else { persisted.startupTabs.append(newTab) }
            return StartupTabSaveResult(undoToken: .added(tabID: newTab.id), totalCount: persisted.startupTabs.count, wasReenabled: false, setAsHome: position == .home, updatedTabs: persisted.startupTabs)
        }
        profile.startupTabs = result.updatedTabs
        return result
    }

    /// 原子回滚最近一次 ⌘D 启动页签写入（按 tabID 精准撤销，不影响管理器期间修改的其他条目）。
    @discardableResult
    func undoStartupTabChange(_ token: StartupTabUndoToken) throws -> [StartupTab] {
        let updatedTabs = try mutateStartupTabs { persisted -> [StartupTab] in
            switch token {
            case .added(let tabID):
                persisted.startupTabs.removeAll { $0.id == tabID }
            case .reenabled(let tabID, let previousIndex):
                if let currentIndex = persisted.startupTabs.firstIndex(where: { $0.id == tabID }) {
                    var tab = persisted.startupTabs.remove(at: currentIndex)
                    tab.isEnabled = false
                    persisted.startupTabs.insert(tab, at: min(max(0, previousIndex), persisted.startupTabs.count))
                }
            }
            return persisted.startupTabs
        }
        profile.startupTabs = updatedTabs
        return updatedTabs
    }

    private func mutateStartupTabs<T>(_ body: (inout Profile) -> T) throws -> T {
        do {
            let output = try workspace.profiles.mutate(id: profile.id, body)
            onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
            return output
        } catch RepositoryError.notFound {
            throw StartupTabShortcutError.profileNotFound
        } catch {
            throw StartupTabShortcutError.saveFailed(error.localizedDescription)
        }
    }

    /// 打开后右键菜单里有「检查元素」。对网页不可见。
    @objc func toggleInspectable(_ sender: Any?) { setInspectable(!inspectable) }

    /// 改所有已开标签的 isInspectable 和 developerExtras；之后新开的窗口在 makeWebView 里跟着这个值。
    func setInspectable(_ value: Bool) {
        inspectable = value
        extensionRuntime?.setInspectable(value)
        WebViewSPI.setDeveloperExtrasEnabled(value, on: configuration.preferences)
        controllers.forEach {
            $0.webView.isInspectable = value
            WebViewSPI.setDeveloperExtrasEnabled(value, on: $0.webView.configuration.preferences)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleInspectable(_:)): item.state = inspectable ? .on : .off; return true
        case #selector(reopenClosedTab(_:)): item.title = ClosedItem.reopenMenuTitle(for: lastClosedItem); return lastClosedItem != nil
        case #selector(performUndo(_:)): item.title = ClosedItem.undoMenuTitle(for: lastClosedItem); return lastClosedItem != nil
        case #selector(restoreLastSession(_:)): return !history.lastSessionTabURLs.isEmpty
        case #selector(clearHistory(_:)): return !history.entries.isEmpty || !history.lastSessionTabURLs.isEmpty
        case #selector(toggleConfirmBeforeClose(_:)): item.state = confirmsBeforeClose ? .on : .off; return true
        case #selector(newWindow(_:)), #selector(newTab(_:)), #selector(focusLocation(_:)),
             #selector(cycleWindowsForward(_:)), #selector(cycleWindowsBackward(_:)),
             #selector(showHistory(_:)), #selector(openHistoryEntry(_:)), #selector(openManager(_:)),
             #selector(quickSwitchEnvironment(_:)): return true
        default: return false
        }
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        didFinishLaunching = true
        guard let startup = pendingStartup else { return }
        pendingStartup = nil
        start(urls: startup.urls, background: startup.background)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !isDestroyingDisposableProfile
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openWindow(url: nil) }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let item = NSMenuItem(title: L10n.text("打开环境管理器"), action: #selector(openManager(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    /// ⌘Q（菜单、Dock）：开关打开或当前为洁净注册环境且还有浏览窗口时，在最前面的窗口上先确认。
    /// 注销、重启、关机发来的退出不问；管理器结束环境用信号，不经过这里。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isDestroyingDisposableProfile else { return .terminateCancel }
        let browsing = controllers.contains { $0.displayURL != nil }
        let needsConfirm = requiresDisposableCloseDecision
            || Self.shouldConfirmBeforeClose(enabled: confirmsBeforeClose, tabCount: controllers.count, browsingPage: browsing, closesEnvironment: true)
        guard needsConfirm,
              !Self.isSystemInitiatedQuit, let host = keyController ?? frontmostController else { return .terminateNow }
        guard host.window.attachedSheet == nil else { return .terminateCancel }
        host.presentCloseConfirmation(tabCount: controllers.count, closesEnvironment: true, fromApplicationQuit: true) { [weak self] confirmed in
            self?.replyToTermination(confirmed)
        }
        return .terminateLater
    }

    /// 退出是不是注销 / 重启 / 关机带来的（Apple 事件里带着退出原因）。
    private static var isSystemInitiatedQuit: Bool {
        NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        // ⌘Q 时窗口都还开着：记下全部标签。关掉最后一个窗口时已经在关窗口那里记过了。
        if !controllers.isEmpty, !destroyedDisposableProfile { saveLastSession(openTabURLs) }
        removeExtensionsSyncObserver()
        shutdownExtensionConsentPresenterIfLoaded()
        if #available(macOS 15.4, *) { extensionBridge?.shutdown() }
        if !destroyedDisposableProfile { history.flush() }
        stopAgentBridge()
        RunnerMain.stopSingbox()
    }
}

extension BrowserSession: NSMenuItemValidation {}

enum StartupTabShortcutError: LocalizedError, Equatable {
    case profileNotFound
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .profileNotFound: return L10n.text("该环境配置已不存在，无法添加到启动页签。")
        case .saveFailed(let detail): return L10n.text("无法保存启动页签：%@", detail)
        }
    }
}

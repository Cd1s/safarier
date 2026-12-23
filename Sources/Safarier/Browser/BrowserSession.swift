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

    static func runOnce(after ready: @escaping @MainActor () async -> Void, timeout: Double, _ action: @escaping @MainActor () -> Void) {
        let gate = ManagedAtomicFlag()
        Task { @MainActor in
            await ready()
            if gate.take() { action() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, timeout)) {
            Task { @MainActor in
                if gate.take() { action() }
            }
        }
    }

    private(set) var profile: Profile
    let workspace: SafarierWorkspace
    let outboundDescription: String
    let configuration: WKWebViewConfiguration
    let extensionRuntime: (any WebExtensionRuntimeProtocol)?
    let userScriptRuntime: UserScriptRuntime?
    private(set) var extensionHooks: (any BrowserExtensionHooks)?
    let device: MacDeviceModel?
    let isPrivate: Bool
    let accent: NSColor
    let startPageDetails: [String]
    let downloads = DownloadsController()
    private(set) var report: PrivacyCapabilityReport
    var blocksLocalNetwork: Bool { report[.localNetworkGuard].name == "active" }
    /// 网页打开的弹窗建 WebView 前补齐页面级隐私设置（本会话实际生效的那一套，见 `WebViewConfigurationFactory.Output.preparePopup`）。
    private let preparePopup: @MainActor (WKWebViewConfiguration) -> PrivacyCapabilityReport
    /// 4 参数导航决策回调放行前，在单次导航的 WKWebpagePreferences 上确保高级隐私保护位（同一个隐私适配器）。
    private let prepareNavigationPreferences: @MainActor (WKWebpagePreferences) -> Void
    /// 最近一个弹窗配置上的落实情况（测试和诊断用）。
    private(set) var lastPopupReport: PrivacyCapabilityReport?
    /// The configuration `admitsPopup` just prepared, so opening the view does not prepare it again.
    private weak var admittedPopup: WKWebViewConfiguration?
    private let deviceSimulation: DeviceSimulation?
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
    /// 启动页签要等扩展载入完成再打开（最多等 `extensionStartupTimeout` 秒），见 `start(urls:background:)`。
    private var waitedForExtensions = false
    static let extensionStartupTimeout: Double = 5
    /// 默认关闭：普通浏览时不向系统登记可远程检查的调试目标。「开发 → 允许检查网页元素」打开，
    /// ⌥⌘I / ⌥⌘C 打开检查器时也会自动打开（之后新开的窗口、网页弹窗都跟着这个值）。网页读不到它。
    private(set) var inspectable = false
    /// 最近关闭的窗口或标签栈，⌘Z / ⇧⌘T 按后进先出顺序恢复。
    private var closedHistory = ClosedItemStack()
    /// 正在整窗批量关闭中的标签控制器，防止 windowWillClose 拆散重复记入关闭栈。
    private var closingWindowBatch: Set<ObjectIdentifier> = []
    var closedItems: [ClosedItem] { closedHistory.items }
    /// 兼容视图：按关闭顺序展开的可恢复网址列表（供诊断与既有测试使用）。
    var closedTabURLs: [URL] { closedHistory.allURLs }
    var lastClosedItem: ClosedItem? { closedHistory.last }
    static let closedTabLimit = ClosedItemStack.defaultLimit
    /// 本环境的浏览历史：持久环境落盘（history/<PROFILE_ID>.json），临时环境只在内存里。
    let history: BrowsingHistoryStore
    let bookmarks: SessionBookmarks
    var bookmarkWindow: BookmarkManagerWindowController?
    /// 「关闭窗口前询问」等浏览器偏好（测试换成独立的 suite）。
    let preferences: UserDefaults
    static let confirmBeforeCloseKey = "SafarierConfirmBeforeClosingWindows"
    /// ⌘Q 确认后回复 AppKit（测试换掉它，不真的退出测试进程）。
    var replyToTermination: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// 写入或撤销启动页签后广播跨进程同步通知（测试可注入拦截）。
    var onProfilesDidChange: (String) -> Void = { scope in
        ProfilesSyncNotification.post(scope: scope)
    }
    /// 当前会话脚本热重载代数，用来判断已打开的页面是否在最近一次热重载之后才提交导航。
    private(set) var userScriptReloadGeneration: UInt64 = 0
    private var userScriptNotifications: UserScriptNotifications?
    private var profilesSyncObserver: NSObjectProtocol?
    private var activeExtensionSyncTask: Task<WebExtensionSyncReport, Never>?
    private var scheduledExtensionSyncTask: Task<Void, Never>?

    /// 和管理器里环境头像一样的配色（按 id 固定），方便认出窗口属于哪个环境。
    private static let palette: [NSColor] = [.systemBlue, .systemPurple, .systemPink, .systemOrange, .systemTeal, .systemGreen, .systemIndigo, .systemMint, .systemBrown]

    init(
        profile: Profile,
        output: WebViewConfigurationFactory.Output,
        outboundDescription: String,
        diagnostics: SPIDiagnostics,
        workspace: SafarierWorkspace? = nil,
        history: BrowsingHistoryStore? = nil,
        preferences: UserDefaults = .standard
    ) {
        self.profile = profile
        let workspace = workspace ?? (try! SafarierWorkspace.default())
        self.workspace = workspace
        let history = history ?? BrowsingHistoryStore.store(for: profile, in: workspace)
        self.history = history
        self.bookmarks = SessionBookmarks(profile: profile, workspace: workspace, history: history)
        self.preferences = preferences
        self.outboundDescription = outboundDescription
        self.configuration = output.configuration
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
            let source = profile.followProxyLanguages || profile.followProxyTimeZone ? L10n.text("（跟随代理出口）") : ""
            details.append(region.joined(separator: " · ") + source)
        }
        self.startPageDetails = details
        super.init()
        bookmarks.onChange = { [weak self] in self?.controllers.forEach { $0.updateBookmarkState() } }
        downloads.onChange = { [weak self] in self?.controllers.forEach { $0.downloadsChanged() } }
        self.userScriptRuntime?.onOpenTab = { [weak self] request in self?.openTab(for: request) }
        self.userScriptRuntime?.onCloseTab = { [weak self] webView in
            self?.controllers.first { $0.webView === webView }?.window.close()
        }
        self.userScriptRuntime?.onDownload = { [weak self] file, onEvent in self?.startDownload(for: file, onEvent: onEvent) }
        self.userScriptRuntime?.onMenuItemsChanged = { [weak self] in self?.refreshOpenUserScriptsPopovers() }
        if let runtime = self.userScriptRuntime {
            userScriptNotifications = UserScriptNotifications(environmentName: profile.name)
            runtime.notificationPresenter = userScriptNotifications
        }
        self.userScriptRuntime?.onConnectRequest = { [weak self] request, answer in
            guard let self, let host = self.controllers.first(where: { $0.webView === request.webView }) else { return answer(.dismissed) }
            UserScriptPrompts.askToConnect(request, profileName: self.profile.name, in: host, answer: answer)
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

    // MARK: - 窗口与标签

    /// 谁让标签打开网址。本地网络拦截只信任浏览器自己的操作。
    enum NavigationInitiator {
        /// 用户在浏览器里的操作：地址栏、历史、启动页签、Agent。
        case browser
        /// 网页（⌘点按、中键点按链接开新标签）、油猴脚本或扩展；`source` 是发起它的网页地址，扩展是它的 `baseURL`。
        case content(source: URL?)
    }

    /// Which kind of web view a load needs. WebKit loads an extension's pages only in a web view built from that
    /// extension's own configuration, and such a view loads nothing else.
    enum PageKind {
        case ordinary
        case extensionPage(ExtensionPage)
        /// An extension address that belongs to no extension running in this environment.
        case noExtension
    }

    static func isExtensionURL(_ url: URL) -> Bool { url.scheme?.lowercased() == "webkit-extension" }

    /// The browser opens any running extension's pages. Content opens them only for the extension it belongs to: for
    /// everyone else the load stays in an ordinary web view, where WebKit refuses it.
    func pageKind(for url: URL, initiator: NavigationInitiator) -> PageKind {
        guard Self.isExtensionURL(url) else { return .ordinary }
        guard let page = extensionHooks?.extensionPage(for: url) else { return .noExtension }
        if case .content(let source) = initiator {
            guard let source, Self.isExtensionURL(source), source.host?.lowercased() == page.url.host?.lowercased() else { return .ordinary }
        }
        return .extensionPage(page)
    }

    private func extensionPage(opening url: URL?, initiator: NavigationInitiator) -> ExtensionPage? {
        guard let url, case .extensionPage(let page) = pageKind(for: url, initiator: initiator) else { return nil }
        return page
    }

    /// An extension was turned on, off or reloaded.
    func extensionsChanged() {
        for controller in controllers { controller.extensionsChanged() }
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

    func start(url: URL?, background: Bool = false) {
        start(urls: url.map { [$0] } ?? [], background: background)
    }

    /// 启动页签共用一个窗口，全部挂好后再统一选中第一项并决定前后台显示，避免中途切页和窗口闪烁。
    func start(urls: [URL], background: Bool = false) {
        // 扩展的后台脚本还没注册好监听器时，起始页里的内容脚本发出的消息会丢失：等扩展载入，最多等这么久。
        // Agent socket 也等到这之后：它一应答，Agent 就会把环境当作已经打开了启动页签。
        // The runtime also exists without extensions (they can be enabled later): nothing to wait for then.
        if let runtime = extensionRuntime, !runtime.states.isEmpty, !waitedForExtensions {
            waitedForExtensions = true
            Self.runOnce(after: { await runtime.waitUntilSettled() }, timeout: Self.extensionStartupTimeout) { [weak self] in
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
            NSApp.activate(ignoringOtherApps: true)
            first.window.makeKeyAndOrderFront(nil)
        }
        // 启动页签建好、选好之后再接受 Agent：它一应答，Agent 就会把环境当作已经打开。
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
        let controller = makeController(configuration: nil, contentSize: host.window.contentLayoutRect.size)
        attachTab(controller, after: host)
        registerExtensionController(controller, activate: false)
        show(controller, url: url, popup: false, background: true)
        return controller
    }

    /// 把 `child` 挂进 `parent` 所在窗口并统一同步同组全部成员的标签组记忆。
    private func attachTab(_ child: BrowserWindowController, after parent: BrowserWindowController) {
        parent.window.addTabbedWindow(child.window, ordered: .above)
        syncTabGroupMembers(for: parent.window)
    }

    /// 仅对真正包含多个标签的窗口把同组所有成员同步到同一 tabGroup 引用，不对单标签窗口提前触碰 tabGroup。
    func syncTabGroupMembers(for window: NSWindow) {
        if let tabbed = window.tabbedWindows, tabbed.count > 1, let group = window.tabGroup {
            let ids = Set(tabbed.map(ObjectIdentifier.init))
            for controller in controllers where ids.contains(ObjectIdentifier(controller.window)) {
                controller.updateKnownTabGroup(group)
                syncExtensionTabGrouping(controller)
            }
        } else if let controller = controllers.first(where: { $0.window === window }) {
            controller.updateKnownTabGroup(nil)
            syncExtensionTabGrouping(controller)
        }
    }

    /// 新窗口。`configuration` 来自网页的 window.open（必须用它，opener 关系才在）；`contentSize` 是弹窗要求的尺寸。
    @discardableResult
    func openWindow(
        url: URL?, configuration popupConfiguration: WKWebViewConfiguration? = nil,
        contentSize: NSSize? = nil, background: Bool = false, initiator: NavigationInitiator = .browser
    ) -> BrowserWindowController {
        // 级联的参照窗口要在新窗口建出来之前取；当前是源代码窗口时退回最前面的浏览窗口，一个都没有就居中。
        let anchor = (keyController ?? frontmostController)?.window
        let controller = makeController(
            configuration: popupConfiguration, extensionPage: extensionPage(opening: url, initiator: initiator), contentSize: contentSize ?? newWindowContentSize()
        )
        if let anchor {
            controller.window.setFrameTopLeftPoint(anchor.cascadeTopLeft(from: NSPoint(x: anchor.frame.minX, y: anchor.frame.maxY)))
        } else {
            controller.window.center()
        }
        // 系统设置「首选标签页打开文稿」为「始终」时，.automatic 会把新窗口并进当前窗口当标签：
        // 显示前临时禁止合并，显示后恢复（⌘T、拖动合并、合并所有窗口照常），⌘N 永远是独立窗口。
        controller.window.tabbingMode = .disallowed
        if background {
            controller.window.orderBack(nil)
        } else {
            controller.window.makeKeyAndOrderFront(nil)
        }
        controller.window.tabbingMode = .automatic
        registerExtensionController(controller, activate: !background)
        show(controller, url: url, popup: popupConfiguration != nil, background: background, initiator: initiator)
        return controller
    }

    /// 在 `host` 所在窗口里加一个标签。`background` 为 true 时不切过去（⌘点按链接）。
    @discardableResult
    func openTab(
        in host: BrowserWindowController?, url: URL?, configuration popupConfiguration: WKWebViewConfiguration? = nil,
        background: Bool = false, initiator: NavigationInitiator = .browser, after neighbor: BrowserWindowController? = nil
    ) -> BrowserWindowController {
        guard let host else {
            return openWindow(url: url, configuration: popupConfiguration, background: background, initiator: initiator)
        }
        let controller = makeController(
            configuration: popupConfiguration, extensionPage: extensionPage(opening: url, initiator: initiator), contentSize: host.window.contentLayoutRect.size
        )
        attachTab(controller, after: neighbor ?? host)
        // 显式设选中的标签：后台打开时留在原标签，前台打开时切到新标签。
        host.window.tabGroup?.selectedWindow = background ? host.window : controller.window
        registerExtensionController(controller, activate: !background)
        if background {
            if host.window.isKeyWindow {
                host.window.makeKeyAndOrderFront(nil)
            } else {
                host.window.orderBack(nil)
            }
        } else {
            controller.window.makeKeyAndOrderFront(nil)
        }
        show(controller, url: url, popup: popupConfiguration != nil, background: background, initiator: initiator)
        return controller
    }

    /// 网页打开的视图（window.open、target=_blank、右键「在新标签页 / 新窗口中打开」）由 WebKit 自己载入：
    /// 不显示起始页，也不把焦点交给地址栏（否则地址栏停在空白编辑状态，后台标签切过去时还会被抢焦点）。
    private func show(_ controller: BrowserWindowController, url: URL?, popup: Bool, background: Bool, initiator: NavigationInitiator = .browser) {
        guard popup else { _ = controller.load(url, initiator: initiator); return }
        controller.updateState()
        if !background { controller.window.makeFirstResponder(controller.webView) }
    }

    private func makeController(
        configuration popupConfiguration: WKWebViewConfiguration?, extensionPage: ExtensionPage? = nil, contentSize: NSSize
    ) -> BrowserWindowController {
        let webView = makeWebView(configuration: popupConfiguration ?? extensionPage?.configuration, isPopup: popupConfiguration != nil)
        let controller = BrowserWindowController(
            session: self, webView: webView, contentSize: contentSize, isPopup: popupConfiguration != nil, extensionOwner: extensionPage?.owner
        )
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

    /// A web view for a tab that goes from an ordinary page to an extension's page, or back.
    func makeWebView(for page: ExtensionPage?) -> BrowserWebView {
        let webView = makeWebView(configuration: page?.configuration, isPopup: false)
        applyDeviceSimulation(to: webView)
        return webView
    }

    private func makeWebView(configuration special: WKWebViewConfiguration?, isPopup: Bool) -> BrowserWebView {
        // 网页打开的视图必须原样用 WebKit 交来的配置（window.opener 在里面），只在它上面补齐页面级设置。
        // createWebViewWith 已经用 admitsPopup 补过；这里兜住直接带配置开窗口、标签的调用方。
        // 扩展页面的配置由 WebKit 从本环境的配置复制而来，不用再补。
        if isPopup, let special, special !== admittedPopup { alignPopupConfiguration(special) }
        admittedPopup = nil
        let webView = BrowserWebView(frame: NSRect(origin: .zero, size: Self.defaultContentSize), configuration: special ?? configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        // A force click on a link previews it in a system panel that loads the page itself, outside this environment's proxy.
        if report[.proxy].name == "active" { webView.allowsLinkPreview = false }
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

    /// Prepares the configuration of a pop-up a page asked for. False when something in it could still go around this
    /// environment's proxy; the pop-up must not open then.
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
        controllers.removeAll { $0 === controller }
        extensionHooks?.tabClosed(controller)
        // The environment ends with its last browser window; the bookmarks window must not keep it running.
        if controllers.isEmpty { bookmarkWindow?.window.close() }
    }

    private func registerExtensionController(_ controller: BrowserWindowController, activate: Bool) {
        extensionHooks?.tabOpened(controller)
        if activate { extensionHooks?.tabActivated(controller) }
    }

    private func syncExtensionTabGrouping(_ controller: BrowserWindowController) {
        // The legacy bridge observes native tab-group changes itself.
    }

    func notifyExtensionTabActivated(_ controller: BrowserWindowController) {
        extensionHooks?.tabActivated(controller)
    }

    func notifyExtensionTabChanged(url: Bool = false, title: Bool = false, loading: Bool = false, for controller: BrowserWindowController) {
        extensionHooks?.tabChanged(controller, url: url, title: title, loading: loading)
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
        if let snapshot = ClosedItemStack.makeWindowSnapshot(
            urls: group.map(\.closableURL),
            selectedIndex: activeIndex,
            frame: hostWindow.frame
        ) {
            closedHistory.pushWindow(snapshot)
        }
        let batchIDs = group.map(ObjectIdentifier.init)
        closingWindowBatch.formUnion(batchIDs)
        defer { closingWindowBatch.subtract(batchIDs) }
        for controller in group where controller.window !== hostWindow {
            controller.window.close()
        }
        hostWindow.close()
    }

    /// 单个控制器即将关闭时统一由会话判定记为「单标签」还是「单标签独立窗口」。
    func recordClosingController(_ controller: BrowserWindowController) {
        guard closingWindowBatch.remove(ObjectIdentifier(controller)) == nil,
              let url = controller.closableURL else { return }
        let knownGroup = controller.knownTabGroup
        let currentGroup: NSWindowTabGroup? = (controller.window.tabbedWindows?.count ?? 0) > 1 ? controller.window.tabGroup : nil
        let hasSiblingInSameWindow: Bool
        if knownGroup != nil || currentGroup != nil {
            hasSiblingInSameWindow = controllers.contains { other in
                guard other !== controller else { return false }
                guard other.knownTabGroup != nil || (other.window.tabbedWindows?.count ?? 0) > 1 else { return false }
                let otherGroup = other.window.tabGroup
                if let currentGroup, otherGroup === currentGroup { return true }
                if let knownGroup, otherGroup === knownGroup { return true }
                return false
            }
        } else {
            hasSiblingInSameWindow = false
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
            if let host = host ?? keyController ?? frontmostController {
                return openTab(in: host, url: url)
            }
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
        let first = makeController(configuration: nil, contentSize: newWindowContentSize())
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
            let next = makeController(configuration: nil, contentSize: first.window.contentLayoutRect.size)
            attachTab(next, after: tail)
            restored.append(next)
            tail = next
        }

        let selectedIndex = min(max(0, closedWindow.selectedIndex), restored.count - 1)
        for (index, controller) in restored.enumerated() where index != selectedIndex {
            controller.prepareDeferredLoad(closedWindow.urls[index])
        }

        let active = restored[selectedIndex]
        if restored.count > 1 {
            first.window.tabGroup?.selectedWindow = active.window
        }
        for (index, controller) in restored.enumerated() {
            registerExtensionController(controller, activate: index == selectedIndex)
        }
        active.window.makeKeyAndOrderFront(nil)
        active.load(closedWindow.urls[selectedIndex])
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

    /// 环境关闭时记下开着的标签，下次「重新打开上次会话的所有标签页」用。临时环境不留。
    func saveLastSession(_ urls: [URL]) {
        guard !isPrivate else { return }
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

    /// 确认框的结果：选了「关闭」返回 true；同时勾了「不再询问」就关掉开关。
    func acceptCloseConfirmation(_ alert: NSAlert, response: NSApplication.ModalResponse) -> Bool {
        guard response == .alertFirstButtonReturn else { return false }
        if alert.suppressionButton?.state == .on { confirmsBeforeClose = false }
        return true
    }

    @objc func toggleConfirmBeforeClose(_ sender: Any?) { confirmsBeforeClose.toggle() }

    @objc func showAbout(_ sender: Any?) { AboutAndUpdateController.showAbout(context: .browser) }
    @objc func checkForUpdates(_ sender: Any?) { AboutAndUpdateController.checkForUpdates(context: .browser) }
    @objc func openGitHub(_ sender: Any?) { AboutAndUpdateController.openGitHub() }

    private var keyController: BrowserWindowController? {
        guard let key = NSApp.keyWindow else { return nil }
        return controllers.first { $0.window === key }
    }

    /// 最前面的浏览窗口（当前 key window 是源代码窗口等非浏览窗口时用它）；都不在屏幕上时取最后打开的。
    var frontmostController: BrowserWindowController? {
        for window in NSApp.orderedWindows {
            if let controller = controllers.first(where: { $0.window === window }) { return controller }
        }
        return controllers.last
    }

    // MARK: - 循环显示窗口

    /// 本环境可见的窗口组，从前到后。
    func windowGroups() -> [NSWindow] {
        // 源代码窗口也算本环境的窗口，⌘` 可以在它和浏览窗口之间切换。
        var mine = Set(controllers.map { ObjectIdentifier($0.window) } + sourceWindows.map { ObjectIdentifier($0.window) })
        if let bookmarkWindow { mine.insert(ObjectIdentifier(bookmarkWindow.window)) }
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
    @objc func newTab(_ sender: Any?) {
        if let host = frontmostController {
            openTab(in: host, url: nil)
        } else {
            openWindow(url: nil)
        }
    }
    @objc func focusLocation(_ sender: Any?) {
        if let host = frontmostController {
            host.window.makeKeyAndOrderFront(nil)
            host.focusLocation(sender)
        } else {
            openWindow(url: nil)
        }
    }
    @objc func reopenClosedTab(_ sender: Any?) { reopenLastClosed(in: nil) }
    @objc func performUndo(_ sender: Any?) { reopenLastClosed(in: nil) }
    @objc func restoreLastSession(_ sender: Any?) { restoreLastSession(in: nil) }
    /// 没有浏览窗口时：⌘Y 新开一个窗口显示历史记录，最近访问在新窗口里打开。
    @objc func showHistory(_ sender: Any?) {
        (frontmostController ?? openWindow(url: nil)).displayHistory()
    }
    @objc func openHistoryEntry(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        if let host = frontmostController {
            host.openURL(url)
        } else {
            openWindow(url: url)
        }
    }
    @objc func clearHistory(_ sender: Any?) {
        if let host = frontmostController { return host.clearHistory(sender) }
        if makeClearHistoryAlert().runModal() == .alertFirstButtonReturn { history.clear() }
    }
    @objc func cycleWindowsForward(_ sender: Any?) { cycleWindows(forward: true) }
    @objc func cycleWindowsBackward(_ sender: Any?) { cycleWindows(forward: false) }
    @objc func openManager(_ sender: Any?) {
        ManagerLauncher.openOrWakeManager(workspace: workspace)
    }
    /// The manager shows the list: it knows what is running and starts environments with all checks.
    @objc func quickSwitchEnvironment(_ sender: Any?) {
        ManagerLauncher.openOrWakeManager(workspace: workspace, request: .showQuickSwitcher)
    }

    // MARK: - ⌘D 启动页签写入与撤销

    /// 读取当前环境在磁盘上的最新启动页签；读取失败时回落到内存快照。
    func latestStartupTabs() -> [StartupTab] {
        (try? workspace.profiles.record(id: profile.id))?.startupTabs ?? profile.startupTabs
    }

    /// 在跨进程文件锁内原子添加或重新启用启动页签，同步会话首页状态并通知环境管理器实时刷新。
    @discardableResult
    func addOrReenableStartupTab(
        url: URL,
        position: StartupTabInsertionPosition,
        reenableTabID: UUID? = nil
    ) throws -> StartupTabSaveResult {
        do {
            let result = try workspace.profiles.mutate(id: profile.id) { persisted -> StartupTabSaveResult in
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
                    return StartupTabSaveResult(
                        undoToken: .reenabled(tabID: tab.id, previousIndex: existingIndex),
                        totalCount: persisted.startupTabs.count,
                        wasReenabled: true,
                        setAsHome: position == .home,
                        updatedTabs: persisted.startupTabs
                    )
                }

                let newTab = StartupTab(url: url, isEnabled: true)
                if position == .home {
                    persisted.startupTabs.insert(newTab, at: 0)
                } else {
                    persisted.startupTabs.append(newTab)
                }
                return StartupTabSaveResult(
                    undoToken: .added(tabID: newTab.id),
                    totalCount: persisted.startupTabs.count,
                    wasReenabled: false,
                    setAsHome: position == .home,
                    updatedTabs: persisted.startupTabs
                )
            }
            profile.startupTabs = result.updatedTabs
            onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
            return result
        } catch RepositoryError.notFound {
            throw StartupTabShortcutError.profileNotFound
        } catch {
            throw StartupTabShortcutError.saveFailed(error.localizedDescription)
        }
    }

    /// 原子回滚最近一次 ⌘D 启动页签写入（按 tabID 精准撤销，不影响管理器期间修改的其他条目）。
    @discardableResult
    func undoStartupTabChange(_ token: StartupTabUndoToken) throws -> [StartupTab] {
        do {
            let updatedTabs = try workspace.profiles.mutate(id: profile.id) { persisted -> [StartupTab] in
                switch token {
                case .added(let tabID):
                    persisted.startupTabs.removeAll { $0.id == tabID }
                case .reenabled(let tabID, let previousIndex):
                    if let currentIndex = persisted.startupTabs.firstIndex(where: { $0.id == tabID }) {
                        var tab = persisted.startupTabs.remove(at: currentIndex)
                        tab.isEnabled = false
                        let targetIndex = min(max(0, previousIndex), persisted.startupTabs.count)
                        persisted.startupTabs.insert(tab, at: targetIndex)
                    }
                }
                return persisted.startupTabs
            }
            profile.startupTabs = updatedTabs
            onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
            return updatedTabs
        } catch RepositoryError.notFound {
            throw StartupTabShortcutError.profileNotFound
        } catch {
            throw StartupTabShortcutError.saveFailed(error.localizedDescription)
        }
    }

    /// 打开后右键菜单里有「检查元素」。对网页不可见。
    @objc func toggleInspectable(_ sender: Any?) {
        setInspectable(!inspectable)
    }

    /// 改所有已开标签的 isInspectable 和 developerExtras；之后新开的窗口在 makeWebView 里跟着这个值。
    func setInspectable(_ value: Bool) {
        inspectable = value
        WebViewSPI.setDeveloperExtrasEnabled(value, on: configuration.preferences)
        controllers.forEach {
            $0.webView.isInspectable = value
            WebViewSPI.setDeveloperExtrasEnabled(value, on: $0.webView.configuration.preferences)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleInspectable(_:)):
            item.state = inspectable ? .on : .off
            return true
        case #selector(reopenClosedTab(_:)):
            item.title = ClosedItem.reopenMenuTitle(for: lastClosedItem)
            return lastClosedItem != nil
        case #selector(performUndo(_:)):
            item.title = ClosedItem.undoMenuTitle(for: lastClosedItem)
            return lastClosedItem != nil
        case #selector(restoreLastSession(_:)):
            return !history.lastSessionTabURLs.isEmpty
        case #selector(clearHistory(_:)):
            return !history.entries.isEmpty || !history.lastSessionTabURLs.isEmpty
        case #selector(toggleConfirmBeforeClose(_:)):
            item.state = confirmsBeforeClose ? .on : .off
            return true
        case #selector(newWindow(_:)), #selector(newTab(_:)), #selector(focusLocation(_:)),
             #selector(cycleWindowsForward(_:)), #selector(cycleWindowsBackward(_:)),
             #selector(showHistory(_:)), #selector(openHistoryEntry(_:)), #selector(openManager(_:)),
             #selector(quickSwitchEnvironment(_:)), #selector(showBookmarks(_:)), #selector(importBookmarks(_:)),
             #selector(exportBookmarks(_:)), #selector(openBookmark(_:)):
            return true
        default:
            return false
        }
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        didFinishLaunching = true
        guard let startup = pendingStartup else { return }
        pendingStartup = nil
        start(urls: startup.urls, background: startup.background)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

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

    /// ⌘Q（菜单、Dock）：开关打开且还有浏览窗口时，在最前面的窗口上先确认。
    /// 注销、重启、关机发来的退出不问；管理器结束环境用信号，不经过这里。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let browsing = controllers.contains { $0.displayURL != nil }
        guard Self.shouldConfirmBeforeClose(enabled: confirmsBeforeClose, tabCount: controllers.count, browsingPage: browsing, closesEnvironment: true),
              !Self.isSystemInitiatedQuit, let host = keyController ?? frontmostController else { return .terminateNow }
        guard host.window.attachedSheet == nil else { return .terminateCancel }
        host.presentCloseConfirmation(tabCount: controllers.count, closesEnvironment: true) { [weak self] confirmed in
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
        if !controllers.isEmpty { saveLastSession(openTabURLs) }
        history.flush()
        userScriptRuntime?.stop()
        stopAgentBridge()
        RunnerMain.stopSingbox()
        workspace.removeTemporaryTraces(of: profile)
    }
}

extension BrowserSession: NSMenuItemValidation {}

enum StartupTabShortcutError: LocalizedError, Equatable {
    case profileNotFound
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .profileNotFound:
            return L10n.text("该环境配置已不存在，无法添加到启动页签。")
        case .saveFailed(let detail):
            return L10n.text("无法保存启动页签：%@", detail)
        }
    }
}

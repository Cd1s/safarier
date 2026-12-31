import AppKit
import UniformTypeIdentifiers
import WebKit
import SafarierCore
import SafarierWebKit

/// 浏览窗口子类：在系统菜单与当前响应链未消费快捷键时，将其转发给已加载扩展的快捷键命令；
/// 在单元测试静默模式下自动隐藏窗口视觉与拦截抢焦点，同时完整保留 `isVisible` 与窗口栈顺序语义。
@MainActor
private final class BrowserWindow: NSWindow {
    var onUnhandledKeyEquivalent: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) {
            return true
        }
        return onUnhandledKeyEquivalent?(event) ?? false
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        TestWindowPresentation.silenceIfTesting(self)
        super.makeKeyAndOrderFront(sender)
        TestWindowPresentation.promoteWithinAppIfQuietTesting(self)
    }

    override func orderFront(_ sender: Any?) {
        TestWindowPresentation.silenceIfTesting(self)
        super.orderFront(sender)
        TestWindowPresentation.promoteWithinAppIfQuietTesting(self)
    }

    override func orderBack(_ sender: Any?) {
        TestWindowPresentation.silenceIfTesting(self)
        super.orderBack(sender)
        TestWindowPresentation.demoteWithinAppIfQuietTesting(self)
    }

    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        TestWindowPresentation.silenceIfTesting(self)
        TestWindowPresentation.silenceIfTesting(sheetWindow)
        super.beginSheet(sheetWindow, completionHandler: handler)
    }
}

/// 一个标签页。用 macOS 原生窗口标签（每个标签是一个 NSWindow），所以 ⌘T、拖出成新窗口、合并窗口、
/// 标签概览都是系统现成的；只有一个标签时不显示标签栏，和 Safari 的「分离」布局一样。
@MainActor
final class BrowserWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation,
    NSMenuItemValidation, NSSharingServicePickerToolbarItemDelegate, NSPopoverDelegate, WKNavigationDelegate, WKUIDelegate, BrowserActions {
    /// 统一工具栏（标题栏 + 工具栏）的高度。真 Safari 单标签窗口实测 outerHeight − innerHeight = 52。
    static let chromeHeight: CGFloat = 52
    /// 网页弹窗（如第三方验证或支付窗口）的最小安全内容区尺寸下限，防止极小 `window.open` 尺寸裁切内容。
    static let minimumPopupContentSize = NSSize(width: 420, height: 360)
    /// Safari 的缩放档位。
    private static let zoomLevels: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]

    unowned let session: BrowserSession
    let window: NSWindow
    var webView: BrowserWebView
    /// 当前 `webView` 绑定的扩展上下文标识；普通网页配置为 `nil`。
    var extensionContextID: String?
    /// 当前标签的静音状态与音频播放状态（供 `WKWebExtensionTab` 查询与切换）。
    var isTabMuted = false
    var isTabPlayingAudio = false
    /// 网页打开的视图（window.open、target=_blank、右键新标签 / 新窗口）：由 WebKit 载入，不显示起始页、不抢地址栏焦点。
    let isPopup: Bool
    private(set) var addressBar: AddressBar
    private let findBar = FindBar()
    /// 起始页按需惰性创建：直接打开网址、弹窗或恢复历史标签时不构建起始页子视图树。
    private var startPage: StartPageView?
    private let content = NSStackView()
    /// webView 的父视图；停靠的网页检查器也放在这里。
    let pageArea = NSView()
    var observations: [NSKeyValueObservation] = []
    private var downloadsPopover: NSPopover?
    private var privacyReportPopover: NSPopover?
    var extensionsPuzzlePopover: NSPopover?
    /// 后台恢复标签尚未加载时的待载入网址：切换激活或刷新时才真正触发 webView.load。
    private(set) var deferredURL: URL?
    /// 浏览器实际请求的原始网址：用于在 WebKit 归一化特殊 `about:` URL 时保留原始启动目标。
    private(set) var requestedURL: URL?
    /// 记录最近已知的多标签 tabGroup（由 BrowserSession 统一维护），避免 AppKit 在 windowWillClose 前拆离造成误判。
    private(set) weak var knownTabGroup: NSWindowTabGroup?
    /// 当前显示的是我们自己的出错页时，记下原本要打开的网址（重新载入时重试它）。
    var failedURL: URL?
    /// 主框架这次导航要去的网址（导航决策时记下，服务器重定向后更新，提交后清空）。
    /// 没提交的导航失败时 webView.url 还是之前那个正常显示的页面，出错页要挂在这个网址上。
    var pendingNavigationURL: URL?
    /// 最近一次提交的网址：用来分辨重定向后 webView.url 是新地址还是旧页面。
    var committedURL: URL?
    /// 我们发起（`load`、浏览器的重新载入）、还没提交的载入。公开 API 分不清它的重定向和网页同时发起的导航，所以：
    /// 去往同一地址（协议、主机、端口）的主框架决策按它的发起方判断，包括同一地址内的重定向（路由器 /redirect → /login）；
    /// 去往别的地址的一律当作不可信，既不看当前页面，也不沿用发起方给的来源：网页借这段时间连不到别的端口，
    /// 扩展、本地网页里 ⌘点按的公网链接也不能借公网重定向跳到本地地址。代价是这段时间里本地网页自己的跳转可能被多拦一次。
    /// 提交、失败或被取消后清空。
    private struct PendingLoad {
        let navigation: WKNavigation?
        let url: URL
        let initiator: NavigationInitiator
        var matched = false
    }
    private var pendingLoad: PendingLoad?
    /// 正在载入我们自己的出错页：这次载入再失败就不再生成出错页，避免来回循环。
    var isLoadingErrorPage = false
    /// 新标签 / 新窗口要在成为 key window 之后再把焦点放进地址栏，早了会被系统重置。
    private(set) var wantsAddressFocus = false
    /// ⇧⌘H 回到起始页（环境没设起始网址时）：载入 about:blank 并显示起始页，直到导航到别的网址。
    private var showingHome = false
    /// 在起始页上打开网页检查器时自动隐藏起始页（否则停靠在 webView 内的检查器会被起始页盖住）。
    var inspectorDismissedStartPage = false
    /// 脱敏的导航诊断（「开发 → 拷贝环境诊断摘要」用）。只有状态码、次数和错误码，不记网址、Cookie、账号。
    var navigationDiagnostics = NavigationDiagnostics()
    /// ⌘Y 的历史记录视图，第一次显示时才建。
    private(set) var historyPage: HistoryPageView?
    /// 当前标签正显示历史记录（盖在网页上，下面的网页保留）。
    private(set) var showingHistory = false
    /// 正在显示的关闭确认 / 清除历史确认 / 外部应用打开确认 / 添加启动页签表单 / 扩展管理面板（测试用）。
    private(set) var closeConfirmation: NSAlert?
    private(set) var clearHistoryConfirmation: NSAlert?
    private(set) var externalAppConfirmation: NSAlert?
    private(set) var isPresentingExternalAppConfirmation = false
    private(set) var addStartupTabSheet: AddStartupTabSheetController?
    var extensionsSheet: BrowserExtensionsSheetController?
    private(set) var startupTabToast: StartupTabToastView?
    private var toastDismissWorkItem: DispatchWorkItem?
    /// 工具栏上的动态扩展按钮容器；零扩展时不插入工具栏，保持空态清爽。
    let extensionsToolbarContainer = ExtensionToolbarContainerView()
    /// 最近一次扩展加载/操作反馈文案（测试用）。
    var lastExtensionMessage: String?
    /// 可注入的扩展消息展示钩子（单测使用，避免卡在模态 NSAlert）。
    var extensionMessagePresenter: ((String) -> Void)?
    /// 可注入的外部应用解析与拉起回调（单测使用，避免依赖本机已安装应用或真实唤起外部程序）。
    var externalAppResolver: (URL) -> ExternalAppTarget? = { BrowserWindowController.resolveExternalApp(for: $0) }
    var externalAppOpener: (URL, URL) -> Void = { url, appURL in
        let schemeDisplay = BrowserWindowController.externalSchemeDisplay(for: url)
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            let nsError = error as NSError
            FileHandle.standardError.write(Data("[external-url] 打开外部协议 \(schemeDisplay) 失败：\(nsError.domain) \(nsError.code)\n".utf8))
            DispatchQueue.main.async { NSSound.beep() }
        }
    }
    /// 可注入的外部应用确认提示钩子（单测使用，避免卡在模态 NSAlert Sheet）。
    var externalAppConfirmationPresenter: ((URL, String?, ExternalAppTarget?, @escaping (Bool) -> Void) -> Void)?

    struct NavigationDiagnostics: Equatable {
        /// 最近一次主框架响应的 HTTP 状态码；新导航开始时清空，非 HTTP 响应（about:、出错页）没有。
        var lastMainFrameStatusCode: Int?
        /// 当前（最近一次）主框架导航经历的服务器重定向次数。
        var redirectCount = 0
        /// 最近一次显示了出错页的加载错误。
        var lastErrorDomain: String?
        var lastErrorCode: Int?
    }

    enum Item {
        static let profile = NSToolbarItem.Identifier("profile")
        static let back = NSToolbarItem.Identifier("back")
        static let forward = NSToolbarItem.Identifier("forward")
        static let privacyReport = NSToolbarItem.Identifier("privacyReport")
        static let address = NSToolbarItem.Identifier("address")
        static let extensions = NSToolbarItem.Identifier("extensions")
        static let share = NSToolbarItem.Identifier("share")
        static let downloads = NSToolbarItem.Identifier("downloads")
        static let newTab = NSToolbarItem.Identifier("newTab")
        static let tabOverview = NSToolbarItem.Identifier("tabOverview")
    }

    init(
        session: BrowserSession,
        webView: BrowserWebView,
        contentSize: NSSize,
        isPopup: Bool = false,
        extensionContextID: String? = nil
    ) {
        self.session = session
        self.webView = webView
        self.extensionContextID = extensionContextID
        self.isPopup = isPopup
        addressBar = AddressBar(isPrivate: session.isPrivate)
        let browserWindow = BrowserWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window = browserWindow
        super.init()
        browserWindow.onUnhandledKeyEquivalent = { [weak self] event in
            self?.performExtensionCommand(for: event) ?? false
        }
        buildWindow(contentSize: contentSize)
        observe()
    }

    // MARK: - 布局

    private func buildWindow(contentSize: NSSize) {
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.tabbingIdentifier = "safarier.\(session.profile.id.uuidString)"
        window.tabbingMode = .automatic
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.title = L10n.text("起始页面")
        if isPopup {
            window.contentMinSize = Self.minimumPopupContentSize
        } else {
            window.minSize = NSSize(width: 500, height: 300)
        }

        let toolbar = NSToolbar(identifier: "SafarierBrowserToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [Item.address]
        window.toolbar = toolbar
        refreshExtensionToolbar()

        attachWebViewCallbacks(to: webView)

        findBar.isHidden = true
        findBar.onFind = { [weak self] text, backwards in self?.find(text, backwards: backwards) }
        findBar.onClose = { [weak self] in self?.hideFind() }

        addressBar.onSubmit = { [weak self] text in self?.navigate(to: text) }
        addressBar.onReload = { [weak self] in self?.reloadPage(nil) }
        addressBar.onStop = { [weak self] in self?.stopLoading(nil) }
        // Esc 取消编辑：在打开的网页上时把焦点还给网页。
        addressBar.onCancel = { [weak self] in
            guard let self, self.displayURL != nil else { return }
            self.window.makeFirstResponder(self.webView)
        }

        // 网页放在普通容器里，按 autoresizing 铺满。WebKit 停靠网页检查器时把检查器视图加进 webView 的父视图，
        // 再自己分配两者的 frame；父视图要是 NSStackView，检查器视图画不出来（窗口里一片空白），关掉后也排不回去。
        webView.frame = pageArea.bounds
        webView.autoresizingMask = [.width, .height]
        pageArea.addSubview(webView)

        content.orientation = .vertical
        content.spacing = 0
        content.addArrangedSubview(findBar)
        content.addArrangedSubview(pageArea)
        for view in [findBar, pageArea] {
            view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        let container = NSView(frame: NSRect(origin: .zero, size: contentSize))
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        window.contentView = container
        window.setContentSize(contentSize)
    }

    func attachWebViewCallbacks(to targetWebView: BrowserWebView) {
        targetWebView.navigationDelegate = self
        targetWebView.uiDelegate = self
        targetWebView.onSearchWeb = { [weak self] url in
            guard let self else { return }
            self.session.openTab(in: self, url: url)
        }
        targetWebView.extensionContextMenuItemsProvider = { [weak self] in
            self?.extensionContextMenuItems() ?? []
        }
    }

    private func ensureStartPage() -> StartPageView {
        if let startPage { return startPage }
        let page = StartPageView(profile: session.profile, accent: session.accent, details: session.startPageDetails)
        page.onOpenURL = { [weak self] url in
            _ = self?.openURL(url, initiator: .browser)
        }
        page.translatesAutoresizingMaskIntoConstraints = false
        if let container = window.contentView {
            container.addSubview(page, positioned: .above, relativeTo: content)
            NSLayoutConstraint.activate([
                page.leadingAnchor.constraint(equalTo: pageArea.leadingAnchor),
                page.trailingAnchor.constraint(equalTo: pageArea.trailingAnchor),
                page.topAnchor.constraint(equalTo: pageArea.topAnchor),
                page.bottomAnchor.constraint(equalTo: pageArea.bottomAnchor),
            ])
            container.layoutSubtreeIfNeeded()
        }
        startPage = page
        return page
    }

    func observe() {
        observations = [
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateState()
                    if #available(macOS 15.4, *) {
                        self.session.notifyExtensionTabProperties(.URL, for: self)
                    }
                }
            },
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.titleChanged()
                    if #available(macOS 15.4, *) {
                        self.session.notifyExtensionTabProperties(.title, for: self)
                    }
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateState()
                    if #available(macOS 15.4, *) {
                        self.session.notifyExtensionTabProperties(.loading, for: self)
                    }
                }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateProgress() } },
            webView.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateState() } },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.window.toolbar?.validateVisibleItems() } },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.window.toolbar?.validateVisibleItems() } },
        ]
    }

    /// 起始页视图是否已按需构建（测试用）。
    var hasLoadedStartPageView: Bool { startPage != nil }

    /// 起始页是不是正显示着（测试和诊断用）。
    var isShowingStartPage: Bool { startPage?.isHidden == false }

    /// 标签底层当前对应的网页地址真源（含待加载后台标签、出错页与当前网页；处于 ⇧⌘H 空白主页时为 nil）。
    private var currentPageURL: URL? {
        showingHome ? nil : (deferredURL ?? failedURL ?? webView.url)
    }

    /// 地址栏、标题、菜单用的当前网址：起始页（新标签或 ⇧⌘H）和历史记录视图时为 nil；后台待加载标签回退 deferredURL。
    var displayURL: URL? {
        showingHome || showingHistory ? nil : (webView.url ?? deferredURL)
    }

    /// 还是没打开过网页的空白起始页（恢复上次会话时第一个网址直接开在这里）。
    var isBlankStartPage: Bool {
        isShowingStartPage && !showingHistory && !webView.isLoading && failedURL == nil && deferredURL == nil
    }

    /// 环境关闭时要记下、下次恢复的网址：包含待加载后台标签、出错页与当前网页；起始页、about: 等不算。
    var sessionURL: URL? {
        currentPageURL.flatMap { BrowsingHistoryStore.isRecordable($0) ? $0 : nil }
    }

    /// 关闭标签或窗口时记入关闭栈的网址：保留底层有效网页，忽略起始页与 about:。
    var closableURL: URL? {
        currentPageURL.flatMap { ClosedItemStack.isRecordableURL($0) ? $0 : nil }
    }

    func updateKnownTabGroup(_ group: NSWindowTabGroup?) {
        knownTabGroup = group
    }

    private func clearPendingPageState() {
        deferredURL = nil
        failedURL = nil
    }

    func updateState() {
        // 后退 / 前进回到 ⇧⌘H 留下的 about:blank 时也显示起始页；网页打开的空白弹窗（isPopup）或已打开检查器的空白页不算。
        if let url = pageURL {
            if url.absoluteString != "about:blank" { inspectorDismissedStartPage = false }
            showingHome = !isPopup && !inspectorDismissedStartPage && url.absoluteString == "about:blank"
        }
        let url = displayURL
        let hideStartPage = showingHistory || isPopup || inspectorDismissedStartPage || url != nil || (webView.isLoading && !showingHome)
        if hideStartPage {
            startPage?.isHidden = true
        } else {
            let page = ensureStartPage()
            if page.isHidden { page.isHidden = false }
        }
        let extensionDisplayName = url.flatMap { session.extensionDisplayName(for: $0) }
        addressBar.update(
            url: url,
            isLoading: webView.isLoading && !showingHome,
            progress: webView.estimatedProgress,
            secure: webView.hasOnlySecureContent,
            displayName: extensionDisplayName
        )
        updateTitle()
        if userScriptsPopover?.isShown == true, lastPopoverURL != url {
            refreshUserScriptsPopoverIfShown()
        }
    }

    func refreshUserScriptsPopoverIfShown() {
        guard let popover = userScriptsPopover, popover.isShown else { return }
        lastPopoverURL = displayURL
        userScriptsPopoverController?.rebuildContent()
    }

    private func updateProgress() {
        addressBar.updateProgress(webView.estimatedProgress, isLoading: isPageLoading && !showingHome)
    }

    private func updateProgress() {
        addressBar.updateProgress(webView.estimatedProgress, isLoading: webView.isLoading && !showingHome)
    }

    /// 标签上显示网页标题；没有标题时扩展页优先显示扩展名称，普通页显示域名。
    private func updateTitle() {
        let nextTitle: String
        if showingHistory {
            nextTitle = L10n.text("历史记录")
        } else if showingHome {
            nextTitle = L10n.text("起始页面")
        } else if let title = webView.title, !title.isEmpty {
            nextTitle = title
        } else if let url = displayURL, let extensionName = session.extensionDisplayName(for: url) {
            nextTitle = extensionName
        } else if let host = displayURL?.host {
            nextTitle = host
        } else {
            nextTitle = displayURL == nil ? L10n.text("起始页面") : (displayURL?.absoluteString ?? "")
        }
        if window.title != nextTitle { window.title = nextTitle }
    }

    // MARK: - 打开网页

    /// 谁让这个标签打开网址。本地网络拦截只信任浏览器自己的操作。
    enum NavigationInitiator {
        /// 用户在浏览器里的操作：地址栏、历史、启动页签、Agent。
        case browser
        /// 网页（⌘点按、中键点按链接开新标签）或扩展；`source` 是发起它的网页地址，扩展为 nil。
        case content(source: URL?)
    }

    private func allowsLoad(_ url: URL, initiator: NavigationInitiator) -> Bool {
        guard case .content(let source) = initiator, session.blocksLocalNetwork,
              !LocalNetworkGuard.allowsTopLevelNavigation(to: url, from: source, browserInitiated: false, revisitsHistory: false) else {
            return true
        }
        FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8))
        return false
    }

    /// 返回 false 表示本地网络拦截没让打开（网页、扩展要去本地地址）：不调 `webView.load`，连接不会发起。
    @discardableResult
    func load(_ url: URL?, initiator: NavigationInitiator = .browser) -> Bool {
        // 被拦截的载入不改变当前标签页状态：恢复中的后台标签保留其待载入地址。
        if let url, !allowsLoad(url, initiator: initiator) {
            updateState()
            return false
        }
        clearPendingPageState()
        guard let url else {
            requestedURL = nil
            updateState()
            wantsAddressFocus = true
            if window.isKeyWindow { focusAddressIfWanted() }
            return true
        }
        return start(URLRequest(url: url), initiator: initiator)
    }

    /// 为整窗恢复中的后台标签预置目标网址：暂不发起网络加载，但立刻显示域名与地址栏，也不构建起始页。
    func prepareDeferredLoad(_ url: URL) {
        requestedURL = url
        deferredURL = url
        failedURL = nil
        showingHome = false
        updateState()
    }

    /// 后台惰性标签首次激活或刷新时，触发真正的网页载入。
    @discardableResult
    func loadDeferredIfNeeded() -> Bool {
        guard let url = deferredURL else { return false }
        deferredURL = nil
        _ = start(URLRequest(url: url), initiator: .browser)
        return true
    }

    /// 网页改了标题（单页应用常在载入完之后才改）：历史记录跟着更新。
    private func titleChanged() {
        updateTitle()
        if failedURL == nil, let url = pageURL, let title = webView.title { session.history.updateTitle(title, for: url) }
    }

    private func navigate(to text: String) {
        guard let url = AddressInput.url(for: text) else { return }
        _ = open(url, initiator: .browser)
    }

    /// 在这个标签里打开网址（历史记录、恢复上次会话、扩展导航等）。
    @discardableResult
    func openURL(_ url: URL, initiator: NavigationInitiator = .browser) -> Bool {
        open(url, initiator: initiator)
    }

    @discardableResult
    private func open(_ url: URL, initiator: NavigationInitiator = .browser) -> Bool {
        if Self.isExternalAppURL(url) {
            handleExternalAppURL(url, sourceHost: nil, isSubframe: false)
            return true
        }
        guard allowsLoad(url, initiator: initiator) else { return false }
        hideHistory()
        clearPendingPageState()
        showingHome = false
        let started = start(URLRequest(url: url), initiator: initiator)
        if started { window.makeFirstResponder(webView) }
        return started
    }

    /// 清除尚未提交的待匹配导航记录（供跨上下文重建 WebView 等路径复用）。
    func clearPendingLoad() {
        pendingLoad = nil
    }

    /// 重新载入当前页，记下发起方：浏览器的按钮和菜单，或扩展（按当前页的地址判断）。
    func reload(fromOrigin: Bool, initiator: NavigationInitiator) {
        let navigation = fromOrigin ? webView.reloadFromOrigin() : webView.reload()
        if let url = webView.url {
            pendingLoad = PendingLoad(navigation: navigation, url: url, initiator: initiator)
        } else {
            pendingLoad = nil
        }
    }

    @discardableResult
    private func start(_ request: URLRequest, initiator: NavigationInitiator) -> Bool {
        guard let url = request.url else { return false }
        guard allowsLoad(url, initiator: initiator) else { return false }
        _ = swapWebViewIfNeeded(for: url)
        requestedURL = url
        pendingLoad = PendingLoad(navigation: webView.load(request), url: url, initiator: initiator)
        return true
    }

    /// 载入空白页并覆写 `pendingLoad`，避免此前未提交本地地址的信任标记残留。
    private func loadBlankPage() {
        let blank = URL(string: "about:blank")!
        pendingLoad = PendingLoad(navigation: webView.load(URLRequest(url: blank)), url: blank, initiator: .browser)
    }

    /// 主框架导航去本地地址时按发起方判断（见 `LocalNetworkGuard.allowsTopLevelNavigation`）。环境没装拦截规则时不拦。
    private func allowsTopLevelNavigation(_ navigationAction: WKNavigationAction, to url: URL) -> Bool {
        // 网页在这段时间抢着导航到同一地址（含 http→https 升级后的 443）也会算作这次载入：它只能连到用户正在打开的地址，
        // 选不了别的端口，构不成扫描，接受这个窗口。
        let sameEndpoint = pendingLoad.map { LocalNetworkGuard.continues(loading: $0.url, at: url) } ?? false
        if sameEndpoint { pendingLoad?.matched = true }
        guard session.blocksLocalNetwork else { return true }
        let source: URL?
        var browserInitiated = false
        switch pendingLoad?.initiator {
        case .browser?:
            browserInitiated = sameEndpoint
            source = nil
        case .content(let origin)?:
            source = sameEndpoint ? origin : nil
        case nil:
            // API 发起的载入 sourceFrame 可能是 nil（头文件标的非空不可靠）。
            let frame: WKFrameInfo? = navigationAction.sourceFrame
            source = frame?.request.url
        }
        let list = webView.backForwardList
        let revisits = navigationAction.navigationType == .backForward
            && ([list.currentItem].compactMap { $0 } + list.backList + list.forwardList).contains { $0.url == url }
        let allowed = LocalNetworkGuard.allowsTopLevelNavigation(to: url, from: source, browserInitiated: browserInitiated, revisitsHistory: revisits)
        if !allowed { FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8)) }
        return allowed
    }

    /// 重新载入当前页，记下发起方：浏览器的按钮和菜单，或扩展（按当前页的地址判断）。
    func reload(fromOrigin: Bool, initiator: BrowserSession.NavigationInitiator) {
        // Asked first: the trust of a reload is for the page in the tab, never for an address whose load was stopped.
        let url = pageURL
        stoppedLoad = nil
        let navigation = fromOrigin ? webView.reloadFromOrigin() : webView.reload()
        if let url { pendingLoad = PendingLoad(navigation: navigation, url: url, initiator: initiator) }
    }

    /// Every load the browser starts itself goes through here, so that `pendingLoad` never describes an older one.
    private func start(_ request: URLRequest, url: URL, initiator: BrowserSession.NavigationInitiator) {
        stoppedLoad = nil
        pendingLoad = PendingLoad(navigation: webView.load(request), url: url, initiator: initiator)
    }

    private func loadBlankPage() {
        let blank = URL(string: "about:blank")!
        start(URLRequest(url: blank), url: blank, initiator: .browser)
    }

    private func allowsLoad(_ url: URL, initiator: BrowserSession.NavigationInitiator) -> Bool {
        guard case .content(let source) = initiator, session.blocksLocalNetwork,
              !LocalNetworkGuard.allowsTopLevelNavigation(to: url, from: source, browserInitiated: false, revisitsHistory: false) else { return true }
        FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8))
        return false
    }

    /// 主框架导航去本地地址时按发起方判断（见 `LocalNetworkGuard.allowsTopLevelNavigation`）。环境没装拦截规则时不拦。
    private func allowsTopLevelNavigation(_ navigationAction: WKNavigationAction, to url: URL) -> Bool {
        // 载入开始后，网页抢着导航到同一地址（含 http→https 升级后的 443）也会算作这次载入：它只能连到用户正在打开的地址，
        // 选不了别的端口，构不成扫描，接受这个窗口。
        let pending = pendingLoad.flatMap { $0.mayBeReplaced ? nil : $0 }
        let sameEndpoint = pending.map { LocalNetworkGuard.continues(loading: $0.url, at: url) } ?? false
        if sameEndpoint { pendingLoad?.matched = true }
        guard session.blocksLocalNetwork else { return true }
        let source: URL?
        var browserInitiated = false
        switch pending?.initiator {
        case .browser?:
            browserInitiated = sameEndpoint
            source = nil
        case .content(let origin)?:
            source = sameEndpoint ? origin : nil
        case nil:
            // API 发起的载入 sourceFrame 可能是 nil（头文件标的非空不可靠）。
            let frame: WKFrameInfo? = navigationAction.sourceFrame
            source = frame?.request.url
        }
        let list = webView.backForwardList
        let revisits = navigationAction.navigationType == .backForward
            && ([list.currentItem].compactMap { $0 } + list.backList + list.forwardList).contains { $0.url == url }
        let allowed = LocalNetworkGuard.allowsTopLevelNavigation(to: url, from: source, browserInitiated: browserInitiated, revisitsHistory: revisits)
        if !allowed { FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8)) }
        return allowed
    }

    private func find(_ text: String, backwards: Bool) {
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.caseSensitive = false
        configuration.wraps = true
        webView.find(text, configuration: configuration) { [weak self] result in
            self?.findBar.show(found: result.matchFound)
        }
    }

    private func hideFind() {
        findBar.isHidden = true
        window.makeFirstResponder(webView)
    }

    func downloadsChanged() {
        guard let toolbar = window.toolbar else { return }
        if !toolbar.items.contains(where: { $0.itemIdentifier == Item.downloads }),
           let index = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.newTab }) {
            toolbar.insertItem(withItemIdentifier: Item.downloads, at: index)
        }
        if let popover = downloadsPopover, popover.isShown {
            popover.contentViewController = session.downloads.makePopoverContent()
        }
    }

    // MARK: - 菜单 / 工具栏动作

    /// 同一窗口里的标签，按标签栏顺序。
    var tabs: [NSWindow] { window.tabGroup?.windows ?? [window] }

    @objc func newWindow(_ sender: Any?) { session.openWindow(url: nil) }
    @objc func newTab(_ sender: Any?) { session.openTab(in: self, url: session.extensionOverrideNewTabPageURL()) }
    /// 标签栏右侧的 "+"。
    @objc func newWindowForTab(_ sender: Any?) { session.openTab(in: self, url: session.extensionOverrideNewTabPageURL()) }
    @objc func reopenClosedTab(_ sender: Any?) { session.reopenLastClosed(in: self) }
    /// ⌘Z：当前焦点控件存在可撤销的原生文本编辑时优先撤销文字；否则按关闭栈还原最近关闭的窗口或标签页。
    @objc func performUndo(_ sender: Any?) {
        if let native = BrowserUndoRouter.nativeAction(in: window, stoppingAt: self) {
            native.perform(sender: sender)
            return
        }
        session.reopenLastClosed(in: self)
    }
    @objc func focusLocation(_ sender: Any?) { addressBar.focus() }
    @objc func closeTab(_ sender: Any?) { window.performClose(sender) }
    /// ⌥⌘W：关掉同一窗口里的其它标签。
    @objc func closeOtherTabs(_ sender: Any?) {
        for tab in tabs where tab !== window { tab.performClose(sender) }
    }
    /// ⇧⌘W：关掉整个窗口（所有标签），需要时先确认。
    @objc func closeWindow(_ sender: Any?) { requestCloseWindow() }

    /// 这次关闭是不是用户用鼠标点了窗口左上角的红叉（而不是 ⌘W、标签栏上的 ×、标签的右键菜单）。
    /// 红叉、⌘W 和 performClose 在 AppKit 里走的是同一个动作，只能看触发它的事件落在哪里。
    static func isCloseButtonClick(_ event: NSEvent?, in window: NSWindow) -> Bool {
        guard let event, event.type == .leftMouseUp || event.type == .leftMouseDown, event.windowNumber == window.windowNumber,
              let button = window.standardWindowButton(.closeButton), let superview = button.superview, !button.isHidden else { return false }
        return button.frame.contains(superview.convert(event.locationInWindow, from: nil))
    }

    /// 窗口里的标签控制器，按标签顺序。
    private var tabControllers: [BrowserWindowController] {
        tabs.compactMap { tab in session.openControllers.first { $0.window === tab } }
    }

    /// 环境的标签是不是全在这个窗口里：关掉它就关掉了整个环境。
    private var closingWindowEndsEnvironment: Bool {
        let mine = Set(tabs.map(ObjectIdentifier.init))
        return session.openControllers.allSatisfy { mine.contains(ObjectIdentifier($0.window)) }
    }

    /// 红叉、⇧⌘W：像 Safari 一样关掉整个窗口。按 `shouldConfirmBeforeClose` 需要时先在窗口上弹确认。
    func requestCloseWindow() {
        guard !session.isDestroyingDisposableProfile else { return }
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let group = tabControllers
        let endsEnvironment = closingWindowEndsEnvironment
        let browsing = group.contains { $0.displayURL != nil }
        let needsConfirm = (endsEnvironment && session.requiresDisposableCloseDecision)
            || BrowserSession.shouldConfirmBeforeClose(enabled: session.confirmsBeforeClose, tabCount: group.count,
                                                       browsingPage: browsing, closesEnvironment: endsEnvironment)
        guard needsConfirm else {
            return closeAllTabs(savingSession: endsEnvironment)
        }
        presentCloseConfirmation(tabCount: group.count, closesEnvironment: endsEnvironment) { [weak self] confirmed in
            if confirmed { self?.closeAllTabs(savingSession: endsEnvironment) }
        }
    }

    /// 直接关掉窗口里的所有标签（不再经过 windowShouldClose），由会话统一原子记录整窗快照并关闭全部标签。
    private func closeAllTabs(savingSession: Bool) {
        session.closeWindowGroup(tabControllers, hostWindow: window, savingSession: savingSession)
    }

    /// 在这个窗口上弹关闭确认（sheet）。`completion` 收到用户是不是选了「关闭」。
    func presentCloseConfirmation(
        tabCount: Int,
        closesEnvironment: Bool,
        fromApplicationQuit: Bool = false,
        completion: @escaping (Bool) -> Void
    ) {
        if closesEnvironment && session.requiresDisposableCloseDecision {
            let alert = session.makeDisposableCloseAlert(tabCount: tabCount)
            closeConfirmation = alert
            if window.isMiniaturized { window.deminiaturize(nil) }
            let sessionRef = session
            TestWindowPresentation.silenceAlertSheetIfTesting(alert)
            alert.beginSheetModal(for: window) { [weak self] response in
                self?.closeConfirmation = nil
                switch BrowserSession.disposableCloseDecision(for: response) {
                case .keepAsPersistent:
                    do {
                        try sessionRef.keepDisposableProfileAsPersistent()
                        completion(true)
                    } catch {
                        self?.presentError(error)
                        completion(false)
                    }
                case .destroyProfileAndData:
                    Task { @MainActor [weak self] in
                        do {
                            try await sessionRef.destroyDisposableProfileAndData()
                            completion(true)
                            if !fromApplicationQuit && sessionRef.openControllers.isEmpty {
                                sessionRef.onTerminateAfterDisposableDestroy()
                            }
                        } catch {
                            if let self {
                                self.presentError(error)
                            } else {
                                let errAlert = NSAlert()
                                errAlert.alertStyle = .warning
                                errAlert.messageText = error.localizedDescription
                                errAlert.runModal()
                            }
                            completion(false)
                        }
                    }
                case .cancel:
                    completion(false)
                }
            }
            return
        }
        let alert = session.makeCloseConfirmationAlert(tabCount: tabCount, closesEnvironment: closesEnvironment)
        closeConfirmation = alert
        if window.isMiniaturized { window.deminiaturize(nil) }
        let sessionRef = session
        TestWindowPresentation.silenceAlertSheetIfTesting(alert)
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.closeConfirmation = nil
            completion(sessionRef.acceptCloseConfirmation(alert, response: response))
        }
    }

    /// ⌘S：把当前页面（DOM）存成 .html。
    @objc func savePageAs(_ sender: Any?) {
        guard let url = displayURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = Self.fileName(title: webView.title, url: url, extension: "html")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url, let self else { return }
            self.webView.documentHTML { [weak self] html in
                guard let html else { return NSSound.beep() }
                do { try Data(html.utf8).write(to: destination, options: .atomic) } catch { self?.presentError(error) }
            }
        }
    }

    /// 导出为 PDF…：整页（不只是可见区域）。
    @objc func exportPDF(_ sender: Any?) {
        guard let url = displayURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = Self.fileName(title: webView.title, url: url, extension: "pdf")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url, let self else { return }
            self.webView.createPDF { [weak self] result in
                do { try result.get().write(to: destination, options: .atomic) } catch { self?.presentError(error) }
            }
        }
    }

    /// 网页标题（没有就用域名）做文件名，去掉文件名里不能用的字符。
    static func fileName(title: String?, url: URL, extension ext: String) -> String {
        let base = (title?.isEmpty == false ? title! : (url.host ?? L10n.text("页面")))
            .components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(base.isEmpty ? L10n.text("页面") : String(base.prefix(120))).\(ext)"
    }

    private func presentError(_ error: Error) {
        NSAlert(error: error).beginSheetModal(for: window)
    }

    @objc func printPage(_ sender: Any?) {
        let operation = webView.printOperation(with: NSPrintInfo.shared)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    @objc func showFind(_ sender: Any?) {
        findBar.isHidden = false
        window.makeFirstResponder(findBar.searchField)
    }
    @objc func findNextMatch(_ sender: Any?) { findBar.isHidden ? showFind(sender) : findBar.findNext() }
    @objc func findPreviousMatch(_ sender: Any?) { findBar.isHidden ? showFind(sender) : findBar.findPrevious() }
    /// ⌘E：用页面里选中的文字查找（也放进系统的查找剪贴板，和其它 App 共用）。
    @objc func useSelectionForFind(_ sender: Any?) {
        webView.selectedText { [weak self] text in
            guard let self, let text, !text.isEmpty else { return NSSound.beep() }
            let pasteboard = NSPasteboard(name: .find)
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            self.findBar.searchField.stringValue = text
            self.findBar.isHidden = false
            self.find(text, backwards: false)
        }
    }
    @objc func stopLoading(_ sender: Any?) {
        webView.stopLoading()
        // 在 WebKit 询问导航决策前停止加载不会触发代理回调，必须立即清除 pendingLoad，
        // 避免留在标签页里的公网页面沿用该次载入的本地地址信任。
        pendingLoad = nil
    }
    @objc func reloadPage(_ sender: Any?) {
        hideHistory()
        if loadDeferredIfNeeded() { return }
        if let failedURL {
            self.failedURL = nil
            _ = start(URLRequest(url: failedURL), initiator: .browser)
        } else {
            reload(fromOrigin: false, initiator: .browser)
        }
    }
    /// ⌥⌘R：不用缓存，从服务器重新载入。
    @objc func reloadFromOrigin(_ sender: Any?) {
        if loadDeferredIfNeeded() { return }
        if let failedURL {
            self.failedURL = nil
            _ = start(URLRequest(url: failedURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData), initiator: .browser)
        } else {
            reload(fromOrigin: true, initiator: .browser)
        }
    }
    /// ⌘0：页面缩放和文本缩放都回到 100%。
    @objc func actualSizePage(_ sender: Any?) {
        webView.pageZoom = 1
        WebViewSPI.setTextZoomFactor(1, on: webView)
        if #available(macOS 15.4, *) { session.notifyExtensionTabProperties(.zoomFactor, for: self) }
    }
    @objc func zoomInPage(_ sender: Any?) {
        webView.pageZoom = Self.zoomLevels.first { $0 > webView.pageZoom + 0.001 } ?? webView.pageZoom
        if #available(macOS 15.4, *) { session.notifyExtensionTabProperties(.zoomFactor, for: self) }
    }
    @objc func zoomOutPage(_ sender: Any?) {
        webView.pageZoom = Self.zoomLevels.last { $0 < webView.pageZoom - 0.001 } ?? webView.pageZoom
        if #available(macOS 15.4, *) { session.notifyExtensionTabProperties(.zoomFactor, for: self) }
    }
    /// ⌥⌘+ / ⌥⌘-：只放大缩小文字（原生引擎桥接），档位和页面缩放一样。
    @objc func zoomTextIn(_ sender: Any?) { stepTextZoom(up: true) }
    @objc func zoomTextOut(_ sender: Any?) { stepTextZoom(up: false) }

    private func nextTextZoom(up: Bool) -> Double? {
        guard let current = WebViewSPI.textZoomFactor(of: webView) else { return nil }
        let levels = Self.zoomLevels.map(Double.init)
        return up ? levels.first { $0 > current + 0.001 } : levels.last { $0 < current - 0.001 }
    }

    private func stepTextZoom(up: Bool) {
        guard let next = nextTextZoom(up: up) else { return NSSound.beep() }
        WebViewSPI.setTextZoomFactor(next, on: webView)
    }

    @objc func goBack(_ sender: Any?) {
        hideHistory()
        failedURL = nil
        requestedURL = nil
        // 实际切向历史记录项时放弃尚未提交的载入及其本地地址信任。
        if webView.goBack() != nil { pendingLoad = nil }
    }
    @objc func goForward(_ sender: Any?) {
        hideHistory()
        failedURL = nil
        requestedURL = nil
        if webView.goForward() != nil { pendingLoad = nil }
    }
    /// ⌘D：弹出原生 Safari 风格下拉表单，把当前网页（或手动编辑的网址）加入本环境的启动页签。
    @objc func addStartupTab(_ sender: Any?) {
        guard window.attachedSheet == nil, addStartupTabSheet == nil else { return }
        let sheet = AddStartupTabSheetController(
            profileName: session.profile.name,
            initialURL: initialStartupTabURL,
            existingTabs: session.latestStartupTabs()
        )
        sheet.onSubmit = { [weak self] url, position, reenableTabID in
            guard let self else { return .failure(StartupTabShortcutError.profileNotFound) }
            do {
                let result = try self.session.addOrReenableStartupTab(
                    url: url,
                    position: position,
                    reenableTabID: reenableTabID
                )
                return .success(result)
            } catch {
                return .failure(error)
            }
        }
        sheet.onFinished = { [weak self] result in
            guard let self else { return }
            self.addStartupTabSheet = nil
            if let result {
                self.showStartupTabToast(for: result)
            }
        }
        addStartupTabSheet = sheet
        sheet.present(attachedTo: window)
    }

    /// 供 ⌘D 表单预填的当前网页地址：优先有效 http/https 网址，空白起始页或历史记录视图返回 nil。
    var initialStartupTabURL: URL? {
        guard !showingHistory, let candidate = currentPageURL else { return nil }
        return AddressInput.webURL(for: candidate.absoluteString)
    }

    private func showStartupTabToast(for result: StartupTabSaveResult) {
        let message: String
        if result.wasReenabled {
            message = L10n.text("已重新启用启动页签")
        } else if result.setAsHome {
            message = L10n.text("已设为首页启动页签（共 %lld 项）", result.totalCount)
        } else {
            message = L10n.text("已添加到启动页签（共 %lld 项）", result.totalCount)
        }
        presentStartupTabToast(message: message, undoToken: result.undoToken, duration: 3.8)
    }

    private func presentStartupTabToast(message: String, undoToken: StartupTabUndoToken?, duration: TimeInterval) {
        guard let container = window.contentView else { return }
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil

        let toast: StartupTabToastView
        if let existing = startupTabToast {
            toast = existing
            // 确保复用的轻提示位于后加入的历史记录视图等覆盖层之上。
            container.addSubview(toast, positioned: .above, relativeTo: nil)
        } else {
            toast = StartupTabToastView(frame: .zero)
            toast.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(toast)
            NSLayoutConstraint.activate([
                toast.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                toast.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            ])
            startupTabToast = toast
        }

        toast.configure(message: message, allowsUndo: undoToken != nil)
        toast.onUndo = undoToken.map { token in
            { [weak self] in
                guard let self else { return }
                do {
                    _ = try self.session.undoStartupTabChange(token)
                    self.presentStartupTabToast(message: L10n.text("已撤销更改"), undoToken: nil, duration: 1.8)
                } catch {
                    self.presentStartupTabToast(message: error.localizedDescription, undoToken: nil, duration: 2.5)
                }
            }
        }
        toast.isHidden = false
        toast.alphaValue = 1

        let work = DispatchWorkItem { [weak self] in
            self?.dismissStartupTabToast()
        }
        toastDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func dismissStartupTabToast() {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        startupTabToast?.removeFromSuperview()
        startupTabToast = nil
    }

    /// ⇧⌘H：打开环境的起始网址；没设时回到起始页。
    @objc func goHome(_ sender: Any?) {
        hideHistory()
        clearPendingPageState()
        if let start = session.profile.startURL {
            open(start)
        } else {
            let blankURL = URL(string: "about:blank")!
            requestedURL = nil
            _ = swapWebViewIfNeeded(for: blankURL)
            inspectorDismissedStartPage = false
            showingHome = true
            loadBlankPage()
            updateState()
        }
    }
    /// Apple Pay 需要 Apple 签发的支付授权（App 的 in-app-payments entitlement 和描述文件），自签名的 Safarier 拿不到，
    /// 网页里的「Apple Pay」按钮在这里无法完成支付。这里提供一条出路：用系统 Safari 打开当前页面完成付款。
    /// Safari 不走这个环境的代理，也不共享它的 Cookie 和登录状态，所以打开前先明确提示。
    @objc func openInSafari(_ sender: Any?) {
        guard let url = displayURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("在系统 Safari 中打开当前页面？")
        alert.informativeText = L10n.text("Apple Pay 需要 Apple 的支付授权，Safarier 内无法完成支付。系统 Safari 不使用这个环境的代理、时区和语言设置，也不共享它的 Cookie 和登录状态，网站会看到你的真实网络。")
        alert.addButton(withTitle: L10n.text("在 Safari 中打开"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let workspace = NSWorkspace.shared
            guard let safari = workspace.urlForApplication(withBundleIdentifier: "com.apple.Safari") else { return NSSound.beep() }
            workspace.open([url], withApplicationAt: safari, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    @objc func copyPageURL(_ sender: Any?) {
        guard let url = displayURL else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
        pasteboard.setString(url.absoluteString, forType: .string)
    }
    @objc func toggleInspectable(_ sender: Any?) { session.toggleInspectable(sender) }

    // MARK: 历史记录

    /// ⌘Y：在当前标签显示历史记录，再按一次回到网页。
    @objc func showHistory(_ sender: Any?) {
        showingHistory ? hideHistory() : displayHistory()
    }

    func displayHistory() {
        let page = historyPage ?? makeHistoryPage()
        showingHistory = true
        page.reload()
        page.isHidden = false
        updateState()
        window.makeFirstResponder(page.searchField)
    }

    func hideHistory() {
        guard showingHistory else { return }
        showingHistory = false
        historyPage?.isHidden = true
        updateState()
        if displayURL != nil { window.makeFirstResponder(webView) }
    }

    /// 和起始页一样叠在网页上（跟着 webView 的边，停靠的网页检查器不会被盖住）。
    private func makeHistoryPage() -> HistoryPageView {
        let page = HistoryPageView(store: session.history, isPrivate: session.isPrivate)
        page.onOpenURL = { [weak self] url in self?.openURL(url) }
        page.onClearRequested = { [weak self] in self?.clearHistory(nil) }
        page.translatesAutoresizingMaskIntoConstraints = false
        page.isHidden = true
        window.contentView?.addSubview(page)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: pageArea.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: pageArea.trailingAnchor),
            page.topAnchor.constraint(equalTo: pageArea.topAnchor),
            page.bottomAnchor.constraint(equalTo: pageArea.bottomAnchor),
        ])
        historyPage = page
        return page
    }

    @objc func restoreLastSession(_ sender: Any?) { session.restoreLastSession(in: self) }

    /// 历史记录菜单底部的最近访问：在当前标签打开。
    @objc func openHistoryEntry(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        openURL(url)
    }

    /// 清除历史记录…：先在窗口上确认。
    @objc func clearHistory(_ sender: Any?) {
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let alert = session.makeClearHistoryAlert()
        clearHistoryConfirmation = alert
        TestWindowPresentation.silenceAlertSheetIfTesting(alert)
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.clearHistoryConfirmation = nil
            if response == .alertFirstButtonReturn { self.session.history.clear() }
        }
    }

    @objc func toggleConfirmBeforeClose(_ sender: Any?) { session.toggleConfirmBeforeClose(sender) }

    // MARK: 开发

    /// ⌥⌘I / ⌥⌘C：打开网页检查器 / JavaScript 控制台（原生引擎桥接）。
    /// ⌥⌘I 和 Safari 一样是开关：检查器开着时关掉它，菜单项随之显示「关闭网页检查器」。
    @objc func showWebInspector(_ sender: Any?) {
        if WebViewSPI.isInspectorVisible(webView) { closeInspector() } else { openInspector(.show) }
    }
    @objc func showJavaScriptConsole(_ sender: Any?) { openInspector(.showConsole) }

    private func closeInspector() {
        if case .failure(let failure) = WebViewSPI.inspector(.close, on: webView) {
            FileHandle.standardError.write(Data("[inspector] close 失败：\(failure)\n".utf8))
            NSSound.beep()
            return
        }
        // 检查器是从起始页打开的：关掉后把起始页还回来。
        if inspectorDismissedStartPage && webView.url?.absoluteString == "about:blank" {
            inspectorDismissedStartPage = false
            updateState()
        }
    }

    private func openInspector(_ action: WebViewSPI.InspectorAction) {
        // inspectable 默认关闭：打开检查器时自动打开（所有标签一起），菜单里的勾选也跟着变。
        if !session.inspectable { session.setInspectable(true) }
        webView.isInspectable = true
        WebViewSPI.setDeveloperExtrasEnabled(true, on: webView.configuration.preferences)
        if isShowingStartPage {
            inspectorDismissedStartPage = true
            showingHome = false
            startPage?.isHidden = true
            if webView.url == nil {
                loadBlankPage()
            }
        }
        if case .failure(let failure) = WebViewSPI.inspector(action, on: webView) {
            FileHandle.standardError.write(Data("[inspector] \(action.rawValue) 失败：\(failure)\n".utf8))
            NSSound.beep()
        }
    }

    /// Apple Pay 需要 Apple 签发的支付授权（App 的 in-app-payments entitlement 和描述文件），自签名的 Safarier 拿不到，
    /// 网页里的「Apple Pay」按钮在这里无法完成支付。这里提供一条出路：用系统 Safari 打开当前页面完成付款。
    /// Safari 不走这个环境的代理，也不共享它的 Cookie 和登录状态，所以打开前先明确提示。
    @objc func openInSafari(_ sender: Any?) {
        guard let url = displayURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("在系统 Safari 中打开当前页面？")
        alert.informativeText = L10n.text("Apple Pay 需要 Apple 的支付授权，Safarier 内无法完成支付。系统 Safari 不使用这个环境的代理、时区和语言设置，也不共享它的 Cookie 和登录状态，网站会看到你的真实网络。")
        alert.addButton(withTitle: L10n.text("在 Safari 中打开"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let workspace = NSWorkspace.shared
            guard let safari = workspace.urlForApplication(withBundleIdentifier: "com.apple.Safari") else { return NSSound.beep() }
            workspace.open([url], withApplicationAt: safari, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// 诊断摘要写到哪个剪贴板（测试换成私有剪贴板，不碰用户的系统剪贴板）。
    var diagnosticsPasteboard: NSPasteboard = .general

    /// ⌥⇧⌘D：把当前窗口的脱敏诊断摘要（JSON）拷到剪贴板，方便贴进问题报告。
    @objc func copyDiagnostics(_ sender: Any?) {
        let pasteboard = diagnosticsPasteboard
        pasteboard.clearContents()
        pasteboard.setString(sanitizedDiagnosticsSummary(), forType: .string)
    }

    /// ⌥⌘U：显示服务器发来的页面原文（取不到时退回当前 DOM）。
    @objc func showPageSource(_ sender: Any?) {
        guard let url = displayURL else { return }
        let title = webView.title?.isEmpty == false ? webView.title! : (url.host ?? url.absoluteString)
        let started = WebViewSPI.mainResourceData(of: webView) { [weak self] data in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.session.showSource(PageSourceWindowController.decode(data), title: title, url: url, relativeTo: self.window)
            } else {
                self.showSourceFromDOM(title: title, url: url)
            }
        }
        if case .failure = started { showSourceFromDOM(title: title, url: url) }
    }

    private func showSourceFromDOM(title: String, url: URL) {
        webView.documentHTML { [weak self] html in
            guard let self, let html else { return NSSound.beep() }
            self.session.showSource(html, title: title, url: url, relativeTo: self.window)
        }
    }

    // MARK: 窗口与标签

    @objc func cycleWindowsForward(_ sender: Any?) { session.cycleWindows(forward: true) }
    @objc func cycleWindowsBackward(_ sender: Any?) { session.cycleWindows(forward: false) }

    /// 复制标签页：在当前窗口新开一个标签，打开同一个网址。
    @objc func duplicateTab(_ sender: Any?) { session.openTab(in: self, url: displayURL) }

    /// ⌘1…⌘8 切到第 1…8 个标签，⌘9 切到最后一个（菜单项的 tag 是数字）。
    @objc func selectTabByNumber(_ sender: Any?) {
        guard let number = (sender as? NSMenuItem)?.tag else { return }
        selectTab(number: number)
    }

    func selectTab(number: Int) {
        let tabs = tabs
        guard let target = Self.tab(number: number, in: tabs) else { return }
        window.tabGroup?.selectedWindow = target
        target.makeKeyAndOrderFront(nil)
        if let targetController = session.openControllers.first(where: { $0.window === target }) {
            targetController.loadDeferredIfNeeded()
            session.notifyExtensionControllerFocused(targetController)
        }
    }

    static func tab<T>(number: Int, in tabs: [T]) -> T? {
        if number >= 9 { return tabs.last }
        return number >= 1 && number <= tabs.count ? tabs[number - 1] : nil
    }

    @objc private func showTabOverview(_ sender: Any?) { window.toggleTabOverview(sender) }

    @objc private func showExtensions(_ sender: Any?) { session.extensionHooks?.showExtensions(for: self) }

    /// ⌥⌘L：显示 / 收起下载列表。
    @objc func toggleDownloads(_ sender: Any?) {
        if let popover = downloadsPopover, popover.isShown {
            popover.performClose(sender)
        } else {
            showDownloads(sender)
        }
    }

    @objc private func showDownloads(_ sender: Any?) {
        downloadsChanged()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = session.downloads.makePopoverContent()
        if let view = sender as? NSView {
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if let item = window.toolbar?.items.first(where: { $0.itemIdentifier == Item.downloads }) {
            popover.show(relativeTo: item)
        } else {
            popover.show(relativeTo: addressBar.bounds, of: addressBar, preferredEdge: .minY)
        }
        downloadsPopover = popover
    }

    @objc func showPrivacyReport(_ sender: Any?) {
        if let popover = privacyReportPopover, popover.isShown {
            popover.performClose(sender)
            privacyReportPopover = nil
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = PrivacyReportPopover.makeViewController(
            profile: session.profile,
            currentURL: displayURL,
            report: session.report,
            outboundDescription: session.outboundDescription
        )
        if let view = sender as? NSView {
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if let item = window.toolbar?.items.first(where: { $0.itemIdentifier == Item.privacyReport }) {
            popover.show(relativeTo: item)
        } else {
            popover.show(relativeTo: addressBar.bounds, of: addressBar, preferredEdge: .minY)
        }
        privacyReportPopover = popover
    }

    @objc func showUserScriptsPopover(_ sender: Any?) {
        if let popover = userScriptsPopover, popover.isShown {
            popover.performClose(sender)
            userScriptsPopover = nil
            userScriptsPopoverController = nil
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let controller = UserScriptsPopoverController(windowController: self)
        popover.contentViewController = controller
        lastPopoverURL = displayURL
        if let view = sender as? NSView {
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if let item = window.toolbar?.items.first(where: { $0.itemIdentifier == Item.userScripts }) {
            popover.show(relativeTo: item)
        } else {
            popover.show(relativeTo: addressBar.bounds, of: addressBar, preferredEdge: .minY)
        }
        userScriptsPopover = popover
        userScriptsPopoverController = controller
    }

    func popoverDidClose(_ notification: Notification) {
        if (notification.object as? NSPopover) === userScriptsPopover {
            userScriptsPopover = nil
            userScriptsPopoverController = nil
            lastPopoverURL = nil
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(goBack(_:)): return webView.canGoBack && !arrowKeyWhileEditing(item)
        case #selector(goForward(_:)): return webView.canGoForward && !arrowKeyWhileEditing(item)
        case #selector(stopLoading(_:)): return isPageLoading
        case #selector(actualSizePage(_:)): return webView.pageZoom != 1 || (WebViewSPI.textZoomFactor(of: webView) ?? 1) != 1
        case #selector(zoomInPage(_:)): return displayURL != nil && webView.pageZoom < (Self.zoomLevels.last ?? 3) - 0.001
        case #selector(zoomOutPage(_:)): return displayURL != nil && webView.pageZoom > (Self.zoomLevels.first ?? 0.5) + 0.001
        case #selector(zoomTextIn(_:)): return displayURL != nil && nextTextZoom(up: true) != nil
        case #selector(zoomTextOut(_:)): return displayURL != nil && nextTextZoom(up: false) != nil
        case #selector(printPage(_:)), #selector(reloadPage(_:)), #selector(reloadFromOrigin(_:)), #selector(savePageAs(_:)),
             #selector(exportPDF(_:)), #selector(openInSafari(_:)), #selector(copyPageURL(_:)), #selector(showPageSource(_:)), #selector(useSelectionForFind(_:)),
             #selector(showFind(_:)), #selector(findNextMatch(_:)), #selector(findPreviousMatch(_:)), #selector(duplicateTab(_:)):
            return displayURL != nil
        case #selector(openInSafari(_:)):
            guard let scheme = displayURL?.scheme?.lowercased() else { return false }
            return scheme == "http" || scheme == "https"
        case #selector(goHome(_:)): return displayURL != nil || session.profile.startURL != nil
        case #selector(addStartupTab(_:)): return window.attachedSheet == nil && addStartupTabSheet == nil
        case #selector(closeOtherTabs(_:)): return tabs.count > 1
        case #selector(reopenClosedTab(_:)):
            item.title = ClosedItem.reopenMenuTitle(for: session.lastClosedItem)
            return session.lastClosedItem != nil
        case #selector(performUndo(_:)):
            if let native = BrowserUndoRouter.nativeAction(in: window, stoppingAt: self) {
                item.title = native.title
                return true
            }
            item.title = ClosedItem.undoMenuTitle(for: session.lastClosedItem)
            return session.lastClosedItem != nil
        case #selector(selectTabByNumber(_:)): return Self.tab(number: item.tag, in: tabs) != nil
        case #selector(showWebInspector(_:)):
            item.title = WebViewSPI.isInspectorVisible(webView) ? L10n.text("关闭网页检查器") : L10n.text("显示网页检查器")
            return WebViewSPI.hasInspector(webView)
        case #selector(showJavaScriptConsole(_:)): return WebViewSPI.hasInspector(webView)
        case #selector(toggleInspectable(_:)), #selector(restoreLastSession(_:)), #selector(clearHistory(_:)),
             #selector(toggleConfirmBeforeClose(_:)):
            return session.validateMenuItem(item)
        case #selector(showHistory(_:)):
            item.title = showingHistory ? L10n.text("隐藏历史记录") : L10n.text("显示所有历史记录")
            return true
        default: return true
        }
    }

    /// ⌘← / ⌘→ 在地址栏、查找栏里是移到行首 / 行尾：这时让菜单不接，按键交给文本框。
    private func arrowKeyWhileEditing(_ item: NSMenuItem) -> Bool {
        [BrowserMenu.leftArrow, BrowserMenu.rightArrow].contains(item.keyEquivalent) && window.firstResponder is NSTextView
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case Item.back: return webView.canGoBack
        case Item.forward: return webView.canGoForward
        default: return true
        }
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.profile, Item.back, Item.forward, .flexibleSpace, Item.privacyReport, Item.address, .flexibleSpace]
            + (hasExtensions ? [Item.extensions] : []) + [Item.userScripts, Item.share, Item.newTab, Item.tabOverview]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [Item.extensions, Item.downloads]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case Item.profile:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = ProfileBadge(profile: session.profile, accent: session.accent, isPrivate: session.isPrivate)
            item.label = L10n.text("环境")
            item.toolTip = session.startPageDetails.joined(separator: "\n")
            return item
        case Item.back:
            return button(identifier, symbol: "chevron.left", label: L10n.text("后退"), action: #selector(goBack(_:)))
        case Item.forward:
            return button(identifier, symbol: "chevron.right", label: L10n.text("前进"), action: #selector(goForward(_:)))
        case Item.privacyReport:
            return button(identifier, symbol: "shield.lefthalf.filled", label: L10n.text("隐私报告"), action: #selector(showPrivacyReport(_:)))
        case Item.address:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = addressBar
            // 地址栏自己绘制背景，避免系统玻璃与自绘底色叠成双层框。
            item.isBordered = false
            item.label = L10n.text("地址")
            item.visibilityPriority = .high
            return item
        case Item.extensions:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = extensionsToolbarContainer
            // 与相邻的隐私报告按钮一致，使用系统原生工具栏边框/玻璃胶囊外观。
            item.isBordered = true
            item.label = L10n.text("扩展")
            item.toolTip = L10n.text("扩展")
            return item
        case Item.share:
            let item = NSSharingServicePickerToolbarItem(itemIdentifier: identifier)
            item.delegate = self
            item.label = L10n.text("共享")
            item.toolTip = L10n.text("共享")
            return item
        case Item.downloads:
            return button(identifier, symbol: "arrow.down.circle", label: L10n.text("下载"), action: #selector(showDownloads(_:)))
        case Item.newTab:
            return button(identifier, symbol: "plus", label: L10n.text("新建标签页"), action: #selector(newTab(_:)))
        case Item.tabOverview:
            return button(identifier, symbol: "square.on.square", label: L10n.text("显示所有标签页"), action: #selector(showTabOverview(_:)))
        default:
            return nil
        }
    }

    private func button(_ identifier: NSToolbarItem.Identifier, symbol: String, label: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.toolTip = label
        item.target = self
        item.action = action
        item.isBordered = true
        return item
    }

    func items(for pickerToolbarItem: NSSharingServicePickerToolbarItem) -> [Any] {
        displayURL.map { [ProxyBypassGuard.shareItem(for: $0, title: webView.title, in: webView)] } ?? []
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        session.syncTabGroupMembers(for: window)
        loadDeferredIfNeeded()
        focusAddressIfWanted()
        session.notifyExtensionControllerFocused(self)
    }

    func windowDidMove(_ notification: Notification) {
        // 仅在标签组归属或标签顺序真实发生变化时才同步扩展窗口映射，避免拖拽窗口时每像素全量对齐。
        if session.syncTabGroupMembers(for: window) {
            session.reconcileExtensionWindowsIfNeeded()
        }
    }

    func windowDidResize(_ notification: Notification) {
        if #available(macOS 15.4, *) {
            session.notifyExtensionTabProperties(.size, for: self)
        }
    }

    /// 只有空白的新标签 / 新窗口才把焦点放进地址栏；网页打开的视图、已经开始载入的标签不抢焦点。
    private var shouldFocusAddress: Bool {
        wantsAddressFocus && !isPopup && webView.url == nil && !webView.isLoading
    }

    private func focusAddressIfWanted() {
        guard shouldFocusAddress else { wantsAddressFocus = false; return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.shouldFocusAddress else { self.wantsAddressFocus = false; return }
            self.wantsAddressFocus = false
            self.addressBar.focus()
        }
    }

    /// 用户关窗口 / 标签（红叉、⌘W、标签栏上的 ×）。代码直接调 close() 不经过这里（Agent、测试）。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        session.syncTabGroupMembers(for: window)
        return shouldClose(fromCloseButton: Self.isCloseButtonClick(NSApp.currentEvent, in: window))
    }

    /// 返回 AppKit 要不要接着关这个标签：
    /// - ⌘W、标签栏上的 ×：多标签窗口里只关这一个标签，不问（和 Safari 一样）；
    /// - 红叉，或者窗口里只剩这一个标签：等于关窗口，按 `shouldConfirmBeforeClose` 需要时先确认；
    ///   多标签窗口由 `requestCloseWindow` 自己关掉所有标签，这里返回 false。
    func shouldClose(fromCloseButton: Bool) -> Bool {
        guard !session.isDestroyingDisposableProfile else { return false }
        guard fromCloseButton || tabs.count == 1 else { return true }
        guard window.attachedSheet == nil else { return false }
        guard tabs.count == 1 else {
            requestCloseWindow()
            return false
        }
        let endsEnvironment = closingWindowEndsEnvironment
        let needsConfirm = (endsEnvironment && session.requiresDisposableCloseDecision)
            || BrowserSession.shouldConfirmBeforeClose(enabled: session.confirmsBeforeClose, tabCount: 1,
                                                       browsingPage: displayURL != nil, closesEnvironment: endsEnvironment)
        guard needsConfirm else {
            if endsEnvironment { session.saveLastSession(session.openTabURLs) }
            return true
        }
        presentCloseConfirmation(tabCount: 1, closesEnvironment: endsEnvironment) { [weak self] confirmed in
            if confirmed { self?.closeAllTabs(savingSession: endsEnvironment) }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        addStartupTabSheet?.dismiss(result: nil)
        addStartupTabSheet = nil
        extensionsSheet?.dismiss()
        extensionsSheet = nil
        if let popover = extensionsPuzzlePopover, popover.isShown {
            popover.performClose(nil)
        }
        extensionsPuzzlePopover = nil
        dismissStartupTabToast()
        session.recordClosingController(self)
        observations.removeAll()
        webView.stopLoading()
        session.userScriptRuntime?.cancelRequests(in: webView)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.onSearchWeb = nil
        webView.extensionContextMenuItemsProvider = nil
        session.controllerClosed(self)
    }

    // MARK: - WKUIDelegate

    /// 计算网页弹窗的目标内容区尺寸：优先采用 `windowFeatures` 指定宽高，缺省回退父窗口内容尺寸，并施加最小安全下限。
    static func resolvedPopupContentSize(
        requestedWidth: CGFloat?,
        requestedHeight: CGFloat?,
        fallbackSize: NSSize
    ) -> NSSize {
        let width = max(minimumPopupContentSize.width, requestedWidth ?? fallbackSize.width)
        let height = max(minimumPopupContentSize.height, requestedHeight ?? fallbackSize.height)
        return NSSize(width: width, height: height)
    }

    /// 网页的 target=_blank / window.open：必须用 WebKit 给的 configuration 新建 WebView 并返回，
    /// window.opener 才在（第三方登录弹窗靠它）。带尺寸的 window.open 开成窗口，其它开成标签，和 Safari 一样。
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let forcedWindow = self.webView.openNextAsWindow
        let forcedBackground = self.webView.openNextInBackgroundTab
        self.webView.openNextAsWindow = false
        self.webView.openNextInBackgroundTab = false
        let wantsWindow = forcedWindow || windowFeatures.width != nil || windowFeatures.height != nil
        let targetSize = Self.resolvedPopupContentSize(
            requestedWidth: windowFeatures.width.map { CGFloat($0.doubleValue) },
            requestedHeight: windowFeatures.height.map { CGFloat($0.doubleValue) },
            fallbackSize: window.contentLayoutRect.size
        )
        let flags = navigationAction.modifierFlags
        let background = forcedBackground || ((flags.contains(.command) || navigationAction.buttonNumber == 2) && !flags.contains(.shift))

        if let targetURL = navigationAction.request.url, Self.isExternalAppURL(targetURL) {
            let sourceHost = Self.externalRequestSourceHost(navigationAction: navigationAction, fallbackURL: displayURL ?? pendingNavigationURL)
            Task { @MainActor [weak self] in
                self?.handleExternalAppURL(targetURL, sourceHost: sourceHost, isSubframe: false)
            }
            return nil
        }

        let sourceFrame: WKFrameInfo? = navigationAction.sourceFrame
        if let targetURL = navigationAction.request.url, session.blocksLocalNetwork,
           !LocalNetworkGuard.allowsTopLevelNavigation(to: targetURL, from: sourceFrame?.request.url, browserInitiated: false, revisitsHistory: false) {
            FileHandle.standardError.write(Data(LocalNetworkGuard.blockedWindowLog.utf8))
            return nil
        }

        // 若当前标签与目标 URL 跨越扩展页/普通网页边界，则按目标上下文配置打开，避免 WebKit 跨界拒绝导航。
        if let targetURL = navigationAction.request.url,
           !targetURL.absoluteString.isEmpty,
           targetURL.absoluteString != "about:blank",
           needsWebViewSwap(for: targetURL) {
            let contentInitiator: NavigationInitiator = .content(source: sourceFrame?.request.url)
            if wantsWindow {
                session.openWindow(
                    url: targetURL,
                    contentSize: targetSize,
                    isPopup: windowFeatures.width != nil || windowFeatures.height != nil,
                    background: background,
                    initiator: contentInitiator
                )
            } else {
                session.openTab(in: self, url: targetURL, background: background, initiator: contentInitiator)
            }
            return nil
        }

        if let contextID = extensionContextID {
            if session.report[.proxy].name == "active" || !configuration.websiteDataStore.proxyConfigurations.isEmpty {
                let bypassState = ProxyBypassGuard().apply(to: configuration)
                guard case .active = bypassState else {
                    FileHandle.standardError.write(
                        Data("[proxy] extension pop-up refused: \(PrivacyFeature.proxyBypassGuard.rawValue): \(bypassState.summary)\n".utf8)
                    )
                    return nil
                }
            }
            if session.blocksLocalNetwork {
                LocalNetworkGuard.disableSpeculativePreconnect(on: configuration)
            }
            let source: BrowserSession.WebViewContentSource = .extensionPopup(configuration, contextID: contextID)
            if wantsWindow {
                return session.openWindow(source: source, url: nil, contentSize: targetSize, isPopup: true).webView
            }
            return session.openTab(in: self, source: source, url: nil, isPopup: true, background: background).webView
        }

        // 普通网页弹窗必须通过代理旁路检查（位于 needsWebViewSwap 与 extensionContextID 分支之后，避免干扰扩展弹窗与上下文切换）。
        guard session.admitsPopup(configuration) else { return nil }

        if wantsWindow {
            return session.openWindow(url: nil, configuration: configuration, contentSize: targetSize).webView
        }
        // ⌘点按 / 中键点按 target=_blank 链接也走这里：开在后台（加 ⇧ 切过去），和普通链接一致。
        return session.openTab(in: self, url: nil, configuration: configuration, background: background).webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        window.close()
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = pageAlert(frame, message)
        alert.addButton(withTitle: L10n.text("好"))
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = pageAlert(frame, message)
        alert.addButton(withTitle: L10n.text("好"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = pageAlert(frame, prompt)
        let input = NSTextField(string: defaultText ?? "")
        input.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = input
        alert.addButton(withTitle: L10n.text("好"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn ? input.stringValue : nil) }
    }

    private func pageAlert(_ frame: WKFrameInfo, _ message: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L10n.text("%@ 显示：", frame.securityOrigin.host.isEmpty ? L10n.text("此网页") : frame.securityOrigin.host)
        alert.informativeText = message
        return alert
    }

    /// <input type=file>
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    /// 摄像头 / 麦克风：和 Safari 一样每次询问。
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let what: String
        switch type {
        case .camera: what = L10n.text("摄像头")
        case .microphone: what = L10n.text("麦克风")
        case .cameraAndMicrophone: what = L10n.text("摄像头和麦克风")
        @unknown default: what = L10n.text("媒体设备")
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("允许「%@」使用你的%@吗？", origin.host, what)
        alert.addButton(withTitle: L10n.text("允许"))
        alert.addButton(withTitle: L10n.text("不允许"))
        alert.beginSheetModal(for: window) { decisionHandler($0 == .alertFirstButtonReturn ? .grant : .deny) }
    }

    /// WKWebView 默认不告诉网页窗口有多大，网页读到 outerWidth = outerHeight = 0（真 Safari 不会这样，
    /// 指纹脚本常拿它识别嵌入式 WebView）。实现这个委托回调，WebKit 才把真实窗口尺寸交给网页。
    /// 开了高级隐私保护时 WebKit 会让 outer 等于视口，和真 Safari 无痕窗口实测一致。
    @objc(_webView:getWindowFrameWithCompletionHandler:)
    func webViewGetWindowFrame(_ webView: WKWebView, completionHandler: @escaping (CGRect) -> Void) {
        completionHandler(window.frame)
    }

    // MARK: - WKNavigationDelegate

    /// 和 Safari 的导航代理一样用 4 参数版本：放行前在这次导航的 WKWebpagePreferences 上确保高级隐私保护位。
    /// 实现了它 WebKit 就只调它（3 参数版本不再被调用，留着给直接调用的地方）。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        decideNavigation(navigationAction, in: webView) { policy in
            if policy == .allow { self.session.alignNavigationPreferences(preferences) }
            decisionHandler(policy, preferences)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decideNavigation(navigationAction, in: webView, decisionHandler: decisionHandler)
    }

    private func decideNavigation(_ navigationAction: WKNavigationAction, in webView: WKWebView, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let decisionHandler: (WKNavigationActionPolicy) -> Void = { [weak self] policy in
            // 我们发起的载入被取消或转成下载后不会再提交，不能让它的放行留给之后的导航；拒绝的是别的导航时保留它。
            if policy != .allow, navigationAction.targetFrame?.isMainFrame == true, let self, let pending = self.pendingLoad,
               let url = navigationAction.request.url, LocalNetworkGuard.continues(loading: pending.url, at: url) {
                self.pendingLoad = nil
            }
            decisionHandler(policy)
        }
        // 非浏览器内置协议（如 claude://、mailto:、zoommtg://）：优先取消 WebView 加载并弹确认交给外部应用，
        // 避免误触发本地网络正则拦截或 WKWebView 报 -1002 unsupported URL 覆盖当前页。
        if let url = navigationAction.request.url, Self.isExternalAppURL(url) {
            decisionHandler(.cancel)
            let sourceHost = Self.externalRequestSourceHost(navigationAction: navigationAction, fallbackURL: displayURL ?? pendingNavigationURL)
            let isSubframe = navigationAction.targetFrame?.isMainFrame == false
            Task { @MainActor [weak self] in
                self?.handleExternalAppURL(url, sourceHost: sourceHost, isSubframe: isSubframe)
            }
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url,
           !allowsTopLevelNavigation(navigationAction, to: url) {
            decisionHandler(.cancel)
            return
        }
        // 覆盖 target="_blank"（targetFrame == nil）的直接下载（<a target="_blank" download> 或 ⌥+点按）等不会进入 createWebViewWith 的路径；
        // 此处独立按 sourceFrame 判定，避免改写当前标签的 pendingLoad 状态。
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url, session.blocksLocalNetwork {
            let source: WKFrameInfo? = navigationAction.sourceFrame
            if !LocalNetworkGuard.allowsTopLevelNavigation(to: url, from: source?.request.url, browserInitiated: false, revisitsHistory: false) {
                FileHandle.standardError.write(Data(LocalNetworkGuard.blockedWindowLog.utf8))
                decisionHandler(.cancel)
                return
            }
        }
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        // ⌘点按 / 中键点按链接：后台新标签（加 ⇧ 切过去）；⌥点按：下载。和 Safari 一样。
        // 只管在本页里点的链接：新窗口 / 新标签的第一次载入也带着打开它的那次点击（右键菜单、⌘点按）的信息，不能再分流一次。
        let flags = navigationAction.modifierFlags
        if navigationAction.navigationType == .linkActivated, navigationAction.sourceFrame.webView === webView {
            switch Self.linkClickDecision(targetIsMainFrame: navigationAction.targetFrame.map(\.isMainFrame), flags: flags, buttonNumber: navigationAction.buttonNumber) {
            case .openTab(let background):
                if let url = navigationAction.request.url {
                    decisionHandler(.cancel)
                    // 新标签仍算这个网页发起的，不因为换成新标签就当作浏览器直接打开。
                    let source: WKFrameInfo? = navigationAction.sourceFrame
                    session.openTab(in: self, url: url, background: background, initiator: .content(source: source?.request.url))
                    return
                }
            case .download:
                decisionHandler(.download)
                return
            case .allow:
                break
            }
        }
        if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url {
            // 仅对跨文档上下文协议（webkit-extension/http/https/file/about）执行边界校验，
            // 避免对 blob:/data:/javascript:/mailto:/tel: 等特殊协议误触发 WebView Swap。
            if needsWebViewSwap(for: url) {
                decisionHandler(.cancel)
                // 保持网页/扩展发起方语义，避免跨界切换 WebView 时提权为 `.browser`。
                let source: WKFrameInfo? = navigationAction.sourceFrame
                let contentInitiator: NavigationInitiator = .content(source: source?.request.url)
                Task { @MainActor [weak self] in
                    _ = self?.open(url, initiator: contentInitiator)
                }
                return
            }
            pendingNavigationURL = url
        }
        decisionHandler(.allow)
    }

    enum LinkClickDecision: Equatable {
        case allow
        case openTab(background: Bool)
        case download
    }

    /// 本页里点链接的分流。`targetIsMainFrame` 为 nil 表示 target=_blank / 新窗口：不在这里截，
    /// 交给 createWebViewWith 用 WebKit 给的 configuration 开新标签，window.opener 和 Referer 才保留（那里同样按 ⌘ / 中键开后台标签）。
    /// 主框架里 ⌘点按 / 中键点按开新标签（不加 ⇧ 在后台）；主框架或新窗口的 ⌥点按下载；子框架里的链接照常。
    static func linkClickDecision(targetIsMainFrame: Bool?, flags: NSEvent.ModifierFlags, buttonNumber: Int) -> LinkClickDecision {
        if targetIsMainFrame == true, flags.contains(.command) || buttonNumber == 2 {
            return .openTab(background: !flags.contains(.shift))
        }
        if targetIsMainFrame != false, flags.contains(.option) { return .download }
        return .allow
    }

    // MARK: - 外部应用协议跳转

    /// 已解析的本机外部应用目标。
    struct ExternalAppTarget: Equatable {
        let appURL: URL
        let displayName: String
    }

    /// 浏览器自身或 WebKit 原生处理的协议集合，绝不转交系统外部应用（特别是 `file:`，防止网页触发打开本地文件）。
    private static let internalWebSchemes: Set<String> = [
        "http",
        "https",
        "about",
        "file",
        "data",
        "blob",
        "javascript",
        "webkit-extension",
    ]

    /// 判断 `url` 是否为应由本机外部应用处理的自定义协议（如 `claude://`、`mailto:`、`zoommtg://`）。
    static func isExternalAppURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        if internalWebSchemes.contains(scheme) { return false }
        if WKWebView.handlesURLScheme(scheme) { return false }
        return true
    }

    /// 查询可处理该自定义协议的本机外部应用；若解析回 Safarier 自身则拒绝，防止拉起死循环。
    static func resolveExternalApp(
        for url: URL,
        appURLResolver: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) },
        currentBundleURL: URL = Bundle.main.bundleURL
    ) -> ExternalAppTarget? {
        guard isExternalAppURL(url), let appURL = appURLResolver(url) else { return nil }
        let resolvedApp = appURL.standardizedFileURL.resolvingSymlinksInPath()
        let selfApp = currentBundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedApp != selfApp else { return nil }
        let bundle = Bundle(url: appURL)
        let bundleNames = [
            bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
            bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String,
            FileManager.default.displayName(atPath: appURL.path),
            appURL.deletingPathExtension().lastPathComponent,
        ]
        let displayName = bundleNames
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? appURL.lastPathComponent
        return ExternalAppTarget(appURL: appURL, displayName: displayName)
    }

    /// 格式化协议展示文本（如 `claude://`、`mailto:`），只暴露协议名，绝不包含路径、查询参数或令牌。
    static func externalSchemeDisplay(for url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return "" }
        return url.absoluteString.lowercased().hasPrefix("\(scheme)://") ? "\(scheme)://" : "\(scheme):"
    }

    /// 提取触发外部协议跳转的来源域名（优先安全源域名，其次来源帧 URL，最后兜底当前/待加载地址）。
    static func externalRequestSourceHost(navigationAction: WKNavigationAction, fallbackURL: URL?) -> String? {
        let originHost = navigationAction.sourceFrame.securityOrigin.host
        if !originHost.isEmpty { return originHost }
        if let sourceHost = navigationAction.sourceFrame.request.url?.host, !sourceHost.isEmpty { return sourceHost }
        if let fallbackHost = fallbackURL?.host, !fallbackHost.isEmpty { return fallbackHost }
        return nil
    }

    /// 构建外部应用确认 / 缺失提示弹窗（纯展示文案，不回显链接中的敏感查询参数或令牌）。
    static func makeExternalAppAlert(url: URL, sourceHost: String?, target: ExternalAppTarget?) -> NSAlert {
        let alert = NSAlert()
        let scheme = externalSchemeDisplay(for: url)
        if let target {
            if let sourceHost, !sourceHost.isEmpty {
                alert.messageText = L10n.text("允许「%@」打开「%@」吗？", sourceHost, target.displayName)
            } else {
                alert.messageText = L10n.text("要在「%@」中打开此链接吗？", target.displayName)
            }
            alert.informativeText = L10n.text(
                "将通过「%@」协议打开外部应用「%@」。外部应用不使用这个环境的代理、时区和语言设置，也不共享它的 Cookie 和登录状态。",
                scheme,
                target.displayName
            )
            alert.addButton(withTitle: L10n.text("允许"))
            alert.addButton(withTitle: L10n.text("取消"))
        } else {
            alert.messageText = L10n.text("没有可打开「%@」链接的应用", scheme)
            alert.informativeText = L10n.text("本机未安装可处理此协议的应用程序，原页面已保留。")
            alert.addButton(withTitle: L10n.text("好"))
        }
        return alert
    }

    /// 统一处理网页或地址栏触发的外部应用协议：
    /// 同一窗口已有弹窗时丢弃重复触发防止堆叠；子框架探测未安装协议时静默忽略以免干扰原页面。
    func handleExternalAppURL(_ url: URL, sourceHost: String?, isSubframe: Bool) {
        guard Self.isExternalAppURL(url) else { return }
        guard !isPresentingExternalAppConfirmation, externalAppConfirmation == nil, window.attachedSheet == nil else { return }
        let target = externalAppResolver(url)
        if target == nil, isSubframe { return }

        if let presenter = externalAppConfirmationPresenter {
            isPresentingExternalAppConfirmation = true
            presenter(url, sourceHost, target) { [weak self] allowed in
                guard let self else { return }
                self.isPresentingExternalAppConfirmation = false
                guard allowed, let target else { return }
                self.externalAppOpener(url, target.appURL)
            }
            return
        }

        let alert = Self.makeExternalAppAlert(url: url, sourceHost: sourceHost, target: target)
        isPresentingExternalAppConfirmation = true
        externalAppConfirmation = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.isPresentingExternalAppConfirmation = false
            self.externalAppConfirmation = nil
            guard let target, response == .alertFirstButtonReturn else { return }
            self.externalAppOpener(url, target.appURL)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame {
            navigationDiagnostics.lastMainFrameStatusCode = (navigationResponse.response as? HTTPURLResponse)?.statusCode
        }
        // The page that opens now starts with what earlier pages stored.
        session.userScriptRuntime?.refreshStoredValues()
        if navigationResponse.isForMainFrame, offersUserScript(for: navigationResponse.response) {
            decisionHandler(.cancel)
            return
        }
        let disposition = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        if !navigationResponse.canShowMIMEType || (navigationResponse.isForMainFrame && disposition.hasPrefix("attachment")) {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        session.downloads.track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        session.downloads.track(download)
    }

    /// HTTP 基本 / 摘要认证：弹出用户名密码，只在本次会话里记住。
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM].contains(method) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard challenge.previousFailureCount < 3 else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("登录「%@」", challenge.protectionSpace.host)
        alert.informativeText = challenge.protectionSpace.realm.map { L10n.text("网站要求输入用户名和密码（%@）。", $0) } ?? L10n.text("网站要求输入用户名和密码。")
        let user = NSTextField(string: challenge.proposedCredential?.user ?? "")
        user.placeholderString = L10n.text("用户名")
        let password = NSSecureTextField(string: "")
        password.placeholderString = L10n.text("密码")
        let stack = NSStackView(views: [user, password])
        stack.orientation = .vertical
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 54)
        alert.accessoryView = stack
        alert.addButton(withTitle: L10n.text("登录"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.window.initialFirstResponder = user
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(user: user.stringValue, password: password.stringValue, persistence: .forSession))
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if pendingLoad?.navigation === navigation { pendingLoad?.started = true }
        if stoppedLoad != nil {
            stoppedLoad = nil
            loadStateChanged()
        }
        navigationDiagnostics.lastMainFrameStatusCode = nil
        navigationDiagnostics.redirectCount = 0
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        navigationDiagnostics.redirectCount += 1
        // 重定向后 webView.url 是新的目标；如果还是旧页面的网址（新地址表示不出来），保留导航决策时记下的那个。
        if let url = webView.url, url != committedURL { pendingNavigationURL = url }
    }

    /// 真正打开了别的网页（点链接、手势后退等）：出错页记下的网址作废，⌘R 重新载入的是当前页。
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let isPendingNavigationCommit = pendingLoad?.navigation === navigation
        // 别的导航先提交了也说明我们那次已经结束；还没对上决策的载入只认自己的提交。
        if isPendingNavigationCommit || pendingLoad?.matched == true { pendingLoad = nil }
        if !isPendingNavigationCommit { requestedURL = nil }
        if let failedURL, webView.url != failedURL { self.failedURL = nil }
        stoppedLoad = nil
        committedURL = webView.url
        committedScriptGeneration = session.userScriptReloadGeneration
        // WebKit reports the commit before any script of the new page runs, so this only ends the old page's requests.
        session.userScriptRuntime?.cancelRequests(in: webView)
        pendingNavigationURL = nil
        isLoadingErrorPage = false
        refreshUserScriptsPopoverIfShown()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pendingNavigationURL = nil
        // 出错页不记（failedURL 指着它）；起始页、about: 等由历史记录自己过滤掉。
        if failedURL == nil, let url = webView.url { session.history.recordVisit(url, title: webView.title) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // 只认自己的那次：新载入打断旧导航时，旧导航的失败回调可能晚于新载入到达。
        if pendingLoad?.navigation === navigation { pendingLoad = nil }
        showErrorPage(error, provisional: true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showErrorPage(error, provisional: false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        FileHandle.standardError.write(Data("[webcontent] 网页进程退出，重新载入\n".utf8))
        reload(fromOrigin: false, initiator: .browser)
    }

    /// 和 Safari 一样在页面里显示出错原因（不弹窗）。代理连不上时也走这里，不会改走直连。
    private func showErrorPage(_ error: Error, provisional: Bool) {
        let nsError = error as NSError
        let pending = pendingNavigationURL
        if provisional { pendingNavigationURL = nil }
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        // 102 = 下载等策略变化打断了这次载入。
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 { return }
        navigationDiagnostics.lastErrorDomain = nsError.domain
        navigationDiagnostics.lastErrorCode = nsError.code
        FileHandle.standardError.write(Data("[load-error] \(nsError.domain) \(nsError.code) \(nsError.localizedDescription)\n".utf8))
        if isLoadingErrorPage {
            // 出错页自己没载入成功：不再生成新的出错页。
            isLoadingErrorPage = false
            FileHandle.standardError.write(Data("[load-error] 出错页本身载入失败，保留当前页面\n".utf8))
            return
        }
        guard let url = Self.errorPageURL(for: nsError, provisional: provisional, pending: pending, current: webView.url) else {
            // 不知道是哪个网址出错（错误里没有失败网址、也不是我们记下的导航）：不能拿正在显示的正常页面顶替。
            FileHandle.standardError.write(Data("[load-error] 错误里没有失败网址，保留当前页面\n".utf8))
            return
        }
        failedURL = url
        isLoadingErrorPage = true
        let pageTitle = Self.escape(L10n.text("无法打开页面"))
        let heading = Self.escape(L10n.text("无法打开该页面"))
        let proxyActive: Bool
        if case .active = session.report[.proxy] {
            proxyActive = true
        } else {
            proxyActive = false
        }
        let message = Self.escape(L10n.text(
            "无法打开“%@”，因为：%@",
            url.host ?? url.absoluteString,
            Self.errorReason(nsError, failingURL: url, proxyActive: proxyActive)
        ))
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><title>\(pageTitle)</title><style>
        :root { color-scheme: light dark; }
        body { font: -apple-system-body; font-family: -apple-system; margin: 0; height: 100vh; display: flex; align-items: center; justify-content: center; background: Canvas; }
        main { max-width: 520px; text-align: center; color: GrayText; padding: 24px; }
        h1 { font-size: 22px; font-weight: 600; color: CanvasText; margin: 0 0 12px; }
        p { font-size: 14px; line-height: 1.5; margin: 0; }
        </style></head><body><main><h1>\(heading)</h1>
        <p>\(message)</p></main></body></html>
        """
        // 浏览器自己生成的出错页挂在失败地址下：不发网络请求，但 WebKit 仍会回调导航决策，必须标记为浏览器发起。
        pendingLoad = PendingLoad(
            navigation: webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html),
            url: url,
            initiator: .browser
        )
    }

    /// 出错页挂在哪个网址上：错误里带的失败网址 → 失败网址字符串 →（没提交的导航）这次导航要去的网址 →（已提交的导航）当前网址。
    /// 没提交的导航失败时 webView.url 还是之前正常显示的页面，不能拿它当失败网址，否则正常页面会被一张写着它自己网址的出错页盖掉
    /// （例如 CFNetwork 因为网址表示不出来报 -1000 bad URL 时，错误里没有失败网址）。都没有就返回 nil，保留当前页面。
    static func errorPageURL(for error: NSError, provisional: Bool, pending: URL?, current: URL?) -> URL? {
        if let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL { return url }
        if let text = error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String, let url = URL(string: text), url.scheme != nil {
            return url
        }
        return provisional ? pending : current
    }

    /// 常见网络错误用中文说明，后面附上系统原文（便于对照日志）。
    /// WebKit 在代理或本机直连 `sing-box` 通道遭遇上游 DNS/SOCKS5 解析失败时，常返回误导性的 `-1000 bad URL`；
    /// 当目标网址本身是合法 `http`/`https` 网址且代理通道已生效时，给出更贴近实际的排障说明。
    static func errorReason(_ error: NSError, failingURL: URL? = nil, proxyActive: Bool = false) -> String {
        let reason: String?
        switch (error.domain, error.code) {
        case (NSURLErrorDomain, NSURLErrorBadURL):
            if proxyActive,
               let failingURL,
               let scheme = failingURL.scheme?.lowercased(),
               (scheme == "http" || scheme == "https"),
               !(failingURL.host?.isEmpty ?? true) {
                reason = L10n.text("代理或 DNS 解析失败，请检查网络或刷新重试")
            } else {
                reason = L10n.text("网址无效")
            }
        case (NSURLErrorDomain, NSURLErrorUnsupportedURL), ("WebKitErrorDomain", 101):
            reason = L10n.text("网址无效")
        case (NSURLErrorDomain, NSURLErrorCannotFindHost), (NSURLErrorDomain, NSURLErrorDNSLookupFailed):
            reason = L10n.text("找不到服务器")
        case (NSURLErrorDomain, NSURLErrorCannotConnectToHost):
            reason = L10n.text("无法连接服务器")
        case (NSURLErrorDomain, NSURLErrorTimedOut):
            reason = L10n.text("连接超时")
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet):
            reason = L10n.text("没有连接到互联网")
        case (NSURLErrorDomain, NSURLErrorNetworkConnectionLost):
            reason = L10n.text("网络连接中断")
        case (NSURLErrorDomain, NSURLErrorSecureConnectionFailed),
             (NSURLErrorDomain, NSURLErrorServerCertificateHasBadDate),
             (NSURLErrorDomain, NSURLErrorServerCertificateUntrusted),
             (NSURLErrorDomain, NSURLErrorServerCertificateHasUnknownRoot),
             (NSURLErrorDomain, NSURLErrorServerCertificateNotYetValid):
            reason = L10n.text("无法建立安全连接")
        default:
            reason = nil
        }
        guard let reason else { return error.localizedDescription }
        return L10n.text("%@（%@）", reason, error.localizedDescription)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: - 脱敏诊断

    /// 当前窗口的环境诊断摘要（JSON）。只含环境模式、内核 / UA 版本、各项能力状态、机型目标视口与实际视口、
    /// 是否网页弹窗和脱敏的导航状态；不含环境名、环境 id、出站描述、网址的 query / fragment、Cookie、账号或令牌。
    func sanitizedDiagnosticsSummary() -> String {
        let report = session.report
        let capabilities = Dictionary(uniqueKeysWithValues: PrivacyFeature.allCases.map { feature -> (String, Any) in
            let state = report[feature]
            // 代理的说明里有服务器地址，只给状态。
            let detail = feature == .proxy ? nil : state.detail.map(Self.redact)
            return (feature.rawValue, ["state": state.name, "detail": detail as Any? ?? NSNull()])
        })
        let device: Any = session.device.map { model -> [String: Any] in
            [
                "model": model.id,
                "targetViewport": Self.sizeJSON(model.viewportSize),
                "newWindowViewport": session.viewportFit.map { Self.sizeJSON($0.actual) } as Any? ?? NSNull(),
                "scaledToFitScreen": session.viewportFit?.isScaled ?? false,
            ]
        } ?? NSNull()
        let summary: [String: Any] = [
            "environment": [
                "mode": session.profile.mode.rawValue,
                "private": session.isPrivate,
                "inspectable": session.inspectable,
                "openTabs": session.openControllers.count,
            ],
            "engine": [
                "webKit": SafarierWebKitInfo.systemWebKitVersion as Any? ?? NSNull(),
                "safari": SafarierWebKitInfo.installedSafariVersion as Any? ?? NSNull(),
                "userAgentApplicationName": webView.configuration.applicationNameForUserAgent as Any? ?? NSNull(),
                "customUserAgent": webView.customUserAgent.flatMap { $0.isEmpty ? nil : $0 } as Any? ?? NSNull(),
            ],
            "capabilities": capabilities,
            "device": device,
            "window": [
                "isPopup": isPopup,
                "tabsInWindow": tabs.count,
                "frameSize": Self.sizeJSON(window.frame.size),
                "webViewViewport": Self.sizeJSON(webView.bounds.size),
            ],
            "navigation": [
                "page": Self.sanitizeURL(displayURL) as Any? ?? NSNull(),
                "isLoading": isPageLoading,
                "showingErrorPage": failedURL != nil,
                "lastMainFrameStatusCode": navigationDiagnostics.lastMainFrameStatusCode as Any? ?? NSNull(),
                "redirectCount": navigationDiagnostics.redirectCount,
                "lastError": navigationDiagnostics.lastErrorDomain.map { domain -> [String: Any] in
                    ["domain": domain, "code": navigationDiagnostics.lastErrorCode ?? 0]
                } as Any? ?? NSNull(),
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// 只留 `scheme://host/path`：去掉用户名密码、端口、query 和 fragment，host 转小写。
    /// 没有 host 的网址（about:、data:、blob:、file: 等）只留 scheme；about: 保留页面名（about:blank）。
    static func sanitizeURL(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let host = components?.percentEncodedHost, !host.isEmpty else {
            guard scheme == "about" else { return "\(scheme):" }
            // 新版 Foundation 把 about:blank#x 的 # 编码进路径（blank%23x），所以只取开头的页面名。
            let page = (components?.percentEncodedPath ?? "").prefix { $0.isLetter || $0.isNumber || $0 == "-" }
            return "about:\(page)"
        }
        var clean = URLComponents()
        clean.scheme = scheme
        clean.percentEncodedHost = host.lowercased()
        let path = components?.percentEncodedPath ?? ""
        clean.percentEncodedPath = path.isEmpty ? "/" : path
        return clean.string
    }

    /// 能力说明里可能带出的标识：网址只留 scheme://host/path，UUID 和 IPv4 地址换成占位符。
    private static let urlPattern = try! NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9+.-]*://[^\s，。；、）)\]]+"#)

    static func redact(_ text: String) -> String {
        var result = text
        for match in urlPattern.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let replacement = URL(string: String(result[range])).flatMap(sanitizeURL) ?? "<url>"
            result.replaceSubrange(range, with: replacement)
        }
        result = result.replacingOccurrences(of: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#, with: "<uuid>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, with: "<ip>", options: .regularExpression)
        return result
    }

    private static func sizeJSON(_ size: CGSize) -> [Int] {
        [Int(size.width.rounded()), Int(size.height.rounded())]
    }
    struct ExternalAppTarget: Equatable {
        let appURL: URL
        let displayName: String
    }

    /// 浏览器自身或 WebKit 原生处理的协议集合，绝不转交系统外部应用（特别是 `file:`，防止网页触发打开本地文件）。
    private static let internalWebSchemes: Set<String> = [
        "http",
        "https",
        "about",
        "file",
        "data",
        "blob",
        "javascript",
        "webkit-extension",
    ]

    /// 判断 `url` 是否为应由本机外部应用处理的自定义协议（如 `claude://`、`mailto:`、`zoommtg://`）。
    static func isExternalAppURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        if internalWebSchemes.contains(scheme) { return false }
        if WKWebView.handlesURLScheme(scheme) { return false }
        return true
    }

    /// 查询可处理该自定义协议的本机外部应用；若解析回 Safarier 自身则拒绝，防止拉起死循环。
    static func resolveExternalApp(
        for url: URL,
        appURLResolver: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) },
        currentBundleURL: URL = Bundle.main.bundleURL
    ) -> ExternalAppTarget? {
        guard isExternalAppURL(url), let appURL = appURLResolver(url) else { return nil }
        let resolvedApp = appURL.standardizedFileURL.resolvingSymlinksInPath()
        let selfApp = currentBundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedApp != selfApp else { return nil }
        let bundle = Bundle(url: appURL)
        let bundleNames = [
            bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
            bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String,
            FileManager.default.displayName(atPath: appURL.path),
            appURL.deletingPathExtension().lastPathComponent,
        ]
        let displayName = bundleNames
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? appURL.lastPathComponent
        return ExternalAppTarget(appURL: appURL, displayName: displayName)
    }

    /// 格式化协议展示文本（如 `claude://`、`mailto:`），只暴露协议名，绝不包含路径、查询参数或令牌。
    static func externalSchemeDisplay(for url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return "" }
        return url.absoluteString.lowercased().hasPrefix("\(scheme)://") ? "\(scheme)://" : "\(scheme):"
    }

    /// 提取触发外部协议跳转的来源域名（优先安全源域名，其次来源帧 URL，最后兜底当前/待加载地址）。
    static func externalRequestSourceHost(navigationAction: WKNavigationAction, fallbackURL: URL?) -> String? {
        let originHost = navigationAction.sourceFrame.securityOrigin.host
        if !originHost.isEmpty { return originHost }
        if let sourceHost = navigationAction.sourceFrame.request.url?.host, !sourceHost.isEmpty { return sourceHost }
        if let fallbackHost = fallbackURL?.host, !fallbackHost.isEmpty { return fallbackHost }
        return nil
    }

    /// 构建外部应用确认 / 缺失提示弹窗（纯展示文案，不回显链接中的敏感查询参数或令牌）。
    static func makeExternalAppAlert(url: URL, sourceHost: String?, target: ExternalAppTarget?) -> NSAlert {
        let alert = NSAlert()
        let scheme = externalSchemeDisplay(for: url)
        if let target {
            if let sourceHost, !sourceHost.isEmpty {
                alert.messageText = L10n.text("允许「%@」打开「%@」吗？", sourceHost, target.displayName)
            } else {
                alert.messageText = L10n.text("要在「%@」中打开此链接吗？", target.displayName)
            }
            alert.informativeText = L10n.text(
                "将通过「%@」协议打开外部应用「%@」。外部应用不使用这个环境的代理、时区和语言设置，也不共享它的 Cookie 和登录状态。",
                scheme,
                target.displayName
            )
            alert.addButton(withTitle: L10n.text("允许"))
            alert.addButton(withTitle: L10n.text("取消"))
        } else {
            alert.messageText = L10n.text("没有可打开「%@」链接的应用", scheme)
            alert.informativeText = L10n.text("本机未安装可处理此协议的应用程序，原页面已保留。")
            alert.addButton(withTitle: L10n.text("好"))
        }
        return alert
    }

    /// 统一处理网页或地址栏触发的外部应用协议：
    /// 同一窗口已有弹窗时丢弃重复触发防止堆叠；子框架探测未安装协议时静默忽略以免干扰原页面。
    func handleExternalAppURL(_ url: URL, sourceHost: String?, isSubframe: Bool) {
        guard Self.isExternalAppURL(url) else { return }
        guard !isPresentingExternalAppConfirmation, externalAppConfirmation == nil, window.attachedSheet == nil else { return }
        let target = externalAppResolver(url)
        if target == nil, isSubframe { return }

        if let presenter = externalAppConfirmationPresenter {
            isPresentingExternalAppConfirmation = true
            presenter(url, sourceHost, target) { [weak self] allowed in
                guard let self else { return }
                self.isPresentingExternalAppConfirmation = false
                guard allowed, let target else { return }
                self.externalAppOpener(url, target.appURL)
            }
            return
        }

        let alert = Self.makeExternalAppAlert(url: url, sourceHost: sourceHost, target: target)
        isPresentingExternalAppConfirmation = true
        externalAppConfirmation = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.isPresentingExternalAppConfirmation = false
            self.externalAppConfirmation = nil
            guard let target, response == .alertFirstButtonReturn else { return }
            self.externalAppOpener(url, target.appURL)
        }
    }



}

/// 工具栏左侧的环境标识：彩色首字母 + 环境名；无痕环境像 Safari 一样标「私密浏览」。
@MainActor
final class ProfileBadge: NSView {
    /// 圆形色块，左右留出边距：新版工具栏把左侧几项包在一个两端是半圆的胶囊里，方块或贴边会顶出圆弧。
    static let dotDiameter: CGFloat = 18
    static let leadingInset: CGFloat = 8
    static let trailingInset: CGFloat = 6

    let dot = NSView()

    init(profile: Profile, accent: NSColor, isPrivate: Bool) {
        super.init(frame: .zero)
        let letter = NSTextField(labelWithString: profile.name.first.map { String($0).uppercased() } ?? "?")
        letter.font = .systemFont(ofSize: 10, weight: .bold)
        letter.textColor = .white
        letter.alignment = .center
        dot.wantsLayer = true
        dot.layer?.backgroundColor = accent.cgColor
        dot.layer?.cornerRadius = Self.dotDiameter / 2
        letter.translatesAutoresizingMaskIntoConstraints = false
        dot.addSubview(letter)
        let name = NSTextField(labelWithString: isPrivate ? L10n.text("%@ · 私密浏览", profile.name) : profile.name)
        name.font = .systemFont(ofSize: 12, weight: .medium)
        name.textColor = .secondaryLabelColor
        name.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [dot, name])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: Self.dotDiameter),
            dot.heightAnchor.constraint(equalToConstant: Self.dotDiameter),
            letter.centerXAnchor.constraint(equalTo: dot.centerXAnchor),
            letter.centerYAnchor.constraint(equalTo: dot.centerYAnchor),
            name.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.leadingInset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.trailingInset),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

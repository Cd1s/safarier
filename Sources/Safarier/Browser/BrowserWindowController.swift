import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

/// 一个标签页。用 macOS 原生窗口标签（每个标签是一个 NSWindow），所以 ⌘T、拖出成新窗口、合并窗口、
/// 标签概览都是系统现成的；只有一个标签时不显示标签栏，和 Safari 的「分离」布局一样。
@MainActor
final class BrowserWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation,
    NSMenuItemValidation, NSSharingServicePickerToolbarItemDelegate, NSPopoverDelegate, WKNavigationDelegate, WKUIDelegate, BrowserActions {
    /// 统一工具栏（标题栏 + 工具栏）的高度。真 Safari 单标签窗口实测 outerHeight − innerHeight = 52。
    static let chromeHeight: CGFloat = 52
    /// Safari 的缩放档位。
    private static let zoomLevels: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]

    unowned let session: BrowserSession
    let window: NSWindow
    /// The web view on screen. It changes when the tab goes from an ordinary page to an extension's page or back, see `useWebView(for:)`.
    private(set) var webView: BrowserWebView
    /// 网页打开的视图（window.open、target=_blank、右键新标签 / 新窗口）：由 WebKit 载入，不显示起始页、不抢地址栏焦点。
    let isPopup: Bool
    /// The extension (`ExtensionPage.owner`) whose configuration `webView` was built from; nil for an ordinary web view.
    private(set) var extensionOwner: AnyObject?
    var isExtensionPage: Bool { extensionOwner != nil }
    /// The page a swap took off the screen. It comes back when the load that replaced it ends without a page (stopped, turned
    /// into a download, redirect refused), as a page does when a navigation in one web view ends like that. Behind an error
    /// page it waits for Back.
    private struct SetAsidePage {
        let webView: BrowserWebView
        let owner: AnyObject?
        let committedURL: URL?
        var stoppedLoad: StoppedLoad?
        var mediaPaused = false
    }
    private var setAside: SetAsidePage?
    /// An extension address that no running extension owned. It is tried again when extensions change.
    private var refusedExtensionLoad: (url: URL, initiator: BrowserSession.NavigationInitiator)?
    /// The extension closed this page itself.
    private var closedByExtension = false
    private(set) var addressBar: AddressBar
    private let findBar = FindBar()
    /// 起始页按需惰性创建：直接打开网址、弹窗或恢复历史标签时不构建起始页子视图树。
    private var startPage: StartPageView?
    private let content = NSStackView()
    /// webView 的父视图；停靠的网页检查器也放在这里。
    let pageArea = NSView()
    private var observations: [NSKeyValueObservation] = []
    /// 扩展按钮：弹出面板和扩展菜单的锚点。
    private(set) weak var extensionsButton: NSButton?
    private(set) var externalAppConfirmation: NSAlert?
    private(set) var isPresentingExternalAppConfirmation = false
    var externalAppResolver: (URL) -> ExternalAppTarget? = { BrowserWindowController.resolveExternalApp(for: $0) }
    var externalAppOpener: (URL, URL) -> Void = { url, appURL in
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }
    var externalAppConfirmationPresenter: ((URL, String?, ExternalAppTarget?, @escaping (Bool) -> Void) -> Void)?
    /// A page in a tab that is not in front asked to open an app: the question waits until the user looks at the tab.
    private var waitingExternalRequest: (url: URL, sourceHost: String?, isSubframe: Bool, fromSubframe: Bool)?
    private(set) var pagePrompts = PagePrompts()
    /// The page's `alert`, `confirm`, `prompt`, permission or login question that is on screen.
    private(set) var pageDialog: NSAlert?
    /// Everything on this tab that waits for an answer, oldest first; only the first one is on screen.
    private(set) var pageQuestions: [PageQuestion] = []
    /// Set only while an agent's upload command waits for the chooser it opened.
    var agentUpload: AgentUpload?
    private var downloadsPopover: NSPopover?
    private var privacyReportPopover: NSPopover?
    /// 后台恢复标签尚未加载时的待载入网址：切换激活或刷新时才真正触发 webView.load。
    private(set) var deferredURL: URL?
    /// URL requested by the browser before WebKit normalizes special about: URLs.
    private(set) var requestedURL: URL?
    /// 记录最近已知的多标签 tabGroup（由 BrowserSession 统一维护），避免 AppKit 在 windowWillClose 前拆离造成误判。
    private(set) weak var knownTabGroup: NSWindowTabGroup?
    private var userScriptsPopover: NSPopover?
    private var userScriptsPopoverController: UserScriptsPopoverController?
    private var lastPopoverURL: URL?
    private(set) var committedScriptGeneration: UInt64 = 0
    /// 当前显示的是我们自己的出错页时，记下原本要打开的网址（重新载入时重试它）。
    private(set) var failedURL: URL?
    /// 主框架这次导航要去的网址（导航决策时记下，服务器重定向后更新，提交后清空）。
    /// 没提交的导航失败时 webView.url 还是之前那个正常显示的页面，出错页要挂在这个网址上。
    private(set) var pendingNavigationURL: URL?
    /// 最近一次提交的网址：用来分辨重定向后 webView.url 是新地址还是旧页面。
    private var committedURL: URL?
    /// 我们发起（`load`、浏览器的重新载入）、还没提交的载入。公开 API 分不清它的重定向和网页同时发起的导航，所以：
    /// 去往同一地址（协议、主机、端口）的主框架决策按它的发起方判断，包括同一地址内的重定向（路由器 /redirect → /login）；
    /// 去往别的地址的一律当作不可信，既不看当前页面，也不沿用发起方给的来源：网页借这段时间连不到别的端口，
    /// 扩展、本地网页里 ⌘点按的公网链接也不能借公网重定向跳到本地地址。代价是这段时间里本地网页自己的跳转可能被多拦一次。
    /// 提交、失败或被取消后清空。
    private struct PendingLoad {
        let navigation: WKNavigation?
        let url: URL
        let initiator: BrowserSession.NavigationInitiator
        var matched = false
    }
    private var pendingLoad: PendingLoad?
    /// A load that the user stopped. Stopped before the new page has started, WebKit never takes the load back: `webView.url`
    /// keeps the address that was not reached and `isLoading` stays true. `url` is what WebKit reported at the stop; as
    /// long as it still does, the tab shows `pageURL`, the address of the page that is really there.
    /// It belongs to the web view and goes with it when the tab swaps web views.
    private var stoppedLoad: StoppedLoad?
    private typealias StoppedLoad = (url: URL?, pageURL: URL?)
    /// 正在载入我们自己的出错页：这次载入再失败就不再生成出错页，避免来回循环。
    private(set) var isLoadingErrorPage = false
    /// 新标签 / 新窗口要在成为 key window 之后再把焦点放进地址栏，早了会被系统重置。
    private(set) var wantsAddressFocus = false
    /// ⇧⌘H 回到起始页（环境没设起始网址时）：载入 about:blank 并显示起始页，直到导航到别的网址。
    private var showingHome = false
    /// 在起始页上打开网页检查器时自动隐藏起始页（否则停靠在 webView 内的检查器会被起始页盖住）。
    private var inspectorDismissedStartPage = false
    /// 脱敏的导航诊断（「开发 → 拷贝环境诊断摘要」用）。只有状态码、次数和错误码，不记网址、Cookie、账号。
    private(set) var navigationDiagnostics = NavigationDiagnostics()
    /// ⌘Y 的历史记录视图，第一次显示时才建。
    private(set) var historyPage: HistoryPageView?
    /// 当前标签正显示历史记录（盖在网页上，下面的网页保留）。
    private(set) var showingHistory = false
    /// 正在显示的关闭确认 / 清除历史确认 / 添加启动页签表单（测试用）。
    private(set) var closeConfirmation: NSAlert?
    private(set) var clearHistoryConfirmation: NSAlert?
    private(set) var addStartupTabSheet: AddStartupTabSheetController?
    var bookmarkSheet: BookmarkEditorSheet?
    private(set) var startupTabToast: StartupTabToastView?
    private var toastDismissWorkItem: DispatchWorkItem?

    struct NavigationDiagnostics: Equatable {
        /// 最近一次主框架响应的 HTTP 状态码；新导航开始时清空，非 HTTP 响应（about:、出错页）没有。
        var lastMainFrameStatusCode: Int?
        /// 当前（最近一次）主框架导航经历的服务器重定向次数。
        var redirectCount = 0
        /// 最近一次显示了出错页的加载错误。
        var lastErrorDomain: String?
        var lastErrorCode: Int?
    }

    private enum Item {
        static let profile = NSToolbarItem.Identifier("profile")
        static let back = NSToolbarItem.Identifier("back")
        static let forward = NSToolbarItem.Identifier("forward")
        static let privacyReport = NSToolbarItem.Identifier("privacyReport")
        static let address = NSToolbarItem.Identifier("address")
        static let extensions = NSToolbarItem.Identifier("extensions")
        static let userScripts = NSToolbarItem.Identifier("userScripts")
        static let share = NSToolbarItem.Identifier("share")
        static let downloads = NSToolbarItem.Identifier("downloads")
        static let newTab = NSToolbarItem.Identifier("newTab")
        static let tabOverview = NSToolbarItem.Identifier("tabOverview")
    }

    init(session: BrowserSession, webView: BrowserWebView, contentSize: NSSize, isPopup: Bool = false, extensionOwner: AnyObject? = nil) {
        self.session = session
        self.webView = webView
        self.isPopup = isPopup
        self.extensionOwner = extensionOwner
        addressBar = AddressBar(isPrivate: session.isPrivate)
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        self.committedScriptGeneration = session.userScriptReloadGeneration
        super.init()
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
        window.minSize = NSSize(width: 500, height: 300)

        let toolbar = NSToolbar(identifier: "SafarierBrowserToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [Item.address]
        window.toolbar = toolbar

        findBar.isHidden = true
        findBar.onFind = { [weak self] text, backwards in self?.find(text, backwards: backwards) }
        findBar.onClose = { [weak self] in self?.hideFind() }

        addressBar.onSubmit = { [weak self] text in self?.navigate(to: text) }
        addressBar.onReload = { [weak self] in self?.reloadPage(nil) }
        addressBar.onStop = { [weak self] in self?.stopLoading(nil) }
        addressBar.onBookmark = { [weak self] in self?.addBookmark(nil) }
        addressBar.suggestions = { [weak self] in self?.session.bookmarks.suggestions(for: $0) ?? [] }
        addressBar.onOpenSuggestion = { [weak self] in self?.openURL($0) }
        // Esc 取消编辑：在打开的网页上时把焦点还给网页。
        addressBar.onCancel = { [weak self] in
            guard let self, self.displayURL != nil else { return }
            self.window.makeFirstResponder(self.webView)
        }

        // 网页放在普通容器里，按 autoresizing 铺满。WebKit 停靠网页检查器时把检查器视图加进 webView 的父视图，
        // 再自己分配两者的 frame；父视图要是 NSStackView，检查器视图画不出来（窗口里一片空白），关掉后也排不回去。
        attachWebView()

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

    private func ensureStartPage() -> StartPageView {
        if let startPage { return startPage }
        let page = StartPageView(profile: session.profile, accent: session.accent, details: session.startPageDetails)
        page.translatesAutoresizingMaskIntoConstraints = false
        if let container = window.contentView {
            container.addSubview(page, positioned: .above, relativeTo: content)
            pinToWebView(page)
            container.layoutSubtreeIfNeeded()
        }
        startPage = page
        return page
    }

    private func pinToWebView(_ overlay: NSView) {
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: webView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
        ])
    }

    private func attachWebView() {
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.onSearchWeb = { [weak self] url in
            guard let self else { return }
            self.session.openTab(in: self, url: url)
        }
        webView.onUserInteraction = { [weak self] in self?.pagePrompts.userInteracted() }
        webView.frame = pageArea.bounds
        webView.autoresizingMask = [.width, .height]
        pageArea.addSubview(webView)
    }

    // MARK: - Web views for extension pages

    /// Puts a web view in the tab that can load `page` (nil: any ordinary page). The tab itself stays, so its place, focus,
    /// window and its identity for extensions do not change. The back and forward list belongs to the web view and does not
    /// carry over.
    private func useWebView(for page: ExtensionPage?) {
        guard page?.owner !== extensionOwner else { return }
        if let kept = setAside, kept.owner === page?.owner, committedURL == nil {
            setAside = nil
            let abandoned = webView
            replaceWebView(with: kept)
            abandoned.stopLoading()
            return
        }
        let previous = SetAsidePage(webView: webView, owner: extensionOwner, committedURL: committedURL, stoppedLoad: stoppedLoad)
        let wasLeaving = pendingLoad != nil || pendingNavigationURL != nil
        replaceWebView(with: SetAsidePage(webView: session.makeWebView(for: page), owner: page?.owner, committedURL: nil))
        webView.pageZoom = previous.webView.pageZoom
        if let zoom = WebViewSPI.textZoomFactor(of: previous.webView), zoom != 1 { WebViewSPI.setTextZoomFactor(zoom, on: webView) }
        // A web view that never showed a page is not worth keeping; an older page set aside before it still is.
        if previous.committedURL != nil {
            // From an error page to a third one: what was behind the error page cannot come back any more.
            dropSetAsidePage()
            setAside = previous
            // The new load takes the place of one already under way there, which could otherwise still commit off screen.
            if wasLeaving {
                previous.webView.stopLoading()
                setAside?.stoppedLoad = Self.stoppedLoad(in: previous.webView, committedURL: previous.committedURL)
            }
        } else {
            previous.webView.stopLoading()
        }
    }

    private func replaceWebView(with next: SetAsidePage) {
        let old = webView
        let hadFocus = (window.firstResponder as? NSView)?.isDescendant(of: old) ?? false
        if WebViewSPI.isInspectorVisible(old) { _ = WebViewSPI.inspector(.close, on: old) }
        observations.removeAll()
        old.navigationDelegate = OffScreenPageDelegate.shared
        old.uiDelegate = nil
        old.onSearchWeb = nil
        old.onUserInteraction = nil
        // A dialog stops the scripts of the page that asked, and that page is gone from the tab. Files that an agent named
        // for a chooser of the old page must not reach the new one.
        for question in pageQuestions where question.kind.blocksScripts { question.answer(false, nil) }
        agentUpload = nil
        old.removeFromSuperview()

        webView = next.webView
        session.userScriptRuntime?.tabChangedWebView(from: old, to: webView)
        extensionOwner = next.owner
        committedURL = next.committedURL
        stoppedLoad = next.stoppedLoad
        pendingLoad = nil
        pendingNavigationURL = nil
        isLoadingErrorPage = false
        if next.mediaPaused { webView.setAllMediaPlaybackSuspended(false, completionHandler: nil) }
        attachWebView()
        observe()
        // Removing the old web view removed the constraints that held these in place.
        if let startPage { pinToWebView(startPage) }
        if let historyPage { pinToWebView(historyPage) }
        if hadFocus { window.makeFirstResponder(webView) }
        // It lists the commands that scripts registered in the page.
        refreshUserScriptsPopoverIfShown()
        window.toolbar?.validateVisibleItems()
    }

    /// The page a swap took off the screen will not come back: its userscripts' requests end with it, as they do when a page
    /// is replaced in its own web view.
    private func dropSetAsidePage() {
        guard let kept = setAside else { return }
        setAside = nil
        kept.webView.stopLoading()
        session.userScriptRuntime?.cancelRequests(in: kept.webView)
    }

    /// The page before an error page is in the web view that was set aside, not in the error page's own list.
    private var returnsToSetAsidePage: Bool { setAside != nil && committedURL != nil }

    /// The load that swapped the web view ended without a page, or the user goes back from its error page.
    private func restoreSetAsidePage() {
        guard let kept = setAside else { return }
        setAside = nil
        let abandoned = webView
        replaceWebView(with: kept)
        abandoned.stopLoading()
        requestedURL = pageURL
        updateState()
        session.notifyExtensionTabChanged(url: true, title: true, loading: true, for: self)
    }

    /// A page stops with its extension. A tab that showed one, or that asked for one that was not there, finds it again when
    /// the extension is back.
    func extensionsChanged() {
        if let owner = setAside?.owner, session.extensionHooks?.isRunning(owner) != true {
            dropSetAsidePage()
            window.toolbar?.validateVisibleItems()
        }
        if let owner = extensionOwner, session.extensionHooks?.isRunning(owner) != true {
            let address = failedURL ?? pageURL ?? requestedURL
            // Not to be set aside: the extension was turned off, and this page would go on running.
            committedURL = nil
            clearPendingPageState()
            if let address, BrowserSession.isExtensionURL(address) {
                start(URLRequest(url: address), url: address, initiator: .browser, byUser: false)
            } else {
                useWebView(for: nil)
                updateState()
            }
        } else if let refused = refusedExtensionLoad, failedURL == refused.url,
                  case .extensionPage = session.pageKind(for: refused.url, initiator: refused.initiator) {
            failedURL = nil
            start(URLRequest(url: refused.url), url: refused.url, initiator: refused.initiator, byUser: false)
        }
    }

    private func observe() {
        observations = [
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated {
                guard let self else { return }
                self.updateState()
                self.session.notifyExtensionTabChanged(url: true, for: self)
            } },
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated {
                guard let self else { return }
                self.titleChanged()
                self.session.notifyExtensionTabChanged(title: true, for: self)
            } },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated {
                guard let self else { return }
                self.updateState()
                self.session.notifyExtensionTabChanged(loading: true, for: self)
            } },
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
        showingHome ? nil : (deferredURL ?? failedURL ?? pageURL)
    }

    /// Call it right after `stopLoading()`; nil when WebKit took the load back.
    private static func stoppedLoad(in webView: WKWebView, committedURL: URL?) -> StoppedLoad? {
        guard webView.isLoading else { return nil }
        // The page may have changed its own address since it was committed, which only the history entry tells.
        let entry = webView.backForwardList.currentItem?.url
        let isSamePage = entry.flatMap { entry in committedURL.map { LocalNetworkGuard.continues(loading: $0, at: entry) } } ?? false
        return (webView.url, isSamePage ? entry : committedURL)
    }

    private var showsStoppedLoad: Bool { stoppedLoad.map { $0.url == webView.url } ?? false }
    /// The address of the page in the tab or of the load that is under way. Use it instead of `webView.url`, see `stoppedLoad`.
    var pageURL: URL? { showsStoppedLoad ? stoppedLoad?.pageURL : webView.url }
    /// Use it instead of `webView.isLoading`, see `stoppedLoad`.
    var isPageLoading: Bool { webView.isLoading && !showsStoppedLoad }

    /// 地址栏、标题、菜单用的当前网址：起始页（新标签或 ⇧⌘H）和历史记录视图时为 nil；后台待加载标签回退 deferredURL。
    var displayURL: URL? {
        showingHome || showingHistory ? nil : (pageURL ?? deferredURL)
    }

    /// 还是没打开过网页的空白起始页（恢复上次会话时第一个网址直接开在这里）。
    var isBlankStartPage: Bool {
        isShowingStartPage && !showingHistory && !isPageLoading && failedURL == nil && deferredURL == nil
    }

    /// 环境关闭时要记下、下次恢复的网址：包含待加载后台标签、出错页与当前网页；起始页、about: 等不算。
    var sessionURL: URL? {
        currentPageURL.flatMap { BrowsingHistoryStore.isRecordable($0) ? $0 : nil }
    }

    /// 关闭标签或窗口时记入关闭栈的网址：保留底层有效网页，忽略起始页与 about:。
    /// A page its extension closed itself (an answered prompt) is not worth reopening either.
    var closableURL: URL? {
        closedByExtension ? nil : currentPageURL.flatMap { ClosedItemStack.isRecordableURL($0) ? $0 : nil }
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
        let hideStartPage = showingHistory || isPopup || inspectorDismissedStartPage || url != nil || (isPageLoading && !showingHome)
        if hideStartPage {
            startPage?.isHidden = true
        } else {
            let page = ensureStartPage()
            if page.isHidden { page.isHidden = false }
        }
        addressBar.update(url: url, isLoading: isPageLoading && !showingHome, progress: webView.estimatedProgress, secure: webView.hasOnlySecureContent)
        updateBookmarkState()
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

    /// 标签上显示网页标题；没有标题时显示域名，和 Safari 一样。
    private func updateTitle() {
        let nextTitle: String
        if showingHistory {
            nextTitle = L10n.text("历史记录")
        } else if showingHome {
            nextTitle = L10n.text("起始页面")
        } else if let title = webView.title, !title.isEmpty {
            nextTitle = title
        } else if let host = displayURL?.host {
            nextTitle = host
        } else {
            nextTitle = displayURL == nil ? L10n.text("起始页面") : (displayURL?.absoluteString ?? "")
        }
        if window.title != nextTitle { window.title = nextTitle }
    }

    // MARK: - 打开网页

    /// 返回 false 表示本地网络拦截没让打开（网页、扩展要去本地地址）：不调 `webView.load`，连接不会发起。
    @discardableResult
    func load(_ url: URL?, initiator: BrowserSession.NavigationInitiator = .browser) -> Bool {
        // A refused load changes nothing in this tab: a restored tab keeps the address it still has to load.
        if let url, !allowsLoad(url, initiator: initiator) {
            updateState()
            return false
        }
        clearPendingPageState()
        requestedURL = url
        guard let url else {
            updateState()
            wantsAddressFocus = true
            if window.isKeyWindow { focusAddressIfWanted() }
            return true
        }
        start(URLRequest(url: url), url: url, initiator: initiator)
        return true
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
        start(URLRequest(url: url), url: url, initiator: .browser)
        return true
    }

    /// 网页改了标题（单页应用常在载入完之后才改）：历史记录跟着更新。
    private func titleChanged() {
        updateTitle()
        if failedURL == nil, let url = pageURL, let title = webView.title { session.history.updateTitle(title, for: url) }
    }

    private func navigate(to text: String) {
        guard let url = AddressInput.url(for: text) else { return }
        open(url)
    }

    /// 在这个标签里打开网址（历史记录、恢复上次会话用）。
    func openURL(_ url: URL) { open(url) }

    private func open(_ url: URL) {
        requestedURL = url
        if Self.isExternalAppURL(url) {
            handleExternalAppURL(url, sourceHost: nil, isSubframe: false)
            return
        }
        hideHistory()
        clearPendingPageState()
        showingHome = false
        start(URLRequest(url: url), url: url, initiator: .browser)
        window.makeFirstResponder(webView)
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
    /// It also puts the kind of web view in the tab that can load `url`.
    /// `byUser` is false for a load that repeats an earlier one by itself: what the user refused stays refused then.
    private func start(_ request: URLRequest, url: URL, initiator: BrowserSession.NavigationInitiator, byUser: Bool = true) {
        if case .browser = initiator, byUser { pagePrompts.userLoadedPage() }
        refusedExtensionLoad = nil
        var request = request, address = url
        switch session.pageKind(for: url, initiator: initiator) {
        case .ordinary:
            useWebView(for: nil)
        case .extensionPage(let page):
            useWebView(for: page)
            if page.url != url {
                address = page.url
                request.url = address
                requestedURL = address
            }
        case .noExtension:
            useWebView(for: nil)
            stoppedLoad = nil
            refusedExtensionLoad = (url, initiator)
            isLoadingErrorPage = false
            showErrorPage(NSError(domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable, userInfo: [NSURLErrorFailingURLErrorKey: url]), provisional: true)
            return
        }
        // Only now: a page that was just set aside has kept its own.
        stoppedLoad = nil
        pendingLoad = PendingLoad(navigation: webView.load(request), url: address, initiator: initiator)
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
    @objc func newTab(_ sender: Any?) { session.openTab(in: self, url: nil) }
    /// 标签栏右侧的 "+"。
    @objc func newWindowForTab(_ sender: Any?) { session.openTab(in: self, url: nil) }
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
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let group = tabControllers
        let endsEnvironment = closingWindowEndsEnvironment
        let browsing = group.contains { $0.displayURL != nil }
        guard BrowserSession.shouldConfirmBeforeClose(enabled: session.confirmsBeforeClose, tabCount: group.count,
                                                      browsingPage: browsing, closesEnvironment: endsEnvironment) else {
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
    func presentCloseConfirmation(tabCount: Int, closesEnvironment: Bool, completion: @escaping (Bool) -> Void) {
        let alert = session.makeCloseConfirmationAlert(tabCount: tabCount, closesEnvironment: closesEnvironment)
        closeConfirmation = alert
        if window.isMiniaturized { window.deminiaturize(nil) }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.closeConfirmation = nil
            completion(self.session.acceptCloseConfirmation(alert, response: response))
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

    @objc func loadExtension(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = L10n.text("加载扩展")
        panel.message = L10n.text("选择包含 manifest.json 的扩展目录或 .appex 扩展包")
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.installExtension(from: url)
        }
    }

    @objc func manageExtensions(_ sender: Any?) {
        showUserScriptsPopover(sender)
    }

    @objc func installSafariExtension(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        installExtension(from: url)
    }

    private func installExtension(from url: URL) {
        do {
            let record = try session.workspace.importExtension(from: url)
            // 等打开面板的表单或菜单完全收起再弹确认框。
            DispatchQueue.main.async { [weak self] in self?.confirmEnablingExtension(record) }
        } catch {
            presentExtensionMessage(L10n.text("扩展加载失败：%@", DisplayText.describe(error)))
        }
    }

    /// Lists what the extension's manifest requests and enables it in this environment only after the user agrees.
    /// Every way to turn on an extension from a browser window goes through here.
    func confirmEnablingExtension(_ record: SafarierExtensionRecord) {
        let summary: ExtensionPermissionSummary
        do {
            summary = try session.workspace.extensionPermissions(for: record)
        } catch {
            session.refreshOpenUserScriptsPopovers()
            presentExtensionMessage(L10n.text("启用「%@」失败：%@", record.name, DisplayText.describe(error)))
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("在「%@」启用「%@」？", session.profile.name, record.name)
        alert.informativeText = (ExtensionConsentText.lines(summary, ephemeral: session.isPrivate) + [L10n.text("扩展数据只保存在这个环境里。")]).joined(separator: "\n")
        alert.addButton(withTitle: L10n.text("启用"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else {
                // The switch in the popover was already flipped: show the real state again.
                self.session.refreshOpenUserScriptsPopovers()
                return
            }
            self.enableExtension(record, consentedTo: summary)
        }
    }

    private func enableExtension(_ record: SafarierExtensionRecord, consentedTo summary: ExtensionPermissionSummary) {
        do {
            try session.workspace.enableExtension(record.id, for: session.profile.id, consentedTo: summary)
        } catch {
            session.refreshOpenUserScriptsPopovers()
            presentExtensionMessage(L10n.text("启用「%@」失败：%@", record.name, DisplayText.describe(error)))
            return
        }
        session.onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: session.workspace.root))
        guard let runtime = session.extensionRuntime else {
            session.refreshOpenUserScriptsPopovers()
            presentExtensionMessage(L10n.text("已安装扩展：%@；当前 WebKit 不提供扩展运行时，重启环境后仍会保留。", record.name))
            return
        }
        Task { @MainActor [weak self] in
            let state = await runtime.load(record)
            guard let self else { return }
            self.session.refreshOpenUserScriptsPopovers()
            switch state {
            case .loaded:
                self.presentExtensionMessage(L10n.text("已加载扩展：%@", record.name))
            case .failed(let reason):
                self.presentExtensionMessage(L10n.text("扩展加载失败：%@（%@）", record.name, reason))
            case .pending:
                self.presentExtensionMessage(L10n.text("扩展正在加载：%@", record.name))
            }
        }
    }

    /// The user chose to see the source of this `.user.js` address, so its next answer is shown instead of offered.
    var userScriptSourceToShow: URL?
    /// The tab whose script opened this one with `setParent`.
    weak var userScriptParent: BrowserWindowController?
    var isOfferingUserScript = false

    @objc func loadUserScript(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = L10n.text("加载油猴脚本")
        panel.message = L10n.text("选择包含 ==UserScript== 元数据的 .user.js 脚本文件")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                let result = try self.session.workspace.importUserScriptWithReport(from: url)
                let record = result.record
                try self.finishUserScriptImport(result, enable: .thisEnvironment)
                self.presentUserScriptMessage(L10n.text("已加载油猴脚本：%@ %@（刷新网页后生效）", record.name, record.version))
            } catch {
                self.presentUserScriptMessage(L10n.text("油猴脚本加载失败：%@", error.localizedDescription))
            }
        }
    }

    @objc func manageUserScripts(_ sender: Any?) {
        showUserScriptsPopover(sender)
    }

    private func presentExtensionMessage(_ text: String) {
        let alert = NSAlert()
        alert.messageText = L10n.text("Safarier 扩展")
        alert.informativeText = text
        alert.addButton(withTitle: L10n.text("好"))
        alert.beginSheetModal(for: window)
    }

    func presentUserScriptMessage(_ text: String) {
        let alert = NSAlert()
        alert.messageText = L10n.text("Safarier 油猴脚本")
        alert.informativeText = text
        alert.addButton(withTitle: L10n.text("好"))
        alert.beginSheetModal(for: window)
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
        // Stopped before WebKit asked for a decision, a load ends without any callback. Its trust must end here, or the page
        // that stays in the tab could use it to reach the same local address.
        pendingLoad = nil
        pendingNavigationURL = nil
        if committedURL == nil, setAside != nil { return restoreSetAsidePage() }
        stoppedLoad = Self.stoppedLoad(in: webView, committedURL: committedURL)
        guard stoppedLoad != nil else { return }
        updateState()
        session.notifyExtensionTabChanged(url: true, for: self)
        session.notifyExtensionTabChanged(loading: true, for: self)
    }
    @objc func reloadPage(_ sender: Any?) {
        hideHistory()
        if loadDeferredIfNeeded() { return }
        if let failedURL {
            self.failedURL = nil
            start(URLRequest(url: failedURL), url: failedURL, initiator: .browser)
        } else {
            pagePrompts.userLoadedPage()
            reload(fromOrigin: false, initiator: .browser)
        }
    }
    /// ⌥⌘R：不用缓存，从服务器重新载入。
    @objc func reloadFromOrigin(_ sender: Any?) {
        if loadDeferredIfNeeded() { return }
        if let failedURL {
            self.failedURL = nil
            start(URLRequest(url: failedURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData), url: failedURL, initiator: .browser)
        } else {
            pagePrompts.userLoadedPage()
            reload(fromOrigin: true, initiator: .browser)
        }
    }
    /// ⌘0：页面缩放和文本缩放都回到 100%。
    @objc func actualSizePage(_ sender: Any?) {
        webView.pageZoom = 1
        WebViewSPI.setTextZoomFactor(1, on: webView)
    }
    @objc func zoomInPage(_ sender: Any?) {
        webView.pageZoom = Self.zoomLevels.first { $0 > webView.pageZoom + 0.001 } ?? webView.pageZoom
    }
    @objc func zoomOutPage(_ sender: Any?) {
        webView.pageZoom = Self.zoomLevels.last { $0 < webView.pageZoom - 0.001 } ?? webView.pageZoom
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
        pagePrompts.userLoadedPage()
        failedURL = nil
        if returnsToSetAsidePage { return restoreSetAsidePage() }
        // Going elsewhere gives up a load that has not been committed, and its trust with it.
        if webView.goBack() != nil { pendingLoad = nil; stoppedLoad = nil }
    }
    @objc func goForward(_ sender: Any?) {
        hideHistory()
        pagePrompts.userLoadedPage()
        failedURL = nil
        if webView.goForward() != nil { pendingLoad = nil; stoppedLoad = nil }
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
        pinToWebView(page)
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
        session.openControllers.first { $0.window === target }?.loadDeferredIfNeeded()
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
        case #selector(goBack(_:)): return (returnsToSetAsidePage || webView.canGoBack) && !arrowKeyWhileEditing(item)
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
        case #selector(goHome(_:)): return displayURL != nil || session.profile.startURL != nil
        case #selector(addStartupTab(_:)): return window.attachedSheet == nil && addStartupTabSheet == nil
        case #selector(addBookmark(_:)): return validateBookmarkItem(item)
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
        case Item.back: return returnsToSetAsidePage || webView.canGoBack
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
        toolbarDefaultItemIdentifiers(toolbar) + [Item.downloads] + (hasExtensions ? [] : [Item.extensions])
    }

    /// The runtime exists in every environment; it only knows extensions that are enabled in this one.
    private var hasExtensions: Bool { !(session.extensionRuntime?.states.isEmpty ?? true) }

    /// Extensions can be turned on and off while the window is open: show the button only while there are any.
    func updateExtensionsButton() {
        guard let toolbar = window.toolbar else { return }
        let shown = toolbar.items.firstIndex { $0.itemIdentifier == Item.extensions }
        if hasExtensions {
            guard shown == nil, let next = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.userScripts }) else { return }
            toolbar.insertItem(withItemIdentifier: Item.extensions, at: next)
        } else if let shown {
            toolbar.removeItem(at: shown)
        }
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
            // 用真实的按钮视图，弹出面板才能明确贴在按钮下方。
            let label = L10n.text("扩展")
            let item = NSToolbarItem(itemIdentifier: identifier)
            // A plain piece: the button next to it, which manages scripts and extensions, has the outlined app-extension symbol.
            let button = NSButton(image: NSImage(systemSymbolName: "puzzlepiece", accessibilityDescription: label) ?? NSImage(),
                                  target: self, action: #selector(showExtensions(_:)))
            button.bezelStyle = .toolbar
            button.setAccessibilityLabel(label)
            item.view = button
            item.label = label
            item.toolTip = label
            extensionsButton = button
            return item
        case Item.userScripts:
            return button(identifier, symbol: "puzzlepiece.extension", label: L10n.text("油猴脚本与扩展"), action: #selector(showUserScriptsPopover(_:)))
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
        session.notifyExtensionTabActivated(self)
        if let request = waitingExternalRequest {
            waitingExternalRequest = nil
            handlePageExternalAppURL(request.url, sourceHost: request.sourceHost, isSubframe: request.isSubframe, fromSubframe: request.fromSubframe)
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
        guard fromCloseButton || tabs.count == 1 else { return true }
        guard window.attachedSheet == nil else { return false }
        guard tabs.count == 1 else {
            requestCloseWindow()
            return false
        }
        let endsEnvironment = closingWindowEndsEnvironment
        guard BrowserSession.shouldConfirmBeforeClose(enabled: session.confirmsBeforeClose, tabCount: 1,
                                                      browsingPage: displayURL != nil, closesEnvironment: endsEnvironment) else {
            if endsEnvironment { session.saveLastSession(session.openTabURLs) }
            return true
        }
        presentCloseConfirmation(tabCount: 1, closesEnvironment: endsEnvironment) { [weak self] confirmed in
            if confirmed { self?.closeAllTabs(savingSession: endsEnvironment) }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        userScriptsPopover?.close()
        userScriptsPopover = nil
        userScriptsPopoverController = nil
        lastPopoverURL = nil
        addStartupTabSheet?.dismiss(result: nil)
        addStartupTabSheet = nil
        bookmarkSheet?.cancel(nil)
        // Closing a window does not end its sheets, and WebKit raises an exception when a question it asked is never answered.
        for sheet in window.sheets { window.endSheet(sheet, returnCode: .cancel) }
        dismissStartupTabToast()
        session.recordClosingController(self)
        observations.removeAll()
        dropSetAsidePage()
        webView.stopLoading()
        returnToUserScriptParent()
        session.userScriptRuntime?.tabClosed(webView)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        session.controllerClosed(self)
    }

    // MARK: - WKUIDelegate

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
        let source: WKFrameInfo? = navigationAction.sourceFrame
        if let url = navigationAction.request.url, session.blocksLocalNetwork,
           !LocalNetworkGuard.allowsTopLevelNavigation(to: url, from: source?.request.url, browserInitiated: false, revisitsHistory: false) {
            FileHandle.standardError.write(Data(LocalNetworkGuard.blockedWindowLog.utf8))
            return nil
        }
        // ⌘点按 / 中键点按 target=_blank 链接也走这里：开在后台（加 ⇧ 切过去），和普通链接一致。
        let flags = navigationAction.modifierFlags
        let background = forcedBackground || ((flags.contains(.command) || navigationAction.buttonNumber == 2) && !flags.contains(.shift))
        let windowSize: NSSize? = forcedWindow || windowFeatures.width != nil || windowFeatures.height != nil
            ? NSSize(
                width: CGFloat(windowFeatures.width?.doubleValue ?? Double(window.contentLayoutRect.width)),
                height: CGFloat(windowFeatures.height?.doubleValue ?? Double(window.contentLayoutRect.height))
            )
            : nil
        // WebKit 给的配置沿用扩展专属的那份，载不了网页：扩展页打开的网页用普通配置另开，不保留 window.opener。
        if isExtensionPage, let url = navigationAction.request.url, Self.isWebPage(url) {
            guard Self.isPlainGet(navigationAction.request) else {
                FileHandle.standardError.write(Data(Self.refusedExtensionPostLog.utf8))
                return nil
            }
            if let windowSize {
                session.openWindow(url: url, contentSize: windowSize, initiator: .content(source: source?.request.url))
            } else {
                session.openTab(in: self, url: url, background: background, initiator: .content(source: source?.request.url))
            }
            return nil
        }
        guard session.admitsPopup(configuration) else { return nil }
        let opened: BrowserWindowController
        if let windowSize {
            opened = session.openWindow(url: nil, configuration: configuration, contentSize: windowSize)
        } else {
            opened = session.openTab(in: self, url: nil, configuration: configuration, background: background)
        }
        opened.extensionOwner = extensionOwner
        return opened.webView
    }

    /// 扩展专属的 web view 载入不了的地址：扩展的地址都不是 http(s)。
    static func isWebPage(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https"
    }

    /// 换到普通 web view 时只能按网址重新发起 GET；表单提交等带正文的请求不悄悄改成 GET，直接拒绝。
    static func isPlainGet(_ request: URLRequest) -> Bool {
        (request.httpMethod ?? "GET").uppercased() == "GET"
    }

    static let refusedExtensionPostLog = "[extension] 扩展页面向网页提交表单，换成普通网页视图会丢掉提交的内容，已拒绝\n"

    func webViewDidClose(_ webView: WKWebView) {
        closeFromContent()
    }

    /// Closed by the page (`window.close()`) or by an extension, not by the user.
    func closeFromContent() {
        closedByExtension = isExtensionPage
        window.close()
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard !pagePrompts.dialogsBlocked else { return completionHandler() }
        let alert = pageAlert(frame, message)
        alert.addButton(withTitle: L10n.text("好"))
        presentScriptDialog(alert, question(.alert, alert, frame, message)) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard !pagePrompts.dialogsBlocked else { return completionHandler(false) }
        let alert = pageAlert(frame, message)
        alert.addButton(withTitle: L10n.text("好"))
        alert.addButton(withTitle: L10n.text("取消"))
        presentScriptDialog(alert, question(.confirm, alert, frame, message)) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard !pagePrompts.dialogsBlocked else { return completionHandler(nil) }
        let alert = pageAlert(frame, prompt)
        let input = NSTextField(string: defaultText ?? "")
        input.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = input
        alert.addButton(withTitle: L10n.text("好"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.window.initialFirstResponder = input
        presentScriptDialog(alert, question(.prompt, alert, frame, prompt, input: input)) { completionHandler($0 == .alertFirstButtonReturn ? input.stringValue : nil) }
    }

    /// Leaving a page with unsaved input. Without this method WebKit leaves without asking; Safari asks, in its own words.
    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func webViewRunBeforeUnload(_ webView: WKWebView, message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard !pagePrompts.dialogsBlocked else { return completionHandler(true) }
        let alert = NSAlert()
        alert.messageText = L10n.text("要离开此网页吗？")
        alert.informativeText = L10n.text("你在此网页中所做的更改可能不会保存。")
        alert.addButton(withTitle: L10n.text("离开网页"))
        alert.addButton(withTitle: L10n.text("留在此网页"))
        presentScriptDialog(alert, question(.beforeunload, alert, frame, alert.messageText + " " + alert.informativeText)) { [weak self] response in
            let leaves = response == .alertFirstButtonReturn
            if !leaves, let self, self.webView === webView {
                // The load ends here without a callback: its trust and its address must not stay behind.
                self.pendingLoad = nil
                self.pendingNavigationURL = nil
            }
            completionHandler(leaves)
        }
    }

    /// The same sheet for an agent: the page's full text, and the buttons as accept and dismiss.
    private func question(_ kind: PageQuestion.Kind, _ alert: NSAlert, _ frame: WKFrameInfo? = nil, _ message: String? = nil, input: NSTextField? = nil) -> PageQuestion {
        PageQuestion(kind: kind, message: message ?? alert.messageText, host: frame?.securityOrigin.host, defaultText: input?.stringValue) { [weak self] accept, text in
            if accept, let text { input?.stringValue = text }
            self?.window.endSheet(alert.window, returnCode: accept ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        }
    }

    private func pageAlert(_ frame: WKFrameInfo, _ message: String) -> NSAlert {
        let alert = NSAlert()
        let origin = Self.promptOrigin(frame.securityOrigin)
        alert.messageText = L10n.text("%@ 显示：", origin.isEmpty ? L10n.text("此网页") : origin)
        alert.informativeText = PromptText.message(message)
        return alert
    }

    /// From the second dialog in a row on, the user can stop the page from showing more.
    private func presentScriptDialog(_ alert: NSAlert, _ question: PageQuestion, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        pagePrompts.dialogShown()
        if pagePrompts.offersToBlockDialogs {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = L10n.text("不再显示此网页的对话框")
        }
        presentPageDialog(alert, question) { [weak self] response in
            if alert.suppressionButton?.state == .on { self?.pagePrompts.blockDialogs() }
            completion(response)
        }
    }

    /// A question of the browser itself that belongs to this tab, such as whether a userscript or an extension may do something.
    /// It waits in the same line as the page's own, so an agent learns why nothing happens. It can refuse, not agree.
    /// An answer that is no button press means "no": a refusal, a closed window.
    func presentPermissionQuestion(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let question = PageQuestion(kind: .permission, message: alert.messageText) { [weak self] _, _ in
            self?.window.endSheet(alert.window, returnCode: .cancel)
        }
        presentPageDialog(alert, question, completion: completion)
    }

    func answer(to alert: NSAlert) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in presentPermissionQuestion(alert) { continuation.resume(returning: $0) } }
    }

    private func presentPageDialog(_ alert: NSAlert, _ question: PageQuestion, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        pageDialog = alert
        pageQuestions.append(question)
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.pageQuestions.removeAll { $0 === question }
            if self?.pageDialog === alert { self?.pageDialog = nil }
            completion(response)
        }
    }

    /// <input type=file>
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        if let upload = agentUpload, upload.isFor(frame) {
            agentUpload = nil
            return completionHandler(upload.answer(allowsMultiple: parameters.allowsMultipleSelection, allowsDirectories: parameters.allowsDirectories))
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        let question = PageQuestion(kind: .file, message: L10n.text("网页要求选择文件。"), host: frame.securityOrigin.host) { _, _ in panel.cancel(nil) }
        pageQuestions.append(question)
        panel.beginSheetModal(for: window) { [weak self] response in
            self?.pageQuestions.removeAll { $0 === question }
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    /// 摄像头 / 麦克风：和 Safari 一样每次询问。
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard !pagePrompts.isRefused(.mediaCapture) else { return decisionHandler(.deny) }
        let what: String
        switch type {
        case .camera: what = L10n.text("摄像头")
        case .microphone: what = L10n.text("麦克风")
        case .cameraAndMicrophone: what = L10n.text("摄像头和麦克风")
        @unknown default: what = L10n.text("媒体设备")
        }
        // A frame is named itself, together with the page around it: the address bar shows only the page.
        let frameOrigin = Self.promptOrigin(frame.securityOrigin)
        let requester = frameOrigin.isEmpty ? Self.promptOrigin(origin) : frameOrigin
        let alert = Self.makeMediaCaptureAlert(requester: requester, page: frame.isMainFrame ? nil : PromptText.origin(committedURL), device: what)
        presentPageDialog(alert, question(.permission, alert, frame)) { [weak self] response in
            let allowed = response == .alertFirstButtonReturn
            if !allowed { self?.pagePrompts.refuse(.mediaCapture) }
            decisionHandler(allowed ? .grant : .deny)
        }
    }

    private static func promptOrigin(_ origin: WKSecurityOrigin) -> String {
        PromptText.origin(scheme: origin.protocol, host: origin.host, port: origin.port)
    }

    static func makeMediaCaptureAlert(requester: String, page: String?, device: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L10n.text("允许「%@」使用你的%@吗？", requester.isEmpty ? L10n.text("此网页") : requester, device)
        if let page, !page.isEmpty, page != requester {
            alert.informativeText = L10n.text("请求来自嵌在「%@」网页里的内容。", page)
        }
        alert.addButton(withTitle: L10n.text("允许"))
        alert.addButton(withTitle: L10n.text("不允许"))
        withoutReturnKey(alert)
        return alert
    }

    /// The question can appear while the user is typing in the page: Return must not grant it.
    private static func withoutReturnKey(_ alert: NSAlert) {
        alert.buttons.first?.keyEquivalent = ""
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
        if let url = navigationAction.request.url, Self.isExternalAppURL(url) {
            decisionHandler(.cancel)
            let sourceHost = Self.externalRequestSourceHost(navigationAction: navigationAction, fallbackURL: committedURL ?? pendingNavigationURL)
            let isSubframe = navigationAction.targetFrame?.isMainFrame == false
            let source: WKFrameInfo? = navigationAction.sourceFrame
            let fromSubframe = source?.isMainFrame == false
            Task { @MainActor [weak self] in
                self?.handlePageExternalAppURL(url, sourceHost: sourceHost, isSubframe: isSubframe, fromSubframe: fromSubframe)
            }
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url,
           !allowsTopLevelNavigation(navigationAction, to: url) {
            decisionHandler(.cancel)
            return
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
        if isExtensionPage, navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url, Self.isWebPage(url) {
            // Loads the browser starts choose their web view in `start`, so this is the page's own link, script or frame. The guard
            // has judged it above by the same source; the new web view's decisions, redirects included, are judged by it again.
            let source: WKFrameInfo? = navigationAction.sourceFrame
            let initiator = BrowserSession.NavigationInitiator.content(source: source?.request.url)
            decisionHandler(.cancel)
            guard Self.isPlainGet(navigationAction.request) else {
                FileHandle.standardError.write(Data(Self.refusedExtensionPostLog.utf8))
                return
            }
            clearPendingPageState()
            requestedURL = url
            start(URLRequest(url: url), url: url, initiator: initiator)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url {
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
        session.downloads.track(download, from: self)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        session.downloads.track(download, from: self)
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
        guard !pagePrompts.isRefused(.login) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("登录「%@」", PromptText.origin(scheme: challenge.protectionSpace.protocol, host: challenge.protectionSpace.host, port: challenge.protectionSpace.port))
        alert.informativeText = challenge.protectionSpace.realm.map { L10n.text("网站要求输入用户名和密码（%@）。", PromptText.shortened($0, limit: 120)) } ?? L10n.text("网站要求输入用户名和密码。")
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
        presentPageDialog(alert, question(.login, alert)) { [weak self] response in
            guard response == .alertFirstButtonReturn else {
                self?.pagePrompts.refuse(.login)
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(user: user.stringValue, password: password.stringValue, persistence: .forSession))
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        stoppedLoad = nil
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
        // 别的导航先提交了也说明我们那次已经结束；还没对上决策的载入只认自己的提交。
        if pendingLoad?.navigation === navigation || pendingLoad?.matched == true { pendingLoad = nil }
        if let failedURL, webView.url == failedURL {
            if setAside?.mediaPaused == false {
                setAside?.mediaPaused = true
                setAside?.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
            }
        } else {
            failedURL = nil
            dropSetAsidePage()
        }
        stoppedLoad = nil
        committedURL = webView.url
        waitingExternalRequest = nil
        pagePrompts.pageCommitted()
        window.toolbar?.validateVisibleItems()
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
        if pendingLoad?.navigation === navigation {
            pendingLoad = nil
            if setAside != nil, committedURL == nil, Self.endsWithoutPage(error as NSError) { return restoreSetAsidePage() }
        }
        showErrorPage(error, provisional: true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showErrorPage(error, provisional: false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        FileHandle.standardError.write(Data("[webcontent] 网页进程退出，重新载入\n".utf8))
        session.userScriptRuntime?.cancelRequests(in: webView)
        reload(fromOrigin: false, initiator: .browser)
    }

    /// 被取消，或者被下载等策略变化打断（102）：不算出错，标签里原来的页面留着。
    private static func endsWithoutPage(_ error: NSError) -> Bool {
        (error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) || (error.domain == "WebKitErrorDomain" && error.code == 102)
    }

    /// 和 Safari 一样在页面里显示出错原因（不弹窗）。代理连不上时也走这里，不会改走直连。
    private func showErrorPage(_ error: Error, provisional: Bool) {
        let nsError = error as NSError
        let pending = pendingNavigationURL
        if provisional { pendingNavigationURL = nil }
        if Self.endsWithoutPage(nsError) { return }
        navigationDiagnostics.lastErrorDomain = nsError.domain
        navigationDiagnostics.lastErrorCode = nsError.code
        // The description can name the website (certificate errors); a temporary environment leaves no trace of it.
        let detail = session.isPrivate ? "" : " \(DisplayText.describe(nsError))"
        FileHandle.standardError.write(Data("[load-error] \(nsError.domain) \(nsError.code)\(detail)\n".utf8))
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
        // An extension's host is a random identifier that tells the user nothing.
        let refusedExtensionPage = BrowserSession.isExtensionURL(url) && nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorResourceUnavailable
        let message = Self.escape(refusedExtensionPage
            ? L10n.text("这是扩展的页面。只有扩展在这个环境里启用时，才能由你或扩展自己打开。")
            : L10n.text("无法打开“%@”，因为：%@", url.host ?? url.absoluteString, Self.errorReason(nsError)))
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
        // Our own page under the failed address: no request is sent, but WebKit still asks for a navigation decision.
        pendingLoad = PendingLoad(navigation: webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html), url: url, initiator: .browser)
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
    static func errorReason(_ error: NSError) -> String {
        let reason: String?
        switch (error.domain, error.code) {
        case (NSURLErrorDomain, NSURLErrorBadURL), (NSURLErrorDomain, NSURLErrorUnsupportedURL), ("WebKitErrorDomain", 101):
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
        // Loads started through the API have no source frame, although the header says otherwise.
        let source: WKFrameInfo? = navigationAction.sourceFrame
        return [source.map { promptOrigin($0.securityOrigin) } ?? "", PromptText.origin(source?.request.url), PromptText.origin(fallbackURL)]
            .first { !$0.isEmpty }
    }

    /// 构建外部应用确认 / 缺失提示弹窗（纯展示文案，不回显链接中的敏感查询参数或令牌）。
    static func makeExternalAppAlert(url: URL, sourceHost: String?, target: ExternalAppTarget?) -> NSAlert {
        let alert = NSAlert()
        let scheme = PromptText.shortened(externalSchemeDisplay(for: url), limit: 32)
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
            ) + "\n\n" + L10n.text("链接：%@", PromptText.externalAddress(url))
            alert.addButton(withTitle: L10n.text("允许"))
            alert.addButton(withTitle: L10n.text("取消"))
            if sourceHost != nil { withoutReturnKey(alert) }
        } else {
            alert.messageText = L10n.text("没有可打开「%@」链接的应用", scheme)
            alert.informativeText = L10n.text("本机未安装可处理此协议的应用程序，原页面已保留。")
            alert.addButton(withTitle: L10n.text("好"))
        }
        return alert
    }

    /// An external link that a page followed, as opposed to one typed into the address bar. A page may not ask again after
    /// a refusal until the user does something in it, a frame may ask only right after such an action, and a tab that is
    /// not in front waits until the user comes to it.
    func handlePageExternalAppURL(_ url: URL, sourceHost: String?, isSubframe: Bool, fromSubframe: Bool) {
        guard !pagePrompts.isRefused(.externalApp), !fromSubframe || pagePrompts.hasRecentInteraction() else { return }
        guard window.isVisible, (window.tabGroup?.selectedWindow ?? window) === window else {
            waitingExternalRequest = (url, sourceHost, isSubframe, fromSubframe)
            return
        }
        // An empty name still tells a page's request from one that the user typed.
        handleExternalAppURL(url, sourceHost: sourceHost ?? "", isSubframe: isSubframe) { [weak self] in
            self?.pagePrompts.refuse(.externalApp)
        }
    }

    /// 统一处理网页或地址栏触发的外部应用协议：
    /// 同一窗口已有弹窗时丢弃重复触发防止堆叠；子框架探测未安装协议时静默忽略以免干扰原页面。
    func handleExternalAppURL(_ url: URL, sourceHost: String?, isSubframe: Bool, onRefusal: (() -> Void)? = nil) {
        guard Self.isExternalAppURL(url) else { return }
        guard !isPresentingExternalAppConfirmation, externalAppConfirmation == nil, window.attachedSheet == nil else { return }
        let target = externalAppResolver(url)
        if target == nil, isSubframe { return }

        if let presenter = externalAppConfirmationPresenter {
            isPresentingExternalAppConfirmation = true
            presenter(url, sourceHost, target) { [weak self] allowed in
                guard let self else { return }
                self.isPresentingExternalAppConfirmation = false
                guard allowed, let target else { onRefusal?(); return }
                self.externalAppOpener(url, target.appURL)
            }
            return
        }

        let alert = Self.makeExternalAppAlert(url: url, sourceHost: sourceHost, target: target)
        isPresentingExternalAppConfirmation = true
        externalAppConfirmation = alert
        let question = self.question(.externalApp, alert)
        pageQuestions.append(question)
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.pageQuestions.removeAll { $0 === question }
            self.isPresentingExternalAppConfirmation = false
            self.externalAppConfirmation = nil
            guard let target, response == .alertFirstButtonReturn else { onRefusal?(); return }
            self.externalAppOpener(url, target.appURL)
        }
    }



}

/// Keeps a page that is off screen where it is: without a delegate WebKit would let it navigate anywhere, past the local
/// network guard.
@MainActor
private final class OffScreenPageDelegate: NSObject, WKNavigationDelegate {
    static let shared = OffScreenPageDelegate()

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.targetFrame?.isMainFrame == false ? .allow : .cancel)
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

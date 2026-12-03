import AppKit
import Foundation
import WebKit
import SafarierCore
import SafarierWebKit

/// 将 Safarier 的单个标签页（`BrowserWindowController`）桥接为 WebKit 的 `WKWebExtensionTab`。
@MainActor
@available(macOS 15.4, *)
final class WebExtensionTabAdapter: NSObject, WKWebExtensionTab {
    weak var controller: BrowserWindowController?
    weak var windowAdapter: WebExtensionWindowAdapter?

    init(controller: BrowserWindowController, windowAdapter: WebExtensionWindowAdapter) {
        self.controller = controller
        self.windowAdapter = windowAdapter
        super.init()
    }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        windowAdapter
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let controller else { return NSNotFound }
        return controller.tabs.firstIndex(where: { $0 === controller.window }) ?? 0
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        controller?.webView
    }

    func url(for context: WKWebExtensionContext) -> URL? {
        controller?.webView.url
    }

    func title(for context: WKWebExtensionContext) -> String? {
        controller?.webView.title
    }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool {
        guard let webView = controller?.webView else { return true }
        return !webView.isLoading
    }

    func isSelected(for context: WKWebExtensionContext) -> Bool {
        guard let controller else { return false }
        if let selected = controller.window.tabGroup?.selectedWindow {
            return selected === controller.window
        }
        return controller.window.isKeyWindow
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        controller?.openURL(url)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        if fromOrigin {
            controller?.reloadFromOrigin(nil)
        } else {
            controller?.reloadPage(nil)
        }
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        guard let controller else {
            completionHandler(nil)
            return
        }
        controller.window.tabGroup?.selectedWindow = controller.window
        controller.window.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        controller?.window.close()
        completionHandler(nil)
    }
}

/// 将 Safarier 的单个窗口组（`NSWindowTabGroup` 或独立 `NSWindow`）桥接为 `WKWebExtensionWindow`。
@MainActor
@available(macOS 15.4, *)
final class WebExtensionWindowAdapter: NSObject, WKWebExtensionWindow {
    unowned let session: BrowserSession
    let groupKey: ObjectIdentifier
    let isPopupWindow: Bool
    var tabs: [WebExtensionTabAdapter] = []

    init(session: BrowserSession, groupKey: ObjectIdentifier, isPopupWindow: Bool) {
        self.session = session
        self.groupKey = groupKey
        self.isPopupWindow = isPopupWindow
        super.init()
    }

    private var primaryWindow: NSWindow? {
        if let active = activeTabController?.window { return active }
        return tabs.first?.controller?.window
    }

    private var activeTabController: BrowserWindowController? {
        if let selected = tabs.first(where: {
            guard let ctrl = $0.controller else { return false }
            return ctrl.window.tabGroup?.selectedWindow === ctrl.window || ctrl.window.isKeyWindow
        })?.controller {
            return selected
        }
        return tabs.first?.controller
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        tabs
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        if let selected = tabs.first(where: {
            guard let ctrl = $0.controller else { return false }
            return ctrl.window.tabGroup?.selectedWindow === ctrl.window || ctrl.window.isKeyWindow
        }) {
            return selected
        }
        return tabs.first
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType {
        isPopupWindow ? .popup : .normal
    }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = primaryWindow else { return .normal }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        if window.isMiniaturized { return .minimized }
        if window.isZoomed { return .maximized }
        return .normal
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool {
        session.isPrivate
    }

    func frame(for context: WKWebExtensionContext) -> CGRect {
        primaryWindow?.frame ?? .null
    }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        primaryWindow?.screen?.frame ?? NSScreen.main?.frame ?? .null
    }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        primaryWindow?.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        for tab in tabs {
            tab.controller?.window.close()
        }
        completionHandler(nil)
    }
}

/// 负责将 `BrowserSession` 的窗口/标签生命周期与 `WKWebExtensionController` 双向联动，
/// 并自动响应扩展权限与新标签/新窗口请求，使 `content_scripts` 和扩展 API 完整生效。
@MainActor
@available(macOS 15.4, *)
final class WebExtensionSessionBridge: NSObject, WKWebExtensionControllerDelegate {
    unowned let session: BrowserSession
    let controller: WKWebExtensionController

    private var windowAdapters: [ObjectIdentifier: WebExtensionWindowAdapter] = [:]
    private var tabAdapters: [ObjectIdentifier: WebExtensionTabAdapter] = [:]
    private weak var lastActiveTab: WebExtensionTabAdapter?

    init(session: BrowserSession, controller: WKWebExtensionController) {
        self.session = session
        self.controller = controller
        super.init()
        controller.delegate = self
    }

    private func groupKey(for window: NSWindow) -> ObjectIdentifier {
        if let tabGroup = window.tabGroup {
            return ObjectIdentifier(tabGroup)
        }
        return ObjectIdentifier(window)
    }

    func registerController(_ browserController: BrowserWindowController) {
        let ctrlKey = ObjectIdentifier(browserController)
        if tabAdapters[ctrlKey] != nil { return }

        let wKey = groupKey(for: browserController.window)
        let isNewWindow = windowAdapters[wKey] == nil
        let windowAdapter = windowAdapters[wKey] ?? WebExtensionWindowAdapter(
            session: session,
            groupKey: wKey,
            isPopupWindow: browserController.isPopup
        )
        windowAdapters[wKey] = windowAdapter

        let tabAdapter = WebExtensionTabAdapter(controller: browserController, windowAdapter: windowAdapter)
        windowAdapter.tabs.append(tabAdapter)
        tabAdapters[ctrlKey] = tabAdapter

        if isNewWindow {
            controller.didOpenWindow(windowAdapter)
        }
        controller.didOpenTab(tabAdapter)
        let previous = lastActiveTab
        lastActiveTab = tabAdapter
        controller.didActivateTab(tabAdapter, previousActiveTab: previous)
    }

    func unregisterController(_ browserController: BrowserWindowController) {
        let ctrlKey = ObjectIdentifier(browserController)
        guard let tabAdapter = tabAdapters.removeValue(forKey: ctrlKey) else { return }
        let windowAdapter = tabAdapter.windowAdapter
        windowAdapter?.tabs.removeAll { $0 === tabAdapter }
        let windowClosing = windowAdapter?.tabs.isEmpty ?? true
        controller.didCloseTab(tabAdapter, windowIsClosing: windowClosing)
        if let windowAdapter, windowClosing {
            windowAdapters.removeValue(forKey: windowAdapter.groupKey)
            controller.didCloseWindow(windowAdapter)
        }
        if lastActiveTab === tabAdapter {
            lastActiveTab = nil
        }
    }

    func notifyTabActivated(_ browserController: BrowserWindowController) {
        guard let tabAdapter = tabAdapters[ObjectIdentifier(browserController)],
              lastActiveTab !== tabAdapter else { return }
        let previous = lastActiveTab
        lastActiveTab = tabAdapter
        controller.didActivateTab(tabAdapter, previousActiveTab: previous)
    }

    func notifyTabPropertiesChanged(
        url: Bool = false,
        title: Bool = false,
        loading: Bool = false,
        for browserController: BrowserWindowController
    ) {
        guard let tabAdapter = tabAdapters[ObjectIdentifier(browserController)] else { return }
        var props: WKWebExtension.TabChangedProperties = []
        if url { props.insert(.URL) }
        if title { props.insert(.title) }
        if loading { props.insert(.loading) }
        guard !props.isEmpty else { return }
        controller.didChangeTabProperties(props, for: tabAdapter)
    }

    // MARK: - WKWebExtensionControllerDelegate

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openWindowsFor extensionContext: WKWebExtensionContext
    ) -> [any WKWebExtensionWindow] {
        let focused = focusedWindowAdapter()
        var ordered: [WebExtensionWindowAdapter] = []
        if let focused {
            ordered.append(focused)
        }
        for adapter in windowAdapters.values where adapter !== focused {
            ordered.append(adapter)
        }
        return ordered
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        focusedWindowFor extensionContext: WKWebExtensionContext
    ) -> (any WKWebExtensionWindow)? {
        focusedWindowAdapter()
    }

    private func focusedWindowAdapter() -> WebExtensionWindowAdapter? {
        if let front = session.frontmostController,
           let tab = tabAdapters[ObjectIdentifier(front)],
           let win = tab.windowAdapter {
            return win
        }
        return windowAdapters.values.first
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionWindow)?, Error?) -> Void
    ) {
        let firstURL = configuration.tabURLs.first
        let ctrl = session.openWindow(url: firstURL, background: !configuration.shouldBeFocused)
        for extraURL in configuration.tabURLs.dropFirst() {
            session.openTab(in: ctrl, url: extraURL, background: true)
        }
        let adapter = tabAdapters[ObjectIdentifier(ctrl)]?.windowAdapter
        completionHandler(adapter, nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewTabUsing configuration: WKWebExtension.TabConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionTab)?, Error?) -> Void
    ) {
        let host: BrowserWindowController?
        if let targetWindow = configuration.window as? WebExtensionWindowAdapter {
            host = targetWindow.tabs.first?.controller
        } else {
            host = session.frontmostController
        }
        let ctrl = session.openTab(in: host, url: configuration.url, background: !configuration.shouldBeActive)
        let adapter = tabAdapters[ObjectIdentifier(ctrl)]
        completionHandler(adapter, nil)
    }

    private func confirmDynamicPermission(
        extensionName: String,
        detail: String,
        in tab: (any WKWebExtensionTab)?,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let hostWindow = (tab as? WebExtensionTabAdapter)?.controller?.window
            ?? session.frontmostController?.window
        guard let hostWindow, hostWindow.isVisible else {
            completion(false)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.text("扩展「%@」请求额外权限", extensionName)
        alert.informativeText = detail
        alert.addButton(withTitle: L10n.text("拒绝"))
        alert.addButton(withTitle: L10n.text("允许"))
        alert.beginSheetModal(for: hostWindow) { response in
            completion(response == .alertSecondButtonReturn)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        guard !permissions.isEmpty else { completionHandler([], nil); return }
        let name = extensionContext.webExtension.displayName ?? extensionContext.webExtension.displayShortName ?? L10n.text("扩展")
        let list = permissions.map(\.rawValue).sorted().joined(separator: ", ")
        confirmDynamicPermission(
            extensionName: name,
            detail: L10n.text("请求 API 权限：%@", list),
            in: tab
        ) { allowed in
            completionHandler(allowed ? permissions : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        guard !urls.isEmpty else { completionHandler([], nil); return }
        let name = extensionContext.webExtension.displayName ?? extensionContext.webExtension.displayShortName ?? L10n.text("扩展")
        let hosts = Set(urls.compactMap(\.host)).sorted().prefix(5).joined(separator: ", ")
        confirmDynamicPermission(
            extensionName: name,
            detail: L10n.text("请求访问网站：%@", hosts.isEmpty ? L10n.text("指定网址") : hosts),
            in: tab
        ) { allowed in
            completionHandler(allowed ? urls : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        guard !matchPatterns.isEmpty else { completionHandler([], nil); return }
        let name = extensionContext.webExtension.displayName ?? extensionContext.webExtension.displayShortName ?? L10n.text("扩展")
        let patterns = matchPatterns.map(\.string).sorted().prefix(5).joined(separator: ", ")
        confirmDynamicPermission(
            extensionName: name,
            detail: L10n.text("请求匹配网站范围：%@", patterns),
            in: tab
        ) { allowed in
            completionHandler(allowed ? matchPatterns : [], nil)
        }
    }
}

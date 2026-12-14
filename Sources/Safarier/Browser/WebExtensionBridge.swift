import AppKit
import Foundation
import WebKit
import SafarierCore
import SafarierWebKit

/// 仅在窗口确实属于多标签组时读取 `NSWindowTabGroup`，避免对单标签窗口提前触碰 `window.tabGroup` 引发 AppKit 状态副作用。
@MainActor
private func existingTabGroup(for controller: BrowserWindowController) -> NSWindowTabGroup? {
    if let known = controller.knownTabGroup {
        return known
    }
    if let tabbed = controller.window.tabbedWindows, tabbed.count > 1 {
        return controller.window.tabGroup
    }
    return nil
}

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
        if let windowAdapter, let index = windowAdapter.tabs.firstIndex(where: { $0 === self }) {
            return index
        }
        if let group = existingTabGroup(for: controller),
           let index = group.windows.firstIndex(where: { $0 === controller.window }) {
            return index
        }
        return 0
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        guard let controller, controller.deferredURL == nil else { return nil }
        return controller.webView
    }

    func url(for context: WKWebExtensionContext) -> URL? {
        guard let controller else { return nil }
        if let deferredURL = controller.deferredURL {
            return deferredURL
        }
        return controller.webView.url
    }

    func title(for context: WKWebExtensionContext) -> String? {
        guard let controller else { return nil }
        if controller.deferredURL != nil {
            return controller.window.title
        }
        return controller.webView.title
    }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool {
        guard let controller else { return true }
        if controller.deferredURL != nil {
            return true
        }
        return !controller.webView.isLoading
    }

    func isSelected(for context: WKWebExtensionContext) -> Bool {
        guard let controller else { return false }
        if let selected = existingTabGroup(for: controller)?.selectedWindow {
            return selected === controller.window
        }
        if let windowAdapter, windowAdapter.tabs.count == 1 {
            return windowAdapter.tabs.first === self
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
        existingTabGroup(for: controller)?.selectedWindow = controller.window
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
    var groupKey: ObjectIdentifier
    let isPopupWindow: Bool
    var tabs: [WebExtensionTabAdapter] = []

    init(session: BrowserSession, groupKey: ObjectIdentifier, isPopupWindow: Bool) {
        self.session = session
        self.groupKey = groupKey
        self.isPopupWindow = isPopupWindow
        super.init()
    }

    private func isTabSelected(_ tab: WebExtensionTabAdapter) -> Bool {
        guard let ctrl = tab.controller else { return false }
        if let selected = existingTabGroup(for: ctrl)?.selectedWindow {
            return selected === ctrl.window
        }
        return ctrl.window.isKeyWindow
    }

    private var primaryWindow: NSWindow? {
        if let active = activeTabController?.window { return active }
        return tabs.first?.controller?.window
    }

    private var activeTabController: BrowserWindowController? {
        if let selected = tabs.first(where: { isTabSelected($0) })?.controller {
            return selected
        }
        return tabs.first?.controller
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        tabs.filter { $0.controller != nil }
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        let liveTabs = tabs.filter { $0.controller != nil }
        if let selected = liveTabs.first(where: { isTabSelected($0) }) {
            return selected
        }
        return liveTabs.first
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

    private func groupKey(for browserController: BrowserWindowController) -> ObjectIdentifier {
        if let tabGroup = existingTabGroup(for: browserController) {
            return ObjectIdentifier(tabGroup)
        }
        return ObjectIdentifier(browserController.window)
    }

    func registerController(_ browserController: BrowserWindowController, activate: Bool = true) {
        let ctrlKey = ObjectIdentifier(browserController)
        if tabAdapters[ctrlKey] != nil {
            syncTabGrouping(browserController)
            if activate {
                notifyTabActivated(browserController)
            }
            return
        }

        let wKey = groupKey(for: browserController)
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

        if let tabGroup = existingTabGroup(for: browserController) {
            reorderTabs(in: windowAdapter, matching: tabGroup)
        }

        if isNewWindow {
            controller.didOpenWindow(windowAdapter)
        }
        controller.didOpenTab(tabAdapter)
        if activate {
            let previous = lastActiveTab
            lastActiveTab = tabAdapter
            controller.didActivateTab(tabAdapter, previousActiveTab: previous)
        }
    }

    private func reorderTabs(in windowAdapter: WebExtensionWindowAdapter, matching tabGroup: NSWindowTabGroup) {
        let groupWindowIDs = tabGroup.windows.map(ObjectIdentifier.init)
        let orderedTabs: [WebExtensionTabAdapter] = groupWindowIDs.compactMap { winID in
            windowAdapter.tabs.first { $0.controller.map { ObjectIdentifier($0.window) } == winID }
        }
        guard !orderedTabs.isEmpty else { return }
        let orderedSet = Set(orderedTabs.map(ObjectIdentifier.init))
        let remaining = windowAdapter.tabs.filter { !orderedSet.contains(ObjectIdentifier($0)) }
        windowAdapter.tabs = orderedTabs + remaining
    }

    /// 在标签实际加入或切换窗口/TabGroup 后，同步真实的 `WebExtensionWindowAdapter` 分组、顺序与选中态。
    func syncTabGrouping(_ browserController: BrowserWindowController) {
        let ctrlKey = ObjectIdentifier(browserController)
        guard let primaryTab = tabAdapters[ctrlKey] else { return }

        if let tabGroup = existingTabGroup(for: browserController) {
            let targetKey = ObjectIdentifier(tabGroup)
            let groupWindowIDs = tabGroup.windows.map(ObjectIdentifier.init)
            let orderedTabs: [WebExtensionTabAdapter] = groupWindowIDs.compactMap { winID in
                tabAdapters.values.first { $0.controller.map { ObjectIdentifier($0.window) } == winID }
            }
            let groupTabSet = Set(orderedTabs.map(ObjectIdentifier.init))

            let targetWindow: WebExtensionWindowAdapter
            if let existing = windowAdapters[targetKey] {
                targetWindow = existing
            } else if let reusable = orderedTabs.compactMap(\.windowAdapter).first(where: { adapter in
                adapter.tabs.allSatisfy { groupTabSet.contains(ObjectIdentifier($0)) }
            }) {
                windowAdapters.removeValue(forKey: reusable.groupKey)
                reusable.groupKey = targetKey
                windowAdapters[targetKey] = reusable
                targetWindow = reusable
            } else {
                let created = WebExtensionWindowAdapter(
                    session: session,
                    groupKey: targetKey,
                    isPopupWindow: browserController.isPopup
                )
                windowAdapters[targetKey] = created
                controller.didOpenWindow(created)
                targetWindow = created
            }

            for tab in orderedTabs where tab.windowAdapter !== targetWindow {
                let oldWindow = tab.windowAdapter
                let oldIndex = oldWindow?.tabs.firstIndex(where: { $0 === tab }) ?? 0
                oldWindow?.tabs.removeAll { $0 === tab }
                tab.windowAdapter = targetWindow
                targetWindow.tabs.append(tab)
                controller.didMoveTab(tab, from: oldIndex, in: oldWindow)
                if let oldWindow, oldWindow.tabs.isEmpty {
                    windowAdapters.removeValue(forKey: oldWindow.groupKey)
                    controller.didCloseWindow(oldWindow)
                }
            }

            if !orderedTabs.isEmpty {
                let remaining = targetWindow.tabs.filter { !groupTabSet.contains(ObjectIdentifier($0)) }
                targetWindow.tabs = orderedTabs + remaining
            }

            if let selectedWindow = tabGroup.selectedWindow,
               let selectedTab = orderedTabs.first(where: { $0.controller?.window === selectedWindow }) {
                let shouldNotifyActivation = selectedWindow.isKeyWindow
                    || lastActiveTab?.windowAdapter === targetWindow
                if shouldNotifyActivation, lastActiveTab !== selectedTab {
                    let previous = lastActiveTab
                    lastActiveTab = selectedTab
                    controller.didActivateTab(selectedTab, previousActiveTab: previous)
                }
            }
            return
        }

        // 单标签独立窗口场景
        let targetKey = ObjectIdentifier(browserController.window)
        guard let oldWindow = primaryTab.windowAdapter, oldWindow.groupKey != targetKey else { return }

        if oldWindow.tabs.count == 1, oldWindow.tabs.first === primaryTab {
            windowAdapters.removeValue(forKey: oldWindow.groupKey)
            oldWindow.groupKey = targetKey
            windowAdapters[targetKey] = oldWindow
        } else {
            let oldIndex = oldWindow.tabs.firstIndex(where: { $0 === primaryTab }) ?? 0
            let newWindow = windowAdapters[targetKey] ?? WebExtensionWindowAdapter(
                session: session,
                groupKey: targetKey,
                isPopupWindow: browserController.isPopup
            )
            let isNewWindow = windowAdapters[targetKey] == nil
            windowAdapters[targetKey] = newWindow
            if isNewWindow {
                controller.didOpenWindow(newWindow)
            }
            oldWindow.tabs.removeAll { $0 === primaryTab }
            primaryTab.windowAdapter = newWindow
            if !newWindow.tabs.contains(where: { $0 === primaryTab }) {
                newWindow.tabs.append(primaryTab)
            }
            controller.didMoveTab(primaryTab, from: oldIndex, in: oldWindow)
            if oldWindow.tabs.isEmpty {
                windowAdapters.removeValue(forKey: oldWindow.groupKey)
                controller.didCloseWindow(oldWindow)
            }
        }

        if browserController.window.isKeyWindow, lastActiveTab !== primaryTab {
            let previous = lastActiveTab
            lastActiveTab = primaryTab
            controller.didActivateTab(primaryTab, previousActiveTab: previous)
        }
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
        if configuration.shouldBePrivate && session.profile.mode != .ephemeral {
            let error = NSError(
                domain: "Safarier.WebExtension",
                code: 1001,
                userInfo: [
                    NSLocalizedDescriptionKey: L10n.text("当前为持久环境，已拒绝扩展打开无痕窗口的请求；请在临时无痕环境中使用该功能。")
                ]
            )
            completionHandler(nil, error)
            return
        }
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
        summary: String,
        items: [String],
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

        if items.count <= 5 {
            let joined = items.joined(separator: "\n")
            alert.informativeText = joined.isEmpty ? summary : "\(summary)\n\(joined)"
        } else {
            alert.informativeText = L10n.text("%@（共 %lld 项，请完整核对以下全部待授权范围）：", summary, Int64(items.count))
            let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 150))
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = false
            scrollView.borderType = .bezelBorder

            let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 364, height: 150))
            textView.isEditable = false
            textView.isSelectable = true
            textView.drawsBackground = true
            textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            textView.textContainerInset = NSSize(width: 6, height: 6)
            textView.isVerticallyResizable = true
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.textContainer?.containerSize = NSSize(width: 352, height: CGFloat.greatestFiniteMagnitude)
            textView.textContainer?.widthTracksTextView = true
            textView.string = items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")

            scrollView.documentView = textView
            alert.accessoryView = scrollView
        }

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
        let items = permissions.map(\.rawValue).sorted()
        confirmDynamicPermission(
            extensionName: name,
            summary: L10n.text("请求 API 权限："),
            items: items,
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
        let items = urls.map(\.absoluteString).sorted()
        confirmDynamicPermission(
            extensionName: name,
            summary: L10n.text("请求访问网站："),
            items: items,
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
        let items = matchPatterns.map(\.string).sorted()
        confirmDynamicPermission(
            extensionName: name,
            summary: L10n.text("请求匹配网站范围："),
            items: items,
            in: tab
        ) { allowed in
            completionHandler(allowed ? matchPatterns : [], nil)
        }
    }
}

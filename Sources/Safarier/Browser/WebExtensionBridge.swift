import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

/// 浏览会话交给扩展的入口。协议本身不带系统版本限制，BrowserSession 只认它；实现要 macOS 15.4。
@MainActor
protocol BrowserExtensionHooks: AnyObject {
    func tabOpened(_ tab: BrowserWindowController)
    func tabClosed(_ tab: BrowserWindowController)
    func tabActivated(_ tab: BrowserWindowController)
    func tabChanged(_ tab: BrowserWindowController, url: Bool, title: Bool, loading: Bool)
    /// 工具栏扩展按钮：只有一个扩展时直接触发它的动作（有弹出面板就显示面板），多个时先弹菜单选。
    func showExtensions(for tab: BrowserWindowController)
    /// The page at an extension address, or nil when no extension running here owns the address.
    func extensionPage(for url: URL) -> ExtensionPage?
    /// Whether the extension that owns a page (`ExtensionPage.owner`) is still running.
    func isRunning(_ owner: AnyObject) -> Bool
}

/// A page of a running extension and what a web view needs to load it.
struct ExtensionPage {
    let url: URL
    /// The extension context. After a reload the extension has a new one, and web views of the old one are dead.
    let owner: AnyObject
    let configuration: WKWebViewConfiguration
}

/// 把这个环境的标签页和窗口交给扩展。扩展只看得到本环境的标签；它要求新开的标签和窗口都由本会话创建，
/// 和普通标签用同一份配置（数据存储、代理、隐私设置、机型模拟）。
/// 一个浏览器标签 = 一个 BrowserWindowController；一个扩展窗口 = 一个 NSWindow 标签组。
@MainActor
@available(macOS 15.4, *)
final class WebExtensionBridge: NSObject, BrowserExtensionHooks, WKWebExtensionControllerDelegate {
    /// WebKit keeps calling tab and window adapters for a while after a session goes away: nothing here holds it.
    private(set) weak var session: BrowserSession?
    let runtime: WebExtensionRuntime
    private var tabs: [ObjectIdentifier: ExtensionTab] = [:]
    /// 扩展窗口（逻辑身份）。AppKit 在打开、合并、拆分时会换掉 NSWindowTabGroup 对象，所以不用它当身份：
    /// 每次对照时，一组标签沿用大多数成员原来所属的扩展窗口（见 `reconcile(preferring:)`）。
    private var windows: [Int: ExtensionWindow] = [:]
    private var nextWindowKey = 0
    /// 已通知扩展的标签所属的扩展窗口。
    private var assignment: [ObjectIdentifier: Int] = [:]
    /// 已经通知过扩展「打开了」的标签；还没通知的标签不报激活事件（新窗口先成为 key 再显示）。
    private var announced = Set<ObjectIdentifier>()
    /// 扩展所知的每个窗口里的标签顺序（扩展窗口 → 标签），用来发现拖动、合并和重新排序。
    private var orders: [Int: [ObjectIdentifier]] = [:]
    private var placementTimer: Timer?
    private var groupObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    /// 同一轮事件循环里的多次标签组变化合并成一次对照；`pendingMover` 是第一次变化时判断出的被拖动标签。
    private var reconcileScheduled = false
    private var pendingMover: ObjectIdentifier?
    /// 在标签栏上按下鼠标时点中的标签（原生标签栏各标签等宽，按下时还是拖动前的顺序）。拖动中的每次对照都用它。
    private var pressedTab: ObjectIdentifier?
    private var mouseMonitor: Any?
    /// Native tab group each extension window was in at the last reconcile (a tie-breaker, see `matchWindows`).
    private var nativeGroups: [Int: ObjectIdentifier] = [:]
    /// 报告一步移动时标签的位置：一次对照里有多步移动时，WebKit 读到的应是这一步之后的位置，而不是最终位置。
    private var reportedIndex: [ObjectIdentifier: Int] = [:]
    /// 测试用：第几次对照（每次对照加一），和 `onTabMoved` 一起看出几条移动是否来自同一次对照。
    private(set) var reconcileBatch = 0
    /// 测试用：每次向扩展报告标签移动时调用（标签，原位置）。
    var onTabMoved: ((BrowserWindowController, Int) -> Void)?
    private weak var activeTab: ExtensionTab?
    /// WebKit gives an extension a new random host every time it is loaded. Hosts of pages that were open, with the
    /// extension's identifier, so that a tab or a closed tab finds its page again after the extension was reloaded.
    private var pageHosts: [String: String] = [:]

    init(session: BrowserSession, runtime: WebExtensionRuntime) {
        self.session = session
        self.runtime = runtime
        super.init()
        runtime.controller.delegate = self
        runtime.onContextsChanged = { [weak self] in self?.session?.extensionsChanged() }
        placementTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if event.type == .leftMouseDown {
                    self.recordPress(event)
                } else {
                    // The gesture is over: let a reconcile it scheduled run with the record, then forget it.
                    DispatchQueue.main.async { [weak self] in self?.pressedTab = nil }
                }
            }
            return event
        }
    }

    deinit {
        placementTimer?.invalidate()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
    }

    /// 按下鼠标的位置落在某个窗口的标签上时，记下那个标签（这次手势有效，松开后清掉）。标签栏夹在工具栏和
    /// 内容区之间，高度 = 窗口高度 − 内容区高度 − 工具栏高度；各标签等宽，右端留出「+」按钮。落在标签之外不记。
    private func recordPress(_ event: NSEvent) {
        pressedTab = nil
        guard let window = event.window, let host = openControllers.first(where: { $0.window === window }) else { return }
        let order = host.tabs
        let point = event.locationInWindow
        let tabBarBottom = window.contentLayoutRect.maxY
        let tabBarHeight = window.frame.height - window.contentLayoutRect.height - BrowserWindowController.chromeHeight
        guard order.count > 1, tabBarHeight > 0, point.y >= tabBarBottom, point.y < tabBarBottom + tabBarHeight else { return }
        let width = (window.frame.width - Self.newTabButtonWidth) / CGFloat(order.count)
        guard width > 0, point.x >= 0, point.x < width * CGFloat(order.count) else { return }
        pressedTab = openControllers.first { $0.window === order[Int(point.x / width)] }.map(ObjectIdentifier.init)
    }

    /// 原生标签栏右端「+」按钮的宽度（macOS 14–15），用来排除按在按钮上的情况。
    private static let newTabButtonWidth: CGFloat = 30

    var controller: WKWebExtensionController { runtime.controller }

    private var openControllers: [BrowserWindowController] { session?.openControllers ?? [] }

    var loadedContexts: [WKWebExtensionContext] {
        Array(controller.extensionContexts).sorted { $0.webExtension.displayName ?? "" < $1.webExtension.displayName ?? "" }
    }

    // MARK: - 标签与窗口的对应

    func tab(for browser: BrowserWindowController) -> ExtensionTab {
        let key = ObjectIdentifier(browser)
        if let existing = tabs[key] { return existing }
        let created = ExtensionTab(browser: browser, bridge: self)
        tabs[key] = created
        return created
    }

    func browser(for tab: (any WKWebExtensionTab)?) -> BrowserWindowController? {
        (tab as? ExtensionTab)?.browser
    }

    /// 标签所在的扩展窗口。还没对照过的标签跟着同一标签组里已有的成员；整组都是新的就开一个新窗口，
    /// `announce` 时通知扩展。WebKit 通过代理方法来问窗口时不反向通知，它正在从返回值里认识这些窗口。
    func window(for browser: BrowserWindowController, announce: Bool = true) -> ExtensionWindow {
        if let key = assignment[ObjectIdentifier(browser)], let existing = windows[key] { return existing }
        let mates = nativeGroup(of: browser)
        if let key = mates.lazy.compactMap({ self.assignment[ObjectIdentifier($0)] }).first, let existing = windows[key] {
            assignment[ObjectIdentifier(browser)] = key
            return existing
        }
        let created = makeWindow()
        assignment[ObjectIdentifier(browser)] = created.key
        if announce { controller.didOpenWindow(created) }
        return created
    }

    private func makeWindow() -> ExtensionWindow {
        nextWindowKey += 1
        let created = ExtensionWindow(key: nextWindowKey, bridge: self)
        windows[created.key] = created
        return created
    }

    /// 某个扩展窗口里的标签，按标签栏顺序。
    func browsers(in window: ExtensionWindow) -> [BrowserWindowController] {
        let members = openControllers.filter { assignment[ObjectIdentifier($0)] == window.key }
        guard let order = members.first?.tabs else { return members }
        return members.sorted { (order.firstIndex(of: $0.window) ?? .max) < (order.firstIndex(of: $1.window) ?? .max) }
    }

    /// 和 `browser` 在同一个原生标签组里的已打开标签，按标签栏顺序。
    private func nativeGroup(of browser: BrowserWindowController) -> [BrowserWindowController] {
        let order = browser.tabs
        return openControllers.filter { order.contains($0.window) }
            .sorted { (order.firstIndex(of: $0.window) ?? .max) < (order.firstIndex(of: $1.window) ?? .max) }
    }

    /// 每个标签组的 `windows` 在每次拖动、合并、拆分时同步变化（KVO，一步一次，可能经过中间状态）。
    /// 同一轮事件循环里的变化合并成一次对照；第一次变化时记下被拖动的标签（`draggedTab(in:)`）。
    private func observeTabGroup(of browser: BrowserWindowController) {
        guard let group = browser.window.tabGroup else { return }
        let key = ObjectIdentifier(group)
        guard groupObservations[key] == nil else { return }
        groupObservations[key] = group.observe(\.windows, options: []) { [weak self] observed, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let pressed = self.pressedTab.flatMap { id in self.openControllers.first { ObjectIdentifier($0) == id } }
                self.scheduleReconcile(mover: pressed.map { ObjectIdentifier($0.window) } ?? Self.draggedTab(in: observed))
            }
        }
    }

    private func scheduleReconcile(mover: ObjectIdentifier?) {
        if !reconcileScheduled { pendingMover = mover }
        guard !reconcileScheduled else { return }
        reconcileScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reconcileScheduled = false
            let windowID = self.pendingMover
            self.pendingMover = nil
            self.reconcile(preferring: self.openControllers.first { ObjectIdentifier($0.window) == windowID })
        }
    }

    /// 被拖动的标签：拖动中（左键按着）取鼠标下的标签位（原生标签栏各标签等宽）；否则取选中的标签，
    /// 原生标签栏按下鼠标就会选中标签。只用来区分相邻交换这种两种拖法结果相同的情况。
    static func draggedTab(in group: NSWindowTabGroup) -> ObjectIdentifier? {
        let members = group.windows
        if NSEvent.pressedMouseButtons & 1 != 0, let frame = members.first?.frame, frame.width > 0 {
            let slot = Int((NSEvent.mouseLocation.x - frame.minX) / (frame.width / CGFloat(members.count)))
            return ObjectIdentifier(members[min(max(slot, 0), members.count - 1)])
        }
        return group.selectedWindow.map(ObjectIdentifier.init)
    }

    /// 对照扩展所知的窗口和顺序（`orders`）与现在的原生标签组，把差别按顺序告诉扩展：新窗口、跨窗口移动、
    /// 窗口内重排、空掉的窗口。触发点：标签组变化（合并到下一轮事件循环）、开关标签、窗口成为 key，
    /// 以及每秒一次兜底。只比较两边都有的标签的相对顺序，所以新开、关闭标签造成的位置变化不算移动。
    private func reconcile(preferring explicitMover: BrowserWindowController? = nil) {
        // A reconcile that runs before the scheduled one (a tab opened, closed or activated mid-drag) uses the same
        // drag information instead of committing the order without it.
        let queuedMover = pendingMover.flatMap { id in openControllers.first { ObjectIdentifier($0.window) == id } }
        let pressed = pressedTab.flatMap { id in openControllers.first { ObjectIdentifier($0) == id } }
        let mover = explicitMover ?? queuedMover ?? pressed
        reconcileBatch += 1
        let open = openControllers.filter { announced.contains(ObjectIdentifier($0)) }
        let byID = Dictionary(uniqueKeysWithValues: open.map { (ObjectIdentifier($0), $0) })

        // Native groups right now, each keeping the extension window most of its members belonged to.
        var groups: [[ObjectIdentifier]] = []
        var grouped = Set<ObjectIdentifier>()
        for browser in open where !grouped.contains(ObjectIdentifier(browser)) {
            let members = nativeGroup(of: browser).map(ObjectIdentifier.init).filter { byID[$0] != nil }
            grouped.formUnion(members)
            groups.append(members)
        }
        var current: [Int: [ObjectIdentifier]] = [:]
        var opened: [ExtensionWindow] = []
        // A group still in the same native tab group as a window was last time is the likelier owner on a tie.
        var continuity: [Int: Int] = [:]
        for (index, members) in groups.enumerated() {
            guard let native = members.first.flatMap({ byID[$0]?.window.tabGroup }).map(ObjectIdentifier.init) else { continue }
            continuity[index] = nativeGroups.first { $0.value == native }?.key
        }
        let kept = Self.matchWindows(groups, previous: assignment.filter { windows[$0.value] != nil },
                                     continuity: continuity, mover: mover.map(ObjectIdentifier.init))
        for (index, members) in groups.enumerated() {
            let key: Int
            if let existing = kept[index] {
                key = existing
            } else {
                let created = makeWindow()
                opened.append(created)
                key = created.key
            }
            current[key] = members
        }

        for window in opened { controller.didOpenWindow(window) }
        var model = orders.mapValues { $0.filter { byID[$0] != nil } }
        let destination = Dictionary(uniqueKeysWithValues: current.flatMap { key, ids in ids.map { ($0, key) } })
        // Tabs that changed windows: leave the old window's list, join the new one at their current position.
        for (oldKey, ids) in model {
            for id in ids {
                guard let newKey = destination[id], newKey != oldKey, let browser = byID[id],
                      let from = model[oldKey]?.firstIndex(of: id) else { continue }
                model[oldKey]?.remove(at: from)
                let target = min(current[newKey]?.firstIndex(of: id) ?? 0, model[newKey]?.count ?? 0)
                model[newKey, default: []].insert(id, at: target)
                assignment[id] = newKey
                report(browser, from: from, to: target, in: windows[oldKey])
            }
        }
        for (id, key) in destination { assignment[id] = key }
        // Reordering inside a window.
        let moverID = mover.map(ObjectIdentifier.init)
        for (key, order) in current {
            for move in Self.moves(from: model[key] ?? [], to: order, preferring: moverID) {
                guard let browser = byID[move.tab] else { continue }
                report(browser, from: move.from, to: move.to, in: windows[key])
            }
        }
        orders = current
        nativeGroups = current.reduce(into: [:]) { result, entry in
            if let native = entry.value.first.flatMap({ byID[$0]?.window.tabGroup }) { result[entry.key] = ObjectIdentifier(native) }
        }
        for (key, window) in windows where current[key] == nil {
            windows.removeValue(forKey: key)
            controller.didCloseWindow(window)
        }
        for browser in open { observeTabGroup(of: browser) }
        let live = Set(open.compactMap { $0.window.tabGroup.map(ObjectIdentifier.init) })
        groupObservations = groupObservations.filter { live.contains($0.key) }
    }

    private func report(_ browser: BrowserWindowController, from: Int, to: Int, in oldWindow: ExtensionWindow?) {
        reportedIndex[ObjectIdentifier(browser)] = to
        controller.didMoveTab(tab(for: browser), from: from, in: oldWindow)
        reportedIndex.removeValue(forKey: ObjectIdentifier(browser))
        onTabMoved?(browser, from)
    }

    /// 标签在扩展眼里的位置（正在报告移动时用这一步的位置）。
    func index(of browser: BrowserWindowController) -> Int {
        reportedIndex[ObjectIdentifier(browser)] ?? browser.tabs.firstIndex(of: browser.window) ?? NSNotFound
    }

    /// Which extension window each native group keeps, as an optimal assignment over all groups:
    /// most tabs left in their window, then most windows kept, then a group still in the same native tab group as
    /// before (`continuity`, group index → window), then not handing the dragged tab's old window to the group the
    /// tab went to. So a tab dragged into another window moves while both windows keep their identity, and on a split
    /// the tabs that stayed keep the window.
    nonisolated static func matchWindows(
        _ groups: [[ObjectIdentifier]],
        previous: [ObjectIdentifier: Int],
        continuity: [Int: Int] = [:],
        mover: ObjectIdentifier? = nil
    ) -> [Int: Int] {
        let overlaps: [[Int: Int]] = groups.map { members in
            members.compactMap { previous[$0] }.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        }
        let keys = Array(Set(overlaps.flatMap(\.keys))).sorted()
        guard !groups.isEmpty, !keys.isEmpty else { return [:] }
        func weight(_ group: Int, _ key: Int) -> Int {
            guard let overlap = overlaps[group][key], overlap > 0 else { return 0 }
            var value = overlap * 1_000_000 + 1_000
            if continuity[group] == key { value += 10 }
            if let mover, groups[group].contains(mover), previous[mover] == key { value -= 1 }
            return value
        }
        let size = max(groups.count, keys.count)
        let top = (groups.indices.flatMap { g in keys.map { weight(g, $0) } }.max() ?? 0) + 1
        let cost = (0..<size).map { row in
            (0..<size).map { column in row < groups.count && column < keys.count ? top - weight(row, keys[column]) : top }
        }
        var result: [Int: Int] = [:]
        for (row, column) in hungarian(cost).enumerated() where row < groups.count && column < keys.count {
            if weight(row, keys[column]) > 0 { result[row] = keys[column] }
        }
        return result
    }

    /// Minimum-cost perfect assignment for a square cost matrix (Kuhn–Munkres): returns the column for each row.
    nonisolated static func hungarian(_ cost: [[Int]]) -> [Int] {
        let n = cost.count
        var u = [Int](repeating: 0, count: n + 1), v = [Int](repeating: 0, count: n + 1)
        var p = [Int](repeating: 0, count: n + 1), way = [Int](repeating: 0, count: n + 1)
        for row in 1...n {
            p[0] = row
            var column0 = 0
            var minimum = [Int](repeating: Int.max, count: n + 1)
            var used = [Bool](repeating: false, count: n + 1)
            repeat {
                used[column0] = true
                let row0 = p[column0]
                var delta = Int.max, column1 = 0
                for column in 1...n where !used[column] {
                    let current = cost[row0 - 1][column - 1] - u[row0] - v[column]
                    if current < minimum[column] { minimum[column] = current; way[column] = column0 }
                    if minimum[column] < delta { delta = minimum[column]; column1 = column }
                }
                for column in 0...n {
                    if used[column] { u[p[column]] += delta; v[column] -= delta } else { minimum[column] -= delta }
                }
                column0 = column1
            } while p[column0] != 0
            repeat {
                let column1 = way[column0]
                p[column0] = p[column1]
                column0 = column1
            } while column0 != 0
        }
        var assignment = [Int](repeating: 0, count: n)
        for column in 1...n where p[column] > 0 { assignment[p[column] - 1] = column - 1 }
        return assignment
    }

    /// Moves that turn `old` into `new` (tabs only in one of them are ignored), one per dragged tab, each `from` and
    /// `to` valid at the moment it is reported, so replaying them in order yields `new`. If moving only `mover` explains the change, that tab was dragged (this
    /// settles adjacent swaps, which look the same whichever tab was dragged). Otherwise the tabs in the longest run
    /// that kept their relative order stayed put and every other tab was dragged next to its new left neighbour.
    nonisolated static func moves(from old: [ObjectIdentifier], to new: [ObjectIdentifier], preferring mover: ObjectIdentifier?) -> [(tab: ObjectIdentifier, from: Int, to: Int)] {
        var list = old.filter(new.contains)
        let target = new.filter(list.contains)
        guard list != target else { return [] }
        let stable: Set<ObjectIdentifier>
        if let mover, target.contains(mover), target.filter({ $0 != mover }) == list.filter({ $0 != mover }) {
            stable = Set(target).subtracting([mover])
        } else {
            stable = longestOrderedRun(target.map { list.firstIndex(of: $0)! })
                .reduce(into: Set<ObjectIdentifier>()) { $0.insert(target[$1]) }
        }
        var placed = stable
        var result: [(tab: ObjectIdentifier, from: Int, to: Int)] = []
        for (position, id) in target.enumerated() where !stable.contains(id) {
            guard let from = list.firstIndex(of: id) else { continue }
            list.remove(at: from)
            let left = target[..<position].last(where: placed.contains)
            let insertAt = left.flatMap { list.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            list.insert(id, at: insertAt)
            placed.insert(id)
            if from != insertAt { result.append((id, from, insertAt)) }
        }
        return result
    }

    /// Positions (into `values`) of a longest strictly increasing subsequence.
    nonisolated static func longestOrderedRun(_ values: [Int]) -> [Int] {
        var tails: [Int] = []            // positions of the smallest tail for each length
        var previous = Array(repeating: -1, count: values.count)
        for (position, value) in values.enumerated() {
            var low = 0, high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if values[tails[middle]] < value { low = middle + 1 } else { high = middle }
            }
            if low > 0 { previous[position] = tails[low - 1] }
            if low == tails.count { tails.append(position) } else { tails[low] = position }
        }
        var run: [Int] = []
        var cursor = tails.last ?? -1
        while cursor >= 0 {
            run.append(cursor)
            cursor = previous[cursor]
        }
        return run.reversed()
    }

    // MARK: - BrowserExtensionHooks

    func tabOpened(_ browser: BrowserWindowController) {
        guard announced.insert(ObjectIdentifier(browser)).inserted else { return }
        _ = window(for: browser)
        controller.didOpenTab(tab(for: browser))
        reconcile()
        if browser.window.isKeyWindow { tabActivated(browser) }
    }

    func tabClosed(_ browser: BrowserWindowController) {
        let id = ObjectIdentifier(browser)
        announced.remove(id)
        guard let closed = tabs[id] else { return }
        // WebKit asks the closing tab for its window while handling the close: keep the mapping until it returns.
        let windowKey = assignment[id]
        let windowIsClosing = !openControllers.contains { $0 !== browser && assignment[ObjectIdentifier($0)] == windowKey }
        controller.didCloseTab(closed, windowIsClosing: windowIsClosing)
        tabs.removeValue(forKey: id)
        assignment.removeValue(forKey: id)
        if activeTab === closed { activeTab = nil }
        reconcile()
    }

    func tabActivated(_ browser: BrowserWindowController) {
        guard announced.contains(ObjectIdentifier(browser)) else { return }
        reconcile()
        let activated = tab(for: browser)
        guard activated !== activeTab else { return }
        let previous = activeTab
        activeTab = activated
        controller.didActivateTab(activated, previousActiveTab: previous)
        controller.didFocusWindow(window(for: browser))
    }

    func tabChanged(_ browser: BrowserWindowController, url: Bool, title: Bool, loading: Bool) {
        guard let changed = tabs[ObjectIdentifier(browser)] else { return }
        var properties: WKWebExtension.TabChangedProperties = []
        if url { properties.insert(.URL) }
        if title { properties.insert(.title) }
        if loading { properties.insert(.loading) }
        guard !properties.isEmpty else { return }
        controller.didChangeTabProperties(properties, for: changed)
    }

    func showExtensions(for browser: BrowserWindowController) {
        let contexts = loadedContexts
        if contexts.count == 1, let only = contexts.first {
            only.performAction(for: tab(for: browser))
            return
        }
        let menu = NSMenu()
        if contexts.isEmpty {
            let item = NSMenuItem(title: L10n.text("没有载入的扩展"), action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        for context in contexts {
            let action = context.action(for: tab(for: browser))
            let name = context.webExtension.displayName ?? action?.label ?? ""
            let badge = action?.badgeText ?? ""
            let item = NSMenuItem(title: badge.isEmpty ? name : "\(name) (\(badge))", action: #selector(performExtensionAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ExtensionMenuTarget(context: context, browser: browser)
            item.image = action?.icon(for: NSSize(width: 16, height: 16)) ?? context.webExtension.icon(for: NSSize(width: 16, height: 16))
            item.isEnabled = action?.isEnabled ?? true
            menu.addItem(item)
        }
        guard let anchor = browser.extensionsButton else { return }
        let below = anchor.isFlipped ? anchor.bounds.maxY + 4 : anchor.bounds.minY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.minX, y: below), in: anchor)
    }

    @objc private func performExtensionAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? ExtensionMenuTarget, let browser = target.browser else { return }
        target.context.performAction(for: tab(for: browser))
    }

    // MARK: - Extension pages

    func isRunning(_ owner: AnyObject) -> Bool { controller.extensionContexts.contains { $0 === owner } }

    func extensionPage(for url: URL) -> ExtensionPage? {
        guard let host = url.host?.lowercased() else { return nil }
        let contexts = controller.extensionContexts
        var address = url
        var owner = contexts.first { $0.baseURL.host?.lowercased() == host }
        if owner == nil, let identifier = pageHosts[host], let reloaded = contexts.first(where: { $0.uniqueIdentifier == identifier }),
           var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.host = reloaded.baseURL.host
            address = parts.url ?? url
            owner = reloaded
        }
        guard let owner, let configuration = owner.webViewConfiguration else { return nil }
        if let current = owner.baseURL.host?.lowercased() { pageHosts[current] = owner.uniqueIdentifier }
        return ExtensionPage(url: address, owner: owner, configuration: configuration)
    }

    // MARK: - WKWebExtensionControllerDelegate

    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        // 最前面的窗口排第一（WebKit 要求和 focusedWindow 一致）。
        var seen = Set<Int>()
        var ordered: [ExtensionWindow] = []
        let frontToBack = NSApp.orderedWindows
        for browser in openControllers.sorted(by: { (frontToBack.firstIndex(of: $0.window) ?? .max) < (frontToBack.firstIndex(of: $1.window) ?? .max) }) {
            let window = window(for: browser, announce: false)
            if seen.insert(window.key).inserted { ordered.append(window) }
        }
        return ordered
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let key = openControllers.first(where: { $0.window.isKeyWindow || $0.window.isMainWindow }) else { return nil }
        return window(for: key, announce: false)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewTabUsing configuration: WKWebExtension.TabConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void
    ) {
        // 以目标窗口当前选中的标签为锚点：后台打开时 openTab 会把锚点保持为选中，不能是别的标签。
        let host = (configuration.window as? ExtensionWindow)?.selectedBrowser ?? activeTab?.browser
        guard let session else { return completionHandler(nil, Self.sessionClosed) }
        let opened = session.openTab(
            in: host, url: configuration.url, background: !configuration.shouldBeActive, initiator: .content(source: extensionContext.baseURL)
        )
        completionHandler(tab(for: opened), nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void
    ) {
        // 持久环境没有真正的无痕窗口：拒绝，不悄悄用这个环境的 Cookie 和持久存储打开。
        guard let session else { return completionHandler(nil, Self.sessionClosed) }
        if configuration.shouldBePrivate, !session.isPrivate {
            completionHandler(nil, NSError(domain: "SafarierWebExtensions", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Private windows are not available in this environment.",
            ]))
            return
        }
        let urls = configuration.tabURLs
        let initiator = BrowserSession.NavigationInitiator.content(source: extensionContext.baseURL)
        let first = session.openWindow(url: urls.first, background: !configuration.shouldBeFocused, initiator: initiator)
        for url in urls.dropFirst() { session.openTab(in: first, url: url, background: true, initiator: initiator) }
        completionHandler(window(for: first), nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        presentActionPopup action: WKWebExtension.Action,
        for context: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        guard let popover = action.popupPopover else {
            completionHandler(nil)
            return
        }
        // WebKit 取面板时已经开始载入页面；套上机型像素比后重新载入，让页面脚本一开始读到的就是模拟值。
        if let popupWebView = action.popupWebView, session?.applyDeviceSimulation(to: popupWebView) == true { popupWebView.reload() }
        guard let browser = browser(for: action.associatedTab) ?? activeTab?.browser else {
            action.closePopup()
            completionHandler(nil)
            return
        }
        // 明确贴在按钮下边缘：交给 AppKit 按工具栏项自动选边时，WebKit 的面板会跑到按钮上方。
        let anchor: NSView = browser.extensionsButton ?? browser.webView
        let bottom: NSRectEdge = anchor.isFlipped ? .maxY : .minY
        let rect = anchor === browser.webView
            ? NSRect(x: anchor.bounds.maxX - 40, y: anchor.isFlipped ? 0 : anchor.bounds.maxY - 1, width: 1, height: 1)
            : anchor.bounds
        popover.show(relativeTo: rect, of: anchor, preferredEdge: anchor === browser.webView ? (anchor.isFlipped ? .minY : .maxY) : bottom)
        completionHandler(nil)
    }

    // 运行时额外申请的可选权限：问用户，只在本环境、本次运行里生效。

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        // 临时环境不给网络过滤规则：WebKit 会把规则编译进系统临时目录，关闭环境后还留在磁盘上。
        guard let session else { return completionHandler([], nil) }
        let allowed = session.isPrivate
            ? permissions.filter { !ExtensionPermissionSummary.declarativeNetRequestPermissions.contains($0.rawValue) }
            : permissions
        guard !allowed.isEmpty else {
            completionHandler([], nil)
            return
        }
        confirm(extensionContext, items: allowed.map(\.rawValue).sorted(), in: tab) { completionHandler($0 ? allowed : [], nil) }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        let items = Set(urls.compactMap(\.host)).sorted()
        confirm(extensionContext, items: items, in: tab) { completionHandler($0 ? urls : [], nil) }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        let items = matchPatterns.map(\.string).sorted()
        confirm(extensionContext, items: items, in: tab) { completionHandler($0 ? matchPatterns : [], nil) }
    }

    private static let sessionClosed = NSError(domain: "SafarierWebExtensions", code: 2, userInfo: [
        NSLocalizedDescriptionKey: "This environment's browser session has closed.",
    ])

    private func confirm(_ context: WKWebExtensionContext, items: [String], in tab: (any WKWebExtensionTab)?, completion: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = L10n.text("「%@」请求额外权限", context.webExtension.displayName ?? "")
        alert.informativeText = L10n.text("只对环境「%@」生效，关闭环境后需要重新允许：\n%@", session?.profile.name ?? "", items.joined(separator: "\n"))
        alert.addButton(withTitle: L10n.text("允许"))
        alert.addButton(withTitle: L10n.text("不允许"))
        guard let window = browser(for: tab)?.window ?? activeTab?.browser?.window, window.attachedSheet == nil else {
            completion(alert.runModal() == .alertFirstButtonReturn)
            return
        }
        alert.beginSheetModal(for: window) { completion($0 == .alertFirstButtonReturn) }
    }
}

@available(macOS 15.4, *)
private final class ExtensionMenuTarget: NSObject {
    let context: WKWebExtensionContext
    weak var browser: BrowserWindowController?

    init(context: WKWebExtensionContext, browser: BrowserWindowController) {
        self.context = context
        self.browser = browser
    }
}

/// 一个浏览器标签在扩展眼里的样子。只引用标签，不持有它。
@MainActor
@available(macOS 15.4, *)
final class ExtensionTab: NSObject, WKWebExtensionTab {
    weak var browser: BrowserWindowController?
    weak var bridge: WebExtensionBridge?

    init(browser: BrowserWindowController, bridge: WebExtensionBridge) {
        self.browser = browser
        self.bridge = bridge
    }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        browser.flatMap { bridge?.window(for: $0) }
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let browser else { return NSNotFound }
        return bridge?.index(of: browser) ?? NSNotFound
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? { browser?.webView }
    func title(for context: WKWebExtensionContext) -> String? { browser?.webView.title }
    func url(for context: WKWebExtensionContext) -> URL? { browser?.webView.url }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !(browser?.webView.isLoading ?? false) }

    func isSelected(for context: WKWebExtensionContext) -> Bool {
        guard let browser else { return false }
        return (browser.window.tabGroup?.selectedWindow ?? browser.window) === browser.window
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let browser {
            browser.window.tabGroup?.selectedWindow = browser.window
            browser.window.makeKeyAndOrderFront(nil)
        }
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.closeFromContent()
        completionHandler(nil)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let browser else { return completionHandler(nil) }
        guard browser.load(url, initiator: .content(source: context.baseURL)) else {
            return completionHandler(NSError(domain: "SafarierWebExtensions", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Local network addresses are blocked in this environment.",
            ]))
        }
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.reload(fromOrigin: fromOrigin, initiator: .content(source: browser?.webView.url))
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.webView.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.webView.goForward()
        completionHandler(nil)
    }
}

/// 一个 NSWindow 标签组在扩展眼里的样子。
@MainActor
@available(macOS 15.4, *)
final class ExtensionWindow: NSObject, WKWebExtensionWindow {
    let key: Int
    weak var bridge: WebExtensionBridge?

    init(key: Int, bridge: WebExtensionBridge) {
        self.key = key
        self.bridge = bridge
    }

    private var members: [BrowserWindowController] { bridge?.browsers(in: self) ?? [] }

    var selectedBrowser: BrowserWindowController? { selected }

    private var selected: BrowserWindowController? {
        let members = members
        let selectedWindow = members.first?.window.tabGroup?.selectedWindow
        return members.first { $0.window === selectedWindow } ?? members.first
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        members.compactMap { bridge?.tab(for: $0) }
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        selected.flatMap { bridge?.tab(for: $0) }
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = selected?.window else { return .normal }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        if window.isMiniaturized { return .minimized }
        return .normal
    }

    /// 临时环境的窗口算无痕窗口；扩展在本环境里有访问权（见 WebExtensionSupport.configure）。
    func isPrivate(for context: WKWebExtensionContext) -> Bool { bridge?.session?.isPrivate ?? false }

    func frame(for context: WKWebExtensionContext) -> CGRect { selected?.window.frame ?? .null }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        selected?.window.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        for member in members { member.closeFromContent() }
        completionHandler(nil)
    }
}

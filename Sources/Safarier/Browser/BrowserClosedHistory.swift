import AppKit
import SafarierCore

/// 关闭的一整个独立窗口快照：保留标签顺序、关闭前激活标签下标与窗口位置尺寸。
struct ClosedWindow: Equatable {
    var urls: [URL]
    var selectedIndex: Int
    var frame: NSRect?
}

/// 关闭栈条目：区分「多标签窗口内关闭单个标签」与「关闭整个独立窗口（含单标签独立窗口）」。
enum ClosedItem: Equatable {
    case tab(URL)
    case window(ClosedWindow)

    /// 菜单「编辑 → 撤销」动态文案。
    static func undoMenuTitle(for item: ClosedItem?) -> String {
        switch item {
        case .window: return L10n.text("撤销关闭窗口")
        case .tab: return L10n.text("撤销关闭标签页")
        case nil: return L10n.text("撤销")
        }
    }

    /// 菜单「文件 / 历史记录 → 重新打开…」动态文案。
    static func reopenMenuTitle(for item: ClosedItem?) -> String {
        switch item {
        case .window: return L10n.text("重新打开上次关闭的窗口")
        case .tab, nil: return L10n.text("重新打开上次关闭的标签页")
        }
    }
}

/// 同一环境内最近关闭窗口与标签页的后进先出栈（上限固定、纯值类型、易单测）。
struct ClosedItemStack: Equatable {
    static let defaultLimit = 20

    let limit: Int
    private(set) var items: [ClosedItem] = []

    init(limit: Int = defaultLimit) {
        self.limit = max(1, limit)
    }

    var last: ClosedItem? { items.last }
    var isEmpty: Bool { items.isEmpty }

    /// 按关闭顺序展开的可恢复网址列表（供诊断与兼容读取）。
    var allURLs: [URL] {
        items.flatMap { item -> [URL] in
            switch item {
            case .tab(let url): return [url]
            case .window(let window): return window.urls
            }
        }
    }

    static func isRecordableURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        return scheme != "about"
    }

    mutating func pushTab(_ url: URL?) {
        guard let url, Self.isRecordableURL(url) else { return }
        append(.tab(url))
    }

    mutating func pushWindow(_ window: ClosedWindow) {
        let validURLs = window.urls.filter(Self.isRecordableURL)
        guard !validURLs.isEmpty else { return }
        let clampedIndex = min(max(0, window.selectedIndex), validURLs.count - 1)
        append(.window(ClosedWindow(urls: validURLs, selectedIndex: clampedIndex, frame: window.frame)))
    }

    @discardableResult
    mutating func popLast() -> ClosedItem? {
        items.popLast()
    }

    private mutating func append(_ item: ClosedItem) {
        items.append(item)
        if items.count > limit {
            items.removeFirst(items.count - limit)
        }
    }

    /// 从一组标签网址中剔除空白页并把原选中下标映射到最接近的有效标签。
    static func makeWindowSnapshot(
        urls: [URL?],
        selectedIndex: Int,
        frame: NSRect?
    ) -> ClosedWindow? {
        var kept: [URL] = []
        var mappedSelected = 0
        var bestDistance = Int.max
        for (index, candidate) in urls.enumerated() {
            guard let url = candidate, isRecordableURL(url) else { continue }
            let mapped = kept.count
            kept.append(url)
            let distance = abs(index - selectedIndex)
            if distance < bestDistance {
                bestDistance = distance
                mappedSelected = mapped
            }
        }
        guard !kept.isEmpty else { return nil }
        return ClosedWindow(urls: kept, selectedIndex: mappedSelected, frame: frame)
    }

    /// 按当前可用屏幕区域校验并裁剪待恢复窗口的位置与尺寸；原屏幕已断开时返回 nil 交由级联/居中处理。
    static func resolvedRestoredFrame(_ saved: NSRect?, visibleFrames: [NSRect]) -> NSRect? {
        guard let saved, saved.width >= 300, saved.height >= 200, !visibleFrames.isEmpty else { return nil }
        var bestScreen: NSRect?
        var bestArea: CGFloat = 0
        for visible in visibleFrames {
            let overlap = saved.intersection(visible)
            guard !overlap.isNull, overlap.width >= 120, overlap.height >= 80 else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestScreen = visible
            }
        }
        guard let target = bestScreen else { return nil }
        let width = min(saved.width, target.width)
        let height = min(saved.height, target.height)
        let x = min(max(saved.minX, target.minX), target.maxX - width)
        let y = min(max(saved.minY, target.minY), target.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

/// 沿窗口响应链探测当前焦点的原生文本撤销动作（地址栏、查找栏的 NSTextView.undoManager 及网页 WKContentView 的 undo:）。
@MainActor
enum BrowserUndoRouter {
    @MainActor
    enum NativeAction {
        case undoManager(UndoManager, title: String)
        case responder(AnyObject, title: String)

        var title: String {
            switch self {
            case .undoManager(_, let title), .responder(_, let title): return title
            }
        }

        func perform(sender: Any?) {
            switch self {
            case .undoManager(let manager, _):
                manager.undo()
            case .responder(let target, _):
                NSApp.sendAction(Selector(("undo:")), to: target, from: sender)
            }
        }
    }

    static func nativeAction(in window: NSWindow, stoppingAt boundary: NSObject) -> NativeAction? {
        let undoSelector = Selector(("undo:"))
        var current: NSResponder? = window.firstResponder
        while let responder = current {
            if responder === window || responder === boundary { break }
            if let textView = responder as? NSTextView, let manager = textView.undoManager {
                guard manager.canUndo else { return nil }
                let title = manager.undoMenuItemTitle
                return .undoManager(manager, title: title.isEmpty ? L10n.text("撤销") : title)
            }
            if responder.responds(to: undoSelector) {
                let probe = NSMenuItem(title: L10n.text("撤销"), action: undoSelector, keyEquivalent: "")
                if let menuValidator = responder as? NSMenuItemValidation {
                    return menuValidator.validateMenuItem(probe)
                        ? .responder(responder, title: probe.title.isEmpty ? L10n.text("撤销") : probe.title)
                        : nil
                }
                if let uiValidator = responder as? NSUserInterfaceValidations {
                    return uiValidator.validateUserInterfaceItem(probe)
                        ? .responder(responder, title: probe.title.isEmpty ? L10n.text("撤销") : probe.title)
                        : nil
                }
                return .responder(responder, title: probe.title)
            }
            current = responder.nextResponder
        }
        if let manager = window.undoManager, manager.canUndo {
            let title = manager.undoMenuItemTitle
            return .undoManager(manager, title: title.isEmpty ? L10n.text("撤销") : title)
        }
        return nil
    }
}

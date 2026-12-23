import AppKit
import SafarierCore

/// Safari 式智能地址栏：不编辑时居中显示域名（https 带锁），点进去显示完整网址并全选；
/// 右侧刷新 / 停止，底部是加载进度条。无痕环境用 Safari 无痕窗口的黑底样式。
@MainActor
final class AddressBar: NSView, NSTextFieldDelegate {
    var onSubmit: ((String) -> Void)?
    var onReload: (() -> Void)?
    var onStop: (() -> Void)?
    /// 按 Esc 取消编辑之后调用（标签控制器把焦点还给网页）。
    var onCancel: (() -> Void)?
    /// Bookmarks and history that match the text being typed.
    var suggestions: ((String) -> [AddressSuggestions.Suggestion])?
    var onOpenSuggestion: ((URL) -> Void)?
    /// The star: adds the page to the bookmarks or edits its bookmark.
    var onBookmark: (() -> Void)?

    private enum Icons {
        static let search = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: L10n.text("搜索"))
        static let secure = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: L10n.text("安全连接"))
        static let insecure = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L10n.text("不安全"))
        static let stop = NSImage(systemSymbolName: "xmark", accessibilityDescription: L10n.text("停止载入此页面"))
        static let reload = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L10n.text("重新载入此页面"))
        static let star = NSImage(systemSymbolName: "star", accessibilityDescription: L10n.text("添加书签"))
        static let starred = NSImage(systemSymbolName: "star.fill", accessibilityDescription: L10n.text("编辑书签"))
    }

    private struct RenderedState: Equatable {
        var url: URL?
        var isLoading: Bool
        var secure: Bool
    }

    private let field = AddressTextField()
    private let securityIcon = NSImageView()
    private let reloadButton = NSButton()
    private let starButton = NSButton()
    /// Most tabs never show suggestions, so they do not get a window for them either.
    private var loadedSuggestionList: AddressSuggestionList?
    var suggestionList: AddressSuggestionList {
        if let loadedSuggestionList { return loadedSuggestionList }
        let list = AddressSuggestionList(isPrivate: isPrivate)
        list.onPick = { [weak self] in self?.open($0) }
        loadedSuggestionList = list
        return list
    }
    private var showsSuggestions: Bool { loadedSuggestionList?.isVisible == true }
    /// nil while there is nothing that could be saved.
    private(set) var isBookmarked: Bool?
    private let progress = ProgressLine()
    private let isPrivate: Bool

    private var renderedState: RenderedState?

    var url: URL? { renderedState?.url }
    private var isLoading: Bool { renderedState?.isLoading ?? false }
    var displayedText: String { field.stringValue }

    init(isPrivate: Bool) {
        self.isPrivate = isPrivate
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: 30))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        build()
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        securityIcon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        securityIcon.contentTintColor = .secondaryLabelColor

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.lineBreakMode = .byTruncatingMiddle
        field.cell?.isScrollable = true
        field.cell?.usesSingleLineMode = true
        field.delegate = self
        field.textColor = isPrivate ? .white : .labelColor
        field.alignment = .center
        if isPrivate {
            field.placeholderAttributedString = NSAttributedString(
                string: L10n.text("搜索或输入网站名称"),
                attributes: [.foregroundColor: NSColor(white: 1, alpha: 0.45), .font: field.font ?? .systemFont(ofSize: 13)]
            )
        } else {
            field.placeholderString = L10n.text("搜索或输入网站名称")
        }
        field.editingText = { [weak self] in self?.url?.absoluteString ?? "" }
        field.onPasteAndGo = { [weak self] text in
            self?.submit(text)
        }

        for (button, action) in [(reloadButton, #selector(reloadOrStop)), (starButton, #selector(bookmark))] {
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.imagePosition = .imageOnly
            button.symbolConfiguration = .init(pointSize: 12, weight: .medium)
            button.contentTintColor = .secondaryLabelColor
            button.target = self
            button.action = action
        }
        starButton.isHidden = true

        for view in [securityIcon, field, starButton, reloadButton, progress] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            securityIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            securityIcon.centerYAnchor.constraint(equalTo: centerYAnchor),
            securityIcon.widthAnchor.constraint(equalToConstant: 14),
            field.leadingAnchor.constraint(equalTo: securityIcon.trailingAnchor, constant: 4),
            field.trailingAnchor.constraint(equalTo: starButton.leadingAnchor, constant: -4),
            starButton.trailingAnchor.constraint(equalTo: reloadButton.leadingAnchor, constant: -4),
            starButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            starButton.widthAnchor.constraint(equalToConstant: 18),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            reloadButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            reloadButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            reloadButton.widthAnchor.constraint(equalToConstant: 18),
            progress.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            progress.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            progress.bottomAnchor.constraint(equalTo: bottomAnchor),
            progress.heightAnchor.constraint(equalToConstant: 2),
        ])
        let preferred = widthAnchor.constraint(equalToConstant: 480)
        preferred.priority = .defaultLow
        preferred.isActive = true
    }

    override func updateLayer() {
        if isPrivate {
            layer?.backgroundColor = NSColor(white: 0.08, alpha: 1).cgColor
        } else {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            layer?.backgroundColor = (dark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.055)).cgColor
        }
    }

    override var wantsUpdateLayer: Bool { true }

    // MARK: - 状态

    func update(url: URL?, isLoading: Bool, progress value: Double, secure: Bool) {
        updateProgress(value, isLoading: isLoading)
        let next = RenderedState(url: url, isLoading: isLoading, secure: secure)
        guard next != renderedState else { return }
        let previous = renderedState
        renderedState = next

        if previous == nil || previous?.url != url || previous?.secure != secure {
            let icon = Self.securityImage(for: url, secure: secure)
            if securityIcon.image !== icon { securityIcon.image = icon }
            let hidden = icon == nil
            if securityIcon.isHidden != hidden { securityIcon.isHidden = hidden }
        }
        if (previous == nil || previous?.url != url), !field.isEditing {
            refresh()
        }
        if previous == nil || previous?.isLoading != isLoading {
            reloadButton.image = isLoading ? Icons.stop : Icons.reload
            reloadButton.toolTip = isLoading ? L10n.text("停止载入此页面") : L10n.text("重新载入此页面")
        }
        let hideReload = url == nil && !isLoading
        if reloadButton.isHidden != hideReload { reloadButton.isHidden = hideReload }
    }

    /// 仅更新加载进度条，不触碰图标、按钮和文本框。
    func updateProgress(_ value: Double, isLoading: Bool) {
        progress.value = isLoading ? max(0.1, value) : 0
    }

    func setBookmarked(_ value: Bool?) {
        guard value != isBookmarked else { return }
        isBookmarked = value
        starButton.isHidden = value == nil
        starButton.image = value == true ? Icons.starred : Icons.star
        starButton.contentTintColor = value == true ? .systemYellow : .secondaryLabelColor
        starButton.toolTip = value == true ? L10n.text("编辑书签") : L10n.text("添加书签")
    }

    @objc private func bookmark() { onBookmark?() }

    func focus() {
        window?.makeFirstResponder(field)
    }

    private static func securityImage(for url: URL?, secure: Bool) -> NSImage? {
        guard let scheme = url?.scheme?.lowercased() else { return Icons.search }
        switch scheme {
        case "https" where secure: return Icons.secure
        case "http", "https": return Icons.insecure
        default: return nil
        }
    }

    /// 不编辑时只显示域名（去掉 www.），和 Safari 默认设置一样。
    private func refresh() {
        if field.alignment != .center { field.alignment = .center }
        let nextText: String
        if let url, let host = url.host {
            nextText = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        } else {
            nextText = url?.absoluteString ?? ""
        }
        if field.stringValue != nextText { field.stringValue = nextText }
        let nextTip = url?.absoluteString
        if field.toolTip != nextTip { field.toolTip = nextTip }
    }

    private func submit(_ text: String) {
        window?.makeFirstResponder(nil)
        onSubmit?(text)
    }

    private func open(_ suggestion: AddressSuggestions.Suggestion) {
        window?.makeFirstResponder(nil)
        loadedSuggestionList?.hide()
        onOpenSuggestion?(suggestion.url)
    }

    func controlTextDidChange(_ notification: Notification) {
        // While an input method composes, the text is not what the user means yet, and the arrow keys belong to it.
        guard field.isEditing, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
              let found = suggestions?(field.stringValue), !found.isEmpty else {
            loadedSuggestionList?.hide()
            return
        }
        suggestionList.show(found, below: self)
    }

    @objc private func reloadOrStop() {
        isLoading ? onStop?() : onReload?()
    }

    // MARK: - NSTextFieldDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            // Return opens what was typed unless a suggestion was chosen: none is preselected.
            if let suggestion = loadedSuggestionList?.selected { open(suggestion) } else { submit(field.stringValue) }
            return true
        case #selector(NSResponder.moveDown(_:)) where showsSuggestions:
            suggestionList.moveSelection(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)) where showsSuggestions:
            suggestionList.moveSelection(by: -1)
            return true
        case #selector(NSResponder.cancelOperation(_:)) where showsSuggestions:
            suggestionList.hide()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            window?.makeFirstResponder(nil)
            onCancel?()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        field.isEditing = false
        loadedSuggestionList?.hide()
        refresh()
    }
}

/// 拿到焦点时切到编辑状态：显示完整网址并全选。
/// 文字要在 super.becomeFirstResponder() 之前换好：编辑中再设 stringValue，AppKit 会直接结束编辑、焦点丢掉。
/// 右键菜单在「粘贴」下面加 Safari 的「粘贴并前往」（剪贴板是网址）/「粘贴并搜索」（其它文字）。
final class AddressTextField: NSTextField {
    var editingText: (() -> String)?
    var isEditing = false
    var onPasteAndGo: ((String) -> Void)?

    static let pasteAndGoIdentifier = NSUserInterfaceItemIdentifier("safarier.pasteAndGo")

    /// 剪贴板里的文字（复制的链接只有 URL 类型时也能取到）。
    static func clipboardText(_ pasteboard: NSPasteboard = .general) -> String? {
        let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL)
        return text?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// 剪贴板是网址时「粘贴并前往」，是普通文字时「粘贴并搜索」，空的时候不加。
    static func pasteAndGoTitle(for text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = AddressInput.url(for: text) else { return nil }
        return url.absoluteString.hasPrefix(AddressInput.searchURLPrefix) ? L10n.text("粘贴并搜索") : L10n.text("粘贴并前往")
    }

    /// 在「粘贴」后面（没有「粘贴」就放最后）插入「粘贴并前往 / 搜索」；已经有了就不再加。
    static func addPasteAndGo(to menu: NSMenu, clipboard: String?, target: AnyObject) {
        guard let title = pasteAndGoTitle(for: clipboard),
              !menu.items.contains(where: { $0.identifier == pasteAndGoIdentifier }) else { return }
        let item = NSMenuItem(title: title, action: #selector(pasteAndGo(_:)), keyEquivalent: "")
        item.identifier = pasteAndGoIdentifier
        item.target = target
        let index = menu.items.firstIndex { $0.action == #selector(NSText.paste(_:)) }.map { $0 + 1 } ?? menu.items.count
        menu.insertItem(item, at: index)
    }

    /// 字段编辑器（NSTextView）的代理是这个文本框：右键菜单弹出前在这里加项。
    @objc(textView:menu:forEvent:atIndex:)
    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        Self.addPasteAndGo(to: menu, clipboard: Self.clipboardText(), target: self)
        return menu
    }

    @objc func pasteAndGo(_ sender: Any?) {
        guard let text = Self.clipboardText() else { return NSSound.beep() }
        stringValue = text
        onPasteAndGo?(text)
    }

    override func becomeFirstResponder() -> Bool {
        if !isEditing, let text = editingText?() {
            alignment = .left
            stringValue = text
        }
        let accepted = super.becomeFirstResponder()
        if accepted {
            isEditing = true
            currentEditor()?.selectAll(nil)
        }
        return accepted
    }
}

/// 地址栏底部的蓝色进度线：使用独立 CALayer 更新宽度，避免高频进度上报反复走 CPU draw(_:)。
final class ProgressLine: NSView {
    private let fillLayer = CALayer()
    private var _value: Double = 0

    var value: Double {
        get { _value }
        set {
            let clamped = max(0, min(1, newValue))
            if abs(clamped - _value) < 0.005 && clamped != 0 && clamped != 1 { return }
            guard clamped != _value else { return }
            _value = clamped
            updateFillLayer()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        fillLayer.cornerRadius = 1
        fillLayer.isHidden = true
        layer?.addSublayer(fillLayer)
        updateFillColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        updateFillLayer()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFillColor()
    }

    private func updateFillColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fillLayer.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }

    private func updateFillLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.isHidden = value <= 0
        fillLayer.frame = NSRect(x: 0, y: 0, width: bounds.width * value, height: bounds.height)
        CATransaction.commit()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

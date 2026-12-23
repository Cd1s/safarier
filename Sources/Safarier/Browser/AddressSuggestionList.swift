import AppKit
import SafarierCore

/// The list under the address bar. It never takes the keyboard: the text field keeps it and moves the selection.
@MainActor
final class AddressSuggestionList: NSObject {
    var onPick: ((AddressSuggestions.Suggestion) -> Void)?
    private(set) var items: [AddressSuggestions.Suggestion] = []
    private(set) var selectedIndex: Int?
    private(set) var rows: [AddressSuggestionRow] = []

    private let panel: NSPanel
    private let stack = NSStackView()
    private weak var parent: NSWindow?

    static let rowHeight: CGFloat = 28
    private static let inset: CGFloat = 5

    init(isPrivate: Bool) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        if isPrivate { panel.appearance = NSAppearance(named: .darkAqua) }
        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 9
        background.layer?.masksToBounds = true
        stack.orientation = .vertical
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: Self.inset, left: Self.inset, bottom: Self.inset, right: Self.inset)
        stack.autoresizingMask = [.width, .height]
        background.addSubview(stack)
        panel.contentView = background
    }

    var isVisible: Bool { !items.isEmpty }
    var selected: AddressSuggestions.Suggestion? { selectedIndex.map { items[$0] } }

    func show(_ suggestions: [AddressSuggestions.Suggestion], below view: NSView) {
        guard !suggestions.isEmpty, let window = view.window else { return hide() }
        items = suggestions
        selectedIndex = nil
        for row in rows { row.removeFromSuperview() }
        rows = suggestions.map { suggestion in
            let row = AddressSuggestionRow(suggestion)
            row.onPick = { [weak self] in self?.onPick?(suggestion) }
            stack.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: Self.rowHeight),
                row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * Self.inset),
            ])
            return row
        }
        let anchor = window.convertToScreen(view.convert(view.bounds, to: nil))
        let height = CGFloat(rows.count) * Self.rowHeight + 2 * Self.inset
        panel.setFrame(NSRect(x: anchor.minX, y: anchor.minY - height - 4, width: anchor.width, height: height), display: true)
        stack.frame = panel.contentView?.bounds ?? .zero
        guard parent !== window else { return }
        attach(to: window)
    }

    private func attach(to window: NSWindow) {
        parent = window
        window.addChildWindow(panel, ordered: .above)
        // Nothing else tells when the browser goes to the background or the bar moves away.
        for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(parentChanged(_:)), name: name, object: window)
        }
    }

    @objc private func parentChanged(_ notification: Notification) { hide() }

    func hide() {
        items = []
        selectedIndex = nil
        guard let parent else { return }
        self.parent = nil
        NotificationCenter.default.removeObserver(self)
        parent.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// Past either end the selection goes back to the text that was typed.
    func moveSelection(by offset: Int) {
        guard isVisible else { return }
        let positions = items.count + 1
        let next = ((selectedIndex ?? items.count) + offset + positions) % positions
        selectedIndex = next == items.count ? nil : next
        for (index, row) in rows.enumerated() { row.isSelected = index == selectedIndex }
        if let selectedIndex { NSAccessibility.post(element: rows[selectedIndex], notification: .focusedUIElementChanged) }
    }
}

@MainActor
final class AddressSuggestionRow: NSView {
    var onPick: (() -> Void)?
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }
    let titleLabel: NSTextField
    let addressLabel: NSTextField
    private let icon = NSImageView()

    init(_ suggestion: AddressSuggestions.Suggestion) {
        titleLabel = NSTextField(labelWithString: suggestion.title)
        // The host first and whole: the title comes from the page and may claim to be another one.
        let host = BookmarkAddress.realHost(of: suggestion.url) ?? ""
        addressLabel = NSTextField(labelWithString: host + String(suggestion.url.path.prefix(200)))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        icon.image = NSImage(systemSymbolName: suggestion.isBookmark ? "star.fill" : "clock", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addressLabel.font = .systemFont(ofSize: 11)
        addressLabel.lineBreakMode = .byTruncatingTail
        addressLabel.setContentCompressionResistancePriority(.init(260), for: .horizontal)
        for view in [icon, titleLabel, addressLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.widthAnchor.constraint(equalToConstant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            addressLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            addressLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            addressLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.6),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(L10n.text("%@，%@", suggestion.title, addressLabel.stringValue))
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        layer?.backgroundColor = isSelected ? NSColor.controlAccentColor.cgColor : nil
        titleLabel.textColor = isSelected ? .alternateSelectedControlTextColor : .labelColor
        addressLabel.textColor = isSelected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        icon.contentTintColor = isSelected ? .alternateSelectedControlTextColor : .secondaryLabelColor
    }

    // The panel is never the key window; without this the first click would only count as activating it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func mouseDown(with event: NSEvent) { isSelected = true }

    override func mouseUp(with event: NSEvent) {
        isSelected = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPick?()
        return true
    }
}

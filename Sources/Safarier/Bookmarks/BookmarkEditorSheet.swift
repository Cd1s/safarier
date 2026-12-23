import AppKit
import SafarierCore

/// The form for a new bookmark, a new folder, or changing either. Shows the host an address really leads to: an imported
/// title can claim anything.
@MainActor
final class BookmarkEditorSheet: NSObject, NSTextFieldDelegate {
    enum Subject {
        case newBookmark(title: String, url: URL?)
        case newFolder
        case existing(BookmarkCollection, BookmarkNode)
    }

    let panel: NSPanel
    let nameField = NSTextField(string: "")
    let addressField = NSTextField(string: "")
    let hostLabel = NSTextField(wrappingLabelWithString: "")
    let placePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    let errorLabel = NSTextField(wrappingLabelWithString: "")
    let saveButton: NSButton
    let cancelButton: NSButton
    let removeButton: NSButton

    private let subject: Subject
    private let hasAddress: Bool
    private weak var hostWindow: NSWindow?

    /// Closes the sheet unless it throws; the error is shown then.
    var onSave: ((_ title: String, _ url: URL?, _ place: BookmarkPlace) throws -> Void)?
    var onRemove: (() throws -> Void)?
    var onClosed: (() -> Void)?

    init(subject: Subject, places: [BookmarkPlace], selected: BookmarkPlace?) {
        self.subject = subject
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        cancelButton = NSButton(title: L10n.text("取消"), target: nil, action: nil)
        cancelButton.keyEquivalent = "\u{1b}"
        removeButton = NSButton(title: L10n.text("移除书签"), target: nil, action: nil)
        removeButton.hasDestructiveAction = true

        let heading: String
        switch subject {
        case .newBookmark(let title, let url):
            heading = L10n.text("添加书签")
            hasAddress = true
            nameField.stringValue = BookmarkTitle.cleaned(title)
            addressField.stringValue = url?.absoluteString ?? ""
            saveButton = NSButton(title: L10n.text("添加"), target: nil, action: nil)
        case .newFolder:
            heading = L10n.text("新建文件夹")
            hasAddress = false
            nameField.stringValue = L10n.text("未命名文件夹")
            saveButton = NSButton(title: L10n.text("添加"), target: nil, action: nil)
        case .existing(_, let node):
            heading = node.isFolder ? L10n.text("编辑文件夹") : L10n.text("编辑书签")
            hasAddress = !node.isFolder
            nameField.stringValue = node.title
            addressField.stringValue = node.url?.absoluteString ?? ""
            saveButton = NSButton(title: L10n.text("保存"), target: nil, action: nil)
        }
        saveButton.keyEquivalent = "\r"
        super.init()

        for (button, action) in [(cancelButton, #selector(cancel(_:))), (saveButton, #selector(save(_:))), (removeButton, #selector(remove(_:)))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        if case .existing(_, let node) = subject, !node.isFolder { removeButton.isHidden = false } else { removeButton.isHidden = true }
        BookmarkLibrary.fill(placePopUp.menu ?? NSMenu(), with: places)
        if let selected, let item = placePopUp.itemArray.first(where: { ($0.representedObject as? BookmarkPlace)?.isSamePlace(as: selected) == true }) {
            placePopUp.select(item)
        }
        layout(heading: heading)
        refresh()
    }

    var selectedPlace: BookmarkPlace? { placePopUp.selectedItem?.representedObject as? BookmarkPlace }

    private func layout(heading: String) {
        let title = NSTextField(labelWithString: heading)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        for field in [nameField, addressField] {
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.cell?.wraps = false
            field.delegate = self
        }
        addressField.placeholderString = L10n.text("输入或粘贴网址，例如 example.com")
        for label in [hostLabel, errorLabel] { label.font = .systemFont(ofSize: 11) }
        hostLabel.textColor = .secondaryLabelColor
        hostLabel.isSelectable = true
        errorLabel.textColor = .systemRed

        var rows: [[NSView]] = [[label(L10n.text("名称")), nameField]]
        if hasAddress {
            rows.append([label(L10n.text("网址")), addressField])
            rows.append([label(L10n.text("实际主机")), hostLabel])
        }
        rows.append([label(L10n.text("位置")), placePopUp])
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 8
        grid.columnSpacing = 8

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [removeButton, spacer, cancelButton, saveButton])
        let stack = NSStackView(views: [title, grid, errorLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 420),
            nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        panel.contentView = content
    }

    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        return label
    }

    /// The address as it will be saved. An existing one that is only shown stays as it is.
    private var parsedURL: URL? { AddressInput.webURL(for: addressField.stringValue) }

    func refresh(error: String? = nil) {
        if hasAddress {
            let url = parsedURL
            hostLabel.stringValue = url.flatMap(BookmarkAddress.realHost(of:)) ?? "—"
            saveButton.isEnabled = url.map(BookmarkAddress.isAllowed) ?? false
        } else {
            saveButton.isEnabled = !nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        errorLabel.stringValue = error ?? ""
        errorLabel.isHidden = error == nil
        if let size = panel.contentView?.fittingSize { panel.setContentSize(size) }
    }

    func controlTextDidChange(_ notification: Notification) { refresh() }

    func present(attachedTo window: NSWindow) {
        hostWindow = window
        window.beginSheet(panel)
        panel.makeFirstResponder(nameField)
        nameField.selectText(nil)
    }

    @objc func save(_ sender: Any?) {
        guard saveButton.isEnabled, let place = selectedPlace else { return NSSound.beep() }
        close { try self.onSave?(BookmarkTitle.cleaned(self.nameField.stringValue), self.hasAddress ? self.parsedURL : nil, place) }
    }

    @objc func remove(_ sender: Any?) { close { try self.onRemove?() } }

    @objc func cancel(_ sender: Any?) { close {} }

    private func close(after action: () throws -> Void) {
        do { try action() } catch { return refresh(error: DisplayText.describe(error)) }
        if let hostWindow, hostWindow.attachedSheet === panel { hostWindow.endSheet(panel) }
        panel.orderOut(nil)
        hostWindow = nil
        let closed = onClosed
        onClosed = nil
        closed?()
    }
}

extension BookmarkLibrary {
    /// What saving the form means, as steps that can be undone together.
    static func steps(for subject: BookmarkEditorSheet.Subject, title: String, url: URL?, place: BookmarkPlace, currentFolder: UUID?)
        -> [(BookmarkStore) throws -> BookmarkChange] {
        switch subject {
        case .newBookmark:
            return [{ store in
                guard let url, BookmarkAddress.isAllowed(url) else { throw BookmarkError.invalidAddress }
                return try store.edit(place.collection) { try $0.insert([BookmarkNode(title: title, url: url, addedAt: Date())], into: place.folder) }
            }]
        case .newFolder:
            return [{ store in
                try store.edit(place.collection) { try $0.insert([BookmarkNode(folder: title, addedAt: Date())], into: place.folder) }
            }]
        case .existing(let collection, let node):
            var steps: [(BookmarkStore) throws -> BookmarkChange] = [{ store in
                try store.edit(collection) { try $0.update(node.id, title: title, url: url) }
            }]
            if place.collection != collection || place.folder != currentFolder {
                steps.append { store in
                    try store.transfer([node.id], from: collection, to: place.collection, into: place.folder, copying: false)
                }
            }
            return steps
        }
    }
}

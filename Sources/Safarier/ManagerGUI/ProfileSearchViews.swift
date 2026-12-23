import AppKit
import SwiftUI
import SafarierCore

/// Search field that keeps the focus while ↓ ↑ ↩ Esc act on the results next to it.
/// `.searchable` cannot do that on macOS 14: it neither reports these keys nor lets ⌘F focus it.
struct ProfileSearchField: NSViewRepresentable {
    enum Command {
        case next, previous, open, cancel
    }

    @Binding var text: String
    let prompt: String
    var size: NSControl.ControlSize = .regular
    /// Asks for the focus; `onFocused` reports that it has it, so that the request can be withdrawn.
    var wantsFocus = false
    var onFocused: () -> Void = {}
    /// Returns false to let the field do what it normally does with the key.
    let onCommand: (Command) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        // The clear button changes the text without a text-change notification.
        field.target = context.coordinator
        field.action = #selector(Coordinator.textChanged(_:))
        field.sendsSearchStringImmediately = true
        field.placeholderString = prompt
        field.controlSize = size
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: size))
        field.setAccessibilityLabel(prompt)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        // Setting the text ends an unfinished Chinese input.
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
        if wantsFocus { context.coordinator.focus(field) }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: ProfileSearchField
        private var isFocusing = false

        init(_ parent: ProfileSearchField) { self.parent = parent }

        @objc func textChanged(_ sender: NSSearchField) { update(from: sender) }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { update(from: field) }
        }

        private func update(from field: NSSearchField) {
            if parent.text != field.stringValue { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)): return parent.onCommand(.next)
            case #selector(NSResponder.moveUp(_:)): return parent.onCommand(.previous)
            case #selector(NSResponder.insertNewline(_:)): return parent.onCommand(.open)
            case #selector(NSResponder.cancelOperation(_:)): return parent.onCommand(.cancel)
            default: return false
            }
        }

        /// The field may not be in its window yet: a new window or a sidebar that is just being shown.
        func focus(_ field: NSSearchField, attempts: Int = 20) {
            guard attempts == 20 ? !isFocusing : true else { return }
            isFocusing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (attempts == 20 ? 0 : 0.05)) { [weak self, weak field] in
                MainActor.assumeIsolated {
                    guard let self, let field else { return }
                    if let window = field.window, !field.isHiddenOrHasHiddenAncestor, window.makeFirstResponder(field) {
                        field.currentEditor()?.selectAll(nil)
                    } else if attempts > 0 {
                        self.focus(field, attempts: attempts - 1)
                        return
                    }
                    self.isFocusing = false
                    self.parent.onFocused()
                }
            }
        }
    }
}

enum SearchHighlight {
    /// Emphasis instead of color: the accent color disappears on a selected row.
    static func attributed(_ text: String, ranges: [Range<String.Index>]) -> AttributedString {
        var out = AttributedString()
        var position = text.startIndex
        for range in ranges {
            out += AttributedString(String(text[position..<range.lowerBound]))
            var hit = AttributedString(String(text[range]))
            hit.inlinePresentationIntent = .stronglyEmphasized
            hit.swiftUI.underlineStyle = Text.LineStyle.single
            out += hit
            position = range.upperBound
        }
        out += AttributedString(String(text[position...]))
        return out
    }
}

/// Says why an environment is in the list when its name does not show it.
struct SearchMatchReason: View {
    let match: ProfileSearch.Match

    var body: some View {
        let excerpt = match.excerpt()
        Label {
            Text(SearchHighlight.attributed(excerpt.text, ranges: excerpt.ranges))
        } icon: {
            Image(systemName: symbol)
        }
        .labelStyle(CompactLabelStyle())
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .help(title)
        .accessibilityLabel(Text(verbatim: "\(title): \(excerpt.text)"))
    }

    private var title: String {
        switch match.field {
        case .name: return L10n.text("名称")
        case .group: return L10n.text("组")
        case .notes: return L10n.text("备注")
        case .proxy: return L10n.text("代理")
        case .node: return L10n.text("节点")
        case .subscription: return L10n.text("订阅")
        case .url: return L10n.text("网址")
        }
    }

    private var symbol: String {
        switch match.field {
        case .name: return "textformat"
        case .group: return "folder"
        case .notes: return "note.text"
        case .proxy: return "network"
        case .node, .subscription: return "antenna.radiowaves.left.and.right"
        case .url: return "link"
        }
    }
}

struct NoSearchResults: View {
    let query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("没有与「%@」匹配的环境", query.trimmingCharacters(in: .whitespacesAndNewlines)))
                .foregroundStyle(.secondary)
            Text("可以搜索名称、组、备注、代理、节点、订阅和网址；中文也可以输入拼音或首字母。")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        // Sidebar lists limit their rows to one line, which cut off the hint.
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
    }
}

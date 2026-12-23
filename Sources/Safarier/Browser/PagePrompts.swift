import Foundation
import SafarierCore

/// Keeps a page from trapping the user with prompts. A sheet blocks the whole window, so a page that asks again right
/// after every answer would leave no moment in which the tab can be closed.
struct PagePrompts {
    enum Kind: Hashable {
        case externalApp, mediaCapture, login
    }

    /// How long after a click or key press a frame may still ask to open another app.
    static let recentInteractionInterval: TimeInterval = 5

    /// Dialogs (`alert`, `confirm`, `prompt`) shown since the user last did something in the page.
    private(set) var dialogsInARow = 0
    private(set) var dialogsBlocked = false
    private var refused: Set<Kind> = []
    private var lastInteraction: Date?
    private var interactedSinceDialogBlock = false

    var offersToBlockDialogs: Bool { dialogsInARow > 1 }

    mutating func dialogShown() { dialogsInARow += 1 }

    mutating func blockDialogs() {
        dialogsBlocked = true
        interactedSinceDialogBlock = false
    }

    /// The user said no: the page may not ask again until the user does something in it.
    mutating func refuse(_ kind: Kind) { refused.insert(kind) }

    func isRefused(_ kind: Kind) -> Bool { refused.contains(kind) }

    func hasRecentInteraction(now: Date = Date()) -> Bool {
        guard let lastInteraction else { return false }
        return now.timeIntervalSince(lastInteraction) < Self.recentInteractionInterval
    }

    mutating func userInteracted(at date: Date = Date()) {
        lastInteraction = date
        interactedSinceDialogBlock = true
        dialogsInARow = 0
        refused = []
    }

    /// The user opened or reloaded a page with the browser's own controls.
    mutating func userLoadedPage() { self = PagePrompts() }

    /// Blocked dialogs come back on the next page, but not if the page went there by itself.
    mutating func pageCommitted() {
        if interactedSinceDialogBlock { dialogsBlocked = false }
    }
}

/// Page-controlled text for the browser's own dialogs. Nothing a page sends may push the buttons off the screen,
/// reorder the sentence around it, or hide who is asking.
enum PromptText {
    /// The end of a host name says who owns it, so a long one is cut at the front.
    static func host(_ host: String, limit: Int = 60) -> String {
        let text = visible(host)
        return text.count > limit ? "…\(text.suffix(limit - 1))" : text
    }

    /// Who is asking: the host alone for an ordinary https site, otherwise with what makes it another site, as in
    /// `http://router.example:8080`.
    static func origin(scheme: String?, host name: String, port: Int?) -> String {
        guard !name.isEmpty else { return "" }
        let scheme = scheme?.lowercased() ?? ""
        let standard = ["https": 443, "http": 80][scheme]
        let shown = host(name.contains(":") && !name.hasPrefix("[") ? "[\(name)]" : name)
        let suffix = port.flatMap { $0 == 0 || $0 == standard ? nil : ":\($0)" } ?? ""
        return (scheme.isEmpty || scheme == "https" ? "" : "\(shortened(scheme, limit: 32))://") + shown + suffix
    }

    static func origin(_ url: URL?) -> String {
        origin(scheme: url?.scheme, host: url?.host ?? "", port: url?.port)
    }

    static func shortened(_ text: String, limit: Int) -> String {
        let text = visible(text)
        return text.count > limit ? "\(text.prefix(limit - 1))…" : text
    }

    /// The text of a page's own dialog: kept as it is, line breaks included, up to a size that fits on any screen.
    static func message(_ text: String, maxLines: Int = 20, maxLength: Int = 1000) -> String {
        // Counted in scalars: one visible character can carry any number of combining marks.
        let head = text.unicodeScalars.prefix(maxLength)
        let lines = String(head).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let cut = head.endIndex != text.unicodeScalars.endIndex || lines.count > maxLines
        return lines.prefix(maxLines).joined(separator: "\n") + (cut ? "…" : "")
    }

    /// Where an external link leads, without anything that could be a token: no user info, path, query or fragment.
    /// `mailto:` and phone links show the recipient, which is all they consist of.
    static func externalAddress(_ url: URL) -> String {
        let scheme = shortened(url.scheme?.lowercased() ?? "", limit: 32)
        if let name = url.host(percentEncoded: true), !name.isEmpty { return "\(scheme)://\(host(name))/…" }
        guard ["mailto", "tel", "sms", "facetime", "facetime-audio"].contains(scheme),
              let recipient = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath, !recipient.isEmpty else { return "\(scheme):…" }
        return "\(scheme):\(host(recipient))"
    }

    /// Drops control characters, line breaks and the invisible characters that change text direction.
    static func visible(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: continue
            default: result.append(scalar)
            }
        }
        return String(result)
    }
}

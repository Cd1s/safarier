import Foundation

/// A sheet over a tab that waits for an answer. People answer it in the window; `safarier agent` reads it from here.
@MainActor
final class PageQuestion {
    enum Kind: String {
        case alert, confirm, prompt, beforeunload
        case file, permission, login, externalApp

        /// The page's scripts stand still until these are answered.
        var blocksScripts: Bool {
            switch self {
            case .alert, .confirm, .prompt, .beforeunload: return true
            case .file, .permission, .login, .externalApp: return false
            }
        }

        /// Giving access, signing in or opening another app is up to the person. An agent may only say no.
        var needsPerson: Bool { !blocksScripts }
    }

    let kind: Kind
    let message: String
    let host: String?
    let defaultText: String?
    /// Ends the sheet as its buttons do. The text is for `prompt`.
    let answer: (_ accept: Bool, _ text: String?) -> Void

    init(kind: Kind, message: String, host: String? = nil, defaultText: String? = nil, answer: @escaping (Bool, String?) -> Void) {
        self.kind = kind
        self.message = message
        self.host = host
        self.defaultText = defaultText
        self.answer = answer
    }
}

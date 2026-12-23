import Foundation
import SafarierCore
import WebKit

/// One frame a privileged script runs in. The ID is a random number the script's wrapper made; it is only valid together
/// with the script whose own content world the message came from.
@MainActor
final class UserScriptDocument {
    struct Key: Hashable {
        let scriptID: UUID
        let documentID: String
    }

    struct Command {
        let id: String
        let name: String
        let title: String
        let accessKey: String
        let closesPanel: Bool
    }

    let key: Key
    let scriptName: String
    /// The address the script was started for.
    let url: URL
    let frame: WKFrameInfo
    /// Frames in the order their script started.
    let order: Int
    private(set) weak var webView: WKWebView?
    var commands: [Command] = []

    init(key: Key, scriptName: String, url: URL, frame: WKFrameInfo, webView: WKWebView, order: Int) {
        self.key = key
        self.scriptName = scriptName
        self.url = url
        self.frame = frame
        self.webView = webView
        self.order = order
    }

    /// Calls the wrapper's handler. A frame that shows another page by now ignores it: the ID is different.
    func send(_ event: [String: Any]) {
        webView?.callAsyncJavaScript(Self.dispatch, arguments: ["id": key.documentID, "event": event], in: frame, in: UserScriptRuntime.contentWorld(for: key.scriptID)) { _ in }
    }

    /// Like `send`, and returns what the handler returned; `nil` when the page is gone.
    func ask(_ event: [String: Any]) async -> Any? {
        guard let webView else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
            webView.callAsyncJavaScript(Self.dispatch, arguments: ["id": key.documentID, "event": event], in: frame, in: UserScriptRuntime.contentWorld(for: key.scriptID)) { result in
                continuation.resume(returning: try? result.get())
            }
        }
    }

    /// WebKit's Swift interface traps when a script returns `undefined`.
    private static let dispatch = "const result = window.__sfrEvent ? window.__sfrEvent(id, event) : null; return result === undefined ? null : result;"
}

/// A command from `GM_registerMenuCommand`. Frames of one page that registered the same name share one entry.
public struct UserScriptMenuItem: Equatable {
    public let scriptID: UUID
    public let name: String
    public let title: String
    /// One character, or empty.
    public let accessKey: String
    public let closesPanel: Bool
    let targets: [Target]

    struct Target: Equatable {
        let document: UserScriptDocument.Key
        let command: String
    }
}

/// What `GM_openInTab` asks for.
public struct UserScriptTabRequest {
    public enum Position: Equatable, Sendable {
        case end
        case afterCurrent
        case index(Int)
    }

    public let url: URL
    public let isActive: Bool
    public let position: Position
    /// Closing the new tab returns to the script's tab.
    public let returnsToParent: Bool
    /// The page the script runs in, and its tab.
    public let source: URL
    public private(set) weak var webView: WKWebView?
}

public struct UserScriptNotification: Equatable, Sendable {
    /// Unique among all environments. The same ID replaces an earlier notification.
    public let id: String
    public let scriptName: String
    public let title: String
    public let text: String
    public let isSilent: Bool
}

public enum UserScriptNotificationEvent: Equatable, Sendable {
    case clicked
    case closed
    /// The user does not allow notifications in System Settings.
    case refused
}

/// Shows notifications. The browser implements it with `UserNotifications`, which needs an app bundle.
@MainActor
public protocol UserScriptNotificationPresenter: AnyObject {
    func post(_ notification: UserScriptNotification, onEvent: @escaping @MainActor (UserScriptNotificationEvent) -> Void)
    func withdraw(_ ids: [String])
}

/// A file `GM_download` wants to save.
public struct UserScriptDownload {
    public let request: URLRequest
    /// Empty: the name the site suggests.
    public let name: String
    public let asksForLocation: Bool
    public private(set) weak var webView: WKWebView?
    /// Every redirect has to pass the same rules as the first address.
    public let allowsRedirect: @MainActor (URL) async -> Bool
}

public enum UserScriptDownloadEvent {
    case progress(received: Int64, total: Int64)
    case finished
    case failed(any Error)
}

extension UserScriptRuntime {
    static let maximumCommands = 40
    static let maximumNotificationsPerMinute = 10

    struct ShownNotification {
        let document: UserScriptDocument.Key
        /// The ID the script's page knows.
        let pageID: String
        let url: URL?
        let source: URL
        /// Without an address and a tag, a notification ends with its page.
        let outlivesPage: Bool
    }

    struct OpenedTab {
        let document: UserScriptDocument.Key
        weak var webView: WKWebView?
    }

    // MARK: - Pages

    func document(_ key: UserScriptDocument.Key, record: SafarierUserScriptRecord, url: URL, message: WKScriptMessage) -> UserScriptDocument? {
        if let known = documents[key] { return known }
        guard !key.documentID.isEmpty, let webView = message.webView else { return nil }
        documentCount += 1
        let document = UserScriptDocument(
            key: key, scriptName: "\(record.name)@\(record.version)", url: url, frame: message.frameInfo, webView: webView, order: documentCount
        )
        documents[key] = document
        return document
    }

    func forgetDocuments(where isGone: (UserScriptDocument) -> Bool) {
        let gone = documents.values.filter(isGone)
        guard !gone.isEmpty else { return }
        for document in gone { documents[document.key] = nil }
        let keys = Set(gone.map(\.key))
        let ended = notifications.filter { keys.contains($0.value.document) && !$0.value.outlivesPage }.map(\.key)
        for id in ended { notifications[id] = nil }
        if !ended.isEmpty { notificationPresenter?.withdraw(ended) }
        if gone.contains(where: { !$0.commands.isEmpty }) { menusChanged() }
    }

    /// `webView` was closed. Scripts that opened it learn that.
    public func tabClosed(_ webView: WKWebView) {
        cancelRequests(in: webView)
        for (id, tab) in openedTabs where tab.webView === webView || tab.webView == nil {
            openedTabs[id] = nil
            documents[tab.document]?.send(["type": "tabClosed", "tab": id])
        }
    }

    /// The tab goes on with another web view. For the script that opened it, it is still the same tab.
    public func tabChangedWebView(from old: WKWebView, to new: WKWebView) {
        for (id, tab) in openedTabs where tab.webView === old { openedTabs[id] = OpenedTab(document: tab.document, webView: new) }
    }

    /// Other pages with the same script see a new value at once, and their listeners hear that it came from elsewhere.
    func valueChanged(_ key: String, json: String?, from sender: UserScriptDocument.Key) {
        var event: [String: Any] = ["type": "value", "key": key]
        event["json"] = json
        for document in documents.values where document.key.scriptID == sender.scriptID && document.key != sender { document.send(event) }
    }

    // MARK: - Menu commands

    private static func line(_ value: Any?, limit: Int) -> String {
        let text = (value as? String ?? "").unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : String($0) }.joined()
        return String(text.trimmingCharacters(in: .whitespaces).prefix(limit))
    }

    /// `false`: no name, or too many commands.
    func registerCommand(_ payload: [String: Any], in document: UserScriptDocument) -> Bool {
        let id = String((payload["id"] as? String ?? "").prefix(200))
        let command = UserScriptDocument.Command(
            id: id,
            name: Self.line(payload["name"], limit: 80),
            title: Self.line(payload["title"], limit: 200),
            accessKey: Self.line(payload["accessKey"], limit: 1).lowercased(),
            closesPanel: payload["autoClose"] as? Bool ?? true
        )
        guard !id.isEmpty, !command.name.isEmpty else { return false }
        if let index = document.commands.firstIndex(where: { $0.id == id }) {
            document.commands[index] = command
        } else {
            guard document.commands.count < Self.maximumCommands else { return false }
            document.commands.append(command)
        }
        menusChanged()
        return true
    }

    func unregisterCommand(_ id: String, in document: UserScriptDocument) {
        document.commands.removeAll { $0.id == id }
        menusChanged()
    }

    /// Scripts replace their commands in bursts (a check mark that moves); the panel is rebuilt once.
    private func menusChanged() {
        guard !menuUpdateScheduled else { return }
        menuUpdateScheduled = true
        Task { [weak self] in
            self?.menuUpdateScheduled = false
            self?.onMenuItemsChanged?()
        }
    }

    /// The commands of every script in one tab, the main frame's first.
    public func menuItems(in webView: WKWebView) -> [UserScriptMenuItem] {
        let pages = documents.values.filter { $0.webView === webView }
            .sorted { ($0.frame.isMainFrame ? 0 : 1, $0.order) < ($1.frame.isMainFrame ? 0 : 1, $1.order) }
        var items: [UserScriptMenuItem] = []
        for page in pages {
            for command in page.commands {
                let target = UserScriptMenuItem.Target(document: page.key, command: command.id)
                // Two commands of one frame may share a name; the same name in another frame is the same command.
                if let index = items.firstIndex(where: { item in
                    item.scriptID == page.key.scriptID && item.name == command.name && !item.targets.contains { $0.document == page.key }
                }) {
                    let item = items[index]
                    items[index] = UserScriptMenuItem(
                        scriptID: item.scriptID, name: item.name, title: item.title, accessKey: item.accessKey,
                        closesPanel: item.closesPanel, targets: item.targets + [target]
                    )
                } else if items.filter({ $0.scriptID == page.key.scriptID }).count < Self.maximumCommands {
                    items.append(UserScriptMenuItem(
                        scriptID: page.key.scriptID, name: command.name, title: command.title, accessKey: command.accessKey,
                        closesPanel: command.closesPanel, targets: [target]
                    ))
                }
            }
        }
        return items
    }

    /// Runs the command in every frame that registered it.
    public func run(_ item: UserScriptMenuItem) {
        for target in item.targets { documents[target.document]?.send(["type": "menu", "id": target.command]) }
    }

    // MARK: - Notifications

    /// Returns an error text when the notification is not shown.
    func showNotification(_ payload: [String: Any], in document: UserScriptDocument, record: SafarierUserScriptRecord) -> String? {
        guard let presenter = notificationPresenter else { return "Notifications are not available" }
        let now = Date()
        let recent = (notificationTimes[record.id] ?? []).filter { now.timeIntervalSince($0) < 60 }
        guard recent.count < Self.maximumNotificationsPerMinute else { return "Too many notifications" }
        let pageID = payload["notificationId"] as? String ?? ""
        let text = String((payload["text"] as? String ?? "").prefix(500))
        guard !pageID.isEmpty, !text.isEmpty else { return "A notification needs a text" }
        notificationTimes[record.id] = recent + [now]
        let tag = payload["tag"] as? String ?? ""
        let url = (payload["url"] as? String).flatMap { URL(string: $0) }.flatMap { UserScriptRequestPolicy.isWebAddress($0) ? $0 : nil }
        let id = "\(profileID.uuidString).\(record.id.uuidString)." + (tag.isEmpty ? UUID().uuidString : "tag-\(tag.prefix(200))")
        let title = Self.line(payload["title"], limit: 100)
        notifications[id] = ShownNotification(document: document.key, pageID: pageID, url: url, source: document.url, outlivesPage: url != nil || !tag.isEmpty)
        presenter.post(UserScriptNotification(
            id: id, scriptName: record.name, title: title.isEmpty ? record.name : title, text: text, isSilent: payload["silent"] as? Bool ?? false
        )) { [weak self] event in self?.notificationEvent(event, id: id, pageID: pageID) }
        if let milliseconds = payload["timeout"] as? Double, milliseconds > 0 {
            let seconds = min(milliseconds / 1000, 86_400)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard let self, self.notifications[id]?.pageID == pageID else { return }
                self.notificationPresenter?.withdraw([id])
                self.notificationEvent(.closed, id: id, pageID: pageID)
            }
        }
        return nil
    }

    /// `pageID` tells a notification from an older one that it replaced (`tag`).
    private func notificationEvent(_ event: UserScriptNotificationEvent, id: String, pageID: String) {
        guard let shown = notifications[id], shown.pageID == pageID else { return }
        notifications[id] = nil
        let document = documents[shown.document]
        switch event {
        case .clicked:
            Task { [weak self] in
                let prevented = await document?.ask(["type": "notification", "id": pageID, "event": "click"]) as? Bool ?? false
                if !prevented, let url = shown.url {
                    _ = self?.onOpenTab?(UserScriptTabRequest(
                        url: url, isActive: true, position: .afterCurrent, returnsToParent: false, source: shown.source, webView: document?.webView
                    ))
                }
            }
        case .refused, .closed:
            document?.send(["type": "notification", "id": pageID, "event": "close"])
        }
        // The user can change this in System Settings while the environment runs.
        let isRefused = event == .refused
        if notificationsRefused != isRefused {
            notificationsRefused = isRefused
            onRefusal?()
        }
    }

    func withdrawAllNotifications() {
        guard !notifications.isEmpty else { return }
        notificationPresenter?.withdraw(Array(notifications.keys))
        notifications.removeAll()
    }

    // MARK: - Tabs

    /// The new tab's ID for the script, or `nil` when it was refused.
    func openTab(_ payload: [String: Any], url: URL, in document: UserScriptDocument) -> String? {
        let position: UserScriptTabRequest.Position
        if let index = payload["insertIndex"] as? Int {
            position = .index(max(0, index))
        } else {
            position = payload["insertAfter"] as? Bool == true ? .afterCurrent : .end
        }
        guard let webView = onOpenTab?(UserScriptTabRequest(
            url: url, isActive: payload["active"] as? Bool ?? false, position: position,
            returnsToParent: payload["setParent"] as? Bool ?? false, source: document.url, webView: document.webView
        )) else { return nil }
        let id = UUID().uuidString
        openedTabs[id] = OpenedTab(document: document.key, webView: webView)
        return id
    }

    /// A script can only close tabs it opened from the same page.
    func closeTab(_ id: String, from document: UserScriptDocument) {
        guard let tab = openedTabs[id], tab.document == document.key, let webView = tab.webView else { return }
        onCloseTab?(webView)
    }
}

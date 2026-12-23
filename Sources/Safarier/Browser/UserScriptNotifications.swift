import AppKit
import SafarierCore
import SafarierWebKit
import UserNotifications

/// Shows `GM_notification` through the system. macOS asks for the permission when a script first uses it.
///
/// All environments and the manager are processes of one app, and the system hands a click to one of them. Each of them
/// therefore listens and passes a click it does not know on to the others; the ID is only known to its environment.
@MainActor
final class UserScriptNotifications: NSObject, UserScriptNotificationPresenter {
    nonisolated static let relayName = Notification.Name("sh.safarier.userscript-notification")
    private static let category = "sh.safarier.userscript"

    private let environmentName: String
    private var handlers: [String: @MainActor (UserScriptNotificationEvent) -> Void] = [:]
    private var observer: NSObjectProtocol?

    /// `UNUserNotificationCenter` raises an exception in a process without an app bundle (tests, `swift run`).
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil }

    init(environmentName: String) {
        self.environmentName = environmentName
        super.init()
        observer = DistributedNotificationCenter.default().addObserver(forName: Self.relayName, object: nil, queue: .main) { [weak self] note in
            guard let id = note.object as? String else { return }
            let clicked = note.userInfo?["clicked"] as? String == "1"
            MainActor.assumeIsolated { self?.finish(id, clicked ? .clicked : .closed) }
        }
        UserScriptNotificationRelay.shared.start()
    }

    deinit {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
    }

    func post(_ notification: UserScriptNotification, onEvent: @escaping @MainActor (UserScriptNotificationEvent) -> Void) {
        guard Self.isAvailable else { return onEvent(.refused) }
        handlers[notification.id] = onEvent
        let content = Self.content(notification, environmentName: environmentName)
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            let isAllowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard let self, self.handlers[notification.id] != nil else { return }
            guard isAllowed else { return self.finish(notification.id, .refused) }
            center.setNotificationCategories([
                UNNotificationCategory(identifier: Self.category, actions: [], intentIdentifiers: [], options: .customDismissAction),
            ])
            do {
                try await center.add(UNNotificationRequest(identifier: notification.id, content: content, trigger: nil))
                // Withdrawn while the system was asking the user.
                if self.handlers[notification.id] == nil { center.removeDeliveredNotifications(withIdentifiers: [notification.id]) }
            } catch {
                self.finish(notification.id, .refused)
            }
        }
    }

    func withdraw(_ ids: [String]) {
        for id in ids { handlers[id] = nil }
        guard Self.isAvailable else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func finish(_ id: String, _ event: UserScriptNotificationEvent) {
        handlers.removeValue(forKey: id)?(event)
    }

    /// The second line always says which script and environment it comes from; a script only chooses title and text.
    static func content(_ notification: UserScriptNotification, environmentName: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.subtitle = L10n.text("油猴脚本「%@」· %@", notification.scriptName, environmentName)
        content.body = notification.text
        content.categoryIdentifier = category
        if !notification.isSilent { content.sound = .default }
        return content
    }
}

/// Receives clicks from the system in every process of the app and passes them to the environment they belong to.
final class UserScriptNotificationRelay: NSObject, UNUserNotificationCenterDelegate {
    @MainActor static let shared = UserScriptNotificationRelay()

    @MainActor func start() {
        guard UserScriptNotifications.isAvailable else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let clicked = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        DistributedNotificationCenter.default().postNotificationName(
            UserScriptNotifications.relayName, object: response.notification.request.identifier,
            userInfo: ["clicked": clicked ? "1" : "0"], deliverImmediately: true
        )
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

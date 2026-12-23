import AppKit
import Foundation
import SafarierCore

/// 管理器界面语言。macOS 只在进程启动时解析 Bundle 本地化，所以选了语言就带 `-AppleLanguages`
/// 重新启动自己；进程语言已经对得上时不再重启，避免启动循环。
/// 浏览器窗口的语言仍由各自环境的「区域与语言」决定，这里只影响管理器本身。
enum UILanguage {
    static let defaultsKey = "SafarierUILanguage"

    struct Language: Identifiable, Hashable {
        let id: String

        /// 语言自称，和系统设置里显示的一致。
        var title: String { UILanguage.title(for: id) }
    }

    /// 实际带 `Localizable.strings` 的语言；新增 .lproj 后菜单自动出现，不用改代码。
    static func available(in bundle: Bundle = .main) -> [Language] {
        let codes = Set(bundle.localizations)
            .filter { $0 != "Base" }
            .filter { bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: $0) != nil }
        return codes
            .sorted { title(for: $0).localizedStandardCompare(title(for: $1)) == .orderedAscending }
            .map(Language.init(id:))
    }

    static func title(for identifier: String) -> String {
        Locale(identifier: identifier).localizedString(forIdentifier: identifier) ?? identifier
    }

    static func stored(in defaults: UserDefaults = .standard) -> String? {
        guard let raw = defaults.string(forKey: defaultsKey), !raw.isEmpty else { return nil }
        return raw
    }

    /// 保存的选择里实际可用的语言；没存过或该语言已不再随 App 提供时返回 nil（跟随系统）。
    static func effective(in defaults: UserDefaults = .standard, bundle: Bundle = .main) -> String? {
        UILanguageLaunchPolicy.effectiveLanguage(stored: stored(in: defaults), shipped: available(in: bundle).map(\.id))
    }

    /// The localization this process really uses (`L10n` and SwiftUI look strings up in it).
    private static var active: String? { Bundle.main.preferredLocalizations.first }

    private static var requested: String? {
        UILanguageLaunchPolicy.requestedLanguage(in: ProcessInfo.processInfo.arguments)
    }

    @MainActor
    static func select(_ identifier: String?, in defaults: UserDefaults = .standard) {
        if let identifier {
            defaults.set(identifier, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
        // 菜单还在跟踪时不能立刻退出：等这次点击处理完再拉新实例。
        // Several quick choices end in one relaunch: the first timer reads the latest choice, and the later ones find
        // a relaunch under way. A choice made after that is picked up by the new instance (see `applyAtLaunch`).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            MainActor.assumeIsolated { relaunchFromMenu() }
        }
    }

    // MARK: - Relaunch record

    private static let attemptLanguageKey = "SafarierUILanguageRelaunchLanguage"
    private static let attemptDateKey = "SafarierUILanguageRelaunchDate"
    private static let attemptCountKey = "SafarierUILanguageRelaunchCount"
    private static let revokedKey = "SafarierRevokedUILanguageRelaunches"
    /// Several revoked instances can be on their way at once, but not many.
    private static let maximumRevoked = 8

    static let relaunchIDKey = "SAFARIER_RELAUNCH_ID"

    /// Set when this process was started to replace another manager. Taken out of the environment on the first use:
    /// browser processes inherit the variables.
    static let relaunchID: String? = {
        let id = ProcessInfo.processInfo.environment[relaunchIDKey]
        unsetenv(relaunchIDKey)
        return id
    }()

    private static let instanceKey = "SafarierUILanguageRelaunchInstance"

    /// The new instance leaves its process ID as the first thing it does. LaunchServices may report it only once the app
    /// has come up, and never for one that hangs before that.
    static func announceInstance(_ id: String? = relaunchID, pid: Int32 = getpid(), in defaults: UserDefaults = .standard) {
        guard let id else { return }
        defaults.set("\(id) \(pid)", forKey: instanceKey)
        defaults.synchronize()
    }

    static func announcedInstance(_ id: String, in defaults: UserDefaults = .standard) -> Int32? {
        defaults.synchronize()
        let parts = (defaults.string(forKey: instanceKey) ?? "").split(separator: " ")
        guard parts.count == 2, parts[0] == id else { return nil }
        return Int32(parts[1])
    }

    static func revokeRelaunch(_ id: String, in defaults: UserDefaults = .standard) {
        let others = (defaults.stringArray(forKey: revokedKey) ?? []).filter { $0 != id }
        defaults.set(Array((others + [id]).suffix(maximumRevoked)), forKey: revokedKey)
        defaults.synchronize()
    }

    /// True when the manager that started this process was quit in the meantime.
    static func isRevoked(_ id: String? = relaunchID, in defaults: UserDefaults = .standard) -> Bool {
        guard let id else { return false }
        defaults.synchronize()
        return defaults.stringArray(forKey: revokedKey)?.contains(id) == true
    }

    static func lastAttempt(in defaults: UserDefaults = .standard) -> UILanguageLaunchPolicy.Attempt? {
        guard let language = defaults.string(forKey: attemptLanguageKey),
              let date = defaults.object(forKey: attemptDateKey) as? Date else { return nil }
        return .init(language: language, date: date, count: max(1, defaults.integer(forKey: attemptCountKey)))
    }

    static func recordAttempt(_ attempt: UILanguageLaunchPolicy.Attempt?, in defaults: UserDefaults = .standard) {
        if let attempt {
            defaults.set(attempt.language, forKey: attemptLanguageKey)
            defaults.set(attempt.date, forKey: attemptDateKey)
            defaults.set(attempt.count, forKey: attemptCountKey)
        } else {
            defaults.removeObject(forKey: attemptLanguageKey)
            defaults.removeObject(forKey: attemptDateKey)
            defaults.removeObject(forKey: attemptCountKey)
        }
        // The other process reads this within milliseconds, and this one may exit right after.
        defaults.synchronize()
    }

    /// 重启时要带的参数；跟随系统时不带 `-AppleLanguages`。
    static func launchArguments(for identifier: String?) -> [String] {
        guard let identifier else { return [] }
        return ["-AppleLanguages", "(\(identifier))"]
    }

    /// 启动时套用保存的选择：进程语言还不是选中的语言就重启自己。
    /// Call it while holding the manager lock and before building any window. Returns false when a new instance has
    /// taken over and this process has to exit; otherwise this process still holds the lock and goes on.
    /// 裸可执行文件（`scripts/dev.sh`）没法重新拉起自己，保存后继续运行。
    @MainActor
    static func applyAtLaunch(workspace: SafarierWorkspace) -> Bool {
        let decision = UILanguageLaunchPolicy.decision(
            stored: stored(),
            shipped: available().map(\.id),
            active: active,
            requested: requested,
            lastAttempt: lastAttempt(),
            now: Date()
        )
        guard case .relaunch(let language) = decision else {
            if lastAttempt() != nil { recordAttempt(nil) }
            return true
        }
        guard let relauncher = makeRelauncher(workspace: workspace) else { return true }
        relauncher.begin(language: language)
        while true {
            switch relauncher.poll() {
            case .waiting:
                let next = Date().addingTimeInterval(pollInterval)
                RunLoop.main.run(until: next)
                // The run loop returns at once while it has nothing to wait for.
                Thread.sleep(until: next)
            case .handedOver:
                return false
            case .failed:
                // An alert needs a running app, and this one has not started its event loop yet.
                NotificationCenter.default.addObserver(
                    forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main
                ) { _ in
                    // Not right away: the alert would hold up the rest of the start until it is dismissed.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showRelaunchFailure() }
                }
                return true
            }
        }
    }

    private static let pollInterval: TimeInterval = 0.05

    /// Kept for the lifetime of the process: it knows whether a relaunch is under way.
    @MainActor private static var menuRelauncher: UILanguageRelauncher?

    @MainActor
    static func cancelPendingRelaunch() { menuRelauncher?.cancel() }

    @MainActor
    private static func makeRelauncher(workspace: SafarierWorkspace) -> UILanguageRelauncher? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            FileHandle.standardError.write(Data("语言设置已保存，打包成 .app 后重新启动生效\n".utf8))
            return nil
        }
        return UILanguageRelauncher(environment: UILanguageRelauncher.liveEnvironment(workspace: workspace, bundle: bundle))
    }

    @MainActor
    private static func relaunchFromMenu() {
        let wanted = effective()
        guard menuRelauncher?.isBusy != true,
              UILanguageLaunchPolicy.needsRelaunch(wanted: wanted, active: active, requested: requested),
              let workspace = ManagerApp.workspace else { return }
        if menuRelauncher == nil { menuRelauncher = makeRelauncher(workspace: workspace) }
        guard let relauncher = menuRelauncher else { return }
        relauncher.begin(language: wanted)
        waitForHandover(relauncher, language: wanted)
    }

    @MainActor
    private static func waitForHandover(_ relauncher: UILanguageRelauncher, language: String?) {
        switch relauncher.poll() {
        case .waiting:
            DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
                MainActor.assumeIsolated { waitForHandover(relauncher, language: language) }
            }
        case .handedOver:
            // An open sheet would otherwise block termination and leave two managers.
            for window in NSApp.windows { window.preventsApplicationTerminationWhenModal = false }
            NSApp.terminate(nil)
        case .failed:
            if relauncher.choiceChanged(since: language) {
                relaunchFromMenu()
            } else {
                showRelaunchFailure()
            }
        }
    }

    @MainActor
    private static func showRelaunchFailure() {
        let alert = NSAlert()
        alert.messageText = L10n.text("无法重新启动 Safarier")
        alert.informativeText = L10n.text("语言设置已保存，下次启动时生效。")
        alert.addButton(withTitle: L10n.text("好"))
        alert.runModal()
    }
}

/// App 菜单里的「语言」二级菜单。SwiftUI 的 Commands 会把嵌套菜单摊平，所以用 AppKit 插进 App 菜单；
/// 条目在菜单打开时按实际安装的 .lproj 重建，新增语言不用改代码。
@MainActor
final class LanguageMenuController: NSObject, NSMenuDelegate {
    static let shared = LanguageMenuController()
    private weak var installedItem: NSMenuItem?

    private var observing = false

    func install() {
        ensureInstalled()
        guard !observing else { return }
        observing = true
        // SwiftUI 会在状态变化时重建主菜单，把插进去的条目丢掉：每次菜单栏更新后补齐。
        NotificationCenter.default.addObserver(
            forName: NSApplication.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureInstalled() }
        }
    }

    private func ensureInstalled() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        if let installedItem, installedItem.menu === appMenu, appMenu.items.contains(where: { $0 === installedItem }) {
            return
        }
        let title = L10n.text("语言")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.delegate = self
        item.submenu = submenu
        // 放在「关于 / 检查更新」所在的分隔线之后、Services 之前。
        let index = appMenu.items.firstIndex { $0.submenu?.title == "Services" || $0.title == "Services" } ?? appMenu.items.count
        appMenu.insertItem(item, at: max(0, index - 1))
        installedItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // A saved language that is no longer shipped has no entry to check, and the manager follows the system then.
        rebuild(menu, languages: UILanguage.available(), selected: UILanguage.effective())
    }

    /// 菜单条目由语言表和当前选择决定；测试直接调它，不依赖运行中的 NSApp。
    static func makeSubmenu(languages: [UILanguage.Language], selected: String?) -> NSMenu {
        let menu = NSMenu(title: L10n.text("语言"))
        shared.rebuild(menu, languages: languages, selected: selected)
        return menu
    }

    private func rebuild(_ menu: NSMenu, languages: [UILanguage.Language], selected: String?) {
        menu.removeAllItems()
        let system = NSMenuItem(title: L10n.text("跟随系统"), action: #selector(choose(_:)), keyEquivalent: "")
        system.target = self
        system.representedObject = nil
        system.state = selected == nil ? .on : .off
        menu.addItem(system)
        guard !languages.isEmpty else { return }
        menu.addItem(.separator())
        for language in languages {
            let item = NSMenuItem(title: language.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language.id
            item.state = selected == language.id ? .on : .off
            menu.addItem(item)
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        UILanguage.select(sender.representedObject as? String)
    }
}

import AppKit
import Foundation
import SafarierCore

/// 「关于 Safarier」「检查更新…」和 GitHub 页面入口，管理器和浏览器窗口共用。
@MainActor
enum AboutAndUpdateController {
    /// 调用方所在的进程。浏览器进程里的直连请求不走环境的代理（会泄露真实 IP），所以那边的「检查更新」只打开 Releases 页面，不发请求。
    enum Context {
        case manager
        case browser
    }

    static let fallbackVersion = "1.2.4"
    static let notesLimit = 600

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? fallbackVersion
    }

    static var buildNumber: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

    static var versionLine: String {
        "Safarier v\(currentVersion)" + (buildNumber.map { " (Build \($0))" } ?? "")
    }

    static func openGitHub() { NSWorkspace.shared.open(UpdateChecker.repositoryURL) }
    static func openReleases() { NSWorkspace.shared.open(UpdateChecker.releasesURL) }
    static func openIssues() { NSWorkspace.shared.open(UpdateChecker.issuesURL) }

    static func showAbout(context: Context = .manager) {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.messageText = versionLine
        alert.informativeText = L10n.text("基于 macOS 原生 WebKit 构建的多环境隔离浏览器\n\n%@", UpdateChecker.repositoryURL.absoluteString)
        alert.addButton(withTitle: L10n.text("访问 GitHub 主页"))
        alert.addButton(withTitle: L10n.text("检查更新…"))
        alert.addButton(withTitle: L10n.text("好"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: openGitHub()
        case .alertSecondButtonReturn: checkForUpdates(context: context)
        default: break
        }
    }

    static func checkForUpdates(context: Context = .manager) {
        guard context == .manager else { return openReleases() }
        let current = currentVersion
        Task { @MainActor in
            do {
                present(try await UpdateChecker.checkLatest(currentVersion: current))
            } catch {
                presentFailure(error)
            }
        }
    }

    private static func present(_ status: UpdateStatus) {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        switch status {
        case .updateAvailable(_, let latest):
            alert.messageText = L10n.text("发现新版本 %@", latest.tagName)
            alert.informativeText = L10n.text("当前版本 v%@。\n\n%@", currentVersion, notesSummary(latest))
            alert.addButton(withTitle: L10n.text("立即更新并重启"))
            alert.addButton(withTitle: L10n.text("查看更新内容"))
            alert.addButton(withTitle: L10n.text("查看 GitHub 项目"))
            alert.addButton(withTitle: L10n.text("稍后"))
            switch alert.runModal() {
            case .alertFirstButtonReturn: startInstall(latest)
            case .alertSecondButtonReturn: NSWorkspace.shared.open(latest.htmlURL)
            case .alertThirdButtonReturn: openGitHub()
            default: break
            }
        case .upToDate:
            alert.messageText = L10n.text("当前已是最新版本（v%@）", currentVersion)
            alert.addButton(withTitle: L10n.text("查看 GitHub Releases"))
            alert.addButton(withTitle: L10n.text("好"))
            if alert.runModal() == .alertFirstButtonReturn { openReleases() }
        }
    }

    private static func startInstall(_ release: ReleaseInfo) {
        Task { @MainActor in
            do {
                try await installUpdateAndRelaunch(release)
            } catch {
                presentFailure(error, title: L10n.text("更新失败"))
            }
        }
    }

    private static func presentFailure(_ error: Error, title: String = L10n.text("检查更新失败")) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L10n.text("前往 GitHub Releases"))
        alert.addButton(withTitle: L10n.text("好"))
        if alert.runModal() == .alertFirstButtonReturn { openReleases() }
    }

    /// 更新说明只取开头一段纯文本，不渲染 Markdown。
    static func notesSummary(_ release: ReleaseInfo) -> String {
        let notes = release.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !notes.isEmpty else { return release.name }
        return notes.count > notesLimit ? String(notes.prefix(notesLimit - 1)) + "…" : notes
    }

    // MARK: - 下载、校验、替换并重启

    #if arch(arm64)
    static let currentArch = "arm64"
    #else
    static let currentArch = "x86_64"
    #endif

    private static var isInstalling = false

    /// 下载当前架构的 zip → 核对 SHA-256 → 解压 → 核对 App 身份和版本 → 验签 → 替换正在运行的 .app → 重新打开并退出（见 `UpdateInstaller`）。
    /// 只在管理器进程里调用（直连 GitHub，和「检查更新」一样）。没有可用的 zip，或当前不是从 .app 运行时，退回打开 Release 页面。
    /// 没有 `.sha256` 资产或校验不通过一律抛错，不会安装。
    static func installUpdateAndRelaunch(_ release: ReleaseInfo, onProgress: ((String) -> Void)? = nil) async throws {
        let target = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard target.pathExtension == "app", let zipAsset = release.preferredZipAsset(arch: currentArch) else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }
        // 横幅和「检查更新…」是两个入口，同时安装会互相替换。
        guard !isInstalling else { return }
        isInstalling = true
        defer { isInstalling = false }

        let session = UpdateChecker.makeSession()
        defer { session.finishTasksAndInvalidate() }
        let installer = UpdateInstaller(
            target: target,
            runningVersion: currentVersion,
            download: { try await download($0, session: session) },
            runningEnvironments: { runningEnvironmentCount(appURL: target) }
        )
        try await installer.install(release, zip: zipAsset, onProgress: onProgress) { app in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.activates = true
            if let home = ProcessInfo.processInfo.environment["SAFARIER_HOME"], !home.isEmpty {
                configuration.environment = ["SAFARIER_HOME": home]
            }
            // 先释放单实例锁再启动新版，避免新版启动时撞到旧进程持有的 manager.lock。
            try await ManagerGUI.withLockReleasedForRelaunch(workspace: ManagerApp.workspace) {
                // Returns once macOS has started the process, and throws when it could not.
                _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            }
        }
        NSApp.terminate(nil)
    }

    /// 从这个 .app 启动的其它进程，加上当前工作目录里持有环境锁的 Runner；取两者中较大的数。
    private static func runningEnvironmentCount(appURL: URL) -> Int {
        let processes = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != getpid() && !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().path == appURL.path
        }
        return max(processes.count, ManagerApp.workspace?.runningProfileIDs().count ?? 0)
    }

    private static func download(_ url: URL, session: URLSession) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("Safarier/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw UpdateInstaller.InstallError.downloadFailed(http.statusCode) }
        return data
    }
}

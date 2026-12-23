import AppKit
import SafarierCore
import SafarierWebKit

/// Questions a running userscript raises, shown as a sheet on the tab it runs in.
@MainActor
enum UserScriptPrompts {
    static func askToConnect(
        _ request: UserScriptConnectRequest,
        profileName: String,
        in tab: BrowserWindowController,
        answer: @escaping @MainActor (UserScriptConnectAnswer) -> Void
    ) {
        let (alert, answers) = connectAlert(request, profileName: profileName)
        tab.presentPermissionQuestion(alert) { response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            answer(answers.indices.contains(index) ? answers[index] : .dismissed)
        }
    }

    /// The alert and what each of its buttons means, in the same order.
    static func connectAlert(_ request: UserScriptConnectRequest, profileName: String) -> (NSAlert, [UserScriptConnectAnswer]) {
        let alert = NSAlert()
        alert.messageText = L10n.text("允许油猴脚本「%@」访问「%@」吗？", request.scriptName, request.host)
        var lines = [
            request.isLocal
                ? L10n.text("这是本机或局域网里的地址。允许后，脚本可以从环境「%@」向它发送请求并读取回应。", profileName)
                : L10n.text("脚本没有在 @connect 里声明这个网站。允许后，脚本可以从环境「%@」向它发送请求并读取回应。", profileName),
        ]
        if let page = request.pageHost { lines.append(L10n.text("当前网页：%@", page)) }
        alert.informativeText = lines.joined(separator: "\n")
        var choices: [(String, UserScriptConnectAnswer)] = [
            (L10n.text("允许一次"), .allowOnce),
            (L10n.text("始终允许"), .allowAlways),
        ]
        if request.offersAllHosts { choices.append((L10n.text("始终允许所有网站"), .allowAllHosts)) }
        choices.append((L10n.text("拒绝"), .deny))
        add(choices.map { ($0.0, $0.1 == .deny) }, to: alert)
        return (alert, choices.map(\.1))
    }

    enum InstallAnswer: Equatable {
        case thisEnvironment
        case allEnvironments
        case cancel
    }

    /// Asks before a script from a link is installed. The last button shows the source instead.
    static func installAlert(_ candidate: UserScriptCandidate, profileName: String, enabledCount: Int) -> (NSAlert, [InstallAnswer]) {
        let metadata = candidate.metadata
        let alert = NSAlert()
        alert.messageText = L10n.text("安装油猴脚本「%@」%@？", metadata.name, metadata.version)
        var lines: [String] = []
        if let old = candidate.replaces {
            lines.append(L10n.text("会替换已安装的「%@」%@（在 %lld 个环境启用），并沿用它保存的数据和网站权限。", old.name, old.version, enabledCount))
        }
        lines.append(L10n.text("来源：%@", UserScriptRuntime.sanitizedURLForLog(candidate.url)))
        lines += list(L10n.text("运行网页："), metadata.matches + metadata.includes)
        lines += list(L10n.text("权限："), metadata.grants)
        lines += list(L10n.text("可以访问的网站："), metadata.connects)
        lines += list(L10n.text("加载的外部代码："), metadata.requires)
        lines += list(L10n.text("下载文件的网站："), candidate.fileHosts, limit: 30)
        lines.append(L10n.text("油猴脚本可以读取和修改它运行的网页。只安装你信任的脚本。"))
        alert.informativeText = lines.joined(separator: "\n")
        let choices: [(String, InstallAnswer)] = [
            (L10n.text("安装到「%@」", profileName), .thisEnvironment),
            (L10n.text("安装到所有环境"), .allEnvironments),
            (L10n.text("显示源代码"), .cancel),
        ]
        add(choices.map { ($0.0, $0.1 == .cancel) }, to: alert)
        return (alert, choices.map(\.1))
    }

    /// Asks before an update is applied and shows what it changes about what the script may do.
    static func updateAlert(_ candidate: UserScriptCandidate) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L10n.text("更新油猴脚本「%@」？", candidate.replaces?.name ?? candidate.metadata.name)
        var lines = [L10n.text("版本：%@ → %@", candidate.replaces?.version ?? "-", candidate.metadata.version)]
        lines.append(L10n.text("来源：%@", UserScriptRuntime.sanitizedURLForLog(candidate.url)))
        if let changes = candidate.changes, !changes.isEmpty {
            for (title, change) in [
                (L10n.text("运行网页："), changes.pages), (L10n.text("排除网页："), changes.exclusions), (L10n.text("权限："), changes.grants),
                (L10n.text("可以访问的网站："), changes.connects), (L10n.text("加载的外部代码："), changes.requires),
                (L10n.text("加载的其他文件："), changes.resources),
            ] {
                lines += list(title, change.added.map { "+ \($0)" } + change.removed.map { "− \($0)" })
            }
        } else {
            lines.append(L10n.text("权限和运行网页没有变化。"))
        }
        lines += list(L10n.text("下载文件的网站："), candidate.fileHosts, limit: 30)
        alert.informativeText = lines.joined(separator: "\n")
        add([(L10n.text("更新"), false), (L10n.text("取消"), true)], to: alert)
        return alert
    }

    /// A sheet can appear while the user types into the page: Return must not agree to anything.
    private static func add(_ buttons: [(title: String, isCancel: Bool)], to alert: NSAlert) {
        for (title, isCancel) in buttons {
            alert.addButton(withTitle: title).keyEquivalent = isCancel ? "\u{1b}" : ""
        }
    }

    /// A header can hold hundreds of lines; the count says what is not shown.
    private static func list(_ title: String, _ values: [String], limit: Int = 6) -> [String] {
        guard !values.isEmpty else { return [] }
        var text = values.prefix(limit).map { String($0.prefix(120)) }.joined(separator: ", ")
        if values.count > limit { text += L10n.text("，另有 %lld 项", values.count - limit) }
        return [title + text]
    }
}

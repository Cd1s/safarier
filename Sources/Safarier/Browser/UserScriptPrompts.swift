import AppKit
import SafarierCore
import SafarierWebKit

/// Questions a running userscript raises, shown as a sheet on the tab it runs in.
@MainActor
enum UserScriptPrompts {
    static func askToConnect(
        _ request: UserScriptConnectRequest,
        profileName: String,
        in window: NSWindow,
        answer: @escaping @MainActor (UserScriptConnectAnswer) -> Void
    ) {
        let (alert, answers) = connectAlert(request, profileName: profileName)
        alert.beginSheetModal(for: window) { response in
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
        for (title, choice) in choices {
            let button = alert.addButton(withTitle: title)
            // The sheet can appear while the user types into the page: Return must not grant anything.
            button.keyEquivalent = choice == .deny ? "\u{1b}" : ""
        }
        return (alert, choices.map(\.1))
    }
}

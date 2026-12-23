import AppKit
import SafarierCore
import SafarierWebKit

/// Installing and enabling extensions from a browser window. Every way to turn an extension on here goes through
/// `confirmEnabling`, which lists the permissions first and records exactly the list it showed.
extension BrowserWindowController {
    /// Installs a copy, then asks whether to enable it in this environment. Declining leaves it installed but off.
    func installExtension(from url: URL) {
        do {
            let record = try session.workspace.importExtension(from: url)
            session.onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: session.workspace.root))
            session.refreshOpenUserScriptsPopovers()
            // Let the open panel or menu that started this close before another sheet appears.
            DispatchQueue.main.async { self.confirmEnabling(record) }
        } catch {
            presentExtensionMessage(L10n.text("扩展加载失败：%@", DisplayText.describe(error)))
        }
    }

    /// Lists what the extension will get here and enables it only if the user agrees. `report` receives the outcome;
    /// without it the outcome is shown in an alert.
    func confirmEnabling(_ record: SafarierExtensionRecord, report: (@MainActor (String) -> Void)? = nil) {
        let report: @MainActor (String) -> Void = report ?? { [weak self] text in self?.presentExtensionMessage(text) }
        let summary: ExtensionPermissionSummary
        do {
            summary = try session.workspace.extensionPermissions(for: record)
        } catch {
            report(L10n.text("启用「%@」失败：%@", record.name, DisplayText.describe(error)))
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("在「%@」启用「%@」？", session.profile.name, record.name)
        alert.informativeText = (ExtensionConsentText.lines(summary, ephemeral: session.isPrivate) + [L10n.text("扩展数据只保存在这个环境里。")])
            .joined(separator: "\n")
        alert.addButton(withTitle: L10n.text("启用"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            Task { @MainActor in await self.enable(record, consentedTo: summary, report: report) }
        }
    }

    private func enable(_ record: SafarierExtensionRecord, consentedTo summary: ExtensionPermissionSummary, report: @MainActor (String) -> Void) async {
        do {
            try session.workspace.enableExtension(record.id, for: session.profile.id, consentedTo: summary)
        } catch {
            report(L10n.text("启用「%@」失败：%@", record.name, DisplayText.describe(error)))
            return
        }
        session.onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: session.workspace.root))
        guard let runtime = session.extensionRuntime else {
            session.refreshOpenUserScriptsPopovers()
            report(L10n.text("已启用扩展「%@」，重启环境后生效。", record.name))
            return
        }
        let state = await runtime.load(record)
        session.refreshOpenUserScriptsPopovers()
        switch state {
        case .loaded: report(L10n.text("已启用并加载扩展「%@」。", record.name))
        case .failed(let reason): report(L10n.text("扩展「%@」加载失败：%@", record.name, reason))
        case .pending: break        // turned off again while it was loading
        }
    }
}

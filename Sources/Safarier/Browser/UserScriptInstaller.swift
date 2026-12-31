import AppKit
import SafarierCore
import SafarierWebKit
import WebKit

/// Installing userscripts from a link and updating installed ones, in the tab's own environment.
extension BrowserWindowController {
    /// Called for the answer to a top-level navigation. `true`: a script is offered for installation, do not show it.
    func offersUserScript(for response: URLResponse) -> Bool {
        guard session.userScriptRuntime != nil, let url = response.url, UserScriptRuntime.isUserScript(response) else { return false }
        if userScriptSourceToShow == url {
            userScriptSourceToShow = nil
            return false
        }
        // A page may navigate again and again; one question at a time.
        guard !isOfferingUserScript else { return true }
        isOfferingUserScript = true
        Task { @MainActor [weak self] in await self?.offerUserScript(at: url) }
        return true
    }

    private func offerUserScript(at url: URL) async {
        guard let runtime = session.userScriptRuntime else { return }
        defer { isOfferingUserScript = false }
        let candidate: UserScriptCandidate
        do {
            // WebKit already loaded this address, so the local network rules let the navigation through.
            candidate = try await runtime.fetchUserScript(from: url, allowingLocal: UserScriptOrigin(url))
        } catch {
            // Not a userscript, or it cannot be read: then it is an ordinary file.
            return showUserScriptSource(url)
        }
        let enabled = candidate.replaces.map { session.workspace.affectedProfileIDs(for: $0).count } ?? 0
        let (alert, answers) = UserScriptPrompts.installAlert(candidate, profileName: session.profile.name, enabledCount: enabled)
        let response = await alert.beginSheetModal(for: window)
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let answer = answers.indices.contains(index) ? answers[index] : .cancel
        guard answer != .cancel else { return showUserScriptSource(url) }
        do {
            let result = try session.workspace.importUserScript(code: candidate.code, sourceURL: candidate.url, replacing: candidate.replaces?.id)
            try finishUserScriptImport(result, enable: answer)
            presentUserScriptMessage(L10n.text("已加载油猴脚本：%@ %@（刷新网页后生效）", result.record.name, result.record.version))
        } catch {
            presentUserScriptMessage(L10n.text("油猴脚本加载失败：%@", error.localizedDescription))
        }
    }

    private func showUserScriptSource(_ url: URL) {
        guard session.openControllers.contains(where: { $0 === self }) else { return }
        userScriptSourceToShow = url
        // The user opened a local address themselves, or the first navigation would have been refused.
        load(url, initiator: LocalNetworkGuard.isLocal(url) ? .browser : .content(source: nil))
    }

    /// Enables an imported script and reloads it wherever it already runs.
    func finishUserScriptImport(_ result: UserScriptImportResult, enable: UserScriptPrompts.InstallAnswer) throws {
        let workspace = session.workspace, own = session.profile.id
        var affected = result.affectedProfileIDs
        switch enable {
        case .thisEnvironment:
            try workspace.enableUserScript(result.record.id, for: own)
        case .allEnvironments:
            try workspace.setUserScriptGlobal(result.record.id, enabled: true)
            affected.formUnion(workspace.affectedProfileIDs(for: try workspace.resolveUserScript(result.record.id.uuidString)))
        case .cancel:
            break
        }
        _ = session.reloadUserScripts()
        session.onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
        let others = affected.filter { $0 != own }
        guard !others.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            for id in others where workspace.isRunning(id) {
                _ = try? AgentIPCClient.send(AgentRequest(action: .reloadScripts), to: workspace.agentSocketURL(for: id), timeout: 3)
            }
        }
    }

    /// Looks for new versions of this environment's scripts, asks about each, and returns what happened in one line.
    func checkForUserScriptUpdates() async -> String {
        guard let runtime = session.userScriptRuntime else { return L10n.text("没有可更新的脚本。") }
        let records = (try? session.workspace.enabledUserScripts(for: session.profile.id)) ?? []
        var updated: [String] = [], failed: [String] = []
        for record in records {
            do {
                guard let candidate = try await runtime.availableUpdate(for: record) else { continue }
                guard await UserScriptPrompts.updateAlert(candidate).beginSheetModal(for: window) == .alertFirstButtonReturn else { continue }
                let result = try session.workspace.importUserScript(
                    code: candidate.code, sourceURL: record.sourceURL.flatMap { URL(string: $0) } ?? candidate.url, replacing: record.id
                )
                try finishUserScriptImport(result, enable: .cancel)
                updated.append("\(result.record.name) \(result.record.version)")
            } catch {
                failed.append("\(record.name)：\(error.localizedDescription)")
            }
        }
        var lines: [String] = []
        if !updated.isEmpty { lines.append(L10n.text("已更新：%@（刷新网页后生效）", updated.joined(separator: ", "))) }
        if !failed.isEmpty { lines.append(L10n.text("更新失败：%@", failed.joined(separator: "; "))) }
        return lines.isEmpty ? L10n.text("没有可更新的脚本。") : lines.joined(separator: "\n")
    }

    func presentUserScriptMessage(_ text: String) {
        let alert = NSAlert()
        alert.messageText = L10n.text("Safarier 油猴脚本")
        alert.informativeText = text
        alert.addButton(withTitle: L10n.text("好"))
        alert.beginSheetModal(for: window)
    }

    /// 菜单「加载油猴脚本…」：打开本地 `.user.js` 并安装到当前环境（链接导航来的脚本走 `offersUserScript` 这条路）。
    @objc func loadUserScript(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = L10n.text("加载油猴脚本")
        panel.message = L10n.text("选择包含 ==UserScript== 元数据的 .user.js 脚本文件")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                let result = try self.session.workspace.importUserScriptWithReport(from: url)
                try self.finishUserScriptImport(result, enable: .thisEnvironment)
                self.presentUserScriptMessage(
                    L10n.text("已加载油猴脚本：%@ %@（刷新网页后生效）", result.record.name, result.record.version)
                )
            } catch {
                self.presentUserScriptMessage(L10n.text("油猴脚本加载失败：%@", error.localizedDescription))
            }
        }
    }

    /// 菜单「管理油猴脚本…」：fork 没有浏览器内脚本弹窗，脚本管理在环境管理器里。
    @objc func manageUserScripts(_ sender: Any?) {
        session.openManager(sender)
    }
}

import AppKit
import SafarierCore
import SafarierWebKit
import WebKit

/// What userscripts ask the browser to do for them.
extension BrowserSession {
    /// A userscript acts for the page it runs in, not for the user: the local network rules judge that page.
    func openTab(for request: UserScriptTabRequest) -> WKWebView? {
        if blocksLocalNetwork, !LocalNetworkGuard.allowsTopLevelNavigation(to: request.url, from: request.source, browserInitiated: false, revisitsHistory: false) {
            FileHandle.standardError.write(Data(LocalNetworkGuard.blockedNavigationLog.utf8))
            return nil
        }
        guard let own = openControllers.first(where: { $0.webView === request.webView }) ?? frontmostController else { return nil }
        let windows = own.window.tabGroup?.windows ?? [own.window]
        func controller(_ window: NSWindow?) -> BrowserWindowController? { openControllers.first { $0.window === window } }
        let neighbor: BrowserWindowController?
        switch request.position {
        case .afterCurrent: neighbor = own
        case .end: neighbor = controller(windows.last)
        // The first place would need the tab before it; the second is the closest there is.
        case .index(let index): neighbor = controller(windows[min(max(index - 1, 0), windows.count - 1)])
        }
        // The script's tab may be in the background itself: opening another one there must not switch to it.
        let selected = controller(own.window.tabGroup?.selectedWindow) ?? own
        let opened = openTab(in: selected, url: request.url, background: !request.isActive, initiator: .content(source: request.source), after: neighbor ?? own)
        if request.returnsToParent { opened.userScriptParent = own }
        return opened.webView
    }

    /// `GM_download` uses the tab's own view, so the file comes through the environment's proxy and with its cookies.
    func startDownload(for file: UserScriptDownload, onEvent: @escaping @MainActor (UserScriptDownloadEvent) -> Void) -> (@MainActor () -> Void)? {
        guard let host = openControllers.first(where: { $0.webView === file.webView }) else { return nil }
        let state = UserScriptDownloadState()
        host.webView.startDownload(using: file.request) { [weak self, weak host] download in
            guard let self, !state.isCancelled else { return download.cancel(nil) }
            state.download = download
            self.downloads.track(download, options: DownloadsController.Options(
                name: file.name, window: file.asksForLocation ? host?.window : nil, allowsRedirect: file.allowsRedirect, onEvent: onEvent
            ), from: host)
        }
        return { [weak self] in
            state.isCancelled = true
            if let download = state.download { self?.downloads.cancel(download) }
        }
    }
}

@MainActor
private final class UserScriptDownloadState {
    var isCancelled = false
    var download: WKDownload?
}

/// Installing userscripts from a link and updating installed ones, in the tab's own environment.
extension BrowserWindowController {
    /// Called before this tab goes away. Without this, AppKit selects the tab next to it.
    func returnToUserScriptParent() {
        guard let parent = userScriptParent, window.tabGroup?.selectedWindow === window || window.isKeyWindow else { return }
        DispatchQueue.main.async { [weak parent] in
            guard let parent, parent.session.openControllers.contains(where: { $0 === parent }) else { return }
            parent.window.tabGroup?.selectedWindow = parent.window
        }
    }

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
        // Closed while the file was on its way.
        guard session.openControllers.contains(where: { $0 === self }) else { return }
        let response = await self.answer(to: alert)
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
                // Closing the window ends the question; the next one would open it again.
                guard session.openControllers.contains(where: { $0 === self }) else { break }
                guard await answer(to: UserScriptPrompts.updateAlert(candidate)) == .alertFirstButtonReturn else { continue }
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
}

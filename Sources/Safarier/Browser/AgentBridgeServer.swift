import AppKit
import Darwin
import Foundation
import WebKit
import SafarierCore
import SafarierWebKit

/// 每个运行中的 `BrowserSession` 持有的本地 Unix Domain Socket 自动化桥接服务端。
/// 所有页面脚本均在 `WKContentWorld.defaultClient` 隔离世界中执行，不污染网页自身的 `window` 全局对象。
@MainActor
final class AgentBridgeServer {
    unowned let session: BrowserSession
    let socketURL: URL
    private let bindPath: String
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let tabs = NSMapTable<BrowserWindowController, AgentTab>.weakToStrongObjects()
    /// Downloads whose end a wait has already told the agent.
    private var reportedDownloads: Set<Int> = []
    /// Commands that are being worked on.
    private(set) var openRequests = 0
    private let acceptQueue = DispatchQueue(label: "safarier.agent.accept", qos: .userInitiated)

    init(session: BrowserSession, socketURL: URL) {
        self.session = session
        self.socketURL = socketURL
        self.bindPath = AgentSocketPath.bindablePath(for: socketURL)
    }

    func start() throws {
        guard listenFD < 0 else { return }
        let directory = socketURL.deletingLastPathComponent()
        try PrivateFile.createDirectory(at: directory)

        unlink(socketURL.path)
        if bindPath != socketURL.path {
            unlink(bindPath)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentIPCError.socketCreationFailed(errno) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        do {
            try AgentSocketPath.fillAddress(bindPath, into: &addr)
        } catch {
            close(fd)
            throw error
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            throw AgentIPCError.socketCreationFailed(code)
        }
        _ = chmod(bindPath, mode_t(0o600))
        if bindPath != socketURL.path {
            try? FileManager.default.createSymbolicLink(atPath: socketURL.path, withDestinationPath: bindPath)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(bindPath)
            unlink(socketURL.path)
            throw AgentIPCError.socketCreationFailed(code)
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        listenFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections(listenFD: fd)
        }
        source.setCancelHandler {
            close(fd)
        }
        acceptSource = source
        source.resume()
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        unlink(socketURL.path)
        if bindPath != socketURL.path {
            unlink(bindPath)
        }
    }

    nonisolated private func acceptPendingConnections(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &len)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                break
            }
            // Darwin accepts inherit O_NONBLOCK; reads must wait for the client's first bytes.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(clientFD, &uid, &gid) == 0, uid == geteuid() else {
                close(clientFD)
                continue
            }
            handleClientConnection(clientFD)
        }
    }

    nonisolated private func handleClientConnection(_ clientFD: Int32) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = Darwin.read(clientFD, &buffer, buffer.count)
                if count > 0 {
                    guard data.count + count <= AgentWireIO.maximumMessageBytes else {
                        Self.writeResponse(AgentResponse(ok: false, error: "Agent request exceeds 8 MiB"), to: clientFD)
                        close(clientFD)
                        return
                    }
                    data.append(buffer, count: count)
                    if buffer[0..<count].contains(0x0A) { break }
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            if let newline = data.firstIndex(of: 0x0A) {
                data = data.prefix(upTo: newline)
            }

            let request: AgentRequest
            do {
                request = try JSONDecoder().decode(AgentRequest.self, from: data)
            } catch {
                let message = AgentRequest.unknownAction(in: data).map {
                    "Unknown action \($0): this environment runs an older Safarier than the command. Restart the environment."
                } ?? L10n.text("请求格式无效：%@", String(describing: error))
                Self.writeResponse(AgentResponse(ok: false, error: message), to: clientFD)
                close(clientFD)
                return
            }

            Task { @MainActor [weak self] in
                let response: AgentResponse
                if let self {
                    let work = Task { @MainActor in await self.handle(request) }
                    // Nobody reads the answer of a command that was interrupted, so it need not go on.
                    let watch = Task { @MainActor in
                        while (try? await Task.sleep(nanoseconds: 250_000_000)) != nil, !Task.isCancelled {
                            if Self.hasHungUp(clientFD) { return work.cancel() }
                        }
                    }
                    response = await work.value
                    watch.cancel()
                } else {
                    response = AgentResponse(ok: false, error: L10n.text("会话已关闭"))
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    Self.writeResponse(response, to: clientFD)
                    close(clientFD)
                }
            }
        }
    }

    /// The client ends its request with a half-close, which is not a hang-up.
    nonisolated private static func hasHungUp(_ fd: Int32) -> Bool {
        var entry = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return poll(&entry, 1, 0) > 0 && entry.revents & Int16(POLLHUP) != 0
    }

    nonisolated private static func writeResponse(_ response: AgentResponse, to fd: Int32) {
        guard var bytes = try? JSONEncoder().encode(response) else { return }
        bytes.append(0x0A)
        try? AgentWireIO.writeAll(bytes, to: fd)
    }

    // MARK: - 请求分发

    func handle(_ request: AgentRequest) async -> AgentResponse {
        openRequests += 1
        defer { openRequests -= 1 }
        let work = Task { @MainActor in await self.perform(request) }
        let clock = Task { @MainActor () -> Bool in
            guard let limit = request.timeLimit, (try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))) != nil else { return false }
            work.cancel()
            return true
        }
        var response = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        clock.cancel()
        if await clock.value, !response.ok, let limit = request.timeLimit {
            response.error = "The command did not end within \(String(format: "%g", limit)) seconds and was given up. "
                + "A script it started may still run in the page; look at the page before you go on"
        }
        if response.dialog == nil, let controller = try? existingController(tab: request.tab) {
            response.dialog = controller.pageQuestions.first?.agentDialog
        }
        return response
    }

    private func perform(_ request: AgentRequest) async -> AgentResponse {
        do {
            switch request.action {
            case .status, .tabs:
                return makeTabsResponse()
            case .open:
                return try await handleOpen(request)
            case .snapshot:
                let controller = try await resolveLoadedController(tab: request.tab)
                let snapshot = try await page(of: controller).snapshot(limit: request.limit)
                return AgentResponse(
                    ok: true,
                    profileID: session.profile.id.uuidString,
                    profileName: session.profile.name,
                    tabs: collectTabInfos(),
                    snapshot: snapshot
                )
            case .click:
                guard let target = request.target, !target.isEmpty else {
                    return AgentResponse(ok: false, error: L10n.text("click 缺少目标选择器或引用号（如 e1）"))
                }
                let controller = try await resolveLoadedController(tab: request.tab)
                let page = self.page(of: controller)
                let place = try await page.actionPlace(target, frame: request.frame)
                return try await act(page, "safarier.click(target)", ["target": target], in: place.frame, done: "clicked \(place.label)")
            case .fill:
                guard let target = request.target, !target.isEmpty else {
                    return AgentResponse(ok: false, error: L10n.text("fill 缺少目标选择器或引用号（如 e1）"))
                }
                let value = request.value ?? ""
                let controller = try await resolveLoadedController(tab: request.tab)
                let page = self.page(of: controller)
                let place = try await page.actionPlace(target, frame: request.frame)
                return try await act(page, "safarier.fill(target, value)", ["target": target, "value": value], in: place.frame, done: "filled \(place.label)")
            case .wait:
                guard let condition = AgentWaitCondition(rawValue: request.condition ?? "visible") else {
                    throw AgentPageError("Unknown condition \(request.condition ?? "")")
                }
                let controller = try await resolveLoadedController(tab: request.tab)
                let found = try await page(of: controller).wait(
                    for: condition, request.target ?? "", frame: request.frame, milliseconds: request.timeoutMs ?? 10000
                )
                return AgentResponse(ok: true, evalResultJSON: found)
            case .type:
                guard let target = request.target, !target.isEmpty else {
                    return AgentResponse(ok: false, error: "Missing target")
                }
                let controller = try await resolveLoadedController(tab: request.tab)
                let page = self.page(of: controller)
                let place = try await page.actionPlace(target, frame: request.frame)
                let summary = try await page.helper(
                    "safarier.type(target, value, delay)",
                    ["target": target, "value": request.value ?? "", "delay": request.delayMs ?? 30], in: place.frame
                )
                return AgentResponse(ok: true, evalResultJSON: summary)
            case .clickXY:
                let controller = try await resolveLoadedController(tab: request.tab)
                if let question = controller.pageQuestions.first {
                    throw AgentDialogError(dialog: question.agentDialog, openedByScript: false)
                }
                try await clickAtViewportPoint(request, in: controller.webView)
                // The event reaches the page later; a dialog it opens belongs in this answer.
                try? await Task.sleep(nanoseconds: 80_000_000)
                let opened = controller.pageQuestions.first.map { "; the page opened a dialog: \($0.agentDialog.summary)" } ?? ""
                return AgentResponse(ok: true, message: "clicked viewport coordinates" + opened)
            case .upload:
                guard let target = request.target, !target.isEmpty else { throw AgentPageError("Missing target") }
                let controller = try await resolveLoadedController(tab: request.tab)
                let page = self.page(of: controller)
                let place = try await page.actionPlace(target, frame: request.frame)
                let upload = try AgentUpload(paths: request.files ?? [], frame: place.frame)
                guard controller.agentUpload == nil else { throw AgentPageError("Another upload is waiting in this tab") }
                controller.agentUpload = upload
                defer { if controller.agentUpload === upload { controller.agentUpload = nil } }
                let summary = try await page.helper("safarier.click(target)", ["target": target], in: place.frame)
                for _ in 0..<60 where upload.outcome == nil { try await Task.sleep(nanoseconds: 50_000_000) }
                guard let outcome = upload.outcome else {
                    throw AgentPageError("\(place.label) did not open a file chooser. Use the file input itself; a snapshot lists it as <input type=\"file\"> even when it is hidden")
                }
                try outcome.get()
                return AgentResponse(
                    ok: true,
                    profileID: session.profile.id.uuidString,
                    profileName: session.profile.name,
                    message: "gave \(upload.files.map(\.lastPathComponent).joined(separator: ", ")) to \(place.label)",
                    evalResultJSON: summary
                )
            case .downloads:
                return try await handleDownloads(request)
            case .dialog:
                return try await handleDialog(request)
            case .focus:
                let controller = try resolveController(tab: request.tab)
                controller.loadDeferredIfNeeded()
                controller.window.makeKeyAndOrderFront(nil)
                controller.window.makeFirstResponder(controller.webView)
                NSApp.activate(ignoringOtherApps: true)
                return makeTabsResponse(message: "focused environment")
            case .eval, .evalPage:
                guard let script = request.script, !script.isEmpty else {
                    return AgentResponse(ok: false, error: L10n.text("eval 缺少 JavaScript 代码"))
                }
                let controller = try await resolveLoadedController(tab: request.tab)
                let pageWorld = request.action == .evalPage
                let bootstrap = pageWorld ? "" : AgentPageScript.helpers + "\nconst safarier = window.safarier;"
                let wrapped = """
                \(bootstrap)
                const __result = await (async () => {
                \(script)
                })();
                return JSON.stringify(__result === undefined ? null : __result);
                """
                let page = self.page(of: controller)
                let place = try await page.place("", frame: request.frame ?? "main")
                let jsonString = try await page.run(wrapped, in: place.frame, world: pageWorld ? .page : nil)
                return AgentResponse(
                    ok: true,
                    profileID: session.profile.id.uuidString,
                    profileName: session.profile.name,
                    evalResultJSON: jsonString
                )
            case .screenshot:
                guard let outputPath = request.outputPath, !outputPath.isEmpty else {
                    return AgentResponse(ok: false, error: L10n.text("screenshot 缺少输出路径"))
                }
                let controller = try await resolveLoadedController(tab: request.tab)
                try await takePNGScreenshot(of: page(of: controller), to: URL(fileURLWithPath: outputPath))
                return AgentResponse(
                    ok: true,
                    profileID: session.profile.id.uuidString,
                    profileName: session.profile.name,
                    message: "saved screenshot to \(outputPath)",
                    screenshotPath: outputPath
                )
            case .tabNew:
                let url = try request.url.flatMap(Self.parseURL)
                let host = session.frontmostController ?? session.openControllers.last
                let created = session.openTab(in: host, url: url, background: true)
                if url != nil {
                    await waitUntilLoaded(created)
                }
                return makeTabsResponse(message: "opened tab \(session.openControllers.count)")
            case .reloadScripts:
                let loaded = session.reloadUserScripts()
                return AgentResponse(
                    ok: true,
                    profileID: session.profile.id.uuidString,
                    profileName: session.profile.name,
                    message: "reloaded \(loaded.count) userscript(s)"
                )
            case .reloadExtensions:
                guard let report = try await session.syncExtensionsFromDisk(forceReload: true) else {
                    return AgentResponse(
                        ok: true,
                        profileID: session.profile.id.uuidString,
                        profileName: session.profile.name,
                        message: "reloaded 0/0 extension(s)"
                    )
                }
                let loadedCount = report.states.values.filter { $0 == .loaded }.count
                let summary = "synced \(loadedCount)/\(report.states.count) extension(s), unloaded \(report.unloadedIDs.count)"
                if report.superseded {
                    return AgentResponse(
                        ok: false,
                        profileID: session.profile.id.uuidString,
                        profileName: session.profile.name,
                        message: summary,
                        error: "extension sync superseded by a newer request"
                    )
                }
                if report.hasFailures {
                    var details: [String] = []
                    for id in report.unloadFailures.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                        if let reason = report.unloadFailures[id] {
                            details.append("unload \(id.uuidString): \(reason)")
                        }
                    }
                    for id in report.loadFailures.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                        if let reason = report.loadFailures[id] {
                            details.append("load \(id.uuidString): \(reason)")
                        }
                    }
                    let errorDetail = details.isEmpty ? "extension sync failed" : details.joined(separator: "; ")
                    return AgentResponse(
                        ok: false,
                        profileID: session.profile.id.uuidString,
                        profileName: session.profile.name,
                        message: summary,
                        error: errorDetail
                    )
                }
                return AgentResponse(
                    ok: true,
                    profileID: session.profile.id.uuidString,
                    profileName: session.profile.name,
                    message: summary
                )
            case .tabClose:
                let controller = try resolveController(tab: request.tab)
                controller.window.close()
                return makeTabsResponse(message: "closed tab")
            }
        } catch {
            return AgentResponse(
                ok: false,
                profileID: session.profile.id.uuidString,
                profileName: session.profile.name,
                error: error.localizedDescription
            )
        }
    }

    private func page(of controller: BrowserWindowController) -> AgentPage {
        let tab = tabs.object(forKey: controller) ?? AgentTab(webView: controller.webView)
        tabs.setObject(tab, forKey: controller)
        return AgentPage(controller: controller, tab: tab)
    }

    /// `alert` and its like stop the script inside the click or the input event: the action itself is done then.
    private func act(_ page: AgentPage, _ expression: String, _ arguments: [String: Any], in frame: WebPageFrame?, done: String) async throws -> AgentResponse {
        var response = AgentResponse(ok: true, profileID: session.profile.id.uuidString, profileName: session.profile.name, message: done)
        do {
            response.evalResultJSON = try await page.helper(expression, arguments, in: frame)
        } catch let error as AgentDialogError where error.openedByScript {
            response.message = "\(done); the page opened a dialog: \(error.dialog.summary)"
            response.dialog = error.dialog
        } catch is AgentPageReplacedError {
            response.message = "\(done); the tab went to another page"
        }
        return response
    }

    private func handleDownloads(_ request: AgentRequest) async throws -> AgentResponse {
        // Held as an object: its number changes when a tab before it closes.
        let tab = try request.tab.map { try existingController(tab: $0) }
        /// With a tab only what began there, otherwise everything in the environment.
        func all() -> [AgentDownload] {
            let open = session.openControllers
            return session.downloads.items.reversed().filter { tab == nil || $0.tab === tab }.map { item in
                item.agentDownload(tab: open.firstIndex { $0 === item.tab }.map { $0 + 1 })
            }
        }
        func response(_ downloads: [AgentDownload]) -> AgentResponse {
            AgentResponse(ok: true, profileID: session.profile.id.uuidString, profileName: session.profile.name, downloads: downloads)
        }
        if let number = request.download, !all().contains(where: { $0.number == number }) {
            throw AgentPageError("There is no download \(number)" + (request.tab.map { " in tab \($0)" } ?? ""))
        }
        guard request.waits == true else {
            return response(all().filter { request.download == nil || $0.number == request.download })
        }
        let limit = request.timeoutMs ?? 60000
        guard limit.isFinite, (0...600_000).contains(limit) else {
            throw AgentPageError("The time limit must be between 0 and 600000 milliseconds")
        }
        let deadline = Date().addingTimeInterval(limit / 1000)
        while true {
            // Without a number: whatever ends first, also if that was before the agent began to wait.
            let ended = all().first { item in
                guard item.state != .running else { return false }
                if let number = request.download { return item.number == number }
                return !reportedDownloads.contains(item.number)
            }
            if let ended {
                reportedDownloads.insert(ended.number)
                var result = response([ended])
                if ended.state == .failed {
                    result.ok = false
                    result.error = "The download failed: \(ended.summary)"
                }
                return result
            }
            if Date() >= deadline { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let running = all().filter { $0.state == .running }
        throw AgentPageError("No download ended within \(Int(limit)) ms" + (request.tab.map { " in tab \($0)" } ?? "") + ". "
            + (running.isEmpty ? "None is running" : "Still running: " + running.map(\.summary).joined(separator: "; ")))
    }

    private func handleDialog(_ request: AgentRequest) async throws -> AgentResponse {
        let controller: BrowserWindowController
        if request.tab == nil, let waiting = session.openControllers.first(where: { !$0.pageQuestions.isEmpty }), session.frontmostController?.pageQuestions.isEmpty != false {
            controller = waiting
        } else {
            controller = try existingController(tab: request.tab)
        }
        guard let question = controller.pageQuestions.first else {
            guard request.answer == nil else { throw AgentPageError("No dialog is open") }
            return AgentResponse(ok: true, message: "no dialog is open")
        }
        let dialog = question.agentDialog
        guard let answer = request.answer else {
            return AgentResponse(ok: true, message: dialog.summary, dialog: dialog)
        }
        guard answer == "accept" || answer == "dismiss" else { throw AgentPageError("The answer must be accept or dismiss") }
        if answer == "accept", question.kind.needsPerson {
            throw AgentPageError("Only the person at the computer can accept this: \(dialog.summary)")
        }
        if request.value != nil, answer != "accept" || question.kind != .prompt {
            throw AgentPageError("Text can only be given to accept a prompt")
        }
        question.answer(answer == "accept", request.value)
        for _ in 0..<60 where controller.pageQuestions.contains(where: { $0 === question }) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !controller.pageQuestions.contains(where: { $0 === question }) else { throw AgentPageError("The dialog did not close") }
        // A page often asks the next question right away.
        try await Task.sleep(nanoseconds: 80_000_000)
        let next = controller.pageQuestions.first?.agentDialog
        return AgentResponse(ok: true, message: "\(answer)ed \(dialog.kind)" + (next.map { "; the next dialog is \($0.summary)" } ?? ""), dialog: next)
    }

    private func makeTabsResponse(message: String? = nil) -> AgentResponse {
        AgentResponse(
            ok: true,
            profileID: session.profile.id.uuidString,
            profileName: session.profile.name,
            message: message,
            tabs: collectTabInfos(),
            protocolVersion: AgentRequest.currentProtocol
        )
    }

    private func collectTabInfos() -> [AgentTabInfo] {
        let active = session.frontmostController
        return session.openControllers.enumerated().map { idx, controller in
            let title = controller.webView.title?.isEmpty == false ? controller.webView.title! : controller.window.title
            let displayURL = controller.displayURL ?? controller.webView.url
            let candidate = (controller.requestedURL?.scheme?.lowercased() == "about" && displayURL?.scheme?.lowercased() == "about")
                ? controller.requestedURL
                : displayURL
            let url = candidate?.absoluteString ?? "about:blank"
            return AgentTabInfo(index: idx + 1, title: title, url: url, isActive: controller === active, dialog: controller.pageQuestions.first?.agentDialog)
        }
    }

    private func resolveController(tab: Int?) throws -> BrowserWindowController {
        if session.openControllers.isEmpty {
            _ = session.openWindow(url: nil, background: true)
        }
        return try existingController(tab: tab)
    }

    private func existingController(tab: Int?) throws -> BrowserWindowController {
        if let tab {
            let zeroBased = tab - 1
            guard session.openControllers.indices.contains(zeroBased) else {
                throw NSError(domain: "SafarierAgent", code: 404, userInfo: [NSLocalizedDescriptionKey: L10n.text("找不到标签页 #%lld（当前共 %lld 个标签页）", tab, session.openControllers.count)])
            }
            return session.openControllers[zeroBased]
        }
        if let frontmost = session.frontmostController {
            return frontmost
        }
        guard let last = session.openControllers.last else {
            throw NSError(domain: "SafarierAgent", code: 404, userInfo: [NSLocalizedDescriptionKey: L10n.text("当前环境没有打开的标签页")])
        }
        return last
    }

    /// 访问页面内容前，先唤醒整窗恢复留下的惰性后台标签并等待加载完成。
    private func resolveLoadedController(tab: Int?) async throws -> BrowserWindowController {
        let controller = try resolveController(tab: tab)
        if controller.loadDeferredIfNeeded() {
            await waitUntilLoaded(controller)
        }
        return controller
    }

    private func handleOpen(_ request: AgentRequest) async throws -> AgentResponse {
        let parsedURL = try request.url.flatMap(Self.parseURL)
        let targetController: BrowserWindowController
        if request.newTab == true || session.openControllers.isEmpty {
            targetController = session.openTab(in: session.frontmostController, url: parsedURL, background: true)
        } else {
            targetController = try resolveController(tab: request.tab)
            if let parsedURL {
                targetController.load(parsedURL)
            }
        }
        if parsedURL != nil {
            await waitUntilLoaded(targetController)
        }
        if let question = targetController.pageQuestions.first(where: { $0.kind.blocksScripts }) {
            return makeTabsResponse(message: "the page opened a dialog: \(question.agentDialog.summary)")
        }
        return makeTabsResponse(message: parsedURL.map { "opened \($0.absoluteString)" + (targetController.webView.isLoading ? " (still loading)" : "") } ?? "ready")
    }

    private static func parseURL(_ raw: String) throws -> URL {
        if let webURL = AddressInput.webURL(for: raw) {
            return webURL
        }
        if let url = URL(string: raw), url.scheme != nil {
            return url
        }
        throw NSError(domain: "SafarierAgent", code: 400, userInfo: [NSLocalizedDescriptionKey: L10n.text("无效的 URL：%@", raw)])
    }

    /// Also ends when the page asks something: it does not go on loading before the answer.
    private func waitUntilLoaded(_ controller: BrowserWindowController, timeout: TimeInterval = 8) async {
        let deadline = Date().addingTimeInterval(timeout)
        try? await Task.sleep(nanoseconds: 50_000_000)
        while controller.webView.isLoading && Date() < deadline && !Task.isCancelled && !controller.pageQuestions.contains(where: { $0.kind.blocksScripts }) {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func clickAtViewportPoint(_ request: AgentRequest, in webView: WKWebView) async throws {
        let holdMs = request.delayMs ?? 0
        guard holdMs.isFinite, (0...15000).contains(holdMs) else {
            throw NSError(domain: "SafarierAgent", code: 400, userInfo: [NSLocalizedDescriptionKey: "Hold duration must be between 0 and 15000 milliseconds"])
        }
        let zoom = webView.pageZoom
        guard let x = request.x, let y = request.y, x.isFinite, y.isFinite,
              zoom.isFinite, zoom > 0, x >= 0, y >= 0,
              x * zoom < webView.bounds.width, y * zoom < webView.bounds.height,
              let window = webView.window else {
            throw NSError(domain: "SafarierAgent", code: 400, userInfo: [NSLocalizedDescriptionKey: "Coordinates must be inside the visible web viewport"])
        }
        // DOM viewport coordinates are CSS pixels; AppKit uses points after page zoom.
        let point = NSPoint(x: x * zoom + webView.bounds.minX, y: webView.isFlipped ? y * zoom + webView.bounds.minY : webView.bounds.maxY - y * zoom)
        let windowPoint = webView.convert(point, to: nil)
        // Dispatch to the actual content view without activating a background window.
        let recipient = webView.hitTest(webView.convert(point, to: webView.superview)) ?? webView
        for kind: NSEvent.EventType in [.mouseMoved, .leftMouseDown] {
            guard let event = NSEvent.mouseEvent(
                with: kind, location: windowPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: kind == .mouseMoved ? 0 : 1, pressure: kind == .leftMouseDown ? 1 : 0
            ) else { continue }
            if kind == .mouseMoved {
                recipient.mouseMoved(with: event)
            } else {
                recipient.mouseDown(with: event)
            }
        }
        if holdMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(holdMs * 1_000_000))
        }
        if let upEvent = NSEvent.mouseEvent(
            with: .leftMouseUp, location: windowPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ) {
            recipient.mouseUp(with: upEvent)
        }
    }

    private func takePNGScreenshot(of page: AgentPage, to destinationURL: URL) async throws {
        let image: NSImage = try await page.firstResult(limit: nil) { finish in
            page.webView.takeSnapshot(with: nil) { image, error in
                if let image {
                    finish(.success(image))
                } else {
                    finish(.failure(error ?? AgentPageError(L10n.text("截图返回为空"))))
                }
            }
        }
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "SafarierAgent", code: 500, userInfo: [NSLocalizedDescriptionKey: L10n.text("生成 PNG 图像数据失败")])
        }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: destinationURL, options: .atomic)
    }
}

private extension DownloadsController.Item {
    func agentDownload(tab: Int?) -> AgentDownload {
        let progress = download.progress
        return AgentDownload(
            number: number,
            name: name,
            state: failure != nil ? .failed : finished ? .finished : .running,
            path: destination?.path,
            // A data URL is the file itself.
            url: (download.originalRequest?.url?.absoluteString).map { String($0.prefix(500)) },
            receivedBytes: progress.completedUnitCount,
            totalBytes: progress.totalUnitCount > 0 ? progress.totalUnitCount : nil,
            error: failure,
            tab: tab
        )
    }
}

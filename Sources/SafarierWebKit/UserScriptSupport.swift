import AppKit
import Foundation
import Network
import WebKit
import SafarierCore

/// 管理单个 Profile 会话的油猴脚本（`.user.js`）注入、`GM_*` 原生桥接与结构化日志输出。
/// 仅在当前 Profile 存在已启用脚本时才向 `WKUserContentController` 注册脚本与消息处理器，
/// 零脚本时保持完全零注入、零指纹面。
@MainActor
public final class UserScriptRuntime: NSObject {
    public static let messageHandlerName = "safarierGM"
    /// 特权油猴脚本（非 `@grant none`）运行的默认隔离世界（向后兼容，供不指定脚本的默认场景使用）。
    public static let isolatedContentWorld: WKContentWorld = .world(name: "com.safarier.userscript")

    /// 为指定特权油猴脚本返回独立的隔离 `WKContentWorld`，避免不同特权脚本共享全局状态或原生桥接身份。
    public static func contentWorld(for scriptID: UUID) -> WKContentWorld {
        .world(name: "com.safarier.userscript.\(scriptID.uuidString.lowercased())")
    }

    private struct ScriptBinding {
        let scriptID: UUID
        let world: WKContentWorld
        let sessionToken: String
        let generation: UInt64
        let record: SafarierUserScriptRecord
        let rules: UserScriptRules
        let handler: ScriptMessageHandlerProxy
    }

    @MainActor
    private final class ScriptMessageHandlerProxy: NSObject, WKScriptMessageHandlerWithReply {
        private weak var runtime: UserScriptRuntime?
        let scriptID: UUID
        let boundWorld: WKContentWorld
        let sessionToken: String
        let generation: UInt64

        init(
            runtime: UserScriptRuntime,
            scriptID: UUID,
            boundWorld: WKContentWorld,
            sessionToken: String,
            generation: UInt64
        ) {
            self.runtime = runtime
            self.scriptID = scriptID
            self.boundWorld = boundWorld
            self.sessionToken = sessionToken
            self.generation = generation
            super.init()
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage,
            replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
        ) {
            guard let runtime else {
                replyHandler(nil, "Safarier GM runtime stopped")
                return
            }
            runtime.handleScriptMessage(
                message,
                boundScriptID: scriptID,
                boundWorld: boundWorld,
                boundToken: sessionToken,
                boundGeneration: generation,
                replyHandler: replyHandler
            )
        }
    }

    public let profileID: UUID
    public let workspace: SafarierWorkspace
    public let userContentController: WKUserContentController
    public private(set) var loadedScripts: [SafarierUserScriptRecord] = []
    public private(set) var generation: UInt64 = 0
    /// Opens a tab and returns its view, or `nil` when it was refused.
    public var onOpenTab: (@MainActor (UserScriptTabRequest) -> WKWebView?)?
    public var onCloseTab: (@MainActor (WKWebView) -> Void)?
    /// Saves a file through the environment's downloads. Returns what cancels it.
    public var onDownload: (@MainActor (UserScriptDownload, @escaping @MainActor (UserScriptDownloadEvent) -> Void) -> (@MainActor () -> Void)?)?
    /// Menu commands were added, changed or removed.
    public var onMenuItemsChanged: (@MainActor () -> Void)?
    public weak var notificationPresenter: (any UserScriptNotificationPresenter)?
    /// The last notification was not shown because System Settings do not allow it.
    public internal(set) var notificationsRefused = false

    // State of UserScriptPages.swift.
    var documents: [UserScriptDocument.Key: UserScriptDocument] = [:]
    var documentCount = 0
    var menuUpdateScheduled = false
    var notifications: [String: ShownNotification] = [:]
    var notificationTimes: [UUID: [Date]] = [:]
    var openedTabs: [String: OpenedTab] = [:]

    /// Asks the user whether a script may contact a host. Without a handler such a request is refused.
    public var onConnectRequest: (@MainActor (UserScriptConnectRequest, @escaping @MainActor (UserScriptConnectAnswer) -> Void) -> Void)?
    /// Called when a request was refused, so that a script never stops working without a visible reason.
    public var onRefusal: (@MainActor () -> Void)?
    /// The last host each script was refused, for the userscript panel.
    public private(set) var refusedHosts: [UUID: String] = [:]
    public let connectStore: UserScriptConnectStore

    private let valueStore: UserScriptValueStore
    private let urlSession: URLSession
    private let sessionDelegate = UserScriptSessionDelegate()
    private let allowsLocalNetwork: Bool
    private let usesProxy: Bool
    private var activeBindings: [UUID: ScriptBinding] = [:]

    /// A script with everything it needs to run, ready to be put into pages.
    private struct PreparedScript {
        let record: SafarierUserScriptRecord
        /// The `@require` files, then the script.
        let source: String
        let resources: [String: [String: String]]
        let token: String
    }

    private var prepared: [PreparedScript] = []
    private var valuesChanged = false

    /// Why an enabled script does not run yet: its `@require` and `@resource` files.
    public enum DependencyState: Equatable, Sendable {
        case downloading
        case failed(String)
    }

    public private(set) var dependencyStates: [UUID: DependencyState] = [:]
    /// Called when a script starts to run, or cannot run, after its files were downloaded.
    public var onScriptsChanged: (@MainActor () -> Void)?
    /// Gives requests the user agent and cookies of the environment's pages. The factory completes it after this runtime
    /// is created, so it is only read when a request is sent.
    private let configuration: WKWebViewConfiguration?
    /// A temporary environment: nothing a script stores and nothing about the pages it saw is written to disk.
    let isTemporary: Bool
    static let maximumDownloadBytes = 20 * 1_048_576

    /// An answer is held in memory and copied to the page, so it needs a limit.
    var maximumResponseBytes = 64 * 1_048_576
    var resolveHost: @Sendable (String) async -> [String] = { await UserScriptRequestPolicy.resolve($0) }

    private struct RequestKey: Hashable {
        let scriptID: UUID
        let requestID: String
    }

    /// A request from the moment the script sent it until its answer went back.
    @MainActor
    private final class ActiveRequest {
        let scriptID: UUID
        let scriptName: String
        let documentID: String
        let page: UserScriptOrigin?
        let connects: UserScriptConnectList
        let localHosts = UserScriptApprovedHosts()
        weak var webView: WKWebView?
        private(set) var isCancelled = false
        /// `nil` for `anonymous` requests and downloads: no cookies are sent or stored.
        var cookies: UserScriptCookies?
        /// Cookies the script gave for the first origin.
        var scriptCookie: String?
        let isDownload: Bool
        /// `GM_download`: the file goes to disk and the script does not see it, as with a link on the page. Only the
        /// local network rules apply.
        var savesFile = false
        /// Ends whatever the request is waiting for: the user's answer or the network.
        var onCancel: (@MainActor () -> Void)?

        init(record: SafarierUserScriptRecord, documentID: String, page: UserScriptOrigin?, webView: WKWebView?) {
            scriptID = record.id
            scriptName = "\(record.name)@\(record.version)"
            connects = UserScriptConnectList(record.connects)
            self.documentID = documentID
            self.page = page
            self.webView = webView
            isDownload = false
        }

        /// `origin`: where the user already chose to load a script from, which may be local.
        init(downloadAllowingLocal origin: UserScriptOrigin?) {
            scriptID = UUID()
            scriptName = ""
            connects = UserScriptConnectList([])
            documentID = ""
            page = origin
            isDownload = true
        }

        func cancel() {
            isCancelled = true
            onCancel?()
            onCancel = nil
        }
    }

    private var activeRequests: [RequestKey: ActiveRequest] = [:]
    /// Files the browser itself fetches for scripts (source, updates, `@require`). They belong to no page.
    private var downloads: [UUID: ActiveRequest] = [:]
    /// `GM_download`, by page and the page's own number. They go on when the page is left, like other downloads.
    private var fileDownloads: [String: ActiveRequest] = [:]
    var activeRequestCount: Int { activeRequests.count }
    static let maximumRunningRequests = 16
    /// Running and waiting ones together. A script that asks for more gets an error.
    static let maximumWaitingRequests = 200
    private var runningRequests: [UUID: Int] = [:]
    private var waitingRequests: [UUID: [(waiter: UUID, continuation: CheckedContinuation<Bool, Never>)]] = [:]

    private struct QuestionKey: Hashable {
        let scriptID: UUID
        let host: String
    }

    /// One question on screen and every request that waits for its answer.
    private struct Question {
        let id: UUID
        var waiting: [UUID: CheckedContinuation<UserScriptConnectAnswer, Never>] = [:]
    }

    private var questions: [QuestionKey: Question] = [:]
    /// More open questions than this from one script are not questions any more.
    private static let maximumQuestions = 20

    public init(
        profileID: UUID,
        workspace: SafarierWorkspace,
        userContentController: WKUserContentController,
        proxy: ProxySettings? = nil,
        proxyPassword: String? = nil,
        allowsLocalNetwork: Bool = false,
        isTemporary: Bool = false,
        configuration: WKWebViewConfiguration? = nil
    ) throws {
        self.configuration = configuration
        self.isTemporary = isTemporary
        self.profileID = profileID
        self.workspace = workspace
        self.userContentController = userContentController
        self.valueStore = UserScriptValueStore(baseDirectory: isTemporary ? nil : workspace.userScriptStorageDirectory)
        self.connectStore = UserScriptConnectStore(baseDirectory: isTemporary ? nil : workspace.userScriptStorageDirectory)
        self.allowsLocalNetwork = allowsLocalNetwork
        self.usesProxy = proxy != nil
        self.urlSession = try Self.makeURLSession(proxy: proxy, password: proxyPassword, delegate: sessionDelegate)
        super.init()
    }

    deinit {
        // A session keeps its delegate until it is invalidated.
        urlSession.invalidateAndCancel()
    }

    private static func makeURLSession(proxy: ProxySettings?, password: String?, delegate: URLSessionDelegate) throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        try ProxyConfigurationBuilder.apply(proxy, password: password, to: config)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    public static func sanitizedURLForLog(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.scheme.map { "\($0)://<redacted>" } ?? "<invalid-url>"
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "<redacted-url>"
    }

    private static let addressExpression = try! NSRegularExpression(pattern: "[a-z][a-z0-9+.-]*://[^\\s\"'<>]+", options: .caseInsensitive)

    /// Text from a script or a page for one log line: addresses lose their query, and a line break cannot start a line
    /// that looks like ours.
    static func sanitizedTextForLog(_ text: String) -> String {
        var line = String(text.prefix(4000))
        for match in addressExpression.matches(in: line, range: NSRange(line.startIndex..., in: line)).reversed() {
            guard let range = Range(match.range, in: line) else { continue }
            line.replaceSubrange(range, with: URL(string: String(line[range])).map { sanitizedURLForLog($0) } ?? "<invalid-url>")
        }
        return String(String.UnicodeScalarView(line.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : $0 }))
    }

    private static let hidden = "(not logged in a temporary environment)"

    private func address(_ url: URL) -> String { isTemporary ? Self.hidden : Self.sanitizedURLForLog(url) }
    private func text(_ text: String) -> String { isTemporary ? Self.hidden : Self.sanitizedTextForLog(text) }

    /// Refusals name the host.
    private func text(_ error: any Error) -> String {
        guard isTemporary else { return Self.sanitizedTextForLog(error.localizedDescription) }
        return "\((error as NSError).domain) \((error as NSError).code)"
    }

    private func invalidateActiveBindings() {
        generation &+= 1
        for binding in activeBindings.values {
            userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName, contentWorld: binding.world)
        }
        activeBindings.removeAll()
        for request in Array(activeRequests.values) { request.cancel() }
        forgetDocuments { _ in true }
    }

    /// The page in `webView` is gone (closed, crashed, or another one was opened): nobody waits for its requests.
    public func cancelRequests(in webView: WKWebView) {
        for request in Array(activeRequests.values) where request.webView === webView || request.webView == nil { request.cancel() }
        forgetDocuments { $0.webView === webView || $0.webView == nil }
    }

    public func stop() {
        invalidateActiveBindings()
        userContentController.removeAllUserScripts()
        loadedScripts = []
        prepared = []
        withdrawAllNotifications()
        for request in Array(downloads.values) { request.cancel() }
        urlSession.invalidateAndCancel()
    }

    /// Tests read the log here.
    var onLog: ((String) -> Void)?

    private func log(_ message: String) {
        onLog?(message)
        let ts = Self.isoTimestamp()
        let line = "[\(ts)] [userscript] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    private static func isoTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    /// 重新从磁盘加载当前 Profile 启用的油猴脚本，并刷新 `WKUserContentController`。
    /// 每次重载都会递增 `generation`、移除旧脚本 world 的消息处理器并使旧 token 立即失效。
    @discardableResult
    public func reload() -> [SafarierUserScriptRecord] {
        invalidateActiveBindings()
        userContentController.removeAllUserScripts()

        prepared = []
        dependencyStates = [:]
        loadedScripts = []
        let records = (try? workspace.enabledUserScripts(for: profileID)) ?? []
        guard !records.isEmpty else { return [] }

        var incomplete: [SafarierUserScriptRecord] = []
        for record in records {
            if prepare(record) { continue }
            if dependencyStates[record.id] != nil { incomplete.append(record) }
        }
        installUserScripts()
        let summary = loadedScripts.map { "\($0.name)@\($0.version) (\($0.runAt.rawValue))" }.joined(separator: ", ")
        log("loaded \(loadedScripts.count) script(s) for profile \(profileID.uuidString) (gen=\(generation)): \(summary)")
        if !incomplete.isEmpty {
            let expected = generation
            Task { [weak self] in
                for record in incomplete { await self?.completeDependencies(of: record, generation: expected) }
            }
        }
        return loadedScripts
    }

    /// Reads a script and the files it needs and connects its bridge. `false` when it cannot run (yet).
    private func prepare(_ record: SafarierUserScriptRecord) -> Bool {
        guard let source = try? workspace.userScriptSource(for: record.id) else {
            log("skip unreadable script \(record.name) (\(record.id.uuidString))")
            return false
        }
        let cache = workspace.userScriptResources
        guard record.dependencies.allSatisfy({ cache.entry(for: $0) != nil }) else {
            dependencyStates[record.id] = .downloading
            return false
        }
        var parts: [String] = []
        for address in record.requires.map(record.resolvedAddress) {
            guard let entry = cache.entry(for: address) else { return false }
            // A library may end in a comment or without a semicolon.
            parts.append(String(decoding: entry.data, as: UTF8.self) + "\n;\n")
        }
        var resources: [String: [String: String]] = [:]
        if record.allowsGrant("getResource") {
            for resource in record.resources {
                guard let entry = cache.entry(for: record.resolvedAddress(resource.url)) else { return false }
                resources[resource.name] = ["m": entry.mimeType, "d": entry.data.base64EncodedString()]
            }
        }
        let token = UUID().uuidString
        if record.requiresIsolatedWorld {
            let world = Self.contentWorld(for: record.id)
            if activeBindings[record.id] != nil {
                userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName, contentWorld: world)
            }
            let proxy = ScriptMessageHandlerProxy(runtime: self, scriptID: record.id, boundWorld: world, sessionToken: token, generation: generation)
            userContentController.addScriptMessageHandler(proxy, contentWorld: world, name: Self.messageHandlerName)
            activeBindings[record.id] = ScriptBinding(
                scriptID: record.id, world: world, sessionToken: token, generation: generation,
                record: record, rules: UserScriptRules(record.metadata), handler: proxy
            )
        }
        dependencyStates[record.id] = nil
        prepared.append(PreparedScript(record: record, source: parts.joined() + source, resources: resources, token: token))
        loadedScripts.append(record)
        return true
    }

    /// Puts the prepared scripts into the pages opened from now on, with the values they have stored by now.
    private func installUserScripts() {
        valuesChanged = false
        userContentController.removeAllUserScripts()
        for script in prepared {
            let record = script.record
            let privileged = record.requiresIsolatedWorld
            let wrapped = Self.wrapScript(
                record: record,
                source: script.source,
                initialValues: privileged ? valueStore.allValues(profileID: profileID, scriptID: record.id) : [:],
                bridgeToken: privileged ? script.token : "",
                resources: script.resources
            )
            userContentController.addUserScript(WKUserScript(
                source: wrapped,
                injectionTime: record.runAt == .documentStart ? .atDocumentStart : .atDocumentEnd,
                forMainFrameOnly: record.noFrames,
                in: privileged ? Self.contentWorld(for: record.id) : .page
            ))
        }
    }

    /// `GM_getValue` answers at once, from the values a page was opened with. Called before a page is shown, so that it
    /// starts with what earlier pages stored.
    public func refreshStoredValues() {
        if valuesChanged { installUserScripts() }
    }

    // MARK: - Files scripts need

    private func completeDependencies(of record: SafarierUserScriptRecord, generation expected: UInt64) async {
        let cache = workspace.userScriptResources
        do {
            for address in record.dependencies where cache.entry(for: address) == nil {
                guard let url = URL(string: address) else { throw UserScriptRequestPolicy.Refusal.unsupportedScheme }
                let file = try await download(url, allowingLocal: record.sourceURL.flatMap { URL(string: $0) }.flatMap { UserScriptOrigin($0) })
                guard UserScriptIntegrity.accepts(file.data, for: address) else { throw DownloadError.wrongChecksum(Self.sanitizedURLForLog(url)) }
                try cache.store(file.data, mimeType: file.mimeType, for: address)
            }
            guard expected == generation else { return }
            if prepare(record) {
                installUserScripts()
                log("loaded \(record.name)@\(record.version) after downloading its files")
            }
        } catch {
            guard expected == generation else { return }
            dependencyStates[record.id] = .failed(error.localizedDescription)
            log("cannot run \(record.name)@\(record.version): \(text(error))")
        }
        onScriptsChanged?()
    }

    enum DownloadError: Error, Equatable, LocalizedError {
        case wrongChecksum(String)
        case status(Int, String)

        var errorDescription: String? {
            switch self {
            case .wrongChecksum(let address): return "The checksum of \(address) is wrong"
            case .status(let status, let address): return "HTTP \(status): \(address)"
            }
        }
    }

    /// Fetches a file through the environment's own connection, without cookies.
    func download(_ url: URL, allowingLocal origin: UserScriptOrigin?) async throws -> (data: Data, mimeType: String, url: URL) {
        let request = ActiveRequest(downloadAllowingLocal: origin)
        let id = UUID()
        downloads[id] = request
        defer { downloads[id] = nil }
        let answer = try await send(URLRequest(url: url, timeoutInterval: 30), for: request).get()
        guard (200..<300).contains(answer.response.statusCode) else {
            throw DownloadError.status(answer.response.statusCode, Self.sanitizedURLForLog(url))
        }
        // The type ends up in a data: address, so only a plain type/subtype passes.
        let type = answer.response.mimeType ?? ""
        let isPlain = type.split(separator: "/", omittingEmptySubsequences: false).count == 2 && type.split(separator: "/").allSatisfy { UserScriptRequestPolicy.isToken(String($0)) }
        return (answer.body, isPlain ? type : "application/octet-stream", answer.response.url ?? url)
    }

    // MARK: - Per-Script Isolated Bridge Handling

    private func handleScriptMessage(
        _ message: WKScriptMessage,
        boundScriptID: UUID,
        boundWorld: WKContentWorld,
        boundToken: String,
        boundGeneration: UInt64,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard message.name == Self.messageHandlerName,
              message.world == boundWorld,
              boundGeneration == generation,
              let binding = activeBindings[boundScriptID],
              binding.generation == generation,
              binding.world == boundWorld,
              binding.sessionToken == boundToken,
              let payload = message.body as? [String: Any],
              let token = payload["token"] as? String,
              token == binding.sessionToken,
              let action = payload["action"] as? String else {
            replyHandler(nil, "Unauthorized Safarier GM bridge request")
            return
        }

        // 严禁信任 JS 载荷中自报的 scriptId；身份与权限仅由原生 Handler 绑定的 binding 决定。
        if let rawScriptID = payload["scriptId"] as? String,
           UUID(uuidString: rawScriptID) != boundScriptID {
            log("denied \(action): mismatched payload scriptId \(rawScriptID) for bound script \(boundScriptID.uuidString)")
            replyHandler(nil, "Unauthorized Safarier GM bridge request")
            return
        }

        let scriptID = binding.scriptID
        let record = binding.record
        guard record.requiresIsolatedWorld else {
            log("denied \(action) for unprivileged script \(scriptID.uuidString)")
            replyHandler(nil, "Script is not enabled for privileged GM bridge")
            return
        }

        if record.noFrames && !message.frameInfo.isMainFrame {
            log("denied \(action) for \(record.name): @noframes script invoked from subframe")
            replyHandler(nil, "Script declares @noframes and cannot run in subframes")
            return
        }

        guard let page = Self.page(of: message.frameInfo, startedAt: payload["href"] as? String) else {
            log("denied \(action) for \(record.name): missing frame request URL")
            replyHandler(nil, "Missing frame request URL")
            return
        }

        guard binding.rules.matches(page.url) else {
            log("denied \(action) for \(record.name) on unmatched origin \(address(page.url))")
            replyHandler(nil, "Page origin does not match script @match/@include rules")
            return
        }

        guard record.allowsGrant(action) else {
            log("denied \(action) for \(record.name): missing @grant")
            replyHandler(nil, "Action '\(action)' is not permitted by script @grant declarations")
            return
        }

        let scriptName = "\(record.name)@\(record.version)"
        let documentKey = UserScriptDocument.Key(scriptID: scriptID, documentID: payload["documentId"] as? String ?? "")
        if action == "pageHidden" {
            for request in Array(activeRequests.values) where request.scriptID == scriptID && request.documentID == documentKey.documentID { request.cancel() }
            forgetDocuments { $0.key == documentKey }
            replyHandler(["ok": true], nil)
            return
        }
        guard let document = self.document(documentKey, record: record, url: page.url, message: message) else {
            replyHandler(nil, "The page is gone")
            return
        }

        switch action {
        case "lifecycle":
            let event = payload["event"] as? String == "matched" ? "matched" : "error"
            let url = address(page.url)
            let detail = (payload["detail"] as? String).map { text($0) } ?? ""
            if detail.isEmpty {
                log("\(event) \(scriptName) on \(url)")
            } else {
                log("\(event) \(scriptName) on \(url): \(detail)")
            }
            replyHandler(["ok": true], nil)

        case "log":
            log("log [\(scriptName)]: \(text(payload["message"] as? String ?? ""))")
            replyHandler(["ok": true], nil)

        case "getValue":
            guard let key = payload["key"] as? String else {
                replyHandler(nil, "Missing key")
                return
            }
            if let value = valueStore.getValue(profileID: profileID, scriptID: scriptID, key: key) {
                replyHandler(["found": true, "value": value], nil)
            } else {
                replyHandler(["found": false], nil)
            }

        case "setValue":
            guard let key = payload["key"] as? String else {
                replyHandler(nil, "Missing key")
                return
            }
            guard let json = payload["json"] as? String,
                  let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed) else {
                replyHandler(nil, "The value cannot be stored")
                return
            }
            valueStore.setValue(value, profileID: profileID, scriptID: scriptID, key: key)
            valuesChanged = true
            valueChanged(key, json: json, from: documentKey)
            replyHandler(["ok": true], nil)

        case "deleteValue":
            guard let key = payload["key"] as? String else {
                replyHandler(nil, "Missing key")
                return
            }
            valueStore.deleteValue(profileID: profileID, scriptID: scriptID, key: key)
            valuesChanged = true
            valueChanged(key, json: nil, from: documentKey)
            replyHandler(["ok": true], nil)

        case "listValues":
            let keys = valueStore.listKeys(profileID: profileID, scriptID: scriptID)
            replyHandler(["keys": keys], nil)

        case "setClipboard":
            let text = payload["text"] as? String ?? ""
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            replyHandler(["ok": true], nil)

        case "openInTab":
            guard let rawURL = payload["url"] as? String, let url = URL(string: rawURL) else {
                replyHandler(nil, "Invalid URL")
                return
            }
            // A file opened in a tab is a page the script may also match, and could read from there.
            guard UserScriptRequestPolicy.isWebAddress(url) else {
                log("denied openInTab [\(scriptName)]: not a web address")
                replyHandler(nil, UserScriptRequestPolicy.Refusal.unsupportedScheme.localizedDescription)
                return
            }
            log("openInTab [\(scriptName)]: \(address(url))")
            if let id = openTab(payload, url: url, in: document) {
                replyHandler(["tab": id], nil)
            } else {
                replyHandler(nil, "The tab was not opened")
            }

        case "closeTab":
            closeTab(payload["tab"] as? String ?? "", from: document)
            replyHandler(["ok": true], nil)

        case "menuRegister":
            let isShown = registerCommand(payload, in: document)
            replyHandler(isShown ? ["ok": true] : nil, isShown ? nil : "The menu command has no name, or there are too many")

        case "menuUnregister":
            unregisterCommand(payload["id"] as? String ?? "", in: document)
            replyHandler(["ok": true], nil)

        case "pageShown":
            // The page comes out of the back-forward cache with the values it had when it was left.
            let values = record.allowsGrant("getValue") ? valueStore.allValues(profileID: profileID, scriptID: scriptID) : [:]
            replyHandler(["json": Self.serializeJSON(values)], nil)

        case "download":
            startDownload(payload, record: record, document: document, page: page.origin, replyHandler: replyHandler)

        case "abortDownload":
            fileDownloads["\(documentKey.documentID):\(payload["downloadId"] as? String ?? "")"]?.cancel()
            replyHandler(["ok": true], nil)

        case "notification":
            let problem = showNotification(payload, in: document, record: record)
            log("notification [\(scriptName)]\(problem.map { ": \($0)" } ?? "")")
            replyHandler(problem == nil ? ["ok": true] : nil, problem)

        case "xmlhttpRequest":
            let request = ActiveRequest(
                record: record,
                documentID: payload["documentId"] as? String ?? "",
                page: page.origin,
                webView: message.webView
            )
            if payload["anonymous"] as? Bool != true, let store = configuration?.websiteDataStore.httpCookieStore {
                request.cookies = UserScriptCookies(store: store)
            }
            performXMLHttpRequest(request, payload: payload, replyHandler: replyHandler)

        case "abortRequest":
            let key = RequestKey(scriptID: scriptID, requestID: payload["requestId"] as? String ?? "")
            activeRequests[key]?.cancel()
            replyHandler(["ok": true], nil)

        default:
            replyHandler(nil, "Unsupported GM action: \(action)")
        }
    }

    /// The page a message comes from. `startedAt` is the address the script was started for: a page may change its own
    /// address later (`history.pushState`), and its scripts keep running like in other userscript managers. It only
    /// counts for the same origin, which WebKit reports.
    private static func page(of frame: WKFrameInfo, startedAt: String?) -> (url: URL, origin: UserScriptOrigin?)? {
        guard let current = frame.request.url else { return nil }
        let security = frame.securityOrigin
        let origin = UserScriptOrigin(scheme: security.protocol, host: security.host, port: security.port) ?? UserScriptOrigin(current)
        guard let start = startedAt.flatMap({ URL(string: $0) }),
              start.scheme?.lowercased() == current.scheme?.lowercased(),
              start.host?.lowercased() == current.host?.lowercased(),
              start.port == current.port else { return (current, origin) }
        return (start, origin)
    }

    private func performXMLHttpRequest(
        _ active: ActiveRequest,
        payload: [String: Any],
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        let name = active.scriptName
        guard let url = (payload["url"] as? String).flatMap({ URL(string: $0) }) else {
            replyHandler(nil, "Invalid URL for GM_xmlhttpRequest")
            return
        }
        guard UserScriptRequestPolicy.isWebAddress(url) else {
            log("denied xhr [\(name)]: not a web address")
            replyHandler(nil, UserScriptRequestPolicy.Refusal.unsupportedScheme.localizedDescription)
            return
        }
        let key = RequestKey(scriptID: active.scriptID, requestID: payload["requestId"] as? String ?? UUID().uuidString)
        guard activeRequests.values.filter({ $0.scriptID == active.scriptID }).count < Self.maximumWaitingRequests else {
            replyHandler(nil, UserScriptRequestPolicy.Refusal.tooManyRequests.localizedDescription)
            return
        }
        guard var request = UserScriptRequestPolicy.makeRequest(url: url, payload: payload), activeRequests[key] == nil else {
            replyHandler(nil, UserScriptRequestPolicy.Refusal.invalidRequest.localizedDescription)
            return
        }
        activeRequests[key] = active
        // "Don't send cookies with the request" (Tampermonkey): `cookie` only adds to cookies that are sent.
        if active.cookies == nil { request.setValue(nil, forHTTPHeaderField: "Cookie") }
        active.scriptCookie = active.cookies == nil ? nil : [request.value(forHTTPHeaderField: "Cookie"), payload["cookie"] as? String]
            .compactMap { $0 }.filter { !$0.isEmpty && UserScriptRequestPolicy.isHeaderValue($0) }.joined(separator: "; ")
        let method = request.httpMethod ?? "GET"
        let safeURL = address(url)
        let sent = request
        let responseType = (payload["responseType"] as? String ?? "text").lowercased()
        let mimeType = payload["overrideMimeType"] as? String
        let startedAt = Date()
        Task {
            let result = await self.send(sent, for: active)
            self.activeRequests.removeValue(forKey: key)
            let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
            switch result {
            case .success(let answer):
                self.log("xhr [\(name)] \(method) \(safeURL) -> HTTP \(answer.response.statusCode) (\(elapsed)ms)")
                replyHandler(Self.scriptResponse(answer, responseType: responseType, mimeType: mimeType, requestedURL: url), nil)
            case .failure(let error):
                self.log("xhr error [\(name)] \(method) \(safeURL) (\(elapsed)ms): \(self.text(error))")
                self.noteRefusal(error, scriptID: active.scriptID)
                let isTimeout = (error as? URLError)?.code == .timedOut
                replyHandler(nil, isTimeout ? "TIMEOUT: \(error.localizedDescription)" : error.localizedDescription)
            }
        }
    }

    private static func scriptResponse(_ answer: UserScriptTransfer.Answer, responseType: String, mimeType: String?, requestedURL: URL) -> [String: Any] {
        let status = answer.response.statusCode
        var result: [String: Any] = [
            "status": status,
            "statusText": HTTPURLResponse.localizedString(forStatusCode: status),
            "finalUrl": (answer.response.url ?? requestedURL).absoluteString,
            // Like fetch, without `Set-Cookie`: it can hold cookies that scripts must not see (HttpOnly).
            "responseHeaders": answer.response.allHeaderFields
                .filter { "\($0.key)".lowercased() != "set-cookie" }.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\r\n"),
            "readyState": 4,
        ]
        if responseType == "arraybuffer" || responseType == "blob" {
            result["responseBase64"] = answer.body.base64EncodedString()
            result["responseType"] = mimeType ?? answer.response.value(forHTTPHeaderField: "Content-Type") ?? ""
        } else {
            result["responseText"] = UserScriptRequestPolicy.text(answer.body, response: answer.response, overrideMimeType: mimeType)
        }
        return result
    }

    // MARK: - GM_download

    /// Checks the address like a request and leaves the transfer to the environment's own downloads.
    private func startDownload(
        _ payload: [String: Any],
        record: SafarierUserScriptRecord,
        document: UserScriptDocument,
        page: UserScriptOrigin?,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        let id = payload["downloadId"] as? String ?? ""
        let key = "\(document.key.documentID):\(id)"
        guard let onDownload, !id.isEmpty, fileDownloads[key] == nil,
              let url = (payload["url"] as? String).flatMap({ URL(string: $0) }), UserScriptRequestPolicy.isWebAddress(url),
              let request = UserScriptRequestPolicy.makeRequest(url: url, payload: ["headers": payload["headers"] ?? [:]]) else {
            replyHandler(nil, UserScriptRequestPolicy.Refusal.invalidRequest.localizedDescription)
            return
        }
        let active = ActiveRequest(record: record, documentID: document.key.documentID, page: page, webView: document.webView)
        active.savesFile = true
        fileDownloads[key] = active
        let name = active.scriptName
        let finish: @MainActor (_ event: String, _ detail: String?) -> Void = { [weak self, weak document] event, detail in
            guard let self, self.fileDownloads[key] === active else { return }
            self.fileDownloads[key] = nil
            var message: [String: Any] = ["type": "download", "id": id, "event": event]
            message["detail"] = detail
            document?.send(message)
        }
        let fail: @MainActor (any Error) -> Void = { [weak self] error in
            self?.log("download failed [\(name)]: \(self?.text(error) ?? "")")
            self?.noteRefusal(error, scriptID: record.id)
            finish((error as? URLError)?.code == .timedOut || (error as NSError).code == NSURLErrorTimedOut ? "timeout" : "error", error.localizedDescription)
        }
        replyHandler(["ok": true], nil)
        Task { [weak document] in
            do {
                try await self.authorize(url, for: active)
            } catch {
                return fail(error)
            }
            self.log("download [\(name)]: \(self.address(url))")
            let file = UserScriptDownload(
                request: request,
                name: String((payload["name"] as? String ?? "").prefix(200)),
                asksForLocation: payload["saveAs"] as? Bool ?? false,
                webView: document?.webView,
                allowsRedirect: { [weak self] next in
                    guard let self else { return false }
                    do { try await self.authorize(next, for: active); return true } catch { fail(error); return false }
                }
            )
            var lastProgress = Date.distantPast
            let cancel = onDownload(file) { [weak document] event in
                switch event {
                case .progress(let received, let total):
                    guard Date().timeIntervalSince(lastProgress) > 0.25 else { return }
                    lastProgress = Date()
                    document?.send(["type": "download", "id": id, "event": "progress", "loaded": received, "total": total])
                case .finished: finish("load", nil)
                case .failed(let error): fail(error)
                }
            }
            guard let cancel else { return fail(UserScriptRequestPolicy.Refusal.cancelled) }
            active.onCancel = { cancel(); finish("abort", nil) }
        }
    }

    private func noteRefusal(_ error: any Error, scriptID: UUID) {
        switch error as? UserScriptRequestPolicy.Refusal {
        case .localNetwork(let host), .notConnectable(let host):
            refusedHosts[scriptID] = host
            onRefusal?()
        default:
            break
        }
    }

    private func send(_ request: URLRequest, for active: ActiveRequest) async -> Result<UserScriptTransfer.Answer, any Error> {
        var request = request
        var holdsSlot = false
        defer { if holdsSlot { releaseSlot(of: active.scriptID) } }
        do {
            guard let url = request.url else { throw UserScriptRequestPolicy.Refusal.invalidRequest }
            // A request that waits for the user must not keep the script's other requests waiting.
            try await authorize(url, for: active)
            if !active.isDownload { holdsSlot = await takeSlot(for: active) }
            if request.value(forHTTPHeaderField: "User-Agent") == nil { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
            request = await addingCookies(to: request, for: active)
            guard !active.isCancelled else { throw UserScriptRequestPolicy.Refusal.cancelled }
        } catch {
            return .failure(error)
        }
        let limit = active.isDownload ? Self.maximumDownloadBytes : maximumResponseBytes
        let localHosts = active.localHosts
        // The name may resolve to another address by the time the connection is made; the address that really answered
        // decides. A proxy resolves names itself, and its own address says nothing about the site.
        let checksAddress = !allowsLocalNetwork && !usesProxy
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<UserScriptTransfer.Answer, any Error>, Never>) in
            let task = urlSession.dataTask(with: request)
            let transfer = UserScriptTransfer(
                limit: limit,
                accepts: { address, url in
                    guard checksAddress, LocalNetworkGuard.isLocal(host: address) else { return true }
                    guard let url else { return false }
                    return localHosts.contains(url) || UserScriptRequestPolicy.usesSystemProxy(url)
                },
                redirect: { [weak self] response, next in
                    await self?.follow(next, from: response, for: active) ?? .failure(.cancelled)
                },
                completion: { continuation.resume(returning: $0) }
            )
            active.onCancel = { transfer.refuse(.cancelled, task: task) }
            sessionDelegate.start(task, transfer: transfer)
        }
        active.onCancel = nil
        if case .success(let answer) = result { await active.cookies?.save(from: answer.response) }
        return result
    }

    /// What pages of this environment send, so that a site does not see another browser when a script asks.
    var userAgent: String {
        let name = configuration?.applicationNameForUserAgent ?? ""
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)" + (name.isEmpty ? "" : " \(name)")
    }

    /// Lets a script run a limited number of requests at a time; the others wait in order. `false`: cancelled meanwhile.
    private func takeSlot(for active: ActiveRequest) async -> Bool {
        let id = active.scriptID
        if runningRequests[id, default: 0] < Self.maximumRunningRequests {
            runningRequests[id, default: 0] += 1
            return true
        }
        let waiter = UUID()
        let isGranted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            waitingRequests[id, default: []].append((waiter, continuation))
            active.onCancel = { [weak self] in
                guard let self, let index = self.waitingRequests[id]?.firstIndex(where: { $0.waiter == waiter }) else { return }
                self.waitingRequests[id]?.remove(at: index).continuation.resume(returning: false)
            }
        }
        active.onCancel = nil
        return isGranted
    }

    private func releaseSlot(of id: UUID) {
        if waitingRequests[id]?.isEmpty == false {
            // The slot goes to the next one, so the count stays.
            waitingRequests[id]?.removeFirst().continuation.resume(returning: true)
        } else {
            runningRequests[id, default: 1] -= 1
        }
    }

    private func addingCookies(to request: URLRequest, for active: ActiveRequest) async -> URLRequest {
        guard let url = request.url else { return request }
        var request = request
        let header = await active.cookies?.header(for: url, extra: active.scriptCookie) ?? active.scriptCookie
        request.setValue(header?.isEmpty == false ? header : nil, forHTTPHeaderField: "Cookie")
        return request
    }

    private func follow(_ request: URLRequest, from response: HTTPURLResponse, for active: ActiveRequest) async -> Result<URLRequest, UserScriptRequestPolicy.Refusal> {
        guard let url = request.url else { return .failure(.invalidRequest) }
        do {
            await active.cookies?.save(from: response)
            try await authorize(url, for: active)
            guard !UserScriptRequestPolicy.isSameOrigin(response.url, url) else { return .success(await addingCookies(to: request, for: active)) }
            active.scriptCookie = nil
            return .success(await addingCookies(to: UserScriptRequestPolicy.withoutCredentials(request), for: active))
        } catch {
            return .failure(error as? UserScriptRequestPolicy.Refusal ?? .invalidRequest)
        }
    }

    /// Every address a request goes to passes here first, the ones it is redirected to as well.
    private func authorize(_ url: URL, for active: ActiveRequest) async throws {
        guard UserScriptRequestPolicy.isWebAddress(url) else { throw UserScriptRequestPolicy.Refusal.unsupportedScheme }
        guard let origin = UserScriptOrigin(url) else { throw UserScriptRequestPolicy.Refusal.invalidRequest }
        let host = origin.host
        var isLocal = false
        if !allowsLocalNetwork {
            isLocal = LocalNetworkGuard.isLocal(host: host)
            // Behind a proxy the name must not be resolved here: that would show the site to the local resolver.
            if !isLocal, !usesProxy, !UserScriptHost.isAddress(host), !UserScriptRequestPolicy.usesSystemProxy(url) {
                isLocal = await resolveHost(host).contains { LocalNetworkGuard.isLocal(host: $0) }
            }
        }
        if active.isDownload {
            guard !isLocal || origin == active.page else { throw UserScriptRequestPolicy.Refusal.localNetwork(host) }
            if isLocal { active.localHosts.insert(origin) }
            guard !active.isCancelled else { throw UserScriptRequestPolicy.Refusal.cancelled }
            return
        }
        if active.savesFile, !isLocal {
            guard !active.isCancelled else { throw UserScriptRequestPolicy.Refusal.cancelled }
            return
        }
        let decisions = connectStore.decisions(profileID: profileID, scriptID: active.scriptID)
        switch UserScriptRequestPolicy.verdict(origin: origin, page: active.page, isLocal: isLocal, list: active.connects, decisions: decisions) {
        case .allow: break
        case .refuse(let reason): throw reason
        case .ask:
            let key = UserScriptRequestPolicy.decisionKey(origin, resolvesToLocal: isLocal)
            let isAllowed = await askUser(about: key, isLocal: isLocal, for: active)
            guard isAllowed || active.isCancelled else { throw UserScriptRequestPolicy.Refusal.notConnectable(key) }
        }
        guard !active.isCancelled else { throw UserScriptRequestPolicy.Refusal.cancelled }
        if isLocal || origin == active.page { active.localHosts.insert(origin) }
    }

    private func askUser(about host: String, isLocal: Bool, for active: ActiveRequest) async -> Bool {
        guard let onConnectRequest, !active.isCancelled else { return false }
        let key = QuestionKey(scriptID: active.scriptID, host: host)
        guard questions[key] != nil || questions.keys.filter({ $0.scriptID == active.scriptID }).count < Self.maximumQuestions else { return false }
        let previousCancel = active.onCancel
        let waiter = UUID()
        let answer = await withCheckedContinuation { (continuation: CheckedContinuation<UserScriptConnectAnswer, Never>) in
            let isNew = questions[key] == nil
            var question = questions[key] ?? Question(id: UUID())
            question.waiting[waiter] = continuation
            questions[key] = question
            active.onCancel = { [weak self] in
                previousCancel?()
                self?.stopWaiting(waiter, for: key)
            }
            guard isNew else { return }
            let request = UserScriptConnectRequest(
                scriptID: active.scriptID, scriptName: active.scriptName, host: host, pageHost: active.page?.host,
                isLocal: isLocal, offersAllHosts: active.connects.declaresAll && !isLocal, webView: active.webView
            )
            let id = question.id
            onConnectRequest(request) { [weak self] answer in self?.answered(answer, key: key, questionID: id) }
        }
        active.onCancel = previousCancel
        return [.allowOnce, .allowAlways, .allowAllHosts].contains(answer)
    }

    private func answered(_ answer: UserScriptConnectAnswer, key: QuestionKey, questionID: UUID) {
        let remembered: (host: String, decision: UserScriptConnectDecision)?
        switch answer {
        case .allowAlways: remembered = (key.host, .allow)
        case .allowAllHosts: remembered = (UserScriptConnectStore.allHosts, .allow)
        case .deny: remembered = (key.host, .deny)
        case .allowOnce, .dismissed: remembered = nil
        }
        if let remembered {
            do {
                try connectStore.set(remembered.decision, host: remembered.host, profileID: profileID, scriptID: key.scriptID)
            } catch {
                log("could not save a website permission: \(text(error))")
            }
        }
        guard let question = questions[key], question.id == questionID else { return }
        questions.removeValue(forKey: key)
        for continuation in question.waiting.values { continuation.resume(returning: answer) }
    }

    private func stopWaiting(_ waiter: UUID, for key: QuestionKey) {
        guard let continuation = questions[key]?.waiting.removeValue(forKey: waiter) else { return }
        // The question stays on screen, but a later request asks again instead of waiting for it.
        if questions[key]?.waiting.isEmpty == true { questions.removeValue(forKey: key) }
        continuation.resume(returning: .dismissed)
    }

    // MARK: - JS 包装与 URL 匹配门控

    public static func wrapScript(
        record: SafarierUserScriptRecord,
        source: String,
        initialValues: [String: Any],
        bridgeToken: String = "",
        resources: [String: [String: String]] = [:]
    ) -> String {
        let metaDict: [String: Any] = [
            "id": record.id.uuidString,
            "name": record.name,
            "namespace": record.namespace ?? "",
            "version": record.version,
            "description": record.description ?? "",
            "matches": record.matches,
            "includes": record.includes,
            "excludes": record.excludes,
            "excludeMatches": record.excludeMatches,
            "runAt": record.runAt.rawValue,
            "grants": record.grants,
            "noFrames": record.noFrames,
        ]
        let metaJSON = serializeJSON(metaDict)
        let storageJSON = serializeJSON(initialValues)
        let isIdle = record.runAt == .documentIdle ? "true" : "false"

        return """
        (function() {
        \(UserScriptMatcher.javaScript)
          if (!__sfrMatches(\(UserScriptRules(record.metadata).javaScriptLiteral), window.location)) return;
          const __sfrMeta = \(metaJSON);
          const __sfrHref = window.location.href;
          if (!\(record.requiresIsolatedWorld ? "true" : "false")) {
            const unsafeWindow = window;
            const GM_info = {
              script: {
                name: __sfrMeta.name,
                namespace: __sfrMeta.namespace,
                version: __sfrMeta.version,
                description: __sfrMeta.description,
                matches: __sfrMeta.matches,
                includes: __sfrMeta.includes,
                excludes: __sfrMeta.excludes,
                'run-at': __sfrMeta.runAt,
                grant: __sfrMeta.grants
              },
              scriptHandler: 'Safarier',
              version: '1.6.0'
            };
            function __sfrRunGrantNone() {
              try {
        \(source)
              } catch (err) {
                console.error('[Safarier UserScript]', __sfrMeta.name, err);
              }
            }
            if (\(isIdle)) {
              if (typeof window.requestIdleCallback === 'function') {
                window.requestIdleCallback(__sfrRunGrantNone, { timeout: 1000 });
              } else {
                setTimeout(__sfrRunGrantNone, 0);
              }
            } else {
              __sfrRunGrantNone();
            }
            return;
          }

          // Parsed, not written as a literal: in a literal, a stored "__proto__" key would set an object's prototype.
          const __sfrStore = Object.assign(Object.create(null), JSON.parse(\(stringLiteral(storageJSON))));
          const __sfrScriptId = __sfrMeta.id;
          const __sfrToken = \(serializeJSON(["t": bridgeToken])).t;
          const __sfrListeners = new Map();
          const __sfrDocument = Array.from(crypto.getRandomValues(new Uint32Array(4)), n => n.toString(16)).join('-');
          let __sfrRequestSeq = 1;
          let __sfrListenerSeq = 1;

          function __sfrBridge(action, extra) {
            const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(Self.messageHandlerName);
            if (!handler || typeof handler.postMessage !== 'function') {
              return Promise.reject(new Error('Safarier GM bridge unavailable'));
            }
            // `extra` can hold page data, so it must not replace the fields that say what is asked for.
            return handler.postMessage(Object.assign({}, extra, {
              token: __sfrToken,
              action,
              scriptId: __sfrScriptId,
              documentId: __sfrDocument,
              href: __sfrHref
            }));
          }

          // For calls the script gets no answer from: a refusal must not go unnoticed.
          function __sfrReport(err) { console.error('[Safarier UserScript]', __sfrMeta.name, err); }
          function __sfrCall(fn, ...args) {
            if (typeof fn !== 'function') return undefined;
            try { return fn(...args); } catch (err) { __sfrReport(err); return undefined; }
          }
          function __sfrNotifyListeners(key, oldVal, newVal, remote) {
            for (const entry of Array.from(__sfrListeners.values())) {
              if (entry.key === key) __sfrCall(entry.cb, key, oldVal, newVal, remote);
            }
          }
          // The same text for equal values, whatever order their keys were written in.
          function __sfrCanonical(value) {
            return JSON.stringify(value, (_, v) => v && typeof v === 'object' && !Array.isArray(v) ? Object.entries(v).sort((a, b) => a[0] < b[0] ? -1 : 1) : v);
          }
          function __sfrRemoteValue(key, json) {
            const old = __sfrStore[key];
            const known = key in __sfrStore ? __sfrCanonical(old) : undefined;
            if (known === (json === undefined ? undefined : __sfrCanonical(JSON.parse(json)))) return;
            if (json === undefined) delete __sfrStore[key]; else __sfrStore[key] = JSON.parse(json);
            __sfrNotifyListeners(key, old, __sfrStore[key], true);
          }
          // Stores what JSON can hold; `undefined` removes the value.
          function __sfrSetValue(key, value) {
            const k = String(key);
            const json = JSON.stringify(value);
            if (json === undefined) return __sfrDeleteValue(k);
            const prev = __sfrStore[k];
            __sfrStore[k] = value;
            __sfrNotifyListeners(k, prev, value, false);
            return __sfrBridge('setValue', { key: k, json });
          }
          function __sfrDeleteValue(key) {
            const k = String(key);
            const prev = __sfrStore[k];
            delete __sfrStore[k];
            __sfrNotifyListeners(k, prev, undefined, false);
            return __sfrBridge('deleteValue', { key: k });
          }

          // Calls from the browser. The name is only visible in this script's own world.
          const __sfrHandlers = {
            value(e) { __sfrRemoteValue(e.key, typeof e.json === 'string' ? e.json : undefined); },
            menu(e) {
              const command = __sfrMenus.get(e.id);
              if (command) __sfrCall(command.callback, new MouseEvent('click'));
            },
            notification(e) {
              const shown = __sfrNotifications.get(e.id);
              if (!shown) return false;
              let prevented = false;
              const clicked = e.event === 'click';
              if (clicked) __sfrCall(shown.details.onclick, { id: e.id, preventDefault() { prevented = true; }, get defaultPrevented() { return prevented; } });
              shown.done(clicked);
              return prevented;
            },
            tabClosed(e) {
              const tab = __sfrTabs.get(e.tab);
              if (tab) { __sfrTabs.delete(e.tab); tab.ended(); }
            },
            download(e) {
              const file = __sfrDownloads.get(e.id);
              if (file) file.update(e);
            }
          };
          Object.defineProperty(window, '__sfrEvent', {
            configurable: true,
            value(id, e) { return id === __sfrDocument && __sfrHandlers[e.type] ? __sfrHandlers[e.type](e) : null; }
          });
          window.addEventListener('pagehide', () => { __sfrBridge('pageHidden').catch(() => {}); });
          window.addEventListener('pageshow', event => {
            if (!event.persisted) return;
            __sfrBridge('pageShown').then(res => {
              const values = JSON.parse(res.json);
              for (const key of new Set(Object.keys(values).concat(Object.keys(__sfrStore)))) {
                __sfrRemoteValue(key, Object.prototype.hasOwnProperty.call(values, key) ? JSON.stringify(values[key]) : undefined);
              }
            }).catch(() => {});
            for (const command of __sfrMenus.values()) __sfrBridge('menuRegister', command.payload).catch(__sfrReport);
          });

          const unsafeWindow = window;
          const GM_info = {
            script: {
              name: __sfrMeta.name,
              namespace: __sfrMeta.namespace,
              version: __sfrMeta.version,
              description: __sfrMeta.description,
              matches: __sfrMeta.matches,
              includes: __sfrMeta.includes,
              excludes: __sfrMeta.excludes,
              'run-at': __sfrMeta.runAt,
              grant: __sfrMeta.grants
            },
            scriptHandler: 'Safarier',
            version: '1.6.0'
          };

          function GM_log() {
            const text = Array.from(arguments).map(a => {
              if (typeof a === 'string') return a;
              try { return JSON.stringify(a); } catch (_) { return String(a); }
            }).join(' ');
            console.log('[Safarier UserScript]', __sfrMeta.name, ...arguments);
            __sfrBridge('log', { message: text }).catch(() => {});
          }
          function GM_getValue(key, defaultValue) {
            return Object.prototype.hasOwnProperty.call(__sfrStore, key) ? __sfrStore[key] : defaultValue;
          }
          function GM_setValue(key, value) { __sfrSetValue(key, value).catch(__sfrReport); }
          function GM_deleteValue(key) { __sfrDeleteValue(key).catch(__sfrReport); }
          function GM_listValues() {
            return Object.keys(__sfrStore);
          }
          function __sfrPut(object, key, value) {
            Object.defineProperty(object, key, { value, writable: true, enumerable: true, configurable: true });
          }
          function GM_getValues(keysOrDefaults) {
            const out = {};
            if (Array.isArray(keysOrDefaults)) {
              for (const k of keysOrDefaults) {
                if (Object.prototype.hasOwnProperty.call(__sfrStore, k)) __sfrPut(out, k, __sfrStore[k]);
              }
            } else if (keysOrDefaults && typeof keysOrDefaults === 'object') {
              for (const [k, def] of Object.entries(keysOrDefaults)) {
                __sfrPut(out, k, Object.prototype.hasOwnProperty.call(__sfrStore, k) ? __sfrStore[k] : def);
              }
            }
            return out;
          }
          function GM_setValues(values) {
            if (!values || typeof values !== 'object') return;
            for (const [k, v] of Object.entries(values)) GM_setValue(k, v);
          }
          function GM_deleteValues(keys) {
            if (!Array.isArray(keys)) return;
            for (const k of keys) GM_deleteValue(k);
          }
          function GM_addValueChangeListener(key, callback) {
            const id = __sfrListenerSeq++;
            __sfrListeners.set(id, { key: String(key), cb: callback });
            return id;
          }
          function GM_removeValueChangeListener(id) {
            __sfrListeners.delete(id);
          }
          function GM_addStyle(css) {
            const style = document.createElement('style');
            style.textContent = String(css || '');
            (document.head || document.documentElement || document).appendChild(style);
            return style;
          }
          function GM_setClipboard(text) {
            __sfrBridge('setClipboard', { text: String(text ?? '') }).catch(() => {});
          }
          const __sfrTabs = new Map();
          // Resolves once the tab is open; the returned object works before that.
          function __sfrOpenTab(url, options) {
            const o = typeof options === 'boolean' ? { active: !options } : (options || {});
            let id = null, wantsClose = false;
            const tab = {
              closed: false,
              onclose: null,
              close() {
                wantsClose = true;
                if (id && !tab.closed) __sfrBridge('closeTab', { tab: id }).catch(__sfrReport);
              }
            };
            const ended = () => {
              if (tab.closed) return;
              tab.closed = true;
              __sfrCall(tab.onclose);
            };
            let opened;
            if (o.incognito) {
              opened = Promise.reject(new Error('GM_openInTab: incognito is not supported; use a temporary environment'));
            } else {
              let address = String(url);
              try { address = new URL(address, __sfrHref).href; } catch (_) {}
              opened = __sfrBridge('openInTab', {
                url: address,
                active: typeof o.active === 'boolean' ? o.active : (typeof o.loadInBackground === 'boolean' ? !o.loadInBackground : false),
                insertAfter: o.insert === true,
                insertIndex: typeof o.insert === 'number' && isFinite(o.insert) ? Math.trunc(o.insert) : undefined,
                setParent: Boolean(o.setParent)
              });
            }
            const ready = opened.then(res => {
              id = res.tab;
              __sfrTabs.set(id, { ended });
              if (wantsClose) tab.close();
              return tab;
            });
            ready.catch(ended);
            return { tab, ready };
          }
          function GM_openInTab(url, options) {
            const { tab, ready } = __sfrOpenTab(url, options);
            ready.catch(__sfrReport);
            return tab;
          }
          const __sfrMenus = new Map();
          let __sfrMenuSeq = 1;
          function GM_registerMenuCommand(name, callback, options) {
            const o = typeof options === 'string' ? { accessKey: options } : (options || {});
            let id = o.id;
            if (id === undefined || id === null) {
              while (__sfrMenus.has(String(__sfrMenuSeq))) __sfrMenuSeq++;
              id = __sfrMenuSeq++;
            }
            const payload = {
              id: String(id), name: String(name ?? ''), title: String(o.title ?? ''), accessKey: String(o.accessKey ?? ''), autoClose: o.autoClose !== false
            };
            __sfrMenus.set(String(id), { callback, payload });
            __sfrBridge('menuRegister', payload).catch(__sfrReport);
            return id;
          }
          function GM_unregisterMenuCommand(id) {
            if (__sfrMenus.delete(String(id))) __sfrBridge('menuUnregister', { id: String(id) }).catch(__sfrReport);
          }
          const __sfrNotifications = new Map();
          let __sfrNotificationSeq = 1;
          // Resolves with whether it was clicked.
          function __sfrNotify(first, second, image, onclick) {
            const d = first && typeof first === 'object'
              ? Object.assign({}, first, typeof second === 'function' ? { ondone: second } : {})
              : { text: first, title: second, image, onclick };
            const id = __sfrDocument + ':' + __sfrNotificationSeq++;
            return new Promise(resolve => {
              const done = clicked => {
                if (!__sfrNotifications.delete(id)) return;
                __sfrCall(d.ondone, clicked);
                resolve(clicked);
              };
              __sfrNotifications.set(id, { details: d, done });
              __sfrBridge('notification', {
                notificationId: id, text: String(d.text ?? ''), title: String(d.title || __sfrMeta.name), tag: String(d.tag ?? ''), url: String(d.url ?? ''),
                silent: Boolean(d.silent), timeout: typeof d.timeout === 'number' ? d.timeout : undefined
              }).catch(err => { __sfrReport(err); done(false); });
            });
          }
          function GM_notification(first, second, image, onclick) { __sfrNotify(first, second, image, onclick); }
          const __sfrResources = Object.assign(Object.create(null), JSON.parse(\(stringLiteral(serializeJSON(resources)))));
          function __sfrBytes(base64) {
            const binary = atob(base64);
            const bytes = new Uint8Array(binary.length);
            for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
            return bytes;
          }
          function GM_getResourceText(name) {
            const file = __sfrResources[String(name)];
            return file ? new TextDecoder().decode(__sfrBytes(file.d)) : undefined;
          }
          function GM_getResourceURL(name) {
            const file = __sfrResources[String(name)];
            return file ? 'data:' + file.m + ';base64,' + file.d : undefined;
          }
          const __sfrDownloads = new Map();
          let __sfrDownloadSeq = 1;
          function __sfrDownload(urlOrDetails, name) {
            const d = typeof urlOrDetails === 'string' || urlOrDetails instanceof Blob ? { url: urlOrDetails, name } : (urlOrDetails || {});
            const isBlob = d.url instanceof Blob;
            let address = isBlob ? URL.createObjectURL(d.url) : String(d.url || '');
            try { address = new URL(address, __sfrHref).href; } catch (_) {}
            let finish;
            const result = new Promise((resolve, reject) => { finish = { resolve, reject }; });
            result.catch(() => {});
            if (/^(blob|data):/i.test(address)) {
              // The content is already in this page: saved like a link on it. The browser does not report how that ends.
              const a = document.createElement('a');
              a.href = address;
              a.download = String(d.name || '');
              a.style.display = 'none';
              (document.body || document.documentElement).appendChild(a);
              a.click();
              a.remove();
              if (isBlob) setTimeout(() => URL.revokeObjectURL(address), 60000);
              setTimeout(() => { __sfrCall(d.onload, { url: address, name: d.name }); finish.resolve(d); }, 0);
              return { result, abort() {} };
            }
            const id = String(__sfrDownloadSeq++);
            const failed = (callback, detail) => {
              if (!__sfrDownloads.delete(id)) return;
              const error = { error: 'not_succeeded', details: detail || '' };
              __sfrCall(callback, error);
              finish.reject(error);
            };
            __sfrDownloads.set(id, {
              update(e) {
                if (e.event === 'progress') {
                  __sfrCall(d.onprogress, { loaded: e.loaded, total: e.total, lengthComputable: e.total > 0, done: e.loaded });
                } else if (e.event === 'load') {
                  __sfrDownloads.delete(id);
                  __sfrCall(d.onload, { url: address, name: d.name });
                  finish.resolve(d);
                } else if (e.event === 'timeout') {
                  failed(typeof d.ontimeout === 'function' ? d.ontimeout : d.onerror, e.detail);
                } else {
                  failed(d.onerror, e.event === 'abort' ? 'aborted' : e.detail);
                }
              }
            });
            __sfrBridge('download', {
              downloadId: id, url: address, name: String(d.name || ''), headers: d.headers || {}, saveAs: d.saveAs === true || d.conflictAction === 'prompt'
            }).catch(err => failed(d.onerror, String(err)));
            return { result, abort() { __sfrBridge('abortDownload', { downloadId: id }).catch(__sfrReport); } };
          }
          function GM_download(urlOrDetails, name) {
            const { abort } = __sfrDownload(urlOrDetails, name);
            return { abort };
          }
          // Everything a browser's own request can send, except a stream.
          async function __sfrBody(data) {
            if (data === undefined || data === null || typeof data === 'string') return {};
            const response = new Response(data);
            const bytes = new Uint8Array(await response.arrayBuffer());
            let binary = '';
            for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
            return { dataBase64: btoa(binary), contentType: response.headers.get('content-type') || 'application/octet-stream' };
          }
          function GM_xmlhttpRequest(details) {
            const d = details || {};
            let address = String(d.url || '');
            try { address = new URL(address, __sfrHref).href; } catch (_) {}
            const reqPayload = {
              requestId: __sfrDocument + ':' + __sfrRequestSeq++,
              method: String(d.method || 'GET'),
              url: address,
              headers: d.headers || {},
              data: typeof d.data === 'string' ? d.data : undefined,
              cookie: typeof d.cookie === 'string' ? d.cookie : undefined,
              overrideMimeType: typeof d.overrideMimeType === 'string' ? d.overrideMimeType : undefined,
              timeout: typeof d.timeout === 'number' ? d.timeout : 30000,
              responseType: d.responseType || 'text',
              anonymous: Boolean(d.anonymous)
            };
            let finished = false;
            function __sfrAborted() {
              if (finished) return;
              finished = true;
              const evt = { context: d.context, error: 'aborted', status: 0, statusText: '', responseText: '', readyState: 4 };
              if (typeof d.onabort === 'function') d.onabort(evt);
              if (typeof d.onloadend === 'function') d.onloadend(evt);
            }
            if (typeof d.onloadstart === 'function') {
              try { d.onloadstart({ context: d.context, readyState: 1 }); } catch (_) {}
            }
            __sfrBody(d.data).then(body => {
              if (finished) throw new Error('ABORTED');
              return __sfrBridge('xmlhttpRequest', Object.assign(reqPayload, body));
            }).then(res => {
              if (finished) return;
              finished = true;
              let response = res.responseText;
              if (reqPayload.responseType === 'json') {
                try { response = JSON.parse(res.responseText); } catch (_) {}
              } else if (reqPayload.responseType === 'arraybuffer' && res.responseBase64) {
                response = __sfrBytes(res.responseBase64).buffer;
              } else if (reqPayload.responseType === 'blob' && res.responseBase64) {
                response = new Blob([__sfrBytes(res.responseBase64)], { type: res.responseType || '' });
              }
              const evt = Object.assign({ context: d.context, response }, res);
              if (typeof d.onreadystatechange === 'function') d.onreadystatechange(evt);
              if (typeof d.onload === 'function') d.onload(evt);
              if (typeof d.onloadend === 'function') d.onloadend(evt);
            }).catch(err => {
              const errStr = String(err);
              if (errStr.includes('ABORTED')) return __sfrAborted();
              if (finished) {
                console.error('[Safarier UserScript]', __sfrMeta.name, err);
                return;
              }
              finished = true;
              const evt = { context: d.context, error: errStr, status: 0, statusText: errStr, responseText: '' };
              if (errStr.includes('TIMEOUT:') && typeof d.ontimeout === 'function') {
                d.ontimeout(evt);
              } else if (typeof d.onerror === 'function') {
                d.onerror(evt);
              }
              if (typeof d.onloadend === 'function') d.onloadend(evt);
            });
            return {
              abort() {
                if (finished) return;
                __sfrBridge('abortRequest', { requestId: reqPayload.requestId }).catch(() => {});
                __sfrAborted();
              }
            };
          }
          const GM = {
            info: GM_info,
            log: GM_log,
            async getValue(key, defaultValue) {
              try {
                const res = await __sfrBridge('getValue', { key: String(key) });
                if (res && res.found) return res.value;
                return defaultValue;
              } catch (_) {
                return GM_getValue(key, defaultValue);
              }
            },
            async setValue(key, value) { await __sfrSetValue(key, value); },
            async deleteValue(key) { await __sfrDeleteValue(key); },
            async listValues() {
              try {
                const res = await __sfrBridge('listValues', {});
                return Array.isArray(res && res.keys) ? res.keys : GM_listValues();
              } catch (_) {
                return GM_listValues();
              }
            },
            async getValues(keysOrDefaults) { return GM_getValues(keysOrDefaults); },
            async setValues(values) { GM_setValues(values); },
            async deleteValues(keys) { GM_deleteValues(keys); },
            async addValueChangeListener(key, callback) { return GM_addValueChangeListener(key, callback); },
            async removeValueChangeListener(id) { GM_removeValueChangeListener(id); },
            addStyle: GM_addStyle,
            setClipboard: GM_setClipboard,
            openInTab(url, options) { return __sfrOpenTab(url, options).ready; },
            async registerMenuCommand(name, callback, options) { return GM_registerMenuCommand(name, callback, options); },
            async unregisterMenuCommand(id) { GM_unregisterMenuCommand(id); },
            notification: __sfrNotify,
            async getResourceText(name) { return GM_getResourceText(name); },
            async getResourceURL(name) { return GM_getResourceURL(name); },
            async getResourceUrl(name) { return GM_getResourceURL(name); },
            download(urlOrDetails, name) {
              const { result, abort } = __sfrDownload(urlOrDetails, name);
              return Object.assign(result, { abort });
            },
            xmlHttpRequest: GM_xmlhttpRequest
          };

          function __sfrRunUserScript() {
            __sfrBridge('lifecycle', { event: 'matched', url: __sfrHref }).catch(() => {});
            try {
        \(source)
            } catch (err) {
              const detail = (err && err.stack) ? String(err.stack) : String(err);
              console.error('[Safarier UserScript]', __sfrMeta.name, err);
              __sfrBridge('lifecycle', { event: 'error', url: __sfrHref, detail }).catch(() => {});
            }
          }

          if (\(isIdle)) {
            if (typeof window.requestIdleCallback === 'function') {
              window.requestIdleCallback(__sfrRunUserScript, { timeout: 1000 });
            } else {
              setTimeout(__sfrRunUserScript, 0);
            }
          } else {
            __sfrRunUserScript();
          }
        })();
        """
    }

    private static func serializeJSON(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return UserScriptMatcher.escapingLineSeparators(text)
    }

    private static func stringLiteral(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed) else { return "\"\"" }
        return UserScriptMatcher.escapingLineSeparators(String(decoding: data, as: UTF8.self))
    }
}

public enum UserScriptSupport {
    /// 将当前 Profile 启用的油猴脚本挂载到 `WKWebViewConfiguration.userContentController`。
    /// 未启用任何脚本时不向 WebKit 注入任何脚本或消息处理器。
    @MainActor
    public static func attach(
        profile: Profile,
        workspace: SafarierWorkspace,
        to configuration: WKWebViewConfiguration,
        proxy: ProxySettings? = nil,
        proxyPassword: String? = nil
    ) throws -> (runtime: UserScriptRuntime?, state: CapabilityState) {
        let runtime = try UserScriptRuntime(
            profileID: profile.id,
            workspace: workspace,
            userContentController: configuration.userContentController,
            proxy: proxy,
            proxyPassword: proxyPassword,
            allowsLocalNetwork: profile.allowsLocalNetworkAccess,
            isTemporary: profile.mode == .ephemeral,
            configuration: configuration
        )
        if profile.mode == .ephemeral {
            // Version 1.7.0 wrote the values of temporary environments to disk.
            try? FileManager.default.removeItem(at: workspace.userScriptStorageDirectory.appendingPathComponent(profile.id.uuidString, isDirectory: true))
        }
        let loaded = runtime.reload()
        let state: CapabilityState = loaded.isEmpty
            ? .notRequested
            : .active("\(loaded.count) userscript(s) injected via WKUserScript")
        return (runtime, state)
    }
}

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
    /// Address to open, whether to switch to it, and the address of the page the script runs in.
    public var onOpenTab: (@MainActor (URL, Bool, URL) -> Void)?

    private let valueStore: UserScriptValueStore
    private let urlSession: URLSession
    private var activeBindings: [UUID: ScriptBinding] = [:]

    public init(
        profileID: UUID,
        workspace: SafarierWorkspace,
        userContentController: WKUserContentController,
        proxy: ProxySettings? = nil,
        proxyPassword: String? = nil
    ) throws {
        self.profileID = profileID
        self.workspace = workspace
        self.userContentController = userContentController
        self.valueStore = UserScriptValueStore(baseDirectory: workspace.userScriptStorageDirectory)
        self.urlSession = try Self.makeURLSession(proxy: proxy, password: proxyPassword)
        super.init()
    }

    private static func makeURLSession(proxy: ProxySettings?, password: String?) throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        try ProxyConfigurationBuilder.apply(proxy, password: password, to: config)
        return URLSession(configuration: config)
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

    private func invalidateActiveBindings() {
        generation &+= 1
        for binding in activeBindings.values {
            userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName, contentWorld: binding.world)
        }
        activeBindings.removeAll()
    }

    public func stop() {
        invalidateActiveBindings()
        userContentController.removeAllUserScripts()
        loadedScripts = []
        urlSession.invalidateAndCancel()
    }

    private func log(_ message: String) {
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

        let records = (try? workspace.enabledUserScripts(for: profileID)) ?? []
        if records.isEmpty {
            loadedScripts = []
            return []
        }

        let currentGeneration = generation
        var injected: [SafarierUserScriptRecord] = []
        for record in records {
            guard let source = try? workspace.userScriptSource(for: record.id) else {
                log("skip unreadable script \(record.name) (\(record.id.uuidString))")
                continue
            }
            let privileged = record.requiresIsolatedWorld
            let injectionTime: WKUserScriptInjectionTime = record.runAt == .documentStart ? .atDocumentStart : .atDocumentEnd
            if privileged {
                let world = Self.contentWorld(for: record.id)
                let sessionToken = UUID().uuidString
                let initialValues = valueStore.allValues(profileID: profileID, scriptID: record.id)
                let wrapped = Self.wrapScript(record: record, source: source, initialValues: initialValues, bridgeToken: sessionToken)
                let userScript = WKUserScript(
                    source: wrapped,
                    injectionTime: injectionTime,
                    forMainFrameOnly: record.noFrames,
                    in: world
                )
                userContentController.addUserScript(userScript)
                if activeBindings[record.id] != nil {
                    userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName, contentWorld: world)
                }
                let proxy = ScriptMessageHandlerProxy(
                    runtime: self,
                    scriptID: record.id,
                    boundWorld: world,
                    sessionToken: sessionToken,
                    generation: currentGeneration
                )
                userContentController.addScriptMessageHandler(proxy, contentWorld: world, name: Self.messageHandlerName)
                activeBindings[record.id] = ScriptBinding(
                    scriptID: record.id,
                    world: world,
                    sessionToken: sessionToken,
                    generation: currentGeneration,
                    record: record,
                    handler: proxy
                )
            } else {
                let wrapped = Self.wrapScript(record: record, source: source, initialValues: [:], bridgeToken: "")
                let userScript = WKUserScript(
                    source: wrapped,
                    injectionTime: injectionTime,
                    forMainFrameOnly: record.noFrames,
                    in: .page
                )
                userContentController.addUserScript(userScript)
            }
            injected.append(record)
        }

        loadedScripts = injected
        let summary = injected.map { "\($0.name)@\($0.version) (\($0.runAt.rawValue))" }.joined(separator: ", ")
        log("loaded \(injected.count) script(s) for profile \(profileID.uuidString) (gen=\(currentGeneration)): \(summary)")
        return injected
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

        guard let frameURL = message.frameInfo.request.url else {
            log("denied \(action) for \(record.name): missing frame request URL")
            replyHandler(nil, "Missing frame request URL")
            return
        }

        guard UserScriptMatcher.matches(url: frameURL, metadata: record.metadata) else {
            log("denied \(action) for \(record.name) on unmatched origin \(Self.sanitizedURLForLog(frameURL))")
            replyHandler(nil, "Page origin does not match script @match/@include rules")
            return
        }

        guard record.allowsGrant(action) else {
            log("denied \(action) for \(record.name): missing @grant")
            replyHandler(nil, "Action '\(action)' is not permitted by script @grant declarations")
            return
        }

        let scriptName = "\(record.name)@\(record.version)"

        switch action {
        case "lifecycle":
            let event = payload["event"] as? String ?? "unknown"
            let url = payload["url"] as? String ?? ""
            let detail = payload["detail"] as? String ?? ""
            if detail.isEmpty {
                log("\(event) \(scriptName) on \(url)")
            } else {
                log("\(event) \(scriptName) on \(url): \(detail)")
            }
            replyHandler(["ok": true], nil)

        case "log":
            let text = payload["message"] as? String ?? ""
            log("log [\(scriptName)]: \(text)")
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
            let value = payload["value"] ?? NSNull()
            valueStore.setValue(value, profileID: profileID, scriptID: scriptID, key: key)
            replyHandler(["ok": true], nil)

        case "deleteValue":
            guard let key = payload["key"] as? String else {
                replyHandler(nil, "Missing key")
                return
            }
            valueStore.deleteValue(profileID: profileID, scriptID: scriptID, key: key)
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
            let active = payload["active"] as? Bool ?? true
            log("openInTab [\(scriptName)]: \(Self.sanitizedURLForLog(url)) (active=\(active))")
            onOpenTab?(url, active, frameURL)
            replyHandler(["ok": true], nil)

        case "notification":
            let title = payload["title"] as? String ?? scriptName
            let text = payload["text"] as? String ?? ""
            log("notification [\(title)]: \(text)")
            replyHandler(["ok": true], nil)

        case "xmlhttpRequest":
            performXMLHttpRequest(scriptName: scriptName, payload: payload, replyHandler: replyHandler)

        default:
            replyHandler(nil, "Unsupported GM action: \(action)")
        }
    }

    private func performXMLHttpRequest(
        scriptName: String,
        payload: [String: Any],
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let rawURL = payload["url"] as? String, let url = URL(string: rawURL) else {
            replyHandler(nil, "Invalid URL for GM_xmlhttpRequest")
            return
        }
        guard UserScriptRequestPolicy.isWebAddress(url) else {
            log("denied xhr [\(scriptName)]: not a web address")
            replyHandler(nil, UserScriptRequestPolicy.Refusal.unsupportedScheme.localizedDescription)
            return
        }
        let method = (payload["method"] as? String ?? "GET").uppercased()
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeoutMs = payload["timeout"] as? Double, timeoutMs > 0 {
            request.timeoutInterval = max(1, timeoutMs / 1000.0)
        } else {
            request.timeoutInterval = 30
        }
        if let headers = payload["headers"] as? [String: String] {
            for (k, v) in headers {
                request.setValue(v, forHTTPHeaderField: k)
            }
        }
        if let dataStr = payload["data"] as? String {
            request.httpBody = Data(dataStr.utf8)
        }
        let anonymous = payload["anonymous"] as? Bool ?? false
        if anonymous {
            request.httpShouldHandleCookies = false
        }
        let responseType = (payload["responseType"] as? String ?? "text").lowercased()
        let startedAt = Date()

        let session = self.urlSession
        let delegate = UserScriptRequestDelegate()
        Task {
            do {
                let (data, response) = try await session.data(for: request, delegate: delegate)
                if let refusal = delegate.refusal { throw refusal }
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                let http = response as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                let statusText = HTTPURLResponse.localizedString(forStatusCode: status)
                let finalURL = response.url?.absoluteString ?? rawURL
                var headerLines: [String] = []
                if let allHeaders = http?.allHeaderFields {
                    for (k, v) in allHeaders {
                        headerLines.append("\(k): \(v)")
                    }
                }
                let responseText = String(decoding: data, as: UTF8.self)
                var result: [String: Any] = [
                    "status": status,
                    "statusText": statusText,
                    "finalUrl": finalURL,
                    "responseHeaders": headerLines.joined(separator: "\r\n"),
                    "responseText": responseText,
                    "readyState": 4,
                ]
                if responseType == "arraybuffer" || responseType == "blob" {
                    result["responseBase64"] = data.base64EncodedString()
                }
                let safeURL = Self.sanitizedURLForLog(url)
                await MainActor.run {
                    self.log("xhr [\(scriptName)] \(method) \(safeURL) -> HTTP \(status) (\(elapsedMs)ms)")
                    replyHandler(result, nil)
                }
            } catch let failure {
                let error: any Error = delegate.refusal ?? failure
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                let isTimeout = (error as NSError).code == NSURLErrorTimedOut
                let safeURL = Self.sanitizedURLForLog(url)
                await MainActor.run {
                    self.log("xhr error [\(scriptName)] \(method) \(safeURL) (\(elapsedMs)ms): \(error.localizedDescription)")
                    if isTimeout {
                        replyHandler(nil, "TIMEOUT: \(error.localizedDescription)")
                    } else {
                        replyHandler(nil, error.localizedDescription)
                    }
                }
            }
        }
    }

    // MARK: - JS 包装与 URL 匹配门控

    public static func wrapScript(
        record: SafarierUserScriptRecord,
        source: String,
        initialValues: [String: Any],
        bridgeToken: String = ""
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
          'use strict';
          const __sfrMeta = \(metaJSON);
          if (__sfrMeta.noFrames && window.self !== window.top) return;

          function __sfrEscapeRegex(str) {
            return str.replace(/[.+?^${}()|[\\]\\\\]/g, '\\\\$&');
          }
          function __sfrGlobMatch(glob, target) {
            const re = new RegExp('^' + __sfrEscapeRegex(glob).replace(/\\*/g, '.*') + '$');
            return re.test(target);
          }
          function __sfrGlobOrRegex(pattern, href) {
            const p = String(pattern || '').trim();
            if (p.length >= 2 && p.startsWith('/')) {
              const last = p.lastIndexOf('/');
              if (last > 0) {
                try {
                  return new RegExp(p.slice(1, last), p.slice(last + 1)).test(href);
                } catch (_) {}
              }
            }
            return __sfrGlobMatch(p, href);
          }
          function __sfrMatchPattern(pattern, href) {
            const p = String(pattern || '').trim();
            if (p === '<all_urls>' || p === '*') return true;
            const sep = p.indexOf('://');
            if (sep < 0) return __sfrGlobOrRegex(p, href);
            let urlObj;
            try { urlObj = new URL(href); } catch (_) { return false; }
            const pScheme = p.slice(0, sep).toLowerCase();
            const uScheme = urlObj.protocol.replace(/:$/, '').toLowerCase();
            if (pScheme === '*') {
              if (uScheme !== 'http' && uScheme !== 'https') return false;
            } else if (pScheme !== uScheme) {
              return false;
            }
            const rest = p.slice(sep + 3);
            const slash = rest.indexOf('/');
            const pHost = (slash < 0 ? rest : rest.slice(0, slash)).toLowerCase();
            const pPath = slash < 0 ? '/*' : rest.slice(slash);
            const uHost = urlObj.hostname.toLowerCase();
            const uHostPort = urlObj.host.toLowerCase();
            if (pHost !== '*') {
              if (pHost.startsWith('*.')) {
                const suffix = pHost.slice(2);
                if (uHost !== suffix && !uHost.endsWith('.' + suffix) && uHostPort !== suffix && !uHostPort.endsWith('.' + suffix)) return false;
              } else if (pHost.includes(':')) {
                if (!__sfrGlobMatch(pHost, uHostPort)) return false;
              } else {
                if (!__sfrGlobMatch(pHost, uHost)) return false;
              }
            }
            const uPath = (urlObj.pathname || '/') + (urlObj.search || '') + (urlObj.hash || '');
            return __sfrGlobMatch(pPath, uPath);
          }

          const __sfrHref = window.location.href;
          for (const ex of __sfrMeta.excludeMatches) { if (__sfrMatchPattern(ex, __sfrHref)) return; }
          for (const ex of __sfrMeta.excludes) { if (__sfrGlobOrRegex(ex, __sfrHref)) return; }
          let __sfrMatched = false;
          for (const m of __sfrMeta.matches) { if (__sfrMatchPattern(m, __sfrHref)) { __sfrMatched = true; break; } }
          if (!__sfrMatched) {
            for (const inc of __sfrMeta.includes) { if (__sfrGlobOrRegex(inc, __sfrHref)) { __sfrMatched = true; break; } }
          }
          if (!__sfrMatched) return;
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

          const __sfrStore = Object.assign(Object.create(null), \(storageJSON));
          const __sfrScriptId = __sfrMeta.id;
          const __sfrToken = \(serializeJSON(["t": bridgeToken])).t;
          const __sfrListeners = new Map();
          let __sfrListenerSeq = 1;

          function __sfrBridge(action, extra) {
            const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(Self.messageHandlerName);
            if (!handler || typeof handler.postMessage !== 'function') {
              return Promise.reject(new Error('Safarier GM bridge unavailable'));
            }
            return handler.postMessage(Object.assign({
              token: __sfrToken,
              action,
              scriptId: __sfrScriptId,
              scriptName: __sfrMeta.name + '@' + __sfrMeta.version
            }, extra || {}));
          }

          function __sfrNotifyListeners(key, oldVal, newVal) {
            for (const entry of __sfrListeners.values()) {
              if (entry.key === key) {
                try { entry.cb(key, oldVal, newVal, false); } catch (_) {}
              }
            }
          }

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
          function GM_setValue(key, value) {
            const k = String(key);
            const prev = __sfrStore[k];
            __sfrStore[k] = value;
            __sfrNotifyListeners(k, prev, value);
            __sfrBridge('setValue', { key: k, value }).catch(() => {});
          }
          function GM_deleteValue(key) {
            const k = String(key);
            const prev = __sfrStore[k];
            delete __sfrStore[k];
            __sfrNotifyListeners(k, prev, undefined);
            __sfrBridge('deleteValue', { key: k }).catch(() => {});
          }
          function GM_listValues() {
            return Object.keys(__sfrStore);
          }
          function GM_getValues(keysOrDefaults) {
            const out = {};
            if (Array.isArray(keysOrDefaults)) {
              for (const k of keysOrDefaults) {
                if (Object.prototype.hasOwnProperty.call(__sfrStore, k)) out[k] = __sfrStore[k];
              }
            } else if (keysOrDefaults && typeof keysOrDefaults === 'object') {
              for (const [k, def] of Object.entries(keysOrDefaults)) {
                out[k] = Object.prototype.hasOwnProperty.call(__sfrStore, k) ? __sfrStore[k] : def;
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
          function GM_openInTab(url, options) {
            const active = typeof options === 'boolean' ? !options : (options && typeof options.active === 'boolean' ? options.active : true);
            __sfrBridge('openInTab', { url: String(url), active }).catch(() => {});
            return { closed: false, close() {} };
          }
          const __sfrMenus = new Map();
          let __sfrMenuSeq = 1;
          function GM_registerMenuCommand(name, callback) {
            const id = __sfrMenuSeq++;
            __sfrMenus.set(id, { name, callback });
            return id;
          }
          function GM_unregisterMenuCommand(id) {
            __sfrMenus.delete(id);
          }
          function GM_notification(detailsOrText, title) {
            const payload = typeof detailsOrText === 'string' ? { text: detailsOrText, title: title || __sfrMeta.name } : (detailsOrText || {});
            __sfrBridge('notification', payload).catch(() => {});
          }
          function GM_getResourceText() { return ''; }
          function GM_getResourceURL() { return ''; }
          function GM_download(urlOrDetails, name) {
            const d = typeof urlOrDetails === 'string' ? { url: urlOrDetails, name } : (urlOrDetails || {});
            const a = document.createElement('a');
            a.href = String(d.url || '');
            if (d.name) a.download = String(d.name);
            a.style.display = 'none';
            (document.body || document.documentElement).appendChild(a);
            a.click();
            a.remove();
            if (typeof d.onload === 'function') d.onload();
            return { abort() {} };
          }
          function GM_xmlhttpRequest(details) {
            const d = details || {};
            const reqPayload = {
              method: d.method || 'GET',
              url: String(d.url || ''),
              headers: d.headers || {},
              data: typeof d.data === 'string' ? d.data : undefined,
              timeout: typeof d.timeout === 'number' ? d.timeout : 30000,
              responseType: d.responseType || 'text',
              anonymous: Boolean(d.anonymous)
            };
            let aborted = false;
            if (typeof d.onloadstart === 'function') {
              try { d.onloadstart({ context: d.context, readyState: 1 }); } catch (_) {}
            }
            __sfrBridge('xmlhttpRequest', reqPayload).then(res => {
              if (aborted) return;
              let response = res.responseText;
              if (reqPayload.responseType === 'json') {
                try { response = JSON.parse(res.responseText); } catch (_) {}
              } else if (reqPayload.responseType === 'arraybuffer' && res.responseBase64) {
                const bin = atob(res.responseBase64);
                const bytes = new Uint8Array(bin.length);
                for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                response = bytes.buffer;
              } else if (reqPayload.responseType === 'blob' && res.responseBase64) {
                const bin = atob(res.responseBase64);
                const bytes = new Uint8Array(bin.length);
                for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                response = new Blob([bytes]);
              }
              const evt = Object.assign({ context: d.context, response }, res);
              if (typeof d.onreadystatechange === 'function') d.onreadystatechange(evt);
              if (typeof d.onload === 'function') d.onload(evt);
              if (typeof d.onloadend === 'function') d.onloadend(evt);
            }).catch(err => {
              if (aborted) return;
              const errStr = String(err);
              const evt = { context: d.context, error: errStr, status: 0, statusText: errStr, responseText: '' };
              if (errStr.includes('TIMEOUT:') && typeof d.ontimeout === 'function') {
                d.ontimeout(evt);
              } else if (typeof d.onerror === 'function') {
                d.onerror(evt);
              }
              if (typeof d.onloadend === 'function') d.onloadend(evt);
            });
            return { abort() { aborted = true; } };
          }
          const GM = {
            info: GM_info,
            log: GM_log,
            async getValue(key, defaultValue) {
              try {
                const res = await __sfrBridge('getValue', { key: String(key) });
                if (res && res.found) {
                  __sfrStore[key] = res.value;
                  return res.value;
                }
                return defaultValue;
              } catch (_) {
                return GM_getValue(key, defaultValue);
              }
            },
            async setValue(key, value) {
              const k = String(key);
              const prev = __sfrStore[k];
              __sfrStore[k] = value;
              __sfrNotifyListeners(k, prev, value);
              await __sfrBridge('setValue', { key: k, value });
            },
            async deleteValue(key) {
              const k = String(key);
              const prev = __sfrStore[k];
              delete __sfrStore[k];
              __sfrNotifyListeners(k, prev, undefined);
              await __sfrBridge('deleteValue', { key: k });
            },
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
            addValueChangeListener: GM_addValueChangeListener,
            removeValueChangeListener: GM_removeValueChangeListener,
            addStyle: GM_addStyle,
            setClipboard: GM_setClipboard,
            openInTab: GM_openInTab,
            registerMenuCommand: GM_registerMenuCommand,
            unregisterMenuCommand: GM_unregisterMenuCommand,
            notification: GM_notification,
            getResourceText: GM_getResourceText,
            getResourceURL: GM_getResourceURL,
            download: GM_download,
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
        return text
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
            proxyPassword: proxyPassword
        )
        let loaded = runtime.reload()
        let state: CapabilityState = loaded.isEmpty
            ? .notRequested
            : .active("\(loaded.count) userscript(s) injected via WKUserScript")
        return (runtime, state)
    }
}

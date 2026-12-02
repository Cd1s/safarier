import AppKit
import Foundation
import WebKit
import SafarierCore

/// 管理单个 Profile 会话的油猴脚本（`.user.js`）注入与 `GM_*` 原生桥接。
/// 仅在当前 Profile 存在已启用脚本时才向 `WKUserContentController` 注册脚本与消息处理器，
/// 零脚本时保持完全零注入、零指纹面。
@MainActor
public final class UserScriptRuntime: NSObject, WKScriptMessageHandlerWithReply {
    public static let messageHandlerName = "safarierGM"

    public let profileID: UUID
    public let workspace: SafarierWorkspace
    public let userContentController: WKUserContentController
    public private(set) var loadedScripts: [SafarierUserScriptRecord] = []
    public var onOpenTab: (@MainActor (URL, Bool) -> Void)?

    private let valueStore: UserScriptValueStore
    private var handlerRegistered = false

    public init(
        profileID: UUID,
        workspace: SafarierWorkspace,
        userContentController: WKUserContentController
    ) {
        self.profileID = profileID
        self.workspace = workspace
        self.userContentController = userContentController
        self.valueStore = UserScriptValueStore(baseDirectory: workspace.userScriptStorageDirectory)
        super.init()
    }

    deinit {
        // userContentController 清理在主线程停止时由 stop() 完成。
    }

    public func stop() {
        if handlerRegistered {
            userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName, contentWorld: .page)
            handlerRegistered = false
        }
    }

    /// 重新从磁盘加载当前 Profile 启用的油猴脚本，并刷新 `WKUserContentController`。
    @discardableResult
    public func reload() -> [SafarierUserScriptRecord] {
        let records = (try? workspace.enabledUserScripts(for: profileID)) ?? []
        userContentController.removeAllUserScripts()

        if records.isEmpty {
            if handlerRegistered {
                userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName, contentWorld: .page)
                handlerRegistered = false
            }
            loadedScripts = []
            return []
        }

        if !handlerRegistered {
            userContentController.addScriptMessageHandler(self, contentWorld: .page, name: Self.messageHandlerName)
            handlerRegistered = true
        }

        var injected: [SafarierUserScriptRecord] = []
        for record in records {
            guard let source = try? workspace.userScriptSource(for: record.id) else { continue }
            let initialValues = valueStore.allValues(profileID: profileID, scriptID: record.id)
            let wrapped = Self.wrapScript(record: record, source: source, initialValues: initialValues)
            let injectionTime: WKUserScriptInjectionTime = record.runAt == .documentStart ? .atDocumentStart : .atDocumentEnd
            let userScript = WKUserScript(
                source: wrapped,
                injectionTime: injectionTime,
                forMainFrameOnly: record.noFrames,
                in: .page
            )
            userContentController.addUserScript(userScript)
            injected.append(record)
        }
        loadedScripts = injected
        return injected
    }

    // MARK: - WKScriptMessageHandlerWithReply

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard message.name == Self.messageHandlerName,
              let payload = message.body as? [String: Any],
              let action = payload["action"] as? String,
              let rawScriptID = payload["scriptId"] as? String,
              let scriptID = UUID(uuidString: rawScriptID) else {
            replyHandler(nil, "Invalid Safarier GM bridge request")
            return
        }

        switch action {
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
            let active = payload["active"] as? Bool ?? true
            onOpenTab?(url, active)
            replyHandler(["ok": true], nil)

        case "notification":
            replyHandler(["ok": true], nil)

        case "xmlhttpRequest":
            performXMLHttpRequest(payload: payload, replyHandler: replyHandler)

        default:
            replyHandler(nil, "Unsupported GM action: \(action)")
        }
    }

    private func performXMLHttpRequest(
        payload: [String: Any],
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let rawURL = payload["url"] as? String, let url = URL(string: rawURL) else {
            replyHandler(nil, "Invalid URL for GM_xmlhttpRequest")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = (payload["method"] as? String ?? "GET").uppercased()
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
        let responseType = (payload["responseType"] as? String ?? "text").lowercased()

        Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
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
                await MainActor.run {
                    replyHandler(result, nil)
                }
            } catch {
                await MainActor.run {
                    replyHandler(nil, error.localizedDescription)
                }
            }
        }
    }

    // MARK: - JS 包装与 URL 匹配门控

    public static func wrapScript(
        record: SafarierUserScriptRecord,
        source: String,
        initialValues: [String: Any]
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

          const __sfrStore = Object.assign(Object.create(null), \(storageJSON));
          const __sfrScriptId = __sfrMeta.id;
          function __sfrBridge(action, extra) {
            const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(Self.messageHandlerName);
            if (!handler || typeof handler.postMessage !== 'function') {
              return Promise.reject(new Error('Safarier GM bridge unavailable'));
            }
            return handler.postMessage(Object.assign({ action, scriptId: __sfrScriptId }, extra || {}));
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

          function GM_getValue(key, defaultValue) {
            return Object.prototype.hasOwnProperty.call(__sfrStore, key) ? __sfrStore[key] : defaultValue;
          }
          function GM_setValue(key, value) {
            __sfrStore[key] = value;
            __sfrBridge('setValue', { key: String(key), value }).catch(() => {});
          }
          function GM_deleteValue(key) {
            delete __sfrStore[key];
            __sfrBridge('deleteValue', { key: String(key) }).catch(() => {});
          }
          function GM_listValues() {
            return Object.keys(__sfrStore);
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
          function GM_xmlhttpRequest(details) {
            const d = details || {};
            const reqPayload = {
              method: d.method || 'GET',
              url: String(d.url || ''),
              headers: d.headers || {},
              data: typeof d.data === 'string' ? d.data : undefined,
              timeout: typeof d.timeout === 'number' ? d.timeout : 30000,
              responseType: d.responseType || 'text'
            };
            let aborted = false;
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
              }
              const evt = Object.assign({ context: d.context, response }, res);
              if (typeof d.onreadystatechange === 'function') d.onreadystatechange(evt);
              if (typeof d.onload === 'function') d.onload(evt);
              if (typeof d.onloadend === 'function') d.onloadend(evt);
            }).catch(err => {
              if (aborted) return;
              const evt = { context: d.context, error: String(err), status: 0, statusText: String(err), responseText: '' };
              if (typeof d.onerror === 'function') d.onerror(evt);
              if (typeof d.onloadend === 'function') d.onloadend(evt);
            });
            return { abort() { aborted = true; } };
          }
          const GM = {
            info: GM_info,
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
              __sfrStore[key] = value;
              await __sfrBridge('setValue', { key: String(key), value });
            },
            async deleteValue(key) {
              delete __sfrStore[key];
              await __sfrBridge('deleteValue', { key: String(key) });
            },
            async listValues() {
              try {
                const res = await __sfrBridge('listValues', {});
                return Array.isArray(res && res.keys) ? res.keys : GM_listValues();
              } catch (_) {
                return GM_listValues();
              }
            },
            addStyle: GM_addStyle,
            setClipboard: GM_setClipboard,
            openInTab: GM_openInTab,
            registerMenuCommand: GM_registerMenuCommand,
            unregisterMenuCommand: GM_unregisterMenuCommand,
            notification: GM_notification,
            xmlHttpRequest: GM_xmlhttpRequest
          };

          function __sfrRunUserScript() {
            try {
        \(source)
            } catch (err) {
              console.error('[Safarier UserScript]', __sfrMeta.name, err);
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
        to configuration: WKWebViewConfiguration
    ) -> (runtime: UserScriptRuntime?, state: CapabilityState) {
        let runtime = UserScriptRuntime(
            profileID: profile.id,
            workspace: workspace,
            userContentController: configuration.userContentController
        )
        let loaded = runtime.reload()
        let state: CapabilityState = loaded.isEmpty
            ? .notRequested
            : .active("\(loaded.count) userscript(s) injected via WKUserScript")
        return (runtime, state)
    }
}

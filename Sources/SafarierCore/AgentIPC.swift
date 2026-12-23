import CryptoKit
import Darwin
import Foundation

/// AI Agent 本地 IPC 动作（对标 citrolabs/ego-lite 的 Space + Code-based / CLI-based 架构）。
public enum AgentCommandAction: String, Codable, Equatable, Sendable {
    case status
    case tabs
    case open
    case snapshot
    case click
    case fill
    case type
    case clickXY
    case wait
    case focus
    case eval
    case evalPage
    case screenshot
    case tabNew
    case tabClose
    case reloadScripts
    case reloadExtensions
    case dialog
    case upload
    case downloads
}

public struct AgentRequest: Codable, Equatable, Sendable {
    public var action: AgentCommandAction
    public var tab: Int?
    public var url: String?
    public var newTab: Bool?
    public var target: String?
    public var value: String?
    public var script: String?
    public var outputPath: String?
    public var x: Double?
    public var y: Double?
    public var delayMs: Double?
    public var timeoutMs: Double?
    /// Name of an embedded frame from a snapshot (`f2`), or `main`.
    public var frame: String?
    /// For `dialog`: `accept` or `dismiss`; without it the open dialog is only reported. `value` is the text for a prompt.
    public var answer: String?
    /// Absolute paths for `upload`.
    public var files: [String]?
    /// For `downloads`: wait until one has ended, the one with this number or the next one not reported by a wait yet.
    public var waits: Bool?
    public var download: Int?
    /// For `wait`: `visible` (the default), `gone`, `enabled`, `load`, `url` or `network-idle`.
    public var condition: String?
    /// For `snapshot`: about how many characters `formatted` may have. An older app ignores it, which does no harm.
    public var limit: Int?

    public init(
        action: AgentCommandAction,
        tab: Int? = nil,
        url: String? = nil,
        newTab: Bool? = nil,
        target: String? = nil,
        value: String? = nil,
        script: String? = nil,
        outputPath: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        delayMs: Double? = nil,
        timeoutMs: Double? = nil,
        frame: String? = nil,
        answer: String? = nil,
        files: [String]? = nil,
        waits: Bool? = nil,
        download: Int? = nil,
        condition: String? = nil,
        limit: Int? = nil
    ) {
        self.action = action
        self.tab = tab
        self.url = url
        self.newTab = newTab
        self.target = target
        self.value = value
        self.script = script
        self.outputPath = outputPath
        self.x = x
        self.y = y
        self.delayMs = delayMs
        self.timeoutMs = timeoutMs
        self.frame = frame
        self.answer = answer
        self.files = files
        self.waits = waits
        self.download = download
        self.condition = condition
        self.limit = limit
    }
}

/// The app and the command can have different versions: an environment keeps running the old app after an update.
/// Unknown response fields are ignored on both sides, but an old app would also ignore a request field it does not know, and
/// then act on the wrong element. So a request that needs something newer is only sent after a look at the app's version.
extension AgentRequest {
    /// 1: apps that do not report a version. 2: frames, dialogs, uploads, downloads, wait conditions.
    public static let currentProtocol = 2

    /// How long the app works on this command before it gives up, in seconds; nil for commands that do not wait for a page.
    /// The command line waits a little longer, so that it can show the app's own message.
    public var timeLimit: TimeInterval? {
        func seconds(_ milliseconds: Double?, default value: Double) -> TimeInterval {
            min(max(milliseconds ?? value, 0), 600_000) / 1000
        }
        switch action {
        case .eval, .evalPage, .click, .fill, .upload, .snapshot, .screenshot, .open, .tabNew:
            return seconds(timeoutMs, default: 15000)
        case .type:
            return seconds(timeoutMs, default: 15000 + Double(value?.count ?? 0) * min(max(delayMs ?? 30, 0), 1000))
        case .clickXY:
            return seconds(timeoutMs, default: 15000 + min(max(delayMs ?? 0, 0), 15000))
        case .wait:
            // These two keep their own time; the rest is for a frame that hangs and for describing the page.
            return seconds(timeoutMs, default: 10000) + 10
        case .downloads:
            return seconds(timeoutMs, default: 60000) + 10
        default:
            return nil
        }
    }

    public var requiredProtocol: Int {
        frame != nil || condition != nil || [.dialog, .upload, .downloads].contains(action) ? 2 : 1
    }

    /// The name of the action, if that is what makes a request unreadable.
    public static func unknownAction(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = object["action"] as? String, AgentCommandAction(rawValue: action) == nil else { return nil }
        return String(action.prefix(40))
    }
}

/// A question that is open over a tab.
public struct AgentDialog: Codable, Equatable, Sendable {
    /// `alert`, `confirm`, `prompt`, `beforeunload`, `file`, `permission`, `login` or `externalApp`.
    public var kind: String
    public var message: String
    public var host: String?
    public var defaultText: String?
    /// Only the person at the computer may accept it; an agent can dismiss it.
    public var needsPerson: Bool

    public init(kind: String, message: String, host: String? = nil, defaultText: String? = nil, needsPerson: Bool = false) {
        self.kind = kind
        self.message = message
        self.host = host
        self.defaultText = defaultText
        self.needsPerson = needsPerson
    }

    /// One line for a person or an agent to read.
    public var summary: String {
        "\(kind)\(host.flatMap { $0.isEmpty ? nil : " from \($0)" } ?? ""): \"\(message)\"" + (defaultText.map { " default=\"\($0)\"" } ?? "")
            + (needsPerson ? " (for the person: use agent focus, or dismiss it)" : "")
    }
}

public struct AgentDownload: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case running, finished, failed
    }

    /// Counts up from 1 while the environment runs.
    public var number: Int
    public var name: String
    public var state: State
    /// Nil until the server has answered and the file has a place.
    public var path: String?
    public var url: String?
    public var receivedBytes: Int64
    public var totalBytes: Int64?
    public var error: String?
    /// The tab it began in, by its number now; nil when that tab is closed.
    public var tab: Int?

    public init(number: Int, name: String, state: State, path: String? = nil, url: String? = nil, receivedBytes: Int64 = 0, totalBytes: Int64? = nil, error: String? = nil, tab: Int? = nil) {
        self.number = number
        self.name = name
        self.state = state
        self.path = path
        self.url = url
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.error = error
        self.tab = tab
    }

    public var summary: String {
        var text = "\(number)  \(state.rawValue)  \(tab.map { "tab \($0)" } ?? "closed tab")  \(path ?? name)"
        if state == .running { text += "  \(receivedBytes)" + (totalBytes.map { " of \($0)" } ?? "") + " bytes" }
        return text + (error.map { "  \($0)" } ?? "")
    }
}

public struct AgentTabInfo: Codable, Equatable, Sendable {
    public var index: Int
    public var title: String
    public var url: String
    public var isActive: Bool
    public var dialog: AgentDialog?

    public init(index: Int, title: String, url: String, isActive: Bool, dialog: AgentDialog? = nil) {
        self.index = index
        self.title = title
        self.url = url
        self.isActive = isActive
        self.dialog = dialog
    }
}

public struct AgentElementRef: Codable, Equatable, Sendable {
    public var ref: String
    public var tag: String
    public var type: String?
    public var label: String

    public var x: Double?
    public var y: Double?
    public var width: Double?
    public var height: Double?
    public var value: String?
    public var checked: Bool?
    public var disabled: Bool?
    public var inViewport: Bool?
    /// The embedded frame that contains the element; nil in the main frame.
    public var frame: String?
    public var role: String?
    public var selected: Bool?
    public var expanded: Bool?
    public var pressed: Bool?
    /// Neither on nor off: `checked` or `pressed` is nil then.
    public var mixed: Bool?
    public var required: Bool?
    public var invalid: Bool?
    public var readonly: Bool?
    /// A file input that the page does not show; it has no position.
    public var hidden: Bool?
    /// Texts of the choices of a `select`, at most 30.
    public var options: [String]?

    public init(ref: String, tag: String, type: String? = nil, label: String,
                x: Double? = nil, y: Double? = nil, width: Double? = nil, height: Double? = nil,
                value: String? = nil, checked: Bool? = nil, disabled: Bool? = nil, inViewport: Bool? = nil,
                frame: String? = nil, role: String? = nil, selected: Bool? = nil, expanded: Bool? = nil, pressed: Bool? = nil,
                mixed: Bool? = nil, required: Bool? = nil, invalid: Bool? = nil, readonly: Bool? = nil, hidden: Bool? = nil, options: [String]? = nil) {
        self.ref = ref
        self.tag = tag
        self.type = type
        self.label = label
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.value = value
        self.checked = checked
        self.disabled = disabled
        self.inViewport = inViewport
        self.frame = frame
        self.role = role
        self.selected = selected
        self.expanded = expanded
        self.pressed = pressed
        self.mixed = mixed
        self.required = required
        self.invalid = invalid
        self.readonly = readonly
        self.hidden = hidden
        self.options = options
    }
}

public struct AgentFrameInfo: Codable, Equatable, Sendable {
    public var name: String
    public var url: String?
    public var title: String?
    /// Reference of the element that shows the frame; nil when it could not be told apart from others.
    public var element: String?

    public init(name: String, url: String? = nil, title: String? = nil, element: String? = nil) {
        self.name = name
        self.url = url
        self.title = title
        self.element = element
    }
}

public struct AgentSnapshotPayload: Codable, Equatable, Sendable {
    public var title: String
    public var url: String
    public var textSummary: String
    public var elements: [AgentElementRef]
    public var formatted: String
    public var frames: [AgentFrameInfo]?

    public init(title: String, url: String, textSummary: String, elements: [AgentElementRef], formatted: String, frames: [AgentFrameInfo]? = nil) {
        self.title = title
        self.url = url
        self.textSummary = textSummary
        self.elements = elements
        self.formatted = formatted
        self.frames = frames
    }
}

public struct AgentResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var profileID: String?
    public var profileName: String?
    public var message: String?
    public var error: String?
    public var tabs: [AgentTabInfo]?
    public var snapshot: AgentSnapshotPayload?
    public var evalResultJSON: String?
    public var screenshotPath: String?
    /// Reported with the tab list.
    public var protocolVersion: Int?
    /// A dialog that is open over the tab the request was for.
    public var dialog: AgentDialog?
    public var downloads: [AgentDownload]?

    public init(
        ok: Bool,
        profileID: String? = nil,
        profileName: String? = nil,
        message: String? = nil,
        error: String? = nil,
        tabs: [AgentTabInfo]? = nil,
        snapshot: AgentSnapshotPayload? = nil,
        evalResultJSON: String? = nil,
        screenshotPath: String? = nil,
        protocolVersion: Int? = nil,
        dialog: AgentDialog? = nil,
        downloads: [AgentDownload]? = nil
    ) {
        self.ok = ok
        self.profileID = profileID
        self.profileName = profileName
        self.message = message
        self.error = error
        self.tabs = tabs
        self.snapshot = snapshot
        self.evalResultJSON = evalResultJSON
        self.screenshotPath = screenshotPath
        self.protocolVersion = protocolVersion
        self.dialog = dialog
        self.downloads = downloads
    }
}

public enum AgentIPCError: Error, LocalizedError, Equatable {
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case connectionFailed(String, Int32)
    case writeFailed(Int32)
    case readTimeout
    case emptyResponse
    case messageTooLarge
    case invalidResponse(String)
    case remoteError(String)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return L10n.text("Socket 路径超过系统限制：%@", path)
        case .socketCreationFailed(let code):
            return L10n.text("创建 Unix Socket 失败（errno %d）", code)
        case .connectionFailed(let path, let code):
            return L10n.text("无法连接到环境 Agent Socket（%@, errno %d）", path, code)
        case .writeFailed(let code):
            return L10n.text("向 Agent Socket 发送请求失败（errno %d）", code)
        case .readTimeout:
            return L10n.text("等待 Agent 响应超时")
        case .messageTooLarge:
            return L10n.text("Agent 消息超过 8 MiB 限制")
        case .emptyResponse:
            return L10n.text("Agent 返回了空响应")
        case .invalidResponse(let detail):
            return L10n.text("无法解析 Agent 响应：%@", detail)
        case .remoteError(let message):
            return message
        }
    }
}

public enum AgentSocketPath {
    /// Darwin `sockaddr_un.sun_path` 上限 104 字节；若工作区位于深层临时目录，自动映射为短路径并通过符号链接关联。
    /// The short path is in the user's own cache folder: in `/tmp` another account could take the name first and receive
    /// what the command line sends. A user name of eight letters is already long enough to need it.
    public static func bindablePath(for socketURL: URL) -> String {
        let raw = socketURL.path
        if raw.utf8.count < 100 {
            return raw
        }
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return shortDirectory + "safarier-\(hex).sock"
    }

    /// `/var/folders/…/C/`, which only the user can open. Unlike the temporary folder next to it, macOS does not clean it up.
    private static let shortDirectory: String = {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
        let path = String(cString: buffer)
        return length > 0 && path.hasPrefix("/") && path.utf8.count < 60 ? (path.hasSuffix("/") ? path : path + "/") : "/tmp/"
    }()

    public static func fillAddress(_ path: String, into addr: inout sockaddr_un) throws {
        let utf8 = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count <= maxLen else {
            throw AgentIPCError.socketPathTooLong(path)
        }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in utf8.enumerated() {
                buffer[index] = UInt8(bitPattern: byte)
            }
        }
    }
}

/// Bounded newline-delimited JSON transport shared by the CLI and Runner.
public enum AgentWireIO {
    public static let maximumMessageBytes = 8 * 1024 * 1024

    public static func writeAll(_ data: Data, to fd: Int32) throws {
        guard data.count <= maximumMessageBytes else { throw AgentIPCError.messageTooLarge }
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count > 0 { offset += count }
                else if count < 0 && errno == EINTR { continue }
                else { throw AgentIPCError.writeFailed(errno) }
            }
        }
    }
}

public enum AgentIPCClient {
    /// 发送请求并等待响应。在主线程调用时会自动转动 RunLoop，避免同进程测试死锁。
    public static func send(_ request: AgentRequest, to socketURL: URL, timeout: TimeInterval = 20) throws -> AgentResponse {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Result<AgentResponse, Error>?
            var result: Result<AgentResponse, Error>? {
                get { lock.lock(); defer { lock.unlock() }; return stored }
                set { lock.lock(); defer { lock.unlock() }; stored = newValue }
            }
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let response = try sendBlocking(request, to: socketURL, timeout: timeout)
                box.result = .success(response)
            } catch {
                box.result = .failure(error)
            }
            semaphore.signal()
        }

        let deadline = Date().addingTimeInterval(timeout + 1)
        if Thread.isMainThread {
            while box.result == nil && Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
            }
        } else {
            _ = semaphore.wait(timeout: .now() + timeout + 1)
        }

        guard let result = box.result else {
            throw AgentIPCError.readTimeout
        }
        return try result.get()
    }

    /// Fails when the running app is too old for `request`, instead of letting it act on something else.
    public static func checkSupport(for request: AgentRequest, at socketURL: URL) throws {
        guard request.requiredProtocol > 1 else { return }
        let status = try send(AgentRequest(action: .status), to: socketURL)
        guard (status.protocolVersion ?? 1) >= request.requiredProtocol else {
            throw AgentIPCError.remoteError(L10n.text("这个环境仍在运行旧版 Safarier，不支持此命令；请关闭环境后重新打开。"))
        }
    }

    /// 等待指定环境的 Socket 就绪并返回 `status` 响应。
    @discardableResult
    public static func waitUntilReady(socketURL: URL, timeout: TimeInterval = 10) throws -> AgentResponse {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error = AgentIPCError.readTimeout
        while Date() < deadline {
            do {
                let response = try send(AgentRequest(action: .status), to: socketURL, timeout: 1.5)
                if response.ok { return response }
            } catch {
                lastError = error
            }
            if Thread.isMainThread {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            } else {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        throw lastError
    }

    private static func sendBlocking(_ request: AgentRequest, to socketURL: URL, timeout: TimeInterval) throws -> AgentResponse {
        let connectPath: String = {
            let resolved = socketURL.resolvingSymlinksInPath().path
            if resolved.utf8.count < 100 && FileManager.default.fileExists(atPath: resolved) {
                return resolved
            }
            return AgentSocketPath.bindablePath(for: socketURL)
        }()

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentIPCError.socketCreationFailed(errno) }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let wholeSeconds = Int(timeout)
        let microseconds = Int32((timeout - Double(wholeSeconds)) * 1_000_000)
        var tv = timeval(tv_sec: wholeSeconds, tv_usec: microseconds)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        try AgentSocketPath.fillAddress(connectPath, into: &addr)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            throw AgentIPCError.connectionFailed(socketURL.path, errno)
        }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        try AgentWireIO.writeAll(payload, to: fd)
        shutdown(fd, SHUT_WR)

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard responseData.count + count <= AgentWireIO.maximumMessageBytes else { throw AgentIPCError.messageTooLarge }
                responseData.append(buffer, count: count)
                if buffer[0..<count].contains(0x0A) { break }
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw AgentIPCError.readTimeout
            }
        }

        if let newline = responseData.firstIndex(of: 0x0A) {
            responseData = responseData.prefix(upTo: newline)
        }
        guard !responseData.isEmpty else {
            throw AgentIPCError.emptyResponse
        }
        do {
            return try JSONDecoder().decode(AgentResponse.self, from: responseData)
        } catch {
            throw AgentIPCError.invalidResponse(String(decoding: responseData, as: UTF8.self))
        }
    }
}

public enum AgentSkillGuide {
    /// Idempotently synchronize only Safarier's guide, preserving other installed skills.
    @discardableResult
    public static func install(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> [URL] {
        let data = Data(markdown.utf8)
        let targets = [".claude", ".claude-ifrr", ".agents"].map {
            homeDirectory.appendingPathComponent("\($0)/skills/safarier-browser/SKILL.md")
        }
        for target in targets {
            if (try? Data(contentsOf: target)) == data { continue }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        }
        return targets
    }

    public static let markdown = #"""
    ---
    name: safarier-browser
    description: Control Safarier browser profiles through its local CLI for authorized browsing, form testing, snapshots, screenshots and human-assisted workflows. Use when a task needs Safarier profile storage or proxy isolation.
    ---

    # Safarier browser automation

    Use the installed executable, even when `safarier` is absent from PATH:

    ```sh
    SF=/Applications/Safarier.app/Contents/MacOS/Safarier
    "$SF" agent spaces
    ```

    In interactive shells, `alias safarier='/Applications/Safarier.app/Contents/MacOS/Safarier'` is optional. For a custom installation, use that app's executable path instead. CLI syntax below assumes the `SF` variable above.

    ## Workflow

    1. Choose an existing profile by UUID or exact name. Open it without taking foreground focus:
       ```sh
       "$SF" agent open "Test Space" https://example.com --background
       "$SF" agent snapshot "Test Space"
       ```
    2. Read the snapshot. Each visible interactive element has an `eN` reference, its accessible name (label, `aria-labelledby`, `alt`, text, title or placeholder), viewport center `@(x,y widthxheight)`, value and state: `checked`, `selected`, `expanded`, `pressed` with `=true` or `=false`, and `mixed`, `required`, `invalid`, `readonly`, `disabled` when they apply. Content of open shadow trees is included, and selectors find it too. A `select` lists its options; `fill` takes the value or the visible text of one. Password values are redacted. A snapshot is about 20000 characters long at most (`--max-chars N` changes that): on a larger page the text is cut first, then elements far outside the viewport, and a note says how many. Offscreen coordinates are marked; scroll and take another snapshot before using them. References last until a new snapshot or document replacement; take a fresh snapshot after navigation or structural changes.
    3. Fill controlled forms or type through segmented inputs:
       ```sh
       "$SF" agent fill "Test Space" e1 user@example.com
       "$SF" agent click "Test Space" e2
       "$SF" agent wait "Test Space" 'input[autocomplete="one-time-code"]'
       "$SF" agent type "Test Space" 'input[autocomplete="one-time-code"]' 123456 --delay-ms 30
       ```
       Use an OTP supplied by the user or an authorized test fixture. `type` follows the active element on each character, including auto-advancing single-character inputs. `fill` uses native value setters and beforeinput/input/change events; `beforeinput` cancellation is honored. Site-specific controls may still need their own interaction flow.
    4. Re-snapshot and verify the result before a consequential action. A successful command means the interaction was dispatched, not that an account was created or a transaction completed.

    ## Embedded frames

    A snapshot covers the frames that can be seen, cross-origin ones included. Each has a heading `Frame f1 in [e4]`, and its elements have references such as `f1e2`; coordinates are those of the whole page and work with `click-xy`. A frame keeps its name as long as it exists.

    ```sh
    "$SF" agent fill "Test Space" f1e2 "Example Name"
    "$SF" agent click "Test Space" 'button[type=submit]' --frame f1
    "$SF" agent eval "Test Space" 'return location.href;' --frame f1
    ```

    `click`, `fill`, `type`, `wait` and `eval` accept `--frame NAME` (`main` for the main frame). Without it, a selector is looked up in the main frame first and then in the others; if several of them match, the command stops and names them. `click`, `fill` and `type` need an element that is visible, in a visible frame; the error names a hidden match. Only a file input may be hidden, because pages put their own button in front of it. `wait` looks in all frames, `eval` runs in the main one. A reference into a frame that was removed or went to another page fails: take a new snapshot.

    ## Dialogs

    `alert`, `confirm`, `prompt` and the question before a page with unsaved input is replaced by another one stop the page until someone answers. Closing a tab or window does not ask: `tab-close` discards unsaved input without notice. `click` and `fill` say when they opened one; `status` and `snapshot` show an open one, and other commands fail until it is answered:

    ```sh
    "$SF" agent status "Test Space"
    "$SF" agent dialog "Test Space"
    "$SF" agent dialog "Test Space" accept
    "$SF" agent dialog "Test Space" accept "text for a prompt"
    "$SF" agent dialog "Test Space" dismiss
    ```

    Read the message before you accept it: a `confirm` may delete or buy something. Requests for the camera or microphone, logins and links to other apps are reported too, but only the user can accept them (`focus`); you can dismiss them. An open file chooser is dismissed the same way; use `upload` to answer one.

    ## Files

    ```sh
    "$SF" agent upload "Test Space" e7 ./report.pdf
    "$SF" agent upload "Test Space" 'input[type=file]' a.png b.png --frame f1
    ```

    `upload` clicks the element and answers the file chooser it opens with exactly the files on the command line. Name the file input, or the button that opens the chooser; a snapshot lists file inputs even when the page hides them. Upload only files the user meant to share.

    ```sh
    "$SF" agent click "Test Space" e9
    "$SF" agent downloads "Test Space" --wait --timeout-ms 120000
    "$SF" agent downloads "Test Space"
    "$SF" agent downloads "Test Space" 3 --wait
    ```

    `downloads` lists number, state (`running`, `finished`, `failed`), tab and path. It covers all tabs of the environment, for `--wait` too; add `--tab N` when several tabs download, to see only what began in that tab. A link that opens a new tab downloads in the new one. `--wait` returns the next download that ended and was not returned by an earlier `--wait`, so it does not matter whether a quick one ended before the command started. With a number it waits for that one.

    ## Waiting

    ```sh
    "$SF" agent wait "Test Space" "Order confirmed"
    "$SF" agent wait "Test Space" .spinner --gone
    "$SF" agent wait "Test Space" 'button[type=submit]' --enabled
    "$SF" agent wait "Test Space" --url '*/checkout/done*' --timeout-ms 20000
    "$SF" agent wait "Test Space" --load
    "$SF" agent wait "Test Space" --network-idle
    ```

    One condition per command, with a limit of 10 seconds unless `--timeout-ms` (at most 60000) says otherwise. A target is a CSS selector, a reference or visible text, in any frame. In a `--url` pattern `*` stands for anything; without one, any part of the address matches. After a click that opens another page, `--url` or a text of the new page is more exact than `--load`, because the new load may not have begun. `--network-idle` means no request for half a second; streams and requests that run longer than 5 seconds do not count. When the time is up, the error says what was missing and shows the address, title and first text of the page.

    ## Batch execution

    ```sh
    "$SF" agent eval "Test Space" '
      safarier.fill("#email", "user@example.com");
      safarier.click("button[type=submit]");
      await safarier.waitFor("#confirmation", 10000);
      return { text: safarier.text("#confirmation"), snapshot: safarier.snapshot() };
    '
    ```

    Scripts run in an isolated WebKit client world; `safarier` does not become a page-global object. This shares the DOM, not page JS variables or framework internals. One script works in one frame: `--frame NAME` selects it, and coordinates from `safarier.snapshot()` are then relative to that frame. `eval` is asynchronous, returns JSON, and is given up after 15 seconds (`--timeout-ms N`, at most 600000). Interrupting the command gives it up as well. Neither stops a script that already runs in the page. Keep batches bounded; use `wait` for longer conditions. After a timeout inspect state before retrying: earlier steps may have completed.

    Use `--page-world` to read page globals, including state exposed by a userscript. Page-world execution shares the website's JavaScript context and omits the `safarier` helpers.

    ```sh
    "$SF" agent eval "Test Space" 'return Boolean(window.__myUserScript);' --page-world
    ```

    Helpers:

    - `safarier.snapshot()` refreshes refs and returns `{title,url,textSummary,elements,formatted}`.
    - `safarier.click(target)` scrolls, focuses and invokes a DOM click.
    - `safarier.fill(target,value)` fills input, textarea, select or contenteditable.
    - `await safarier.type(target,text,delayMs=30)` types using the current focused field for every character.
    - `await safarier.waitFor(selectorOrText,timeoutMs=10000)` waits for a visible CSS match, current ref or text substring. Prefer precise CSS selectors to ambiguous text.
    - `await safarier.wait(msOrSelector)` sleeps or waits for a selector.
    - `safarier.press(key)` dispatches DOM keyboard events; it does not implement OS shortcuts or browser default editing.
    - `safarier.text([selector])` extracts rendered text.

    Targets accept `e1`, `[e1]`, `[ref=e1]` or CSS selectors. DOM helper events are synthetic. `type` is not OS keyboard input or a human-behavior simulation.

    ## Coordinates, screenshots and human handoff

    ```sh
    "$SF" agent screenshot "Test Space" /tmp/page.png
    "$SF" agent click-xy "Test Space" 240 380 --tab 1
    "$SF" agent click-xy "Test Space" 240 380 --hold-ms 1000 --tab 1
    "$SF" agent focus "Test Space" --tab 1
    ```

    `click-xy <PROFILE> <X> <Y> [--hold-ms MS] [--tab N]` dispatches native AppKit mouse events to the visible web viewport, in CSS viewport pixels from its top-left corner (page zoom is accounted for). Use a fresh snapshot/screenshot; coordinates change after scrolling, zooming, resizing or navigation. It also reaches canvas controls and content in frames. The optional `--hold-ms MS` keeps the left mouse button down for 0–15000 milliseconds before releasing it (default: 0). Use it for ordinary press-and-hold controls; the CLI extends its response timeout by the hold duration. Direct IPC clients pass this duration in `AgentRequest.delayMs` and must allow enough response time. Native dispatch is not a guarantee that a site accepts an action.

    If a CAPTCHA, passkey confirmation, consent prompt or other human-verification step appears, use `focus`, ask the user to complete it, then inspect the result. Do not solve or bypass CAPTCHA challenges, impersonate a human, or promise an undetectable browser. Profile isolation and Skill availability do not grant permission for external actions.

    ## Tabs and installation

    ```sh
    "$SF" agent tab-list "Test Space"
    "$SF" agent tab-new "Test Space" https://example.org
    "$SF" agent tab-close "Test Space" --tab 2
    "$SF" agent install-skill
    "$SF" agent skill
    ```

    Commands accepting `--tab N` use 1-based indices; re-list after closing a tab. Different profiles can run concurrently; serialize dependent commands within a tab. Local sockets are owner-only (directory 0700, socket 0600); processes under the same macOS account can control that profile. Snapshots and screenshots may contain personal information. Avoid embedding secrets in shell history or persisted logs.

    Opening the Safarier manager synchronizes this guide to `.claude/skills`, `.claude-ifrr/skills` and `.agents/skills` under the user's home directory. Restart or reload your agent's skill discovery if needed. Other clients, including Cursor and OpenCode, may require importing the guide through their own supported configuration.

    [safarier:skill] end of guide
    """#
}

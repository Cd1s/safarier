import CryptoKit
import Foundation
import WebKit
import SafarierCore

/// Runtime status for one imported extension. Parsing and copying are handled by SafarierWorkspace;
/// this type only owns the WebKit controller and contexts for a browser session.
public enum WebExtensionLoadState: Equatable, Sendable {
    case pending
    case loaded
    case failed(String)
}

@MainActor
public protocol WebExtensionRuntimeProtocol: AnyObject {
    var states: [UUID: WebExtensionLoadState] { get }
    func waitUntilSettled() async
    func load(_ record: SafarierExtensionRecord) async
    func unload(_ record: SafarierExtensionRecord)
}

@MainActor
@available(macOS 15.4, *)
public final class WebExtensionRuntime: WebExtensionRuntimeProtocol {
    public let controller: WKWebExtensionController
    public private(set) var states: [UUID: WebExtensionLoadState] = [:]
    /// Loaded contexts keyed by record ID.
    public private(set) var contexts: [UUID: WKWebExtensionContext] = [:]

    private let workspace: SafarierWorkspace
    private let profileID: UUID
    /// Persistent environments keep one extension identity across launches; ephemeral ones get a new one each launch.
    private let stableIdentity: Bool
    private var loadTask: Task<Void, Never>?
    /// Each `load` and `unload` bumps the record's generation; a load that resumes after a newer call does not attach.
    private var generations: [UUID: Int] = [:]
    /// Parses an extension's resources (replaced in tests to hold a load mid-flight).
    var parseExtension: @MainActor (URL) async throws -> WKWebExtension = { try await WKWebExtension(resourceBaseURL: $0) }
    /// Starts a loaded context's background content and returns WebKit's error, if any (replaced in tests).
    var loadBackgroundContent: @MainActor (WKWebExtensionContext) async -> Error? = { context in
        await withCheckedContinuation { continuation in
            context.loadBackgroundContent { continuation.resume(returning: $0) }
        }
    }

    init(controller: WKWebExtensionController, workspace: SafarierWorkspace, profileID: UUID, stableIdentity: Bool, records: [SafarierExtensionRecord]) {
        self.controller = controller
        self.workspace = workspace
        self.profileID = profileID
        self.stableIdentity = stableIdentity
        for record in records { states[record.id] = .pending }
    }

    public func start() {
        guard loadTask == nil else { return }
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let records = (try? self.workspace.enabledExtensions(for: self.profileID)) ?? []
            for record in records { await self.load(record) }
        }
    }

    public func waitUntilSettled() async {
        await loadTask?.value
    }

    /// Loads a record into an already-created session. The caller's copy may be stale (queued at startup, or read
    /// before the user confirmed it), so the current record is read again and must still be enabled and confirmed.
    public func load(_ record: SafarierExtensionRecord) async {
        guard contexts[record.id] == nil else { return }
        let generation = (generations[record.id] ?? 0) + 1
        generations[record.id] = generation
        states[record.id] = .pending
        do {
            try workspace.sanitizeExtensionManifest(for: record)
            let current = try workspace.extensionRecord(matching: record.id.uuidString)
            // Checked and granted from the same summary the user confirmed.
            let summary = try workspace.extensionPermissions(for: current)
            guard current.enabledProfileIDs.contains(profileID), current.consents[profileID.uuidString] == summary.fingerprint else {
                states[record.id] = .failed("not confirmed for this environment")
                return
            }
            let baseURL = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
            let extensionObject = try await parseExtension(baseURL)
            guard generations[record.id] == generation, contexts[record.id] == nil else { return }
            let context = WKWebExtensionContext(for: extensionObject)
            WebExtensionSupport.configure(
                context,
                summary: summary,
                identifier: stableIdentity ? WebExtensionSupport.contextIdentifier(recordID: record.id, profileID: profileID) : nil,
                ephemeral: !stableIdentity
            )
            try controller.load(context)
            contexts[record.id] = context
            // 等后台脚本跑完（监听器已注册）才算载入完成：会话据此推迟打开起始页，
            // 否则页面里的内容脚本可能在后台注册 onMessage 之前发消息，消息被丢掉。
            let backgroundError = extensionObject.hasBackgroundContent ? await loadBackgroundContent(context) : nil
            // Content scripts still run, but listeners in the background script do not: report it instead of "loaded".
            if generations[record.id] == generation {
                states[record.id] = backgroundError.map { .failed("background: " + Self.describe($0)) } ?? .loaded
            }
        } catch {
            if generations[record.id] == generation { states[record.id] = .failed(Self.describe(error)) }
        }
    }

    public func unload(_ record: SafarierExtensionRecord) {
        generations[record.id, default: 0] += 1
        states[record.id] = .pending
        guard let context = contexts.removeValue(forKey: record.id) else { return }
        do {
            try controller.unload(context)
            states[record.id] = .pending
        } catch {
            states[record.id] = .failed(Self.describe(error))
        }
    }

    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "error \(nsError.domain) code \(nsError.code)"
    }
}

public enum WebExtensionSupport {
    /// Attaches a per-environment controller to a fully built configuration, before the first WKWebView is created.
    ///
    /// Isolation: WebKit builds every extension web view (background, popup, options) from a copy of the controller's
    /// `webViewConfiguration`, so it gets this environment's data store (cookies, proxy), process pool (time zone,
    /// font allowlist), preferences and user agent. Extension storage lives under the environment's own controller
    /// identifier; ephemeral environments keep it in memory. Environments without enabled extensions get no controller.
    @MainActor
    public static func attach(
        profile: Profile,
        workspace: SafarierWorkspace,
        to configuration: WKWebViewConfiguration
    ) -> (runtime: (any WebExtensionRuntimeProtocol)?, state: CapabilityState) {
        // 在控制器打开存储目录之前清理，没有启用扩展的环境也要清。直接读清单文件：仓库读取会把缺失的清单当成
        // 空列表，打不开或解不出来时一个都不删。清单按原子替换写入，不加锁读到的也是完整的一份。
        if profile.mode == .persistent, let data = try? Data(contentsOf: workspace.extensionsStoreURL),
           let installed = try? JSONDocumentStore<SafarierExtensionRecord>.decode(data) {
            removeStorageOfUninstalledExtensions(in: DataStoreManager.extensionStorageDirectory(for: profile.id), profileID: profile.id, installed: installed)
        }
        let records: [SafarierExtensionRecord]
        do {
            records = try workspace.enabledExtensions(for: profile.id)
        } catch {
            return (nil, .degraded("Extension metadata could not be read"))
        }
        guard !records.isEmpty else { return (nil, .notRequested) }
        guard #available(macOS 15.4, *) else {
            return (nil, .unavailable("WebExtension engine requires macOS 15.4 or newer"))
        }
        let store = configuration.websiteDataStore
        let persistent = profile.mode == .persistent && store.isPersistent
        let controllerConfiguration: WKWebExtensionController.Configuration = persistent
            ? WKWebExtensionController.Configuration(identifier: profile.id)
            : .nonPersistent()
        // Copied before the controller is attached, so the copy does not reference the controller itself.
        controllerConfiguration.webViewConfiguration = configuration
        controllerConfiguration.defaultWebsiteDataStore = store
        let controller = WKWebExtensionController(configuration: controllerConfiguration)
        configuration.webExtensionController = controller
        let runtime = WebExtensionRuntime(controller: controller, workspace: workspace, profileID: profile.id, stableIdentity: persistent, records: records)
        runtime.start()
        let storage = persistent ? "storage \(profile.id.uuidString)" : "in-memory storage, no declarativeNetRequest"
        // Background pages are created by WebKit without a window, so the per-view devicePixelRatio override cannot reach them.
        let display = profile.deviceModel == nil ? "" : "; background pages keep the display's devicePixelRatio"
        return (runtime, .active("\(records.count) extension(s) scheduled; \(storage), environment data store and proxy\(display)"))
    }

    /// Identity and permissions for one extension in one environment.
    /// - The unique identifier (`browser.runtime.id`, storage directory) is stable per persistent environment so storage
    ///   survives restarts, and differs between environments so extensions cannot link them. `nil` keeps WebKit's
    ///   random identifier (ephemeral environments: every launch is a new identity).
    /// - The base URL keeps WebKit's random per-launch default, like Safari, so pages cannot probe a fixed
    ///   `webkit-extension://` host; WebKit moves local storage from the last base URL on load.
    /// - Exactly what the user confirmed is granted: the API permissions and websites in `summary`. Not WebKit's
    ///   `allRequestedMatchPatterns`, which also contains `externally_connectable` sites that only may send messages.
    ///   Optional permissions still go through the controller delegate.
    /// - Ephemeral environments get no declarativeNetRequest: WebKit compiles those rules into a file in the system
    ///   temporary directory and leaves it there after the environment closes.
    @MainActor
    @available(macOS 15.4, *)
    static func configure(_ context: WKWebExtensionContext, summary: ExtensionPermissionSummary, identifier: String?, ephemeral: Bool) {
        if let identifier { context.uniqueIdentifier = identifier }
        context.isInspectable = false
        // The environment is the privacy boundary; ephemeral environments use non-persistent data stores.
        context.hasAccessToPrivateData = true
        for name in summary.permissions where !(ephemeral && ExtensionPermissionSummary.declarativeNetRequestPermissions.contains(name)) {
            context.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.Permission(rawValue: name))
        }
        for host in summary.hosts {
            guard let pattern = try? WKWebExtension.MatchPattern(string: host) else { continue }
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
    }

    /// Deletes the environment's storage of extensions that are no longer installed (removed in the manager, from the
    /// CLI, or by an earlier version). Each installed extension keeps its folder, enabled here or not. Only one Runner
    /// holds an environment's storage, and this runs before its controller opens it. Only real folders named like
    /// context identifiers are deleted; files and symbolic links are left alone.
    static func removeStorageOfUninstalledExtensions(in directory: URL, profileID: UUID, installed: [SafarierExtensionRecord]) {
        let keep = Set(installed.compactMap { UUID(uuidString: contextIdentifier(recordID: $0.id, profileID: profileID)) })
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent), !keep.contains(id),
                  let values = try? folder.resourceValues(forKeys: keys), values.isDirectory == true, values.isSymbolicLink != true else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Derived, not stored: the same pair always maps to the same identifier, and neither input is visible to pages.
    public static func contextIdentifier(recordID: UUID, profileID: UUID) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("safarier.webextension.context".utf8))
        withUnsafeBytes(of: recordID.uuid) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: profileID.uuid) { hasher.update(bufferPointer: $0) }
        var bytes = Array(hasher.finalize().prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }.uuidString
    }

    public static var isRuntimeAvailable: Bool {
        if #available(macOS 15.4, *) { return true }
        return false
    }
}

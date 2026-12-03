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

public enum WebExtensionUnloadResult: Equatable, Sendable {
    case unloaded
    case notLoaded
    case failed(String)
}

@MainActor
public protocol WebExtensionRuntimeProtocol: AnyObject {
    var states: [UUID: WebExtensionLoadState] { get }
    var grantedPermissionCounts: [UUID: Int] { get }
    var grantedMatchPatternCounts: [UUID: Int] { get }
    func waitUntilSettled() async
    @discardableResult
    func load(_ record: SafarierExtensionRecord) async -> WebExtensionLoadState
    @discardableResult
    func unload(_ record: SafarierExtensionRecord) -> WebExtensionUnloadResult
    @discardableResult
    func reloadAll() async -> [UUID: WebExtensionLoadState]
    func setInspectable(_ enabled: Bool)
}

/// 默认权限代理：仅信任扩展加载阶段由 manifest 显式授予的必需权限，运行时动态请求的额外/可选权限默认拒绝。
@MainActor
@available(macOS 15.4, *)
final class DefaultWebExtensionControllerDelegate: NSObject, WKWebExtensionControllerDelegate {
    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        completionHandler([], nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        completionHandler([], nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        completionHandler([], nil)
    }
}

@MainActor
@available(macOS 15.4, *)
public final class WebExtensionRuntime: WebExtensionRuntimeProtocol {
    public let controller: WKWebExtensionController
    public private(set) var states: [UUID: WebExtensionLoadState] = [:]
    public private(set) var grantedPermissionCounts: [UUID: Int] = [:]
    public private(set) var grantedMatchPatternCounts: [UUID: Int] = [:]

    private let workspace: SafarierWorkspace
    private let profileID: UUID
    private var contexts: [UUID: WKWebExtensionContext] = [:]
    private var operationGenerations: [UUID: UInt64] = [:]
    private var inspectable = false
    private var loadTask: Task<Void, Never>?
    private let defaultDelegate = DefaultWebExtensionControllerDelegate()

    init(controller: WKWebExtensionController, workspace: SafarierWorkspace, profileID: UUID, records: [SafarierExtensionRecord]) {
        self.controller = controller
        self.workspace = workspace
        self.profileID = profileID
        if controller.delegate == nil {
            controller.delegate = defaultDelegate
        }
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

    /// Loads a newly imported record into an already-created session and explicitly grants
    /// its requested API permissions and host/content-script match patterns so WebKit injects content_scripts.
    @discardableResult
    public func load(_ record: SafarierExtensionRecord) async -> WebExtensionLoadState {
        let gen = (operationGenerations[record.id] ?? 0) &+ 1
        operationGenerations[record.id] = gen
        if contexts[record.id] != nil {
            states[record.id] = .loaded
            return .loaded
        }
        states[record.id] = .pending
        do {
            let baseURL = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
            let extensionObject = try await WKWebExtension(resourceBaseURL: baseURL)
            guard operationGenerations[record.id] == gen else {
                return states[record.id] ?? .pending
            }
            let context = WKWebExtensionContext(for: extensionObject)
            context.isInspectable = inspectable
            context.hasAccessToPrivateData = record.allowInPrivateBrowsing

            // 仅显式授予 manifest 中声明的必需权限与必需域名匹配模式，不默认授予 optional_* 或私有浏览数据访问。
            let permissions = extensionObject.requestedPermissions
            for permission in permissions {
                context.setPermissionStatus(.grantedExplicitly, for: permission)
            }

            let matchPatterns = extensionObject.allRequestedMatchPatterns
                .union(extensionObject.requestedPermissionMatchPatterns)
            for pattern in matchPatterns {
                context.setPermissionStatus(.grantedExplicitly, for: pattern)
            }

            try controller.load(context)
            contexts[record.id] = context
            grantedPermissionCounts[record.id] = permissions.count
            grantedMatchPatternCounts[record.id] = matchPatterns.count
            states[record.id] = .loaded
            Self.log("loaded \(record.name) v\(record.version) (mv\(Int(record.manifestVersion))): granted \(permissions.count) required permission(s), \(matchPatterns.count) match pattern(s), privateData=\(record.allowInPrivateBrowsing)")
            return .loaded
        } catch {
            guard operationGenerations[record.id] == gen else {
                return states[record.id] ?? .pending
            }
            let desc = Self.describe(error)
            let state: WebExtensionLoadState = .failed(desc)
            states[record.id] = state
            Self.log("failed \(record.name) v\(record.version): \(desc)")
            return state
        }
    }

    @discardableResult
    public func unload(_ record: SafarierExtensionRecord) -> WebExtensionUnloadResult {
        operationGenerations[record.id] = (operationGenerations[record.id] ?? 0) &+ 1
        guard let context = contexts[record.id] else {
            states.removeValue(forKey: record.id)
            grantedPermissionCounts.removeValue(forKey: record.id)
            grantedMatchPatternCounts.removeValue(forKey: record.id)
            return .notLoaded
        }
        do {
            try controller.unload(context)
            contexts.removeValue(forKey: record.id)
            grantedPermissionCounts.removeValue(forKey: record.id)
            grantedMatchPatternCounts.removeValue(forKey: record.id)
            states.removeValue(forKey: record.id)
            Self.log("unloaded \(record.name) v\(record.version)")
            return .unloaded
        } catch {
            let desc = Self.describe(error)
            states[record.id] = .failed(desc)
            Self.log("failed to unload \(record.name) v\(record.version): \(desc)")
            return .failed(desc)
        }
    }

    public func setInspectable(_ enabled: Bool) {
        inspectable = enabled
        for context in contexts.values {
            context.isInspectable = enabled
        }
    }

    @discardableResult
    public func reloadAll() async -> [UUID: WebExtensionLoadState] {
        let currentIDs = Array(contexts.keys)
        let records = (try? workspace.enabledExtensions(for: profileID)) ?? []
        let allRecords = (try? workspace.extensionRecords()) ?? []
        let byID = Dictionary(uniqueKeysWithValues: allRecords.map { ($0.id, $0) })
        for id in currentIDs {
            if let rec = byID[id] {
                _ = unload(rec)
            } else if let ctx = contexts[id] {
                try? controller.unload(ctx)
                contexts.removeValue(forKey: id)
                states.removeValue(forKey: id)
            }
        }
        var result: [UUID: WebExtensionLoadState] = [:]
        for record in records {
            result[record.id] = await load(record)
        }
        Self.log("reloaded \(records.count) extension(s) for profile \(profileID.uuidString)")
        return result
    }

    public func context(for id: UUID) -> WKWebExtensionContext? {
        contexts[id]
    }

    private static func log(_ message: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = "[\(formatter.string(from: Date()))] [ext] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        let detail = nsError.localizedDescription
        if detail.isEmpty {
            return "error \(nsError.domain) code \(nsError.code)"
        }
        return "error \(nsError.domain) code \(nsError.code): \(detail)"
    }
}

public enum WebExtensionSupport {
    /// Attaches one controller before the first WKWebView is created and starts loading enabled contexts.
    /// The asynchronous parse/load is retained by the returned runtime, which the browser session owns.
    @MainActor
    public static func attach(
        profile: Profile,
        workspace: SafarierWorkspace,
        to configuration: WKWebViewConfiguration
    ) -> (runtime: (any WebExtensionRuntimeProtocol)?, state: CapabilityState) {
        guard #available(macOS 15.4, *) else {
            return (nil, .unavailable("WebExtension engine requires macOS 15.4 or newer"))
        }
        let records: [SafarierExtensionRecord]
        do {
            records = try workspace.enabledExtensions(for: profile.id)
        } catch {
            return (nil, .degraded("Extension metadata could not be read"))
        }
        let controller = WKWebExtensionController()
        configuration.webExtensionController = controller
        let runtime = WebExtensionRuntime(controller: controller, workspace: workspace, profileID: profile.id, records: records)
        runtime.start()
        let state: CapabilityState = records.isEmpty
            ? .notRequested
            : .active("\(records.count) extension context(s) scheduled with explicit permissions")
        return (runtime, state)
    }

    public static var isRuntimeAvailable: Bool {
        if #available(macOS 15.4, *) { return true }
        return false
    }
}

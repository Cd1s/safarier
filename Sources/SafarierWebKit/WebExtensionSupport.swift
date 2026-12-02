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
    var grantedPermissionCounts: [UUID: Int] { get }
    var grantedMatchPatternCounts: [UUID: Int] { get }
    func waitUntilSettled() async
    func load(_ record: SafarierExtensionRecord) async
}

/// 默认权限自动放行代理：在未挂载完整 BrowserSession 窗口桥接（例如单元测试 / Probe 模式）时，
/// 仍确保 WebKit 对动态请求的权限和域名匹配模式自动授予，避免停留在 notDetermined 状态。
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
        completionHandler(permissions, nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        completionHandler(urls, nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        completionHandler(matchPatterns, nil)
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
    public func load(_ record: SafarierExtensionRecord) async {
        states[record.id] = .pending
        do {
            let baseURL = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
            let extensionObject = try await WKWebExtension(resourceBaseURL: baseURL)
            let context = WKWebExtensionContext(for: extensionObject)
            context.isInspectable = false
            context.hasAccessToPrivateData = true

            // 显式授予 manifest 中声明的全部权限与域名匹配模式（包括 content_scripts、host_permissions 与 optional_*），
            // 否则 WebKit 默认停留在 notDetermined/unknown 并静默拦截 content_scripts 注入。
            let permissions = extensionObject.requestedPermissions.union(extensionObject.optionalPermissions)
            for permission in permissions {
                context.setPermissionStatus(.grantedExplicitly, for: permission)
            }

            let matchPatterns = extensionObject.allRequestedMatchPatterns
                .union(extensionObject.requestedPermissionMatchPatterns)
                .union(extensionObject.optionalPermissionMatchPatterns)
            for pattern in matchPatterns {
                context.setPermissionStatus(.grantedExplicitly, for: pattern)
            }

            try controller.load(context)
            contexts[record.id] = context
            grantedPermissionCounts[record.id] = permissions.count
            grantedMatchPatternCounts[record.id] = matchPatterns.count
            states[record.id] = .loaded
            Self.log("loaded \(record.name) v\(record.version) (mv\(Int(record.manifestVersion))): granted \(permissions.count) permission(s), \(matchPatterns.count) match pattern(s), privateData=true")
        } catch {
            let desc = Self.describe(error)
            states[record.id] = .failed(desc)
            Self.log("failed \(record.name) v\(record.version): \(desc)")
        }
    }

    public func unload(_ record: SafarierExtensionRecord) {
        guard let context = contexts.removeValue(forKey: record.id) else { return }
        do {
            try controller.unload(context)
            grantedPermissionCounts.removeValue(forKey: record.id)
            grantedMatchPatternCounts.removeValue(forKey: record.id)
            states[record.id] = .pending
        } catch {
            states[record.id] = .failed(Self.describe(error))
        }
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
        return "error \(nsError.domain) code \(nsError.code)"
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

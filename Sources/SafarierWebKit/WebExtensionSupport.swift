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

public struct WebExtensionSyncReport: Equatable, Sendable {
    public let states: [UUID: WebExtensionLoadState]
    public let unloadedIDs: [UUID]
    public let unloadFailures: [UUID: String]
    public let loadFailures: [UUID: String]
    public let superseded: Bool
    public var hasFailures: Bool { !unloadFailures.isEmpty || !loadFailures.isEmpty }

    public init(
        states: [UUID: WebExtensionLoadState] = [:],
        unloadedIDs: [UUID] = [],
        unloadFailures: [UUID: String] = [:],
        loadFailures: [UUID: String] = [:],
        superseded: Bool = false
    ) {
        self.states = states
        self.unloadedIDs = unloadedIDs
        self.unloadFailures = unloadFailures
        self.loadFailures = loadFailures
        self.superseded = superseded
    }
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
    func syncExtensions(_ targetRecords: [SafarierExtensionRecord], forceReload: Bool) async -> WebExtensionSyncReport
    @discardableResult
    func reloadAll() async -> [UUID: WebExtensionLoadState]
    func setInspectable(_ enabled: Bool)
}

public extension WebExtensionRuntimeProtocol {
    @discardableResult
    func syncExtensions(_ targetRecords: [SafarierExtensionRecord]) async -> WebExtensionSyncReport {
        await syncExtensions(targetRecords, forceReload: false)
    }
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
    private struct LoadedSnapshot: Equatable {
        let record: SafarierExtensionRecord
        let resourcePath: String
        let resourceSignature: String
        let allowInPrivateBrowsing: Bool
    }

    public let controller: WKWebExtensionController
    public private(set) var states: [UUID: WebExtensionLoadState] = [:]
    public private(set) var grantedPermissionCounts: [UUID: Int] = [:]
    public private(set) var grantedMatchPatternCounts: [UUID: Int] = [:]

    private let workspace: SafarierWorkspace
    private let profileID: UUID
    private let profileIsEphemeral: Bool
    public private(set) var contexts: [UUID: WKWebExtensionContext] = [:]
    private var loadedSnapshots: [UUID: LoadedSnapshot] = [:]
    private var operationGenerations: [UUID: UInt64] = [:]
    private var latestSyncGeneration: UInt64 = 0
    private var desiredRecordIDs: Set<UUID> = []
    private var isOperationRunning = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private var inspectable = false
    private var loadTask: Task<Void, Never>?
    private let defaultDelegate = DefaultWebExtensionControllerDelegate()

    init(controller: WKWebExtensionController, workspace: SafarierWorkspace, profileID: UUID, profileIsEphemeral: Bool = false, records: [SafarierExtensionRecord]) {
        self.controller = controller
        self.workspace = workspace
        self.profileID = profileID
        self.profileIsEphemeral = profileIsEphemeral
        if controller.delegate == nil {
            controller.delegate = defaultDelegate
        }
        for record in records {
            states[record.id] = .pending
            desiredRecordIDs.insert(record.id)
        }
    }

    public func start() {
        guard loadTask == nil else { return }
        let initialGeneration = latestSyncGeneration
        loadTask = Task { @MainActor [weak self] in
            guard let self, self.latestSyncGeneration == initialGeneration else { return }
            let records = (try? self.workspace.enabledExtensions(for: self.profileID)) ?? []
            _ = await self.syncExtensions(records)
        }
    }

    public func waitUntilSettled() async {
        await loadTask?.value
        await withSerializedOperation { }
    }

    // MARK: - 串行异步锁

    private func acquireOperationLock() async {
        if !isOperationRunning {
            isOperationRunning = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
        }
    }

    private func releaseOperationLock() {
        if !operationWaiters.isEmpty {
            let next = operationWaiters.removeFirst()
            next.resume()
        } else {
            isOperationRunning = false
        }
    }

    private func withSerializedOperation<T>(_ body: () async -> T) async -> T {
        await acquireOperationLock()
        defer { releaseOperationLock() }
        return await body()
    }

    private func resourceBaseURL(for id: UUID) -> URL {
        workspace.extensionsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func computeResourceSignature(at baseURL: URL) -> String {
        let fm = FileManager.default
        let toMicros: (Date?) -> Int64 = { date in
            guard let date else { return -1 }
            return Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
        }
        let dirAttrs = try? fm.attributesOfItem(atPath: baseURL.path)
        let dirMTimeUs = toMicros(dirAttrs?[.modificationDate] as? Date)

        let manifestURL = baseURL.appendingPathComponent("manifest.json")
        let manifestAttrs = try? fm.attributesOfItem(atPath: manifestURL.path)
        let manifestSize = (manifestAttrs?[.size] as? NSNumber)?.int64Value ?? -1
        let manifestMTimeUs = toMicros(manifestAttrs?[.modificationDate] as? Date)

        var fileCount = 0
        var totalBytes: Int64 = 0
        var latestMTimeUs = dirMTimeUs
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        if let enumerator = fm.enumerator(at: baseURL, includingPropertiesForKeys: keys, options: []) {
            for case let fileURL as URL in enumerator {
                guard let values = try? fileURL.resourceValues(forKeys: Set(keys)) else { continue }
                let mtimeUs = toMicros(values.contentModificationDate)
                if mtimeUs > latestMTimeUs {
                    latestMTimeUs = mtimeUs
                }
                if values.isRegularFile == true {
                    fileCount += 1
                    totalBytes += Int64(values.fileSize ?? 0)
                }
            }
        }
        return "dir:\(dirMTimeUs)|manifest:\(manifestSize):\(manifestMTimeUs)|files:\(fileCount):\(totalBytes):\(latestMTimeUs)"
    }

    private func needsReload(
        loaded: LoadedSnapshot,
        target: SafarierExtensionRecord,
        resourcePath: String,
        resourceSignature: String,
        forceReload: Bool = false
    ) -> Bool {
        forceReload
            || loaded.allowInPrivateBrowsing != target.allowInPrivateBrowsing
            || loaded.resourcePath != resourcePath
            || loaded.resourceSignature != resourceSignature
            || loaded.record.version != target.version
            || loaded.record.manifestVersion != target.manifestVersion
    }

    /// Loads a newly imported record into an already-created session and explicitly grants
    /// its required API permissions and required host/website permission match patterns.
    @discardableResult
    public func load(_ record: SafarierExtensionRecord) async -> WebExtensionLoadState {
        let recordGen = (operationGenerations[record.id] ?? 0) &+ 1
        operationGenerations[record.id] = recordGen
        desiredRecordIDs.insert(record.id)
        return await withSerializedOperation {
            await self.performLoad(record, expectedRecordGeneration: recordGen, expectedSyncGeneration: nil)
        }
    }

    @discardableResult
    public func unload(_ record: SafarierExtensionRecord) -> WebExtensionUnloadResult {
        desiredRecordIDs.remove(record.id)
        return performUnload(id: record.id, displayName: record.name, version: record.version)
    }

    @discardableResult
    public func syncExtensions(_ targetRecords: [SafarierExtensionRecord], forceReload: Bool) async -> WebExtensionSyncReport {
        latestSyncGeneration &+= 1
        let syncGen = latestSyncGeneration
        let targetIDs = Set(targetRecords.map(\.id))
        desiredRecordIDs = targetIDs
        for id in Set(contexts.keys).union(states.keys) where !targetIDs.contains(id) {
            operationGenerations[id] = (operationGenerations[id] ?? 0) &+ 1
        }

        return await withSerializedOperation {
            await self.performSync(targetRecords, syncGeneration: syncGen, forceReload: forceReload)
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
        latestSyncGeneration &+= 1
        let syncGen = latestSyncGeneration
        return await withSerializedOperation {
            let records = (try? self.workspace.enabledExtensions(for: self.profileID)) ?? []
            self.desiredRecordIDs = Set(records.map(\.id))

            var unloadFailures: [UUID: String] = [:]
            let trackedIDs = Set(self.contexts.keys).union(self.states.keys)
            for id in trackedIDs {
                if self.contexts[id] != nil {
                    let snapshot = self.loadedSnapshots[id]
                    let result = self.performUnload(
                        id: id,
                        displayName: snapshot?.record.name ?? id.uuidString,
                        version: snapshot?.record.version ?? ""
                    )
                    if case .failed(let reason) = result {
                        unloadFailures[id] = reason
                    }
                } else {
                    self.clearRecordMetadata(for: id)
                }
            }

            for record in records {
                guard self.latestSyncGeneration == syncGen, self.desiredRecordIDs.contains(record.id) else {
                    break
                }
                if unloadFailures[record.id] != nil {
                    continue
                }
                let recordGen = (self.operationGenerations[record.id] ?? 0) &+ 1
                self.operationGenerations[record.id] = recordGen
                _ = await self.performLoad(record, expectedRecordGeneration: recordGen, expectedSyncGeneration: syncGen)
            }

            Self.log("reloaded \(records.count) extension(s) for profile \(self.profileID.uuidString) (unloadFailures=\(unloadFailures.count))")
            return self.states
        }
    }

    public func context(for id: UUID) -> WKWebExtensionContext? {
        contexts[id]
    }

    // MARK: - 内部串行执行体

    private func performSync(_ targetRecords: [SafarierExtensionRecord], syncGeneration: UInt64, forceReload: Bool) async -> WebExtensionSyncReport {
        guard latestSyncGeneration == syncGeneration else {
            return WebExtensionSyncReport(states: states, superseded: true)
        }

        let targetByID = Dictionary(targetRecords.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var unloadedIDs: [UUID] = []
        var unloadFailures: [UUID: String] = [:]
        var loadFailures: [UUID: String] = [:]
        var superseded = false

        // 1. 卸载已禁用/移除或关键配置发生变更的扩展，并完整记录所有卸载失败。
        let trackedIDs = Set(contexts.keys).union(states.keys)
        for id in trackedIDs {
            guard latestSyncGeneration == syncGeneration else {
                superseded = true
                break
            }
            if let target = targetByID[id] {
                guard contexts[id] != nil else { continue }
                let baseURL = resourceBaseURL(for: id)
                let resourcePath = baseURL.standardizedFileURL.path
                let resourceSignature = Self.computeResourceSignature(at: baseURL)
                let shouldReload: Bool
                if let snapshot = loadedSnapshots[id] {
                    shouldReload = needsReload(
                        loaded: snapshot,
                        target: target,
                        resourcePath: resourcePath,
                        resourceSignature: resourceSignature,
                        forceReload: forceReload
                    )
                } else {
                    shouldReload = true
                }
                if shouldReload {
                    let result = performUnload(id: id, displayName: target.name, version: target.version)
                    switch result {
                    case .unloaded:
                        unloadedIDs.append(id)
                    case .failed(let reason):
                        unloadFailures[id] = reason
                    case .notLoaded:
                        break
                    }
                }
            } else {
                if contexts[id] != nil {
                    let snapshot = loadedSnapshots[id]
                    let result = performUnload(
                        id: id,
                        displayName: snapshot?.record.name ?? id.uuidString,
                        version: snapshot?.record.version ?? ""
                    )
                    switch result {
                    case .unloaded:
                        unloadedIDs.append(id)
                    case .failed(let reason):
                        unloadFailures[id] = reason
                    case .notLoaded:
                        break
                    }
                } else {
                    clearRecordMetadata(for: id)
                }
            }
        }

        if superseded {
            return WebExtensionSyncReport(
                states: states,
                unloadedIDs: unloadedIDs,
                unloadFailures: unloadFailures,
                loadFailures: loadFailures,
                superseded: true
            )
        }

        // 2. 加载缺失或刚卸载待重载的目标扩展；若代次已过期或已被撤权则立即中止。
        for record in targetRecords {
            guard latestSyncGeneration == syncGeneration else {
                superseded = true
                break
            }
            guard desiredRecordIDs.contains(record.id) else {
                continue
            }
            if unloadFailures[record.id] != nil {
                continue
            }
            if contexts[record.id] != nil {
                states[record.id] = .loaded
                continue
            }
            let recordGen = (operationGenerations[record.id] ?? 0) &+ 1
            operationGenerations[record.id] = recordGen
            let state = await performLoad(record, expectedRecordGeneration: recordGen, expectedSyncGeneration: syncGeneration)
            if latestSyncGeneration != syncGeneration {
                superseded = true
                break
            }
            if case .failed(let reason) = state {
                loadFailures[record.id] = reason
            }
        }

        return WebExtensionSyncReport(
            states: states,
            unloadedIDs: unloadedIDs,
            unloadFailures: unloadFailures,
            loadFailures: loadFailures,
            superseded: superseded
        )
    }

    private func isLoadStillValid(
        recordID: UUID,
        expectedRecordGeneration: UInt64,
        expectedSyncGeneration: UInt64?
    ) -> Bool {
        guard operationGenerations[recordID] == expectedRecordGeneration else { return false }
        guard desiredRecordIDs.contains(recordID) else { return false }
        if let expectedSyncGeneration, latestSyncGeneration != expectedSyncGeneration {
            return false
        }
        return true
    }

    private func performLoad(
        _ record: SafarierExtensionRecord,
        expectedRecordGeneration: UInt64,
        expectedSyncGeneration: UInt64?
    ) async -> WebExtensionLoadState {
        guard isLoadStillValid(
            recordID: record.id,
            expectedRecordGeneration: expectedRecordGeneration,
            expectedSyncGeneration: expectedSyncGeneration
        ) else {
            return states[record.id] ?? .pending
        }

        let baseURL = resourceBaseURL(for: record.id)
        let resourcePath = baseURL.standardizedFileURL.path
        let resourceSignature = Self.computeResourceSignature(at: baseURL)

        if contexts[record.id] != nil {
            if let snapshot = loadedSnapshots[record.id],
               !needsReload(
                   loaded: snapshot,
                   target: record,
                   resourcePath: resourcePath,
                   resourceSignature: resourceSignature
               ) {
                states[record.id] = .loaded
                return .loaded
            }
            let unloadResult = performUnload(id: record.id, displayName: record.name, version: record.version)
            if case .failed(let reason) = unloadResult {
                return .failed(reason)
            }
            // 重新记录本轮加载代次（performUnload 递增了代次）。
            let refreshedGen = (operationGenerations[record.id] ?? 0) &+ 1
            operationGenerations[record.id] = refreshedGen
            return await performLoadAfterUnload(
                record,
                baseURL: baseURL,
                resourcePath: resourcePath,
                resourceSignature: resourceSignature,
                expectedRecordGeneration: refreshedGen,
                expectedSyncGeneration: expectedSyncGeneration
            )
        }

        return await performLoadAfterUnload(
            record,
            baseURL: baseURL,
            resourcePath: resourcePath,
            resourceSignature: resourceSignature,
            expectedRecordGeneration: expectedRecordGeneration,
            expectedSyncGeneration: expectedSyncGeneration
        )
    }

    private func performLoadAfterUnload(
        _ record: SafarierExtensionRecord,
        baseURL: URL,
        resourcePath: String,
        resourceSignature: String,
        expectedRecordGeneration: UInt64,
        expectedSyncGeneration: UInt64?
    ) async -> WebExtensionLoadState {
        states[record.id] = .pending
        do {
            let extensionObject = try await WKWebExtension(resourceBaseURL: baseURL)
            guard isLoadStillValid(
                recordID: record.id,
                expectedRecordGeneration: expectedRecordGeneration,
                expectedSyncGeneration: expectedSyncGeneration
            ) else {
                if contexts[record.id] != nil {
                    _ = performUnload(id: record.id, displayName: record.name, version: record.version)
                } else if !desiredRecordIDs.contains(record.id) {
                    clearRecordMetadata(for: record.id)
                }
                Self.log("aborted stale load for \(record.name) v\(record.version)")
                return states[record.id] ?? .pending
            }

            let context = WKWebExtensionContext(for: extensionObject)
            context.isInspectable = inspectable
            let requestedPermissions = extensionObject.requestedPermissions
            let privateDataForTabs = profileIsEphemeral && requestedPermissions.contains(WKWebExtension.Permission(rawValue: "tabs"))
            context.hasAccessToPrivateData = record.allowInPrivateBrowsing || privateDataForTabs

            // 仅显式授予 manifest 中声明的必需 API 权限与必需网站权限匹配模式；
            // 严禁使用 allRequestedMatchPatterns（其包含 externally_connectable），也不默认授予 optional_* 或私有浏览数据访问。
            let permissions = requestedPermissions
            for permission in permissions {
                context.setPermissionStatus(.grantedExplicitly, for: permission)
            }

            let matchPatterns = extensionObject.requestedPermissionMatchPatterns
            for pattern in matchPatterns {
                context.setPermissionStatus(.grantedExplicitly, for: pattern)
            }

            try controller.load(context)
            contexts[record.id] = context
            loadedSnapshots[record.id] = LoadedSnapshot(
                record: record,
                resourcePath: resourcePath,
                resourceSignature: resourceSignature,
                allowInPrivateBrowsing: record.allowInPrivateBrowsing
            )
            grantedPermissionCounts[record.id] = permissions.count
            grantedMatchPatternCounts[record.id] = matchPatterns.count
            if extensionObject.hasBackgroundContent {
                let backgroundError = await withCheckedContinuation { continuation in
                    context.loadBackgroundContent { continuation.resume(returning: $0) }
                }
                if let backgroundError {
                    let detail = Self.describe(backgroundError)
                    states[record.id] = .failed("background: " + detail)
                    Self.log("failed background (record.name) v\(record.version): \(detail)")
                    return .failed("background: " + detail)
                }
            }
            states[record.id] = .loaded
            Self.log("loaded \(record.name) v\(record.version) (mv\(Int(record.manifestVersion))): granted \(permissions.count) required permission(s), \(matchPatterns.count) required match pattern(s), privateData=\(record.allowInPrivateBrowsing)")
            return .loaded
        } catch {
            guard isLoadStillValid(
                recordID: record.id,
                expectedRecordGeneration: expectedRecordGeneration,
                expectedSyncGeneration: expectedSyncGeneration
            ) else {
                if !desiredRecordIDs.contains(record.id) && contexts[record.id] == nil {
                    clearRecordMetadata(for: record.id)
                }
                return states[record.id] ?? .pending
            }
            let desc = Self.describe(error)
            let state: WebExtensionLoadState = .failed(desc)
            states[record.id] = state
            Self.log("failed \(record.name) v\(record.version): \(desc)")
            return state
        }
    }

    private func performUnload(id: UUID, displayName: String, version: String) -> WebExtensionUnloadResult {
        operationGenerations[id] = (operationGenerations[id] ?? 0) &+ 1
        guard let context = contexts[id] else {
            clearRecordMetadata(for: id)
            return .notLoaded
        }
        do {
            try controller.unload(context)
            contexts.removeValue(forKey: id)
            clearRecordMetadata(for: id)
            let versionSuffix = version.isEmpty ? "" : " v\(version)"
            Self.log("unloaded \(displayName)\(versionSuffix)")
            return .unloaded
        } catch {
            let desc = Self.describe(error)
            states[id] = .failed(desc)
            let versionSuffix = version.isEmpty ? "" : " v\(version)"
            Self.log("failed to unload \(displayName)\(versionSuffix): \(desc)")
            return .failed(desc)
        }
    }

    private func clearRecordMetadata(for id: UUID) {
        loadedSnapshots.removeValue(forKey: id)
        grantedPermissionCounts.removeValue(forKey: id)
        grantedMatchPatternCounts.removeValue(forKey: id)
        states.removeValue(forKey: id)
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
        let persistent = profile.mode == .persistent && configuration.websiteDataStore.isPersistent
        let controllerConfiguration: WKWebExtensionController.Configuration = persistent
            ? WKWebExtensionController.Configuration(identifier: profile.id)
            : .nonPersistent()
        controllerConfiguration.webViewConfiguration = configuration
        controllerConfiguration.defaultWebsiteDataStore = configuration.websiteDataStore
        let controller = WKWebExtensionController(configuration: controllerConfiguration)
        configuration.webExtensionController = controller
        let runtime = WebExtensionRuntime(controller: controller, workspace: workspace, profileID: profile.id, profileIsEphemeral: profile.mode == .ephemeral, records: records)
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

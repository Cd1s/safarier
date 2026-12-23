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
    }

    public let controller: WKWebExtensionController
    public private(set) var states: [UUID: WebExtensionLoadState] = [:]
    public private(set) var grantedPermissionCounts: [UUID: Int] = [:]
    public private(set) var grantedMatchPatternCounts: [UUID: Int] = [:]

    private let workspace: SafarierWorkspace
    private let profileID: UUID
    /// Persistent environments keep one extension identity across launches; ephemeral ones get a new one each launch.
    private let stableIdentity: Bool
    /// What extension identities are derived from: the environment, or a random value for this launch only.
    private let identityScope: UUID
    public private(set) var contexts: [UUID: WKWebExtensionContext] = [:]
    /// Called right after an extension was attached to or detached from the controller: tabs may show its pages.
    public var onContextsChanged: (() -> Void)?
    private var loadedSnapshots: [UUID: LoadedSnapshot] = [:]
    private var operationGenerations: [UUID: UInt64] = [:]
    private var latestSyncGeneration: UInt64 = 0
    private var desiredRecordIDs: Set<UUID> = []
    private var isOperationRunning = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private var inspectable = false
    private var loadTask: Task<Void, Never>?
    private let defaultDelegate = DefaultWebExtensionControllerDelegate()
    private var backgroundWaits: [UUID: BackgroundWait] = [:]
    /// Parses an extension's resources (replaced in tests to hold a load mid-flight).
    var parseExtension: @MainActor (URL) async throws -> WKWebExtension = { try await WKWebExtension(resourceBaseURL: $0) }
    /// Starts a loaded context's background content and returns WebKit's error, if any (replaced in tests).
    var loadBackgroundContent: @MainActor (WKWebExtensionContext) async -> (any Error)? = { context in
        await withCheckedContinuation { continuation in
            context.loadBackgroundContent { continuation.resume(returning: $0) }
        }
    }

    init(controller: WKWebExtensionController, workspace: SafarierWorkspace, profileID: UUID, stableIdentity: Bool, records: [SafarierExtensionRecord]) {
        self.controller = controller
        self.workspace = workspace
        self.profileID = profileID
        self.stableIdentity = stableIdentity
        self.identityScope = stableIdentity ? profileID : UUID()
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
            || loaded.resourcePath != resourcePath
            || loaded.resourceSignature != resourceSignature
            || loaded.record.version != target.version
            || loaded.record.manifestVersion != target.manifestVersion
    }

    /// Loads a record into an already-created session. The caller's copy may be stale (queued at startup, or read before
    /// the user confirmed it): the current record is read again and must still be enabled and confirmed.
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
        // Revoke right away instead of queueing: another extension's load may hold the lock for as long as its
        // background script takes to start. A failed unload stays attached and is retried and reported below.
        var revoked: [UUID] = []
        for id in Set(contexts.keys).union(states.keys) where !targetIDs.contains(id) {
            let record = loadedSnapshots[id]?.record
            if case .unloaded = performUnload(id: id, displayName: record?.name ?? id.uuidString, version: record?.version ?? "") {
                revoked.append(id)
            }
        }

        return await withSerializedOperation {
            await self.performSync(targetRecords, syncGeneration: syncGen, forceReload: forceReload, revoked: revoked)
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

    private func performSync(_ targetRecords: [SafarierExtensionRecord], syncGeneration: UInt64, forceReload: Bool, revoked: [UUID]) async -> WebExtensionSyncReport {
        guard latestSyncGeneration == syncGeneration else {
            return WebExtensionSyncReport(states: states, unloadedIDs: revoked, superseded: true)
        }

        let targetByID = Dictionary(targetRecords.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var unloadedIDs = revoked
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
            // Already attached and unchanged. Its state stands: a background script that failed to start is still failed.
            if contexts[record.id] != nil { continue }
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

    /// The stored record and the permissions to grant, or nil when this environment does not have the user's consent to
    /// exactly these permissions. Checked and granted from the same summary.
    private func confirmedExtension(_ id: UUID) throws -> (record: SafarierExtensionRecord, summary: ExtensionPermissionSummary)? {
        let current = try workspace.extensionRecord(matching: id.uuidString)
        try workspace.sanitizeExtensionManifest(for: current)
        let summary = try workspace.extensionPermissions(for: current)
        guard current.enabledProfileIDs.contains(profileID), current.consents[profileID.uuidString] == summary.fingerprint else { return nil }
        return (current, summary)
    }

    /// An extension that may not run here: detach it if an earlier version of it is attached, and say why.
    private func refuseLoad(_ record: SafarierExtensionRecord, reason: String) -> WebExtensionLoadState {
        if contexts[record.id] != nil, case .failed(let detail) = performUnload(id: record.id, displayName: record.name, version: record.version) {
            return .failed(detail)
        }
        states[record.id] = .failed(reason)
        Self.log("refused \(record.name) v\(record.version): \(reason)")
        return .failed(reason)
    }

    private func performLoad(
        _ requested: SafarierExtensionRecord,
        expectedRecordGeneration: UInt64,
        expectedSyncGeneration: UInt64?
    ) async -> WebExtensionLoadState {
        guard isLoadStillValid(
            recordID: requested.id,
            expectedRecordGeneration: expectedRecordGeneration,
            expectedSyncGeneration: expectedSyncGeneration
        ) else {
            return states[requested.id] ?? .pending
        }

        let record: SafarierExtensionRecord
        let summary: ExtensionPermissionSummary
        do {
            guard let confirmed = try confirmedExtension(requested.id) else {
                return refuseLoad(requested, reason: "not confirmed for this environment")
            }
            (record, summary) = confirmed
        } catch {
            return refuseLoad(requested, reason: Self.describe(error))
        }

        let baseURL = resourceBaseURL(for: record.id)
        let resourcePath = baseURL.standardizedFileURL.path
        let resourceSignature = Self.computeResourceSignature(at: baseURL)
        var generation = expectedRecordGeneration

        if contexts[record.id] != nil {
            if states[record.id] == .loaded, let snapshot = loadedSnapshots[record.id],
               !needsReload(
                   loaded: snapshot,
                   target: record,
                   resourcePath: resourcePath,
                   resourceSignature: resourceSignature
               ) {
                return .loaded
            }
            let unloadResult = performUnload(id: record.id, displayName: record.name, version: record.version)
            if case .failed(let reason) = unloadResult {
                return .failed(reason)
            }
            // 重新记录本轮加载代次（performUnload 递增了代次）。
            generation = (operationGenerations[record.id] ?? 0) &+ 1
            operationGenerations[record.id] = generation
        }

        return await performLoadAfterUnload(
            record,
            summary: summary,
            baseURL: baseURL,
            resourcePath: resourcePath,
            resourceSignature: resourceSignature,
            expectedRecordGeneration: generation,
            expectedSyncGeneration: expectedSyncGeneration
        )
    }

    private func performLoadAfterUnload(
        _ record: SafarierExtensionRecord,
        summary: ExtensionPermissionSummary,
        baseURL: URL,
        resourcePath: String,
        resourceSignature: String,
        expectedRecordGeneration: UInt64,
        expectedSyncGeneration: UInt64?
    ) async -> WebExtensionLoadState {
        states[record.id] = .pending
        do {
            let extensionObject = try await parseExtension(baseURL)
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
            WebExtensionSupport.configure(
                context,
                summary: summary,
                identifier: WebExtensionSupport.contextIdentifier(recordID: record.id, profileID: identityScope),
                ephemeral: !stableIdentity
            )
            context.isInspectable = inspectable

            try controller.load(context)
            contexts[record.id] = context
            loadedSnapshots[record.id] = LoadedSnapshot(
                record: record,
                resourcePath: resourcePath,
                resourceSignature: resourceSignature
            )
            let permissions = context.grantedPermissions, matchPatterns = context.grantedPermissionMatchPatterns
            grantedPermissionCounts[record.id] = permissions.count
            grantedMatchPatternCounts[record.id] = matchPatterns.count
            onContextsChanged?()
            if extensionObject.hasBackgroundContent {
                let backgroundError = await startBackground(of: context, id: record.id)
                // Unloaded (and perhaps loaded again) while the script was starting: this result is about a detached context.
                guard contexts[record.id] === context else { return states[record.id] ?? .pending }
                // Content scripts still run, but listeners in the background script do not: report it instead of "loaded".
                if let backgroundError {
                    let detail = Self.describe(backgroundError)
                    states[record.id] = .failed("background: " + detail)
                    Self.log("failed background \(record.name) v\(record.version): \(detail)")
                    return .failed("background: " + detail)
                }
            }
            states[record.id] = .loaded
            Self.log("loaded \(record.name) v\(record.version) (mv\(Int(record.manifestVersion))): granted \(permissions.count) confirmed permission(s), \(matchPatterns.count) confirmed website pattern(s)")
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

    /// Waits for a context's background content. Unloading the context ends the wait: WebKit need not call back for a
    /// context that is gone, and the caller holds the operation lock.
    private func startBackground(of context: WKWebExtensionContext, id: UUID) async -> (any Error)? {
        let error: (any Error)? = await withCheckedContinuation { continuation in
            let wait = BackgroundWait(continuation)
            backgroundWaits[id] = wait
            let load = loadBackgroundContent
            Task { @MainActor in wait.finish(await load(context)) }
        }
        backgroundWaits.removeValue(forKey: id)
        return error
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
            backgroundWaits[id]?.finish(nil)
            onContextsChanged?()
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

/// Resumes its continuation once, with whichever comes first: WebKit's callback or the context being unloaded.
@MainActor
private final class BackgroundWait {
    private var continuation: CheckedContinuation<(any Error)?, Never>?

    init(_ continuation: CheckedContinuation<(any Error)?, Never>) { self.continuation = continuation }

    func finish(_ error: (any Error)?) {
        continuation?.resume(returning: error)
        continuation = nil
    }
}

public enum WebExtensionSupport {
    /// Attaches a per-environment controller to a fully built configuration, before the first WKWebView is created, and
    /// starts loading the enabled extensions. The controller is attached even when none is enabled: web views copy the
    /// configuration when they are created, so a later one could not reach open tabs when an extension is turned on live.
    ///
    /// Isolation: WebKit builds every extension web view (background, popup, options) from a copy of the controller's
    /// `webViewConfiguration`, so it gets this environment's data store (cookies, proxy), process pool (time zone,
    /// font allowlist), preferences and user agent. Extension storage lives under the environment's own controller
    /// identifier; ephemeral environments keep it in memory.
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
        guard #available(macOS 15.4, *) else {
            return (nil, .unavailable("WebExtension engine requires macOS 15.4 or newer"))
        }
        let records: [SafarierExtensionRecord]
        do {
            records = try workspace.enabledExtensions(for: profile.id)
        } catch {
            return (nil, .degraded("Extension metadata could not be read"))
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
        guard !records.isEmpty else { return (runtime, .notRequested) }
        let storage = persistent ? "storage \(profile.id.uuidString)" : "in-memory storage, no declarativeNetRequest"
        // Background pages are created by WebKit without a window, so the per-view devicePixelRatio override cannot reach them.
        let display = profile.deviceModel == nil ? "" : "; background pages keep the display's devicePixelRatio"
        return (runtime, .active("\(records.count) extension(s) scheduled; \(storage), environment data store and proxy\(display)"))
    }

    /// Identity and permissions for one extension in one environment.
    /// - The unique identifier (`browser.runtime.id`, storage directory) is stable per persistent environment so storage
    ///   survives restarts, differs between environments so extensions cannot link them, and is derived from a random
    ///   value in ephemeral environments, so every launch is a new identity.
    /// - The base URL keeps WebKit's random per-launch default, like Safari, so pages cannot probe a fixed
    ///   `webkit-extension://` host; WebKit moves local storage from the last base URL on load.
    /// - Exactly what the user confirmed is granted: the API permissions and websites in `summary`. Not WebKit's
    ///   `requestedPermissionMatchPatterns`, which leaves out content script sites, nor `allRequestedMatchPatterns`,
    ///   which also contains `externally_connectable` sites that only may send messages.
    ///   Optional permissions still go through the controller delegate.
    /// - Ephemeral environments get no declarativeNetRequest: WebKit compiles those rules into a file in the system
    ///   temporary directory and leaves it there after the environment closes.
    @MainActor
    @available(macOS 15.4, *)
    static func configure(_ context: WKWebExtensionContext, summary: ExtensionPermissionSummary, identifier: String, ephemeral: Bool) {
        context.uniqueIdentifier = identifier
        // The environment is the privacy boundary, and turning the extension on in an ephemeral one is the consent for it.
        // Without this WebKit runs no content scripts there, because the whole environment counts as private.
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

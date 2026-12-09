import Foundation
import SafarierCore
import SafarierNetwork

/// 本机网络直连在侧边栏的展示状态。
enum LocalDirectDisplayState: Equatable {
    case automatic(isAvailable: Bool)
    case pinned(displayName: String, interfaceName: String, kind: LocalNetworkInterfaceKind, isOnline: Bool)
}

/// 单个在线物理网卡的公网出口 IP 探测状态。
enum LocalNetworkExitIPState: Equatable {
    case loading
    case resolved(String)
    case failed
}

extension ManagerModel {
    /// 异步刷新本机物理网卡快照（纯本地采集，按代次防旧结果覆盖新状态，不引入后台高频轮询）。
    /// 仅当用户已进入本机直连配置面板或显式点击刷新（`forceExitIPRefresh == true`）时，才顺带在后台探测公网出口 IP，避免普通用户启动管理器产生多余外联。
    func refreshLocalNetworks(forceExitIPRefresh: Bool = false) {
        if forceExitIPRefresh {
            hasRequestedLocalNetworkExitIP = true
            pendingForceExitIPRefresh = true
        }
        localNetworkRefreshGeneration &+= 1
        let generation = localNetworkRefreshGeneration
        let provider = localNetworkSnapshotProvider
        isRefreshingLocalNetworks = true
        localNetworkRefreshTask?.cancel()
        localNetworkRefreshTask = Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                provider()
            }.value
            guard let self, self.localNetworkRefreshGeneration == generation else { return }
            self.localNetworkSnapshot = snapshot
            self.isRefreshingLocalNetworks = false
            self.localNetworkRefreshTask = nil
            self.handleLocalNetworkSnapshotUpdated(snapshot)
        }
    }

    /// 按需触发在线物理网卡公网出口 IP 探测（由本机直连配置面板出现时调用，已有有效指纹缓存或正在探测时不重复请求）。
    func ensureLocalNetworkExitIPsLoaded() {
        hasRequestedLocalNetworkExitIP = true
        guard !isRefreshingLocalNetworks else { return }
        let force = pendingForceExitIPRefresh
        pendingForceExitIPRefresh = false
        refreshLocalNetworkExitIPs(for: localNetworkSnapshot, force: force)
    }

    /// 在后台线程采集最新本机网卡快照，并原子回写到 `@MainActor`（绝不阻塞启动；若面板已请求出口 IP 则非阻塞衔接后台探测，否则零外联）。
    @discardableResult
    func refreshLocalNetworksAsync() async -> NetworkStateSnapshot {
        localNetworkRefreshGeneration &+= 1
        let generation = localNetworkRefreshGeneration
        localNetworkRefreshTask?.cancel()
        localNetworkRefreshTask = nil
        let provider = localNetworkSnapshotProvider
        let fresh = await Task.detached(priority: .userInitiated) {
            provider()
        }.value
        if localNetworkRefreshGeneration == generation {
            localNetworkSnapshot = fresh
            isRefreshingLocalNetworks = false
            handleLocalNetworkSnapshotUpdated(fresh)
        }
        return fresh
    }

    private func handleLocalNetworkSnapshotUpdated(_ snapshot: NetworkStateSnapshot) {
        if hasRequestedLocalNetworkExitIP {
            let force = pendingForceExitIPRefresh
            pendingForceExitIPRefresh = false
            refreshLocalNetworkExitIPs(for: snapshot, force: force)
        } else {
            pruneStaleLocalNetworkExitIPs(for: snapshot)
        }
    }

    private func pruneStaleLocalNetworkExitIPs(for snapshot: NetworkStateSnapshot) {
        var validFingerprints: [String: String] = [:]
        for service in snapshot.physicalServices where service.isOnline {
            validFingerprints[service.id] = Self.exitIPFingerprint(for: service)
        }
        localNetworkExitIPs = localNetworkExitIPs.filter { id, _ in
            guard let liveFingerprint = validFingerprints[id] else { return false }
            return localNetworkExitIPFingerprints[id] == liveFingerprint
        }
        localNetworkExitIPFingerprints = localNetworkExitIPFingerprints.filter { id, fp in
            validFingerprints[id] == fp
        }
    }

    /// 并发探测快照中所有在线物理网卡的真实公网出口 IP（不阻塞界面与启动流程，支持按网卡指纹复用缓存并豁免进行中的同指纹探测）。
    func refreshLocalNetworkExitIPs(for snapshot: NetworkStateSnapshot, force: Bool) {
        let onlineServices = snapshot.physicalServices.filter(\.isOnline)
        let onlineIDs = Set(onlineServices.map(\.id))

        localNetworkExitIPs = localNetworkExitIPs.filter { onlineIDs.contains($0.key) }
        localNetworkExitIPFingerprints = localNetworkExitIPFingerprints.filter { onlineIDs.contains($0.key) }

        let hasActiveTask = localNetworkExitIPTask != nil
        var inFlightMatchingCount = 0
        var needsNewProbe = false

        for service in onlineServices {
            let fingerprint = Self.exitIPFingerprint(for: service)
            let fingerprintChanged = localNetworkExitIPFingerprints[service.id] != fingerprint
            let state = localNetworkExitIPs[service.id]
            if !force, !fingerprintChanged {
                if case .resolved = state { continue }
                if hasActiveTask, state == .loading {
                    inFlightMatchingCount += 1
                    continue
                }
            }
            needsNewProbe = true
        }

        if !needsNewProbe {
            // 若无任何仍在活跃探测中的同指纹在线网卡，则立刻取消上批次遗留任务（例如已离线网卡的慢探测）。
            if inFlightMatchingCount == 0 {
                localNetworkExitIPGeneration &+= 1
                localNetworkExitIPTask?.cancel()
                localNetworkExitIPTask = nil
            }
            return
        }

        var targets: [(service: NetworkServiceState, fingerprint: String)] = []
        for service in onlineServices {
            let fingerprint = Self.exitIPFingerprint(for: service)
            let fingerprintChanged = localNetworkExitIPFingerprints[service.id] != fingerprint
            let hasResolvedIP: Bool
            if case .resolved = localNetworkExitIPs[service.id] {
                hasResolvedIP = true
            } else {
                hasResolvedIP = false
            }

            if force || fingerprintChanged || !hasResolvedIP {
                localNetworkExitIPFingerprints[service.id] = fingerprint
                localNetworkExitIPs[service.id] = .loading
                targets.append((service, fingerprint))
            }
        }

        guard !targets.isEmpty else {
            localNetworkExitIPGeneration &+= 1
            localNetworkExitIPTask?.cancel()
            localNetworkExitIPTask = nil
            return
        }

        localNetworkExitIPGeneration &+= 1
        let generation = localNetworkExitIPGeneration
        let prober = localNetworkExitIPProber
        let probeTargets = targets
        localNetworkExitIPTask?.cancel()
        localNetworkExitIPTask = Task.detached(priority: .utility) { [weak self] in
            await withTaskGroup(of: (String, String, String?).self) { group in
                for target in probeTargets {
                    group.addTask {
                        // 在独立 GCD 并发队列上运行阻塞 BSD socket poll，避免占用 Swift Concurrency 协作线程池影响「启动浏览器」。
                        let ip = await Self.runExitIPProbeOffCooperativePool(service: target.service, prober: prober)
                        return (target.service.id, target.fingerprint, ip)
                    }
                }
                for await (serviceID, fingerprint, exitIP) in group {
                    let shouldContinue = await MainActor.run { [weak self] () -> Bool in
                        guard let self, !Task.isCancelled, self.localNetworkExitIPGeneration == generation else {
                            return false
                        }
                        guard self.localNetworkExitIPFingerprints[serviceID] == fingerprint else { return true }
                        if let exitIP, !exitIP.isEmpty {
                            self.localNetworkExitIPs[serviceID] = .resolved(exitIP)
                        } else {
                            self.localNetworkExitIPs[serviceID] = .failed
                        }
                        return true
                    }
                    if !shouldContinue {
                        group.cancelAll()
                        return
                    }
                }
            }
            await MainActor.run { [weak self] in
                if let self, self.localNetworkExitIPGeneration == generation {
                    self.localNetworkExitIPTask = nil
                }
            }
        }
    }

    /// 供界面读取某物理网卡的公网出口 IP 状态；无后台探测任务时绝不永久停在 `.loading`。
    func localNetworkExitIPState(for service: NetworkServiceState) -> LocalNetworkExitIPState {
        guard service.isOnline else { return .failed }
        if let state = localNetworkExitIPs[service.id] {
            return state
        }
        return (isRefreshingLocalNetworks || localNetworkExitIPTask != nil) ? .loading : .failed
    }

    private nonisolated static let exitIPProbeQueue = DispatchQueue(
        label: "com.safarier.local-network.exit-ip-probe",
        qos: .utility,
        attributes: .concurrent
    )

    private nonisolated static func runExitIPProbeOffCooperativePool(
        service: NetworkServiceState,
        prober: @escaping @Sendable (NetworkServiceState, @escaping @Sendable () -> Bool) -> String?
    ) async -> String? {
        final class CancellationFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var cancelled = false

            func cancel() {
                lock.lock()
                cancelled = true
                lock.unlock()
            }

            var isCancelled: Bool {
                lock.lock()
                defer { lock.unlock() }
                return cancelled
            }
        }

        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                exitIPProbeQueue.async {
                    if flag.isCancelled {
                        continuation.resume(returning: nil)
                        return
                    }
                    let result = prober(service) { flag.isCancelled }
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    private static func exitIPFingerprint(for service: NetworkServiceState) -> String {
        "\(service.interfaceName)|\(service.primaryIPv4 ?? "")|\(service.validRouter ?? "")"
    }

    /// 对指定环境评估当前缓存快照下的本机直连状态（单一权威真源）。
    func localDirectResolution(for profile: Profile) -> LocalDirectResolution? {
        guard case .direct(true, let pinned) = profile.outbound else { return nil }
        return LocalNetworkInterfaceResolver.evaluate(from: localNetworkSnapshot, pinned: pinned)
    }

    /// 按当前缓存快照判断该环境的本机网络直连目标是否在线（用于详情页离线提示）。
    func isLocalDirectTargetAvailable(for profile: Profile) -> Bool {
        guard let resolution = localDirectResolution(for: profile) else { return true }
        return resolution.onlineService != nil
    }

    /// 构造本机直连环境的侧边栏展示绑定（复用 `LocalDirectResolution`，消除重复判定逻辑）。
    func localDirectProxyBinding(for pinned: LocalNetworkInterfacePin?) -> ProxyBinding {
        switch LocalNetworkInterfaceResolver.evaluate(from: localNetworkSnapshot, pinned: pinned) {
        case .automaticOnline:
            return .localDirect(.automatic(isAvailable: true))
        case .automaticUnavailable:
            return .localDirect(.automatic(isAvailable: false))
        case .pinnedOnline(let service, _):
            return .localDirect(.pinned(
                displayName: service.resolvedDisplayName,
                interfaceName: service.interfaceName,
                kind: service.kind,
                isOnline: true
            ))
        case .pinnedOffline(let service):
            return .localDirect(.pinned(
                displayName: service.resolvedDisplayName,
                interfaceName: service.interfaceName,
                kind: service.kind,
                isOnline: false
            ))
        case .pinnedMissing(let pin):
            return .localDirect(.pinned(
                displayName: pin.resolvedDisplayName,
                interfaceName: pin.trimmedInterfaceName,
                kind: .other,
                isOnline: false
            ))
        case .pinnedInvalid:
            let fallback = pinned?.normalized
            return .localDirect(.pinned(
                displayName: fallback?.resolvedDisplayName ?? "",
                interfaceName: fallback?.trimmedInterfaceName ?? "",
                kind: .other,
                isOnline: false
            ))
        }
    }

    /// 显式保存环境时，若已锁定的 `serviceID` 仍在当前活跃物理服务中，则顺带刷新为最新展示名与 BSD 接口名（2A：不静默后台写盘）。
    func refreshedLocalInterfacePin(_ pin: LocalNetworkInterfacePin?) -> LocalNetworkInterfacePin? {
        guard let pin else { return nil }
        let normalized = pin.normalized
        guard !normalized.trimmedServiceID.isEmpty,
              !LocalNetworkInterfaceResolver.isVirtualInterface(normalized.trimmedInterfaceName),
              let live = localNetworkSnapshot.service(matchingServiceID: normalized.trimmedServiceID),
              !live.isInactive,
              !LocalNetworkInterfaceResolver.isVirtualInterface(live.interfaceName) else {
            return pin
        }
        return live.pin
    }
}

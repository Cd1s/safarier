import AppKit
import SwiftUI
import SafarierCore
import SafarierNetwork
import SafarierWebKit

enum RunState {
    case stopped, starting, running
}

/// profile 的出站：直连、独立代理，或订阅节点（启动时经 sing-box 转成本地 SOCKS5）。
enum ProxyBinding {
    case direct
    case localDirect(LocalDirectDisplayState)
    case custom
    case proxy(ProxySettings)
    case missing(UUID)
    case node(Subscription, SubscriptionNode)
    case missingNode(subscription: String?, node: String)
}

/// 图形管理器的状态。数据都在 SafarierWorkspace 的 JSON 里，这里只是读进来的副本；
/// 命令行在别处改了数据，窗口回到前台时会重新读。
@MainActor
final class ManagerModel: ObservableObject {
    enum ProxyTestState: Equatable {
        case queued, running
        case success(ProxyConnectionResult)
        case failure(String)
    }

    struct NodeTestKey: Hashable { let subscriptionID: UUID; let nodeID: UUID }

    enum Selection: Hashable {
        case profile(UUID), subscription(UUID), proxy(UUID), networkResources, extensions
    }

    enum Sheet: Identifiable {
        case newProfile(groupID: UUID? = nil)
        case newGroup(assigningProfileID: UUID?)
        case editGroup(ProfileGroup)
        case newSubscription, newProxy
        case renameSubscription(Subscription)
        case editSubscriptionSource(Subscription)
        case deleteSubscription(Subscription)
        case editProxy(ProxySettings)
        case deleteProxy(ProxySettings)
        case importCookies(Profile)

        var id: String {
            switch self {
            case .newProfile(let groupID): return "new-profile-\(groupID?.uuidString ?? "none")"
            case .newGroup(let profileID): return "new-group-\(profileID?.uuidString ?? "none")"
            case .editGroup(let group): return "edit-group-\(group.id.uuidString)"
            case .newSubscription: return "new-subscription"
            case .renameSubscription(let subscription): return "rename-subscription-\(subscription.id.uuidString)"
            case .editSubscriptionSource(let subscription): return "edit-subscription-source-\(subscription.id.uuidString)"
            case .deleteSubscription(let subscription): return "delete-subscription-\(subscription.id.uuidString)"
            case .newProxy: return "new-proxy"
            case .editProxy(let proxy): return "edit-proxy-\(proxy.id.uuidString)"
            case .deleteProxy(let proxy): return "delete-proxy-\(proxy.id.uuidString)"
            case .importCookies(let profile): return "import-cookies-\(profile.id.uuidString)"
            }
        }
    }

    enum Confirmation {
        case deleteProfile(Profile), purgeProfile(Profile), dissolveGroup(ProfileGroup)
    }

    struct Message: Identifiable { let id = UUID(); var title: String; var detail: String }

    struct PendingNodeTestBuffer {
        let run: UUID
        let policy: HostVPNPolicy
        let nodesByID: [UUID: SubscriptionNode]
        var results: [UUID: Result<ProxyConnectionResult, Error>]
    }

    let probeState = ManagerProbeState()

    let workspace: SafarierWorkspace
    let credentials: any CredentialStore
    let proxyTester: ProxyConnectionTester.Test
    var proxyTestTasks: [UUID: Task<Void, Never>] = [:]
    var proxyTests: [UUID: ProxyTestState] {
        get { probeState.proxyTests }
        set { probeState.proxyTests = newValue }
    }
    let nodeBatchTester: ProxyConnectionTester.NodeBatchTest
    var nodeTestTasks: [UUID: Task<Void, Never>] = [:]
    var nodeTestQueue: [UUID: [SubscriptionNode]] = [:]
    var nodeTestRuns: [UUID: UUID] = [:]
    var nodeTestFlushTasks: [UUID: Task<Void, Never>] = [:]
    var nodeTestPendingBuffers: [UUID: PendingNodeTestBuffer] = [:]
    var nodeTests: [NodeTestKey: ProxyTestState] {
        get { probeState.nodeTests }
        set { probeState.nodeTests = newValue }
    }

    @Published private(set) var profiles: [Profile] = [] { didSet { profileSearchCache.invalidate() } }
    @Published private(set) var profileGroups: [ProfileGroup] = [] { didSet { profileSearchCache.invalidate() } }
    @Published var collapsedGroupKeys: Set<String> = []
    @Published private(set) var proxies: [ProxySettings] = [] { didSet { profileSearchCache.invalidate() } }
    @Published private(set) var subscriptions: [Subscription] = [] { didSet { profileSearchCache.invalidate() } }
    var profileSearchCache = ProfileSearchCache()
    /// 由 ⌘F 触发，搜索框真正拿到焦点后自动清零。
    @Published var wantsSearchFocus = false
    @Published var hostVPNPolicy: HostVPNPolicy = .bypassWhenTunnelActive
    @Published var localNetworkSnapshot: NetworkStateSnapshot = NetworkStateSnapshot()
    var isRefreshingLocalNetworks: Bool {
        get { probeState.isRefreshingLocalNetworks }
        set { probeState.isRefreshingLocalNetworks = newValue }
    }
    var localNetworkExitIPs: [String: LocalNetworkExitIPState] {
        get { probeState.localNetworkExitIPs }
        set { probeState.localNetworkExitIPs = newValue }
    }
    /// 扩展库与发现状态（读写逻辑集中在 `ManagerModel+Extensions.swift`）。
    @Published var extensions: [SafarierExtensionRecord] = []
    @Published var extensionsWorkspaceTab: ExtensionsWorkspaceTab = .installed
    @Published var selectedExtensionID: UUID?
    @Published var discoveredExtensions: [DiscoveredLocalExtension] = []
    @Published var isDiscoveringExtensions = false
    @Published var hasCompletedExtensionDiscovery = false
    @Published var lastExtensionDiscoveryDurationMs: Int?
    @Published var userscriptsDirectoryStatus: UserscriptsDirectoryStatus?
    @Published var userscriptsList: [ParsedUserscriptFile] = []
    @Published var userscriptsSettings: UserscriptsHostSettings = UserscriptsHostSettings()
    @Published var userscriptsNativeState: NativeSafariUserscriptsState = .notAvailable
    @Published var isUserscriptsDirectoryAccessDenied = false
    @Published var isLoadingUserscripts = false
    @Published var isImportingExtension = false
    @Published var isBatchUpgradingExtensions = false
    @Published var importingExtensionIDs: Set<String> = []
    @Published var extensionBanner: ExtensionActionBanner?
    @Published private(set) var running: Set<UUID> = []
    @Published private(set) var starting: Set<UUID> = []
    /// 正在拉取的订阅。
    @Published var refreshing: Set<UUID> = []
    /// 正在清理网站数据的 profile。
    @Published private(set) var purging: Set<UUID> = []
    /// 正在写入 Cookie 的 profile（与启动、清理、删除互斥）。
    @Published private(set) var importingCookies: Set<UUID> = []
    @Published var selection: Selection? {
        didSet { if case .profile(let id) = selection { lastSelectedProfileID = id } }
    }
    private(set) var lastSelectedProfileID: UUID?
    @Published var sheet: Sheet?
    @Published var confirmation: Confirmation?
    @Published var message: Message?

    /// 启动时静默检查到的新版本；`isUpdateBannerDismissed` 只隐藏本轮横幅。
    @Published var availableUpdate: ReleaseInfo?
    @Published var isUpdateBannerDismissed = false
    @Published var isInstallingUpdate = false
    @Published var updateStatusText: String?
    @Published var showingUpdateNotes: ReleaseInfo?
    /// 当前选择的更新通道（正式版 / 包含测试版），持久化在 UserDefaults；编排逻辑见 `ManagerModel+Updates.swift`。
    @Published var updateChannel: UpdateChannel

    private var profileEditors: [UUID: ProfileEditorState] = [:]

    func editor(for profile: Profile) -> ProfileEditorState {
        if let editor = profileEditors[profile.id] { return editor }
        let editor = ProfileEditorState(original: profile)
        profileEditors[profile.id] = editor
        return editor
    }

    private func requireSavedProfile(_ profile: Profile) -> Bool {
        guard let editor = profileEditors[profile.id], editor.hasChanges || editor.isSaving else { return true }
        message = Message(title: L10n.text("环境还有未保存的修改"), detail: L10n.text("请先在详情页保存或还原修改。"))
        return false
    }

    var didCheckForUpdate = false
    let updateDefaults: UserDefaults
    let updateChecker: @Sendable (String, UpdateChannel) async throws -> UpdateStatus
    var updateCheckGeneration: UInt64 = 0
    var updateCheckTask: Task<Void, Never>?
    private var orphanCleanupTask: Task<Void, Never>?
    private var reloadGeneration: UInt64 = 0
    private var runningStateGeneration: UInt64 = 0
    private var backgroundReloadTask: Task<Void, Never>?
    private var backgroundRunningStateTask: Task<Void, Never>?
    let localNetworkSnapshotProvider: @Sendable () -> NetworkStateSnapshot
    let localNetworkExitIPProber: @Sendable (NetworkServiceState, @escaping @Sendable () -> Bool) -> String?
    var localNetworkRefreshTask: Task<Void, Never>?
    var localNetworkRefreshGeneration: UInt64 = 0
    var localNetworkExitIPTask: Task<Void, Never>? {
        didSet {
            probeState.hasActiveLocalNetworkExitIPTask = (localNetworkExitIPTask != nil)
        }
    }
    var localNetworkExitIPGeneration: UInt64 = 0
    var localNetworkExitIPFingerprints: [String: String] = [:]
    var hasRequestedLocalNetworkExitIP = false
    var pendingForceExitIPRefresh = false
    let extensionDiscoveryReport: @Sendable () -> LocalExtensionDiscoveryReport
    var discoveryTask: Task<Void, Never>?
    var discoveryGeneration: UInt64 = 0
    private var monitor: Timer?
    private var activationObserver: NSObjectProtocol?
    private var profilesSyncObserver: NSObjectProtocol?
    let userscriptsHost: UserscriptsNativeHost
    var extensionsSyncObserver: NSObjectProtocol?
    var userscriptsSyncObserver: NSObjectProtocol?
    var userscriptsConfigObserver: NSObjectProtocol?
    var userscriptsStatusTask: Task<Void, Never>?
    var userscriptsListTask: Task<Void, Never>?
    var userscriptsMutationTask: Task<Void, Never>?
    var userscriptsStatusGeneration: UInt64 = 0
    var userscriptsStateGeneration: UInt64 = 0
    var userscriptsMutationGeneration: UInt64 = 0
    var pendingUserscriptsMutationCount = 0
    var hasLoadedUserscriptsState = false
    var extensionBannerDismissTask: Task<Void, Never>?

    init(workspace: SafarierWorkspace, credentials: any CredentialStore = KeychainCredentialStore(),
         proxyTester: ProxyConnectionTester.Test? = nil,
         nodeTester: ProxyConnectionTester.NodeTest? = nil,
         nodeBatchTester: ProxyConnectionTester.NodeBatchTest? = nil,
         extensionDiscovery: (@Sendable () -> [DiscoveredLocalExtension])? = nil,
         extensionDiscoveryReport: (@Sendable () -> LocalExtensionDiscoveryReport)? = nil,
         localNetworkSnapshotProvider: (@Sendable () -> NetworkStateSnapshot)? = nil,
         localNetworkExitIPProber: (@Sendable (NetworkServiceState) -> String?)? = nil,
         syncInitialLocalNetworkSnapshot: Bool = false,
         updateDefaults: UserDefaults = .standard,
         updateChecker: (@Sendable (String, UpdateChannel) async throws -> UpdateStatus)? = nil) {
        self.workspace = workspace
        self.userscriptsHost = UserscriptsNativeHost(workspaceRoot: workspace.root)
        self.credentials = credentials
        let resolvedSnapshotProvider = localNetworkSnapshotProvider ?? {
            LocalNetworkInterfaceResolver.captureCurrentSnapshot()
        }
        self.localNetworkSnapshotProvider = resolvedSnapshotProvider
        self.proxyTester = proxyTester ?? { [workspace] proxy, password in
            try await ProxyConnectionTester.check(
                proxy: proxy,
                password: password,
                hostVPNPolicy: workspace.hostVPNPolicy,
                snapshotProvider: resolvedSnapshotProvider
            )
        }
        self.updateDefaults = updateDefaults
        self.updateChannel = UpdateChannel.load(from: updateDefaults)
        self.updateChecker = updateChecker ?? { current, channel in
            try await UpdateChecker.checkLatest(currentVersion: current, channel: channel)
        }
        if let localNetworkExitIPProber {
            self.localNetworkExitIPProber = { service, _ in localNetworkExitIPProber(service) }
        } else if localNetworkSnapshotProvider != nil || NSClassFromString("XCTestCase") != nil {
            // 单元测试或注入模拟网卡快照但未显式注入公网探测器时，默认禁用真实外网探测。
            self.localNetworkExitIPProber = { _, _ in nil }
        } else {
            self.localNetworkExitIPProber = { service, isCancelled in
                LocalNetworkExitIPProber.probe(for: service, isCancelled: isCancelled)?.exitIP
            }
        }
        if syncInitialLocalNetworkSnapshot {
            self.localNetworkSnapshot = self.localNetworkSnapshotProvider()
        }
        self.extensionDiscoveryReport = Self.makeExtensionDiscoveryReport(
            extensionDiscovery: extensionDiscovery,
            extensionDiscoveryReport: extensionDiscoveryReport
        )
        if let nodeBatchTester { self.nodeBatchTester = nodeBatchTester }
        else if let nodeTester {
            self.nodeBatchTester = { nodes, update in
                try await ProxyConnectionTester.checkConcurrently(nodes: nodes, using: nodeTester, update: update)
            }
        } else {
            self.nodeBatchTester = { [workspace] nodes, update in
                try await ProxyConnectionTester.check(
                    nodes: nodes,
                    hostVPNPolicy: workspace.hostVPNPolicy,
                    snapshotProvider: resolvedSnapshotProvider,
                    update: update
                )
            }
        }
        collapsedGroupKeys = Set(UserDefaults.standard.stringArray(forKey: Self.collapsedGroupsDefaultsKey(for: workspace)) ?? [])
        reload()
        if !syncInitialLocalNetworkSnapshot {
            refreshLocalNetworks()
        }
        selection = profiles.first.map { .profile($0.id) } ?? proxies.first.map { .proxy($0.id) } ?? subscriptions.first.map { .subscription($0.id) }
    }

    deinit {
        updateCheckTask?.cancel()
        orphanCleanupTask?.cancel()
        backgroundReloadTask?.cancel()
        backgroundRunningStateTask?.cancel()
        localNetworkRefreshTask?.cancel()
        localNetworkExitIPTask?.cancel()
        discoveryTask?.cancel()
        userscriptsStatusTask?.cancel()
        userscriptsListTask?.cancel()
        userscriptsMutationTask?.cancel()
        extensionBannerDismissTask?.cancel()
        for task in proxyTestTasks.values { task.cancel() }
        for task in nodeTestTasks.values { task.cancel() }
        for task in nodeTestFlushTasks.values { task.cancel() }
        monitor?.invalidate()
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        if let profilesSyncObserver { DistributedNotificationCenter.default().removeObserver(profilesSyncObserver) }
        if let extensionsSyncObserver { DistributedNotificationCenter.default().removeObserver(extensionsSyncObserver) }
        if let userscriptsSyncObserver { DistributedNotificationCenter.default().removeObserver(userscriptsSyncObserver) }
        if let userscriptsConfigObserver { DistributedNotificationCenter.default().removeObserver(userscriptsConfigObserver) }
    }

    private struct ReloadedWorkspaceData: Sendable {
        let profiles: [Profile]
        let profileGroups: [ProfileGroup]
        let proxies: [ProxySettings]
        let subscriptions: [Subscription]
        let hostVPNPolicy: HostVPNPolicy
    }

    private struct ReloadedWorkspaceSnapshot: Sendable {
        let dataResult: Result<ReloadedWorkspaceData, Error>
        let extensionsResult: Result<[SafarierExtensionRecord], Error>
        let runningProfileIDs: Set<UUID>
    }

    // MARK: - 读取

    func reload() {
        reloadGeneration &+= 1
        backgroundReloadTask?.cancel()
        backgroundReloadTask = nil
        runningStateGeneration &+= 1
        backgroundRunningStateTask?.cancel()
        backgroundRunningStateTask = nil

        let dataResult = Result {
            ReloadedWorkspaceData(
                profiles: try workspace.profiles.all(),
                profileGroups: try workspace.profileGroups.all(),
                proxies: try workspace.proxies.all(),
                subscriptions: try workspace.subscriptions.all(),
                hostVPNPolicy: workspace.hostVPNPolicy
            )
        }
        let extensionsResult = Result { try workspace.extensionRecords() }
        let targetProfiles = (try? dataResult.get().profiles) ?? self.profiles
        let runningIDs = Self.scanRunningProfileIDs(
            profileIDs: targetProfiles.map(\.id),
            workspace: workspace,
            currentPID: getpid(),
            isCancelled: { false }
        ) ?? []
        applyReloadedSnapshot(
            dataResult: dataResult,
            extensionsResult: extensionsResult,
            runningProfileIDs: runningIDs
        )
    }

    /// 写盘类本地状态变更后失效正在飞行的后台重载任务，避免旧快照回写覆盖最新策略或误取消新测速。
    func invalidatePendingBackgroundReload() {
        reloadGeneration &+= 1
        backgroundReloadTask?.cancel()
        backgroundReloadTask = nil
    }

    /// 在独立并发队列读取工作区元数据、扩展记录与环境锁状态，通过代次防覆盖后增量合并回主线程。
    @discardableResult
    func reloadInBackground() -> Task<Void, Never> {
        reloadGeneration &+= 1
        let generation = reloadGeneration
        runningStateGeneration &+= 1
        backgroundRunningStateTask?.cancel()
        backgroundRunningStateTask = nil
        backgroundReloadTask?.cancel()

        let workspace = self.workspace
        let fallbackProfiles = self.profiles
        let currentPID = getpid()

        let task = Task { @MainActor [weak self] in
            let snapshot: ReloadedWorkspaceSnapshot? = await CooperativePoolOffloader.run(
                on: CooperativePoolOffloader.userInitiatedQueue
            ) { isCancelled in
                guard !isCancelled() else { return nil }
                let dataResult = Result {
                    ReloadedWorkspaceData(
                        profiles: try workspace.profiles.all(),
                        profileGroups: try workspace.profileGroups.all(),
                        proxies: try workspace.proxies.all(),
                        subscriptions: try workspace.subscriptions.all(),
                        hostVPNPolicy: workspace.hostVPNPolicy
                    )
                }
                guard !isCancelled() else { return nil }
                let extensionsResult = Result { try workspace.extensionRecords() }
                guard !isCancelled() else { return nil }
                let targetProfiles = (try? dataResult.get().profiles) ?? fallbackProfiles
                guard let runningIDs = Self.scanRunningProfileIDs(
                    profileIDs: targetProfiles.map(\.id),
                    workspace: workspace,
                    currentPID: currentPID,
                    isCancelled: isCancelled
                ) else {
                    return nil
                }
                return ReloadedWorkspaceSnapshot(
                    dataResult: dataResult,
                    extensionsResult: extensionsResult,
                    runningProfileIDs: runningIDs
                )
            }
            guard let self,
                  !Task.isCancelled,
                  self.reloadGeneration == generation,
                  let snapshot else {
                return
            }
            self.backgroundReloadTask = nil
            self.runningStateGeneration &+= 1
            self.backgroundRunningStateTask?.cancel()
            self.backgroundRunningStateTask = nil
            self.applyReloadedSnapshot(
                dataResult: snapshot.dataResult,
                extensionsResult: snapshot.extensionsResult,
                runningProfileIDs: snapshot.runningProfileIDs
            )
        }
        backgroundReloadTask = task
        return task
    }

    private func applyReloadedSnapshot(
        dataResult: Result<ReloadedWorkspaceData, Error>,
        extensionsResult: Result<[SafarierExtensionRecord], Error>,
        runningProfileIDs: Set<UUID>
    ) {
        let previousProxyIndex: Int?
        let previousSubscriptionIndex: Int?
        let previousProfileIndex: Int?
        switch selection {
        case .proxy(let id):
            previousProxyIndex = self.proxies.firstIndex { $0.id == id }
            previousSubscriptionIndex = nil
            previousProfileIndex = nil
        case .subscription(let id):
            previousProxyIndex = nil
            previousSubscriptionIndex = self.subscriptions.firstIndex { $0.id == id }
            previousProfileIndex = nil
        case .profile(let id):
            previousProxyIndex = nil
            previousSubscriptionIndex = nil
            previousProfileIndex = self.profiles.firstIndex { $0.id == id }
        default:
            previousProxyIndex = nil
            previousSubscriptionIndex = nil
            previousProfileIndex = nil
        }

        switch dataResult {
        case .success(let data):
            let profiles = data.profiles
            let profileGroups = data.profileGroups
            let proxies = data.proxies
            let subscriptions = data.subscriptions

            for (id, editor) in profileEditors {
                if let profile = profiles.first(where: { $0.id == id }) {
                    editor.receive(profile)
                } else {
                    profileEditors.removeValue(forKey: id)
                }
            }
            if profiles != self.profiles { self.profiles = profiles }
            if profileGroups != self.profileGroups { self.profileGroups = profileGroups }
            if data.hostVPNPolicy != self.hostVPNPolicy {
                self.hostVPNPolicy = data.hostVPNPolicy
                self.invalidateTestsAfterHostVPNPolicyChange()
            }
            if proxies != self.proxies {
                let previous = Dictionary(uniqueKeysWithValues: self.proxies.map { ($0.id, $0) })
                let current = Dictionary(uniqueKeysWithValues: proxies.map { ($0.id, $0) })
                let changed = Set(previous.keys).union(current.keys).filter { previous[$0] != current[$0] }
                // 前置变化也会改变出口代理的测试结果；只取消受影响的出口，不打断其它代理的测试。
                for id in changed { cancelProxyTest(id) }
                for exit in proxies where exit.upstream?.proxyID.map(changed.contains) == true { cancelProxyTest(exit.id) }
                self.proxies = proxies
            }
            if subscriptions != self.subscriptions {
                let previous = Dictionary(uniqueKeysWithValues: self.subscriptions.map { ($0.id, $0) })
                for old in self.subscriptions where subscriptions.first(where: { $0.id == old.id })?.nodes != old.nodes {
                    cancelNodeTests(subscriptionID: old.id)
                    let filtered = probeState.nodeTests.filter { $0.key.subscriptionID != old.id }
                    if filtered != probeState.nodeTests {
                        probeState.nodeTests = filtered
                    }
                }
                for exit in proxies {
                    guard let id = exit.upstream?.subscriptionID else { continue }
                    if previous[id] != subscriptions.first(where: { $0.id == id }) { cancelProxyTest(exit.id) }
                }
                self.subscriptions = subscriptions
            }
        case .failure(let error):
            report(L10n.text("读取数据失败"), error)
        }

        applyReloadedExtensions(extensionsResult)
        applyRunningState(runningProfileIDs)

        switch selection {
        case .profile(let id) where profile(id) == nil:
            if !profiles.isEmpty {
                let fallback = profiles[min(previousProfileIndex ?? 0, profiles.count - 1)]
                let nextSelection = Selection.profile(fallback.id)
                if selection != nextSelection { selection = nextSelection }
            } else if selection != nil {
                selection = nil
            }
        case .subscription(let id) where subscription(id) == nil:
            if !subscriptions.isEmpty {
                let fallback = subscriptions[min(previousSubscriptionIndex ?? 0, subscriptions.count - 1)]
                let nextSelection = Selection.subscription(fallback.id)
                if selection != nextSelection { selection = nextSelection }
            } else if selection != .networkResources {
                selection = .networkResources
            }
        case .proxy(let id) where proxy(id) == nil:
            if !proxies.isEmpty {
                let fallback = proxies[min(previousProxyIndex ?? 0, proxies.count - 1)]
                let nextSelection = Selection.proxy(fallback.id)
                if selection != nextSelection { selection = nextSelection }
            } else if selection != .networkResources {
                selection = .networkResources
            }
        default: break
        }
    }

    private func applyReloadedExtensions(_ result: Result<[SafarierExtensionRecord], Error>) {
        switch result {
        case .success(let loaded):
            if loaded != extensions { extensions = loaded }
        case .failure(let error):
            if !extensions.isEmpty { extensions = [] }
            if message == nil { report(L10n.text("读取扩展列表失败"), error) }
        }
        let nextSelectedExtensionID: UUID?
        if let currentID = selectedExtensionID, extensions.contains(where: { $0.id == currentID }) {
            nextSelectedExtensionID = currentID
        } else {
            nextSelectedExtensionID = extensions.first?.id
        }
        if nextSelectedExtensionID != selectedExtensionID {
            selectedExtensionID = nextSelectedExtensionID
        }
        if !hasInstalledUserscriptsExtension {
            // 未安装 Userscripts 且状态已是初始空值时跳过无效重复赋值，避免触发多余的 objectWillChange。
            if userscriptsDirectoryStatus != nil {
                refreshUserscriptsDirectoryStatus()
            } else {
                userscriptsStatusTask?.cancel()
                userscriptsStatusTask = nil
            }
            let needsClear = !userscriptsList.isEmpty
                || userscriptsSettings != UserscriptsHostSettings()
                || userscriptsNativeState != .notAvailable
                || isUserscriptsDirectoryAccessDenied
                || hasLoadedUserscriptsState
                || isLoadingUserscripts
            if needsClear {
                clearUserscriptsState()
            }
        } else {
            refreshUserscriptsDirectoryStatus()
            if hasLoadedUserscriptsState {
                refreshUserscriptsState()
            }
        }
    }

    /// Runner 是独立进程，状态只能看锁：定时轮询，回到前台时顺便重读数据。
    func startMonitoring() {
        guard monitor == nil else { return }
        checkForUpdateOnLaunch()
        monitor = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.refreshRunningStateInBackground() }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.reloadInBackground()
                self?.refreshLocalNetworks()
            }
        }
        startObservingProfilesSync()
    }

    /// 监听同工作目录的跨进程环境配置与扩展库变更通知（例如浏览器按 ⌘D 或增删扩展后即时刷新）。
    func startObservingProfilesSync() {
        stopObservingProfilesSync()
        profilesSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: ProfilesSyncNotification.notificationName,
            object: ProfilesSyncNotification.workspaceScope(for: workspace.root),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.reloadInBackground() }
        }
        startObservingExtensionsSync()
    }

    func stopObservingProfilesSync() {
        if let profilesSyncObserver {
            DistributedNotificationCenter.default().removeObserver(profilesSyncObserver)
            self.profilesSyncObserver = nil
        }
        stopObservingExtensionsSync()
    }

    func refreshRunningState() {
        runningStateGeneration &+= 1
        backgroundRunningStateTask?.cancel()
        backgroundRunningStateTask = nil
        let now = Self.scanRunningProfileIDs(
            profileIDs: profiles.map(\.id),
            workspace: workspace,
            currentPID: getpid(),
            isCancelled: { false }
        ) ?? []
        applyRunningState(now)
    }

    /// 在独立并发队列扫描全部环境锁状态，主线程零 `flock` 阻塞，且仅在运行集合变化时触发发布。
    @discardableResult
    func refreshRunningStateInBackground() -> Task<Void, Never>? {
        runningStateGeneration &+= 1
        let generation = runningStateGeneration
        backgroundRunningStateTask?.cancel()

        let profileIDs = profiles.map(\.id)
        guard !profileIDs.isEmpty else {
            backgroundRunningStateTask = nil
            if !running.isEmpty { running = [] }
            return nil
        }

        let workspace = self.workspace
        let currentPID = getpid()
        let task = Task { @MainActor [weak self] in
            let now: Set<UUID>? = await CooperativePoolOffloader.run(
                on: CooperativePoolOffloader.utilityQueue
            ) { isCancelled in
                Self.scanRunningProfileIDs(
                    profileIDs: profileIDs,
                    workspace: workspace,
                    currentPID: currentPID,
                    isCancelled: isCancelled
                )
            }
            guard let self,
                  !Task.isCancelled,
                  self.runningStateGeneration == generation,
                  let now else {
                return
            }
            self.backgroundRunningStateTask = nil
            self.applyRunningState(now)
        }
        backgroundRunningStateTask = task
        return task
    }

    private nonisolated static func scanRunningProfileIDs(
        profileIDs: [UUID],
        workspace: SafarierWorkspace,
        currentPID: Int32,
        isCancelled: () -> Bool
    ) -> Set<UUID>? {
        var now = Set<UUID>()
        for id in profileIDs {
            if isCancelled() { return nil }
            // 后台清理也会暂时持有 profile 锁；管理器自己的锁不能当成运行中的 Runner。
            if workspace.isRunning(id) && workspace.runnerPID(id) != currentPID {
                now.insert(id)
            }
        }
        return now
    }

    private func applyRunningState(_ now: Set<UUID>) {
        if now != running { running = now }
        if !starting.isDisjoint(with: now) { starting.subtract(now) }
        guard orphanCleanupTask == nil else { return }
        let idle = profiles.map(\.id).filter { !now.contains($0) && !starting.contains($0) }
        guard !idle.isEmpty else { return }
        // SIGTERM 的等待最多两秒；连同拿锁和进程身份核验一起放到独立并发队列，避免占满合作线程池。
        let workspace = self.workspace
        orphanCleanupTask = Task { @MainActor [weak self] in
            await CooperativePoolOffloader.run(on: CooperativePoolOffloader.utilityQueue) { isCancelled in
                for id in idle {
                    guard !isCancelled() else { break }
                    SingboxProcessManager.reapOrphanIfIdle(profileID: id, workspace: workspace)
                }
            }
            self?.orphanCleanupFinished()
        }
    }

    private func orphanCleanupFinished() {
        orphanCleanupTask = nil
    }

    func profile(_ id: UUID) -> Profile? { profiles.first { $0.id == id } }
    func profileGroup(_ id: UUID) -> ProfileGroup? { profileGroups.first { $0.id == id } }
    func subscription(_ id: UUID) -> Subscription? { subscriptions.first { $0.id == id } }
    func proxy(_ id: UUID) -> ProxySettings? { proxies.first { $0.id == id } }

    func profiles(using proxy: ProxySettings) -> [Profile] {
        let exits = Set(proxies.filter { $0.upstream?.proxyID == proxy.id }.map(\.id))
        return profiles.filter { $0.proxyID == proxy.id || $0.proxyID.map(exits.contains) == true }
    }

    /// 仅返回直接绑定此代理的环境（不含通过下游出口代理间接经过此代理的环境）。
    func directProfiles(using proxy: ProxySettings) -> [Profile] {
        profiles.filter { $0.proxyID == proxy.id }
    }

    func proxies(using proxy: ProxySettings) -> [ProxySettings] {
        proxies.filter { $0.upstream?.proxyID == proxy.id }
    }

    /// 返回通过下游出口代理间接经过当前代理的环境（不含直接绑定当前代理的环境）。
    func indirectProfiles(using proxy: ProxySettings) -> [(exit: ProxySettings, profile: Profile)] {
        let downstreamByID = Dictionary(uniqueKeysWithValues: proxies(using: proxy).map { ($0.id, $0) })
        guard !downstreamByID.isEmpty else { return [] }
        return profiles.compactMap { profile in
            guard let exitID = profile.proxyID, let exit = downstreamByID[exitID] else { return nil }
            return (exit: exit, profile: profile)
        }
    }

    /// 返回直接绑定某订阅的环境列表。
    func directProfiles(using subscription: Subscription) -> [Profile] {
        profiles.filter { $0.subscriptionID == subscription.id }
    }

    /// 返回通过下游出口代理间接经过某订阅节点的环境列表。
    func indirectProfiles(using subscription: Subscription) -> [(exit: ProxySettings, profile: Profile)] {
        let downstreamByID = Dictionary(uniqueKeysWithValues: proxies(using: subscription).map { ($0.id, $0) })
        guard !downstreamByID.isEmpty else { return [] }
        return profiles.compactMap { profile in
            guard let exitID = profile.proxyID, let exit = downstreamByID[exitID] else { return nil }
            return (exit: exit, profile: profile)
        }
    }

    /// 独立代理删除策略：默认可一键替换为其他代理，或兜底解除引用切回直连。
    enum ProxyDeletionStrategy: Equatable {
        case forbidIfReferenced
        case detachToDirect
        case replaceWithProxy(UUID)
    }

    struct ProxyDeletionPlan: Equatable {
        let directProfileNames: [String]
        let downstreamProxyNames: [String]
        let indirectProfileNames: [String]
        let hasRunningAffectedProfiles: Bool
        let clearsFollowProxyRegion: Bool

        var hasReferences: Bool {
            !directProfileNames.isEmpty || !downstreamProxyNames.isEmpty
        }

        var confirmButtonTitle: String {
            if !downstreamProxyNames.isEmpty {
                return L10n.text("解除引用并删除")
            }
            if !directProfileNames.isEmpty {
                return L10n.text("切回直连并删除")
            }
            return L10n.text("删除")
        }
    }

    func proxyDeletionPlan(for proxy: ProxySettings) -> ProxyDeletionPlan {
        let direct = directProfiles(using: proxy)
        let downstream = proxies(using: proxy)
        let indirect = indirectProfiles(using: proxy)
        let affected = profiles(using: proxy)
        return ProxyDeletionPlan(
            directProfileNames: direct.map(\.name),
            downstreamProxyNames: downstream.map(\.name),
            indirectProfileNames: indirect.map(\.profile.name),
            hasRunningAffectedProfiles: affected.contains { runState($0.id) != .stopped },
            clearsFollowProxyRegion: direct.contains { $0.followProxyLanguages || $0.followProxyTimeZone }
        )
    }

    /// 可用于替换被删代理的候选独立代理（排除自身）。
    func replacementProxies(excluding proxy: ProxySettings) -> [ProxySettings] {
        proxies.filter { $0.id != proxy.id }
    }

    /// 订阅删除策略：支持迁移到其他订阅/独立代理或解绑切回直连。
    enum SubscriptionDeletionStrategy: Equatable {
        case forbidIfReferenced
        case detachToDirect
        case migrateToSubscription(UUID)
        case migrateToProxy(UUID)
    }

    struct SubscriptionDeletionPlan: Equatable {
        let boundProfileNames: [String]
        let downstreamProxyNames: [String]
        let indirectProfileNames: [String]
        let hasRunningAffectedProfiles: Bool
        let clearsFollowProxyRegion: Bool

        var hasReferences: Bool {
            !boundProfileNames.isEmpty || !downstreamProxyNames.isEmpty
        }
    }

    func subscriptionDeletionPlan(for subscription: Subscription) -> SubscriptionDeletionPlan {
        let bound = directProfiles(using: subscription)
        let downstream = proxies(using: subscription)
        let indirect = indirectProfiles(using: subscription)
        let affectedIDs = Set(bound.map(\.id) + indirect.map(\.profile.id))
        return SubscriptionDeletionPlan(
            boundProfileNames: bound.map(\.name),
            downstreamProxyNames: downstream.map(\.name),
            indirectProfileNames: indirect.map(\.profile.name),
            hasRunningAffectedProfiles: affectedIDs.contains { runState($0) != .stopped },
            clearsFollowProxyRegion: bound.contains { $0.followProxyLanguages || $0.followProxyTimeZone }
        )
    }

    /// 可作为迁移目标的其他订阅（排除自身且至少有 1 个可运行节点）。
    func migrationSubscriptions(excluding subscription: Subscription) -> [Subscription] {
        subscriptions.filter { candidate in
            candidate.id != subscription.id
                && candidate.nodes.contains { (try? $0.validateForRuntime()) != nil }
        }
    }

    /// 弹出代理删除确认框前刷新一次最新引用，避免展示过期的占用环境名单。
    func requestDeleteProxy(_ proxy: ProxySettings) {
        reload()
        guard let latest = self.proxy(proxy.id) else { return }
        sheet = .deleteProxy(latest)
    }

    /// 弹出订阅删除确认框前刷新最新引用；正在刷新中的订阅禁止删除。
    func requestDeleteSubscription(_ subscription: Subscription) {
        guard !refreshing.contains(subscription.id) else { return }
        reload()
        guard let latest = self.subscription(subscription.id) else { return }
        sheet = .deleteSubscription(latest)
    }

    /// 测试用并发注入钩子：在非解绑删除的环境引用初检通过后、加锁删除代理前执行。
    var beforeDeleteProxyLock: (() throws -> Void)?


    var selectedProfile: Profile? {
        guard case .profile(let id) = selection else { return nil }
        return profile(id)
    }

    var isViewingNetworkResources: Bool {
        switch selection {
        case .networkResources, .proxy, .subscription: return true
        case .profile, .extensions, nil: return false
        }
    }

    /// 打开独立的「代理与订阅」工作台，优先聚焦当前已有的代理或订阅。
    func openNetworkResources() {
        if let firstProxy = proxies.first { selection = .proxy(firstProxy.id) }
        else if let firstSubscription = subscriptions.first { selection = .subscription(firstSubscription.id) }
        else { selection = .networkResources }
    }

    /// 在环境详情与「代理与订阅」工作台之间切换，返回时尽量恢复上次选中的环境。
    func toggleNetworkResources() {
        if isViewingNetworkResources { restoreLastSelectedProfile() }
        else { openNetworkResources() }
    }

    func restoreLastSelectedProfile() {
        if let lastID = lastSelectedProfileID, profile(lastID) != nil { selection = .profile(lastID) }
        else if let first = profiles.first { selection = .profile(first.id) }
        else { selection = nil }
    }

    func runState(_ id: UUID) -> RunState {
        if running.contains(id) { return .running }
        return starting.contains(id) ? .starting : .stopped
    }

    func proxyBinding(for profile: Profile) -> ProxyBinding {
        switch profile.outbound {
        case .direct(let bypass, let pinned):
            return bypass ? localDirectProxyBinding(for: pinned) : .direct
        case .customSingbox:
            return .custom
        case .subscriptionNode(let subscriptionID, let name):
            guard let subscription = subscription(subscriptionID) else { return .missingNode(subscription: nil, node: name) }
            guard let node = subscription.nodes.first(where: { $0.name == name }) else {
                return .missingNode(subscription: subscription.name, node: name)
            }
            return .node(subscription, node)
        case .proxy(let id):
            return proxies.first { $0.id == id }.map(ProxyBinding.proxy) ?? .missing(id)
        }
    }

    // MARK: - Runner

    func launch(_ profile: Profile) {
        guard requireSavedProfile(profile),
              runState(profile.id) == .stopped,
              !purging.contains(profile.id),
              !importingCookies.contains(profile.id) else { return }
        starting.insert(profile.id)
        let cleanup = orphanCleanupTask
        let needsLocalRecheck: Bool = {
            if case .direct(true, _) = profile.outbound { return true }
            return false
        }()
        if cleanup != nil || needsLocalRecheck {
            // 清理等待或本机物理网卡实时复检均放到后台，不阻塞主线程；回到主线程后再次核验草稿与状态。
            Task { @MainActor [weak self] in
                if let cleanup { await cleanup.value }
                guard let self else { return }
                guard let current = self.profile(profile.id) else {
                    self.starting.remove(profile.id)
                    return
                }
                if case .direct(true, _) = current.outbound {
                    let freshSnapshot = await self.refreshLocalNetworksAsync()
                    // 异步采快照期间用户可能修改或删除了环境，回到主线程后须重取最新记录再核验。
                    guard let latest = self.profile(profile.id) else {
                        self.starting.remove(profile.id)
                        return
                    }
                    if case .direct(true, let pinned) = latest.outbound {
                        do {
                            _ = try LocalNetworkInterfaceResolver.resolve(from: freshSnapshot, pinned: pinned)
                        } catch {
                            self.starting.remove(latest.id)
                            self.report(L10n.text("无法启动「%@」", latest.name), error)
                            return
                        }
                    }
                    self.launchRunner(latest)
                } else {
                    self.launchRunner(current)
                }
            }
        } else {
            launchRunner(profile)
        }
    }

    private func launchRunner(_ profile: Profile) {
        // 清理等待期间仍可编辑配置，真正启动前再次检查草稿。
        guard requireSavedProfile(profile) else {
            starting.remove(profile.id)
            return
        }
        // Runner 找不到 sing-box 也会失败退出，这里先拦下来，提示更直接。
        let singbox = SingboxProcessManager.defaultExecutableURL
        if profile.requiresSingbox(hasUpstreamProxy: { proxy($0)?.upstream != nil }),
           !FileManager.default.isExecutableFile(atPath: singbox.path) {
            starting.remove(profile.id)
            report(L10n.text("无法启动「%@」", profile.name), SingboxProcessError.executableNotFound(singbox))
            return
        }
        let logURL = workspace.runnerLogURL(for: profile.id)
        let logOffset = (try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? UInt64) ?? 0
        let spawner = FoundationProcessSpawner { [weak self] exit in
            Task { @MainActor in
                self?.runnerExited(profile, exit, logURL: logURL, logOffset: logOffset)
            }
        }
        do {
            try workspace.launch(profile, launcher: RunnerLauncher(spawner: spawner, logDirectory: workspace.logsDirectory))
            starting.insert(profile.id)
            // 进程活着却一直没拿到锁（卡住）时，别让按钮永远停在"正在启动"。
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.starting.remove(profile.id)
            }
        } catch {
            starting.remove(profile.id)
            report(L10n.text("无法启动「%@」", profile.name), error)
        }
    }

    private func runnerExited(_ profile: Profile, _ exit: ProcessExit, logURL: URL, logOffset: UInt64) {
        starting.remove(profile.id)
        refreshRunningState()
        guard exit.isFailure else { return }
        let reason = exit.uncaughtSignal
            ? L10n.text("Runner 被信号 %lld 结束。", Int(exit.status))
            : L10n.text("Runner 退出码 %lld。", Int(exit.status))
        let detail = [reason, Self.logTail(logURL, from: logOffset), L10n.text("日志：%@", logURL.path)].compactMap { $0 }
        message = Message(title: L10n.text("「%@」启动失败或异常退出", profile.name), detail: detail.joined(separator: "\n\n"))
    }

    /// 只读本次启动后的末尾 64 KiB，避免异常退出时把整份日志搬进主线程。
    static func logTail(_ url: URL, from offset: UInt64, maxLines: Int = 12) -> String? {
        guard maxLines > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let limit: UInt64 = 64 * 1024
        guard let end = try? handle.seekToEnd(), end > offset else { return nil }
        let start = max(offset, end > limit ? end - limit : 0)
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(end - start)) else { return nil }
        // 截断点可能落在 UTF-8 字符中间；保留后面的有效文本，而不是丢掉全部诊断。
        var bytes = data[...]
        if start > offset, let newline = bytes.firstIndex(of: 0x0A) {
            bytes = bytes[bytes.index(after: newline)...]
        }
        let text = String(decoding: bytes, as: UTF8.self)
        let lines = text.split(separator: "\n").suffix(maxLines)
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    func bringToFront(_ profile: Profile) {
        guard let pid = workspace.runnerPID(profile.id),
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.activate(options: [.activateAllWindows])
    }

    /// 和在 Runner 里按 ⌘Q 一样，正常退出、释放锁。
    func stop(_ profile: Profile) {
        guard let pid = workspace.runnerPID(profile.id), pid != getpid() else { return }
        if let app = NSRunningApplication(processIdentifier: pid), app.terminate() { return }
        kill(pid, SIGTERM)
    }

    // MARK: - profile

    /// 校验期间不修改磁盘记录；失败时旧配置仍然完整保留。
    func saveValidated(_ profile: Profile, isNew: Bool, executableURL: URL = SingboxProcessManager.defaultExecutableURL,
                       expectedProfile: Profile? = nil, selectSavedProfile: Bool = true) async throws {
        try profile.validate()
        var checkedProfile = profile
        if let json = profile.customOutboundJSON {
            checkedProfile.customOutboundJSON = try await Task.detached {
                try CustomOutbound.checked(json, executableURL: executableURL)
            }.value
        }
        if let expectedProfile, try workspace.profiles.record(id: profile.id) != expectedProfile {
            throw ProfileEditorError.changedExternally
        }
        try validateOutboundReferences(for: checkedProfile)
        try save(checkedProfile, isNew: isNew, selectSavedProfile: selectSavedProfile)
    }

    /// 落盘前 Fail-Closed 校验出站引用：绝不把已删除的独立代理、订阅或失效节点写回环境配置。
    private func validateOutboundReferences(for profile: Profile) throws {
        switch profile.outbound {
        case .proxy(let proxyID):
            guard let proxy = try workspace.proxies.record(id: proxyID) else {
                throw ProfileEditorError.invalid(L10n.text("所选独立代理已不存在，请重新选择出站配置。"))
            }
            if proxy.upstream != nil {
                do {
                    if case .custom(let json) = try workspace.validateProxyChain(proxy) {
                        _ = try CustomOutbound.parse(json)
                    }
                } catch {
                    throw ProfileEditorError.invalid(DisplayText.describe(error))
                }
            }
        case .subscriptionNode(let subscriptionID, let nodeName):
            guard let subscription = try workspace.subscriptions.record(id: subscriptionID) else {
                throw ProfileEditorError.invalid(L10n.text("所选订阅已不存在，请重新选择出站配置。"))
            }
            guard subscription.nodes.contains(where: { $0.name == nodeName }) else {
                throw ProfileEditorError.invalid(
                    L10n.text("所选节点「%@」已不在订阅「%@」中，请重新选择节点。", nodeName, subscription.name)
                )
            }
        case .direct, .customSingbox:
            break
        }
    }

    func save(_ profile: Profile, isNew: Bool, selectSavedProfile: Bool = true) throws {
        if isNew {
            try workspace.profiles.insert(profile)
            // 新建持久环境自动登记为 3A 按环境 SHA256 派生扩展身份，存量老持久环境保持 .legacyRecordID 不变。
            if profile.mode == .persistent {
                do {
                    try workspace.markPersistentProfileForDerivedExtensionIdentity(profile.id)
                } catch {
                    _ = try? workspace.profiles.delete(id: profile.id)
                    workspace.removeRunnerArtifacts(for: profile.id)
                    throw error
                }
            }
        } else {
            try workspace.profiles.update(profile)
        }
        reload()
        if selectSavedProfile { selection = .profile(profile.id) }
    }

    /// 复制环境：设置全部照抄、换新 ID，名字加「副本」后缀；网站数据（Cookie、登录状态）不复制。
    @discardableResult
    func duplicate(_ profile: Profile) -> Profile? {
        guard requireSavedProfile(profile) else { return nil }
        let name = Profile.duplicateName(for: profile.name, existing: Set(profiles.map(\.name)))
        let copy = profile.duplicated(name: name)
        do {
            try workspace.profiles.insert(copy)
            if copy.mode == .persistent {
                do {
                    try workspace.markPersistentProfileForDerivedExtensionIdentity(copy.id)
                } catch {
                    _ = try? workspace.profiles.delete(id: copy.id)
                    workspace.removeRunnerArtifacts(for: copy.id)
                    throw error
                }
            }
        } catch {
            report(L10n.text("复制「%@」失败", profile.name), error)
            return nil
        }
        do {
            try workspace.cloneExtensionScopes(from: profile.id, to: copy.id)
        } catch {
            report(L10n.text("同步复制「%@」的扩展配置失败", profile.name), error)
        }
        reload()
        selection = .profile(copy.id)
        return copy
    }

    /// 先清数据再删记录：清除失败时记录还在，可以重试（与命令行 `profile delete --purge-data` 一致）。
    func delete(_ profile: Profile, purgeData: Bool) {
        guard runState(profile.id) == .stopped,
              !purging.contains(profile.id),
              !importingCookies.contains(profile.id) else { return }
        Task {
            do {
                if purgeData, profile.mode == .persistent {
                    purging.insert(profile.id)
                    defer { purging.remove(profile.id) }
                    try await DataStoreManager().removePersistentData(for: profile.id)
                }
                try workspace.profiles.delete(id: profile.id)
                workspace.removeRunnerArtifacts(for: profile.id)
                // 环境已经删掉：清理扩展里的启用记录失败也不影响结果，遗留的 ID 不会再匹配任何环境。
                try? workspace.forgetExtensions(for: profile.id)
                reload()
            } catch {
                report(L10n.text("删除「%@」失败", profile.name), error)
            }
        }
    }

    func purgeData(_ profile: Profile) {
        guard profile.mode == .persistent,
              runState(profile.id) == .stopped,
              !purging.contains(profile.id),
              !importingCookies.contains(profile.id) else { return }
        purging.insert(profile.id)
        Task {
            defer { purging.remove(profile.id) }
            do {
                try await DataStoreManager().removePersistentData(for: profile.id)
                try? FileManager.default.removeItem(at: workspace.historyURL(for: profile.id))
                message = Message(title: L10n.text("已清理「%@」", profile.name), detail: L10n.text("Cookie、登录状态、本地存储、缓存和浏览历史都已删除，环境配置保留。"))
            } catch {
                report(L10n.text("清理「%@」的数据失败", profile.name), error)
            }
        }
    }

    /// 将洁净注册试用环境转为常规正式持久环境（保留当前全部 Cookie 与登录态，此后关闭不再提示销毁）。
    func promoteDisposableProfile(_ profile: Profile) {
        guard profile.isCleanDisposablePersistent,
              !purging.contains(profile.id),
              !importingCookies.contains(profile.id) else { return }
        do {
            try workspace.profiles.mutate(id: profile.id) { persisted in
                persisted.cleanDisposable = false
            }
            reload()
            message = Message(
                title: L10n.text("已将「%@」转为正式环境", profile.name),
                detail: L10n.text("登录状态与网站数据将长期保留，后续关闭窗口不再提示销毁。")
            )
        } catch {
            report(L10n.text("保存「%@」失败", profile.name), error)
        }
    }

    /// 销毁旧洁净环境数据并以全新 UUID 创建同配置洁净持久环境重试（注册失败时 1 秒零残留重来）。
    func recreateCleanDisposableProfile(_ profile: Profile) {
        Task {
            await performRecreateCleanDisposableProfile(profile)
        }
    }

    func performRecreateCleanDisposableProfile(_ profile: Profile) async {
        guard profile.mode == .persistent,
              runState(profile.id) == .stopped,
              !purging.contains(profile.id),
              !importingCookies.contains(profile.id) else { return }
        purging.insert(profile.id)
        defer { purging.remove(profile.id) }
        let replacement = profile.duplicated(name: profile.name)
        do {
            try workspace.profiles.insert(replacement)
            if replacement.mode == .persistent {
                do {
                    try workspace.markPersistentProfileForDerivedExtensionIdentity(replacement.id)
                } catch {
                    _ = try? workspace.profiles.delete(id: replacement.id)
                    workspace.removeRunnerArtifacts(for: replacement.id)
                    throw error
                }
            }
            do {
                try workspace.cloneExtensionScopes(from: profile.id, to: replacement.id)
            } catch {
                _ = try? workspace.profiles.delete(id: replacement.id)
                try? workspace.clearPersistentProfileExtensionIdentityPolicy(for: replacement.id)
                workspace.removeRunnerArtifacts(for: replacement.id)
                throw error
            }
            do {
                try await DataStoreManager().removePersistentData(for: profile.id)
            } catch {
                _ = try? workspace.profiles.delete(id: replacement.id)
                try? workspace.clearPersistentProfileExtensionIdentityPolicy(for: replacement.id)
                workspace.removeRunnerArtifacts(for: replacement.id)
                throw error
            }
            try workspace.profiles.delete(id: profile.id)
            workspace.removeRunnerArtifacts(for: profile.id)
            reload()
            selection = .profile(replacement.id)
            message = Message(
                title: L10n.text("已重建洁净环境「%@」", replacement.name),
                detail: L10n.text("原环境的 Cookie 与网站数据已彻底清除，已为你生成全新隔离 ID 的洁净环境。")
            )
        } catch {
            report(L10n.text("重建洁净环境「%@」失败", profile.name), error)
        }
    }

    func importCookies(from raw: String, for profile: Profile, preParsed: CookieImportResult? = nil) async throws -> CookieImportResult {
        guard let latest = self.profile(profile.id),
              latest.mode == .persistent,
              runState(latest.id) == .stopped,
              !purging.contains(latest.id),
              !importingCookies.contains(latest.id) else {
            throw CookieImportError.profileUnavailable
        }
        importingCookies.insert(latest.id)
        defer { importingCookies.remove(latest.id) }

        let result: CookieImportResult
        if let preParsed {
            result = preParsed
        } else {
            result = try await Task.detached(priority: .userInitiated) {
                try CookieImportParser.parse(raw)
            }.value
        }

        // 后台解析完成后再次核对最新环境状态，防止解析期间环境被删除、启动或清理。
        guard let current = self.profile(latest.id),
              current.mode == .persistent,
              runState(current.id) == .stopped,
              !purging.contains(current.id) else {
            throw CookieImportError.profileUnavailable
        }
        await DataStoreManager().importCookies(result.cookies, for: current.id)
        return result
    }

    func report(_ title: String, _ error: Error) {
        message = Message(title: title, detail: DisplayText.describe(error))
    }
}


// MARK: - 扩展与油猴脚本管理

extension ManagerModel {
    func importUserScript(for profile: Profile) {
        let panel = NSOpenPanel()
        panel.title = L10n.text("加载油猴脚本")
        panel.message = L10n.text("选择包含 ==UserScript== 元数据的 .user.js 脚本文件")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let result = try workspace.importUserScriptWithReport(from: url)
            try workspace.enableUserScript(result.record.id, for: profile.id)
            reload()
            broadcastProfilesSync()
            var notifyIDs = Set(result.affectedProfileIDs)
            notifyIDs.insert(profile.id)
            notifyRunningProfilesReloadScripts(Array(notifyIDs))
        } catch {
            report(L10n.text("油猴脚本加载失败"), error)
        }
    }

    func setUserScriptEnabled(_ script: SafarierUserScriptRecord, enabled: Bool, for profile: Profile) {
        do {
            if enabled {
                try workspace.enableUserScript(script.id, for: profile.id)
            } else {
                try workspace.disableUserScript(script.id, for: profile.id)
            }
            reload()
            broadcastProfilesSync()
            notifyRunningProfilesReloadScripts([profile.id])
        } catch {
            report(L10n.text("更新油猴脚本状态失败"), error)
        }
    }

    func setUserScriptGlobal(_ script: SafarierUserScriptRecord, enabled: Bool) {
        do {
            try workspace.setUserScriptGlobal(script.id, enabled: enabled)
            reload()
            broadcastProfilesSync()
            notifyRunningProfilesReloadScripts(Array(running))
        } catch {
            report(L10n.text("更新油猴脚本状态失败"), error)
        }
    }

    func removeUserScript(_ script: SafarierUserScriptRecord) {
        do {
            _ = try workspace.removeUserScript(script.id.uuidString)
            reload()
            broadcastProfilesSync()
            notifyRunningProfilesReloadScripts(Array(running))
        } catch {
            report(L10n.text("删除油猴脚本失败"), error)
        }
    }

    /// On and confirmed. Extensions enabled before their permissions were ever shown count as off.
    func isExtension(_ record: SafarierExtensionRecord, enabledFor profileID: UUID) -> Bool {
        workspace.isExtensionEnabled(record, for: profileID)
    }

    /// nil when the installed copy cannot be read: nothing can be shown, so nothing can be confirmed either.
    func extensionPermissions(_ record: SafarierExtensionRecord) -> ExtensionPermissionSummary? {
        do {
            return try workspace.extensionPermissions(for: record)
        } catch {
            report(L10n.text("启用「%@」失败", record.name), error)
            return nil
        }
    }

    /// `summary` is the list the user was shown and agreed to. A running environment picks the change up right away.
    func enableExtension(_ record: SafarierExtensionRecord, for profile: Profile, consentedTo summary: ExtensionPermissionSummary) {
        do {
            try workspace.enableExtension(record.id, for: profile.id, consentedTo: summary)
            extensionChanged(for: [profile.id], failureTitle: L10n.text("更新扩展状态失败"))
        } catch {
            report(L10n.text("启用「%@」失败", record.name), error)
        }
    }

    func disableExtension(_ record: SafarierExtensionRecord, for profile: Profile) {
        do {
            try workspace.disableExtension(record.id, for: profile.id)
            extensionChanged(for: [profile.id], failureTitle: L10n.text("更新扩展状态失败"))
        } catch {
            report(L10n.text("停用「%@」失败", record.name), error)
        }
    }

    func notInstalled(_ found: [InstalledSafariExtension]) -> [InstalledSafariExtension] {
        found.filter { !workspace.isInstalled($0, among: extensions) }
    }

    /// Installs only. The caller asks for the permissions next and then calls `enableExtension`.
    func installExtension(from url: URL) -> SafarierExtensionRecord? {
        do {
            let record = try workspace.importExtension(from: url)
            reload()
            return record
        } catch {
            report(L10n.text("安装扩展失败"), error)
            return nil
        }
    }

    private func extensionChanged(for profileIDs: [UUID], failureTitle: String) {
        reload()
        broadcastProfilesSync()
        notifyRunningProfilesReloadExtensions(profileIDs, failureTitle: failureTitle)
    }

    func removeExtension(_ ext: SafarierExtensionRecord) {
        do {
            _ = try workspace.removeExtension(id: ext.id)
            extensionChanged(for: Array(running), failureTitle: L10n.text("删除扩展失败"))
        } catch {
            report(L10n.text("删除扩展失败"), error)
        }
    }

    private func broadcastProfilesSync() {
        ProfilesSyncNotification.post(scope: ProfilesSyncNotification.workspaceScope(for: workspace.root))
    }

    private func notifyRunningProfilesReloadScripts(_ profileIDs: [UUID]) {
        let targets = profileIDs.filter { runState($0) == .running }
        guard !targets.isEmpty else { return }
        let workspace = self.workspace
        Task.detached(priority: .userInitiated) { [weak self] in
            var failedNames: [String] = []
            for id in targets {
                let socketURL = workspace.agentSocketURL(for: id)
                do {
                    let response = try AgentIPCClient.send(AgentRequest(action: .reloadScripts), to: socketURL, timeout: 3)
                    if !response.ok {
                        failedNames.append(response.profileName ?? id.uuidString)
                    }
                } catch {
                    failedNames.append(id.uuidString)
                }
            }
            guard !failedNames.isEmpty else { return }
            let snapshot = failedNames
            await MainActor.run { [weak self] in
                guard let self else { return }
                let names = snapshot.map { raw in
                    UUID(uuidString: raw).flatMap { self.profile($0)?.name } ?? raw
                }.joined(separator: "、")
                self.message = Message(
                    title: L10n.text("更新油猴脚本状态失败"),
                    detail: L10n.text("配置已保存，但运行中环境（%@）热重载未响应，请在该浏览器窗口点击「重载并刷新」。", names)
                )
            }
        }
    }

    private func notifyRunningProfilesReloadExtensions(_ profileIDs: [UUID], failureTitle: String) {
        let targets = profileIDs.filter { runState($0) == .running }
        guard !targets.isEmpty else { return }
        let workspace = self.workspace
        Task.detached(priority: .userInitiated) { [weak self] in
            var failures: [(id: UUID, profileName: String?, reason: String)] = []
            for id in targets {
                let socketURL = workspace.agentSocketURL(for: id)
                do {
                    let response = try AgentIPCClient.send(
                        AgentRequest(action: .reloadExtensions),
                        to: socketURL,
                        timeout: 10
                    )
                    if !response.ok {
                        let reason = response.error ?? response.message ?? L10n.text("扩展同步失败")
                        failures.append((id, response.profileName, reason))
                    }
                } catch {
                    failures.append((id, nil, DisplayText.describe(error)))
                }
            }
            guard !failures.isEmpty else { return }
            let snapshot = failures
            await MainActor.run { [weak self] in
                guard let self else { return }
                let details = snapshot.map { item in
                    let name = item.profileName ?? self.profile(item.id)?.name ?? item.id.uuidString
                    return "\(name)：\(item.reason)"
                }.joined(separator: "\n")
                self.message = Message(
                    title: failureTitle,
                    detail: L10n.text("配置已保存，但运行中环境的扩展同步未完全生效，可能需要重启对应环境：\n%@", details)
                )
            }
        }
    }
}

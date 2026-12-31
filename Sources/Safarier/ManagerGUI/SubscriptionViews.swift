import SwiftUI
import AppKit
import UniformTypeIdentifiers
import SafarierCore
import SafarierNetwork

/// 选中订阅时的详情：链接、更新时间、节点表。节点表不显示 UUID / 密码。
struct SubscriptionDetailView: View {
    @ObservedObject var model: ManagerModel
    let subscription: Subscription

    var body: some View {
        let refreshing = model.refreshing.contains(subscription.id)
        let isInline = model.isInline(subscription)
        let isFile = !isInline && subscription.url.isFileURL
        let usage = Dictionary(grouping: model.profiles.filter { $0.subscriptionID == subscription.id }, by: { $0.nodeName ?? "" })
        let upstreamUsage = Dictionary(grouping: model.proxies(using: subscription), by: { $0.upstream?.nodeName ?? "" })
        let runnableNodes = subscription.nodes.filter { (try? $0.validateForRuntime()) != nil }
        VStack(alignment: .leading, spacing: 0) {
            header(refreshing: refreshing, isInline: isInline, isFile: isFile, runnableNodes: runnableNodes)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            SubscriptionHostVPNNoticesView(
                model: model,
                probeState: model.probeState,
                subscription: subscription
            )
            Divider()
            if subscription.nodes.isEmpty {
                ContentUnavailableView(
                    "没有节点",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text(isInline
                                      ? L10n.text("订阅里没有可识别的节点，点「编辑节点内容…」重新粘贴。")
                                      : L10n.text("订阅里没有可识别的节点，点「刷新订阅」重新拉取。"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SubscriptionNodesTableView(
                    model: model,
                    probeState: model.probeState,
                    subscription: subscription,
                    usage: usage,
                    upstreamUsage: upstreamUsage,
                    hostVPNPolicy: model.hostVPNPolicy,
                    hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel
                )
                .id(subscription.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func header(
        refreshing: Bool,
        isInline: Bool,
        isFile: Bool,
        runnableNodes: [SubscriptionNode]
    ) -> some View {
        let subtitle = isInline
            ? L10n.text("直接粘贴的节点链接（保存在本机）")
            : DisplayText.sanitizeDiagnosticText(subscription.url.absoluteString)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(RoundedRectangle(cornerRadius: 11).fill(Color.indigo.gradient))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(subscription.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .help(subscription.name)
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(subtitle)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(protocolCounts, id: \.type) { item in
                                HStack(spacing: 3) {
                                    ProtocolBadge(type: item.type)
                                    Text(verbatim: "\(item.count)")
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                            }
                            Text(updatedText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .layoutPriority(0)
                Spacer(minLength: 12)
                if isInline {
                    Button { model.sheet = .editSubscriptionSource(subscription) } label: {
                        Label("编辑节点内容…", systemImage: "square.and.pencil")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    Button { model.refresh(subscription) } label: {
                        HStack(spacing: 6) {
                            if refreshing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(refreshing ? L10n.text("正在刷新…") : L10n.text("刷新订阅"))
                                .lineLimit(1)
                        }
                        .frame(minWidth: 96)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(refreshing)
                }
            }

            Divider()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    SubscriptionLatencyActionButton(
                        model: model,
                        probeState: model.probeState,
                        subscription: subscription,
                        runnableNodes: runnableNodes,
                        refreshing: refreshing
                    )
                    Button { model.sheet = .renameSubscription(subscription) } label: {
                        Label("重命名…", systemImage: "pencil")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .fixedSize(horizontal: true, vertical: false)
                    if !isInline {
                        Button { model.sheet = .editSubscriptionSource(subscription) } label: {
                            Label(isFile ? L10n.text("更改文件…") : L10n.text("编辑链接…"), systemImage: "link")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(refreshing)
                    }
                    Spacer(minLength: 12)
                    Button(role: .destructive) { model.requestDeleteSubscription(subscription) } label: {
                        Label("删除…", systemImage: "trash")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(refreshing)
                }

                HStack(spacing: 8) {
                    SubscriptionLatencyActionButton(
                        model: model,
                        probeState: model.probeState,
                        subscription: subscription,
                        runnableNodes: runnableNodes,
                        refreshing: refreshing
                    )
                    Spacer(minLength: 8)
                    Menu {
                        Button {
                            model.sheet = .renameSubscription(subscription)
                        } label: {
                            Label("重命名…", systemImage: "pencil")
                        }
                        if !isInline {
                            Button {
                                model.sheet = .editSubscriptionSource(subscription)
                            } label: {
                                Label(isFile ? L10n.text("更改文件…") : L10n.text("编辑链接…"), systemImage: "link")
                            }
                            .disabled(refreshing)
                        }
                        Divider()
                        Button(role: .destructive) {
                            model.requestDeleteSubscription(subscription)
                        } label: {
                            Label("删除…", systemImage: "trash")
                        }
                        .disabled(refreshing)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.button)
                    .controlSize(.regular)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("更多操作")
                    .accessibilityLabel(L10n.text("更多操作"))
                }
            }
        }
    }

    static func protocolCounts(for nodes: [SubscriptionNode]) -> [(type: SubscriptionNodeType, count: Int)] {
        var counts: [SubscriptionNodeType: Int] = [:]
        for node in nodes {
            counts[node.type, default: 0] += 1
        }
        return SubscriptionNodeType.allCases.compactMap { type in
            guard let count = counts[type], count > 0 else { return nil }
            return (type, count)
        }
    }

    private var protocolCounts: [(type: SubscriptionNodeType, count: Int)] {
        Self.protocolCounts(for: subscription.nodes)
    }

    private var updatedText: String {
        guard let updatedAt = subscription.updatedAt else { return L10n.text("从未更新") }
        return L10n.text("· 更新于 %@", updatedAt.formatted(.relative(presentation: .named)))
    }
}

/// 仅观察 `probeState` 的宿主机 VPN 测速全败逃生条与 Mieru 隧道边界提示，避免测速进度更新拖慢订阅头部重绘。
private struct SubscriptionHostVPNNoticesView: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscription: Subscription

    private var testedStats: (tested: Int, succeeded: Int) {
        var tested = 0
        var succeeded = 0
        for node in subscription.nodes {
            switch probeState.nodeTestState(subscriptionID: subscription.id, node: node) {
            case .success:
                tested += 1
                succeeded += 1
            case .failure:
                tested += 1
            case .queued, .running, nil:
                break
            }
        }
        return (tested, succeeded)
    }

    var body: some View {
        let stats = testedStats
        let escapePresentation = SubscriptionAllTimeoutEscapePresentation.resolve(
            policy: model.hostVPNPolicy,
            hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel,
            testedNodeCount: stats.tested,
            succeededNodeCount: stats.succeeded,
            isTesting: probeState.isTestingNodes(subscriptionID: subscription.id)
        )
        let mieruPresentation = MieruTunnelNoticePresentation.resolve(
            policy: model.hostVPNPolicy,
            hasActiveTunnel: model.localNetworkSnapshot.hasActiveTunnel,
            nodes: subscription.nodes
        )
        if escapePresentation.isVisible || mieruPresentation.isVisible {
            VStack(alignment: .leading, spacing: 8) {
                if escapePresentation.isVisible {
                    SubscriptionAllTimeoutEscapeBannerView(presentation: escapePresentation) {
                        model.switchToHostVPNRelayAndRetest(subscription: subscription)
                    }
                }
                if mieruPresentation.isVisible {
                    MieruTunnelLimitationBadgeView(
                        presentation: mieruPresentation,
                        style: .inlineBanner
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
    }
}

/// 仅观察 `probeState` 的订阅全量测速 / 取消按钮，避免测速进度更新触发头部及父视图重绘。
private struct SubscriptionLatencyActionButton: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscription: Subscription
    let runnableNodes: [SubscriptionNode]
    let refreshing: Bool

    var body: some View {
        if probeState.isTestingNodes(subscriptionID: subscription.id) {
            Button {
                model.cancelNodeTests(subscriptionID: subscription.id)
            } label: {
                Label("取消测试", systemImage: "xmark.circle")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .fixedSize(horizontal: true, vertical: false)
        } else {
            Button {
                model.testNodes(runnableNodes, subscriptionID: subscription.id)
            } label: {
                Label("测试全部延迟", systemImage: "bolt")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(runnableNodes.isEmpty || refreshing)
        }
    }
}

/// 预计算的订阅节点索引：避免 100+ 节点列表在搜索、筛选、测速刷新时反复执行 `validateForRuntime()` 与重名统计。
struct SubscriptionNodeIndex: Equatable {
    struct Entry: Equatable {
        let node: SubscriptionNode
        let sourceOrder: Int
        let lowercaseSearchBlob: String
        let runtimeBlockReason: String?
        let endpoint: String
        let duplicateTag: String?

        var isRunnable: Bool { runtimeBlockReason == nil }
    }

    let entries: [Entry]
    let entryByID: [UUID: Entry]
    let availableProtocols: [SubscriptionNodeType]
    let runnableNodes: [SubscriptionNode]
    let duplicateNames: Set<String>

    init(nodes: [SubscriptionNode]) {
        var nameCounts: [String: Int] = [:]
        nameCounts.reserveCapacity(nodes.count)
        for node in nodes {
            nameCounts[node.name, default: 0] += 1
        }
        let duplicates = Set(nameCounts.compactMap { $0.value > 1 ? $0.key : nil })
        self.duplicateNames = duplicates

        var builtEntries: [Entry] = []
        builtEntries.reserveCapacity(nodes.count)
        var byID: [UUID: Entry] = [:]
        byID.reserveCapacity(nodes.count)
        var presentProtocols = Set<SubscriptionNodeType>()
        var runnable: [SubscriptionNode] = []
        runnable.reserveCapacity(nodes.count)

        for (index, node) in nodes.enumerated() {
            presentProtocols.insert(node.type)
            let endpoint = "\(node.server):\(node.serverPort)"
            let reason: String?
            do {
                try node.validateForRuntime()
                reason = nil
                runnable.append(node)
            } catch {
                reason = DisplayText.describe(error)
            }
            let transportLabel = node.transport ?? "tcp"
            let duplicateTag: String? = duplicates.contains(node.name)
                ? "\(DisplayText.nodeType(node.type)) · \(transportLabel) · \(endpoint)"
                : nil
            let searchBlob = "\(node.name)\n\(endpoint)\n\(DisplayText.nodeType(node.type))".lowercased()
            let entry = Entry(
                node: node,
                sourceOrder: index,
                lowercaseSearchBlob: searchBlob,
                runtimeBlockReason: reason,
                endpoint: endpoint,
                duplicateTag: duplicateTag
            )
            builtEntries.append(entry)
            byID[node.id] = entry
        }

        self.entries = builtEntries
        self.entryByID = byID
        self.availableProtocols = SubscriptionNodeType.allCases.filter { presentProtocols.contains($0) }
        self.runnableNodes = runnable
    }

    /// 单趟完成协议过滤、关键词匹配、可运行筛选、最快节点定位与稳定排序，零重复运行校验。
    func makeSortedRows(
        query: String,
        protocolFilter: SubscriptionNodeType?,
        onlyAvailable: Bool = false,
        sortOrder: [SubscriptionLatencyComparator],
        testState: (SubscriptionNode) -> ManagerModel.ProxyTestState?
    ) -> (rows: [SubscriptionNodeTableRow], runnableFiltered: [SubscriptionNode], fastestRunnable: SubscriptionNodeTableRow?) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var matched: [SubscriptionNodeTableRow] = []
        matched.reserveCapacity(entries.count)
        var runnableFiltered: [SubscriptionNode] = []
        var fastest: SubscriptionNodeTableRow?
        var fastestDuration = TimeInterval.greatestFiniteMagnitude

        for entry in entries {
            if let protocolFilter, entry.node.type != protocolFilter { continue }
            if !needle.isEmpty, !entry.lowercaseSearchBlob.contains(needle) { continue }

            let state = testState(entry.node)
            if entry.isRunnable {
                runnableFiltered.append(entry.node)
            }

            if onlyAvailable {
                guard case .success = state else { continue }
            }

            let row = SubscriptionNodeTableRow(node: entry.node, testState: state, sourceOrder: entry.sourceOrder)
            matched.append(row)

            if entry.isRunnable, case .success(let result) = state, result.duration < fastestDuration {
                fastestDuration = result.duration
                fastest = row
            }
        }

        let comparators = sortOrder.isEmpty ? [SubscriptionLatencyComparator()] : sortOrder
        matched.sort(using: comparators)
        return (matched, runnableFiltered, fastest)
    }
}

/// 根据当前行是否处于选中/高亮底色自动切换高对比配色的延迟视图，
/// 避免系统强调色选中底上直接叠加红/绿低对比度文字（确保明暗模式下对比度 >= 4.5:1）。
struct ContrastAwareLatencyView: View {
    let state: ManagerModel.ProxyTestState?
    let isHighlighted: Bool
    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        if !isHighlighted {
            ProxyLatencyView(state: state)
        } else {
            highlightedBody
        }
    }

    @ViewBuilder
    private var highlightedBody: some View {
        switch state {
        case .queued:
            Text("等待测试")
                .lineLimit(1)
                .foregroundStyle(palette.selectedRowSubtitle)
        case .running:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
                .help("正在测试延迟…")
        case .success(let result):
            let ms = Int((result.duration * 1000).rounded())
            let indicatorColor: Color = result.duration < 0.5
                ? Color(red: 0.45, green: 0.98, blue: 0.62)
                : (result.duration < 1.5 ? Color(red: 1.0, green: 0.85, blue: 0.40) : Color(red: 1.0, green: 0.56, blue: 0.56))
            HStack(spacing: 4) {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(L10n.text("%lld ms", ms))
                    .monospacedDigit()
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .foregroundStyle(Color.white)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.black.opacity(0.58)))
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.text("HTTPS 请求耗时 · %@", result.testedAt.formatted(date: .omitted, time: .standard)))
        case .failure(let message):
            HStack(spacing: 3) {
                Image(systemName: "exclamationmark.circle.fill")
                    .accessibilityHidden(true)
                Text("失败")
                    .fontWeight(.medium)
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color(red: 0.62, green: 0.06, blue: 0.06).opacity(0.92)))
            .fixedSize(horizontal: true, vertical: false)
            .help(DisplayText.sanitizeDiagnosticText(message))
        case nil:
            Text("尚未测试")
                .lineLimit(1)
                .foregroundStyle(palette.selectedRowSubtitle)
        }
    }
}

/// 表格内严格单行的可点击跳转链接，避免 macOS `.buttonStyle(.link)` 在窄列中自动折行撑高行高。
private struct SingleLineTableLinkButton: View {
    let title: String
    let foreground: Color
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .lineLimit(1)
                .truncationMode(.tail)
                .underline(isHovered || isSelected)
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(title)
        .accessibilityAddTraits(.isLink)
    }
}

/// 仅观察 `probeState` 的订阅节点延迟表，支持表内搜索、协议筛选、测速进度汇总、不可运行节点标注、重名区分与一键跳转引用。
private struct SubscriptionNodesTableView: View {
    /// 统一锁定所有列的单元格内容高度与最小行高，避免测速排序或长名称导致 `NSTableView` 自动行高反复跳变与复用错乱。
    private static let rowContentHeight: CGFloat = 20
    private static let tableRowHeight: CGFloat = 28

    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscription: Subscription
    let usage: [String: [Profile]]
    let upstreamUsage: [String: [ProxySettings]]
    let hostVPNPolicy: HostVPNPolicy
    let hasActiveTunnel: Bool
    @Environment(\.managerAppearancePalette) private var palette
    @State private var sortOrder = [SubscriptionLatencyComparator()]
    @State private var searchQuery = ""
    @State private var selectedProtocol: SubscriptionNodeType?
    @State private var selectedNodeID: UUID?
    @State private var nodeIndex: SubscriptionNodeIndex
    @State private var cachedRows: [SubscriptionNodeTableRow]

    init(
        model: ManagerModel,
        probeState: ManagerProbeState,
        subscription: Subscription,
        usage: [String: [Profile]],
        upstreamUsage: [String: [ProxySettings]],
        hostVPNPolicy: HostVPNPolicy,
        hasActiveTunnel: Bool
    ) {
        self.model = model
        self.probeState = probeState
        self.subscription = subscription
        self.usage = usage
        self.upstreamUsage = upstreamUsage
        self.hostVPNPolicy = hostVPNPolicy
        self.hasActiveTunnel = hasActiveTunnel

        let initialIndex = SubscriptionNodeIndex(nodes: subscription.nodes)
        let initialSort = [SubscriptionLatencyComparator()]
        let initialRows = initialIndex.makeSortedRows(
            query: "",
            protocolFilter: nil,
            sortOrder: initialSort
        ) { node in
            probeState.nodeTestState(subscriptionID: subscription.id, node: node)
        }.rows
        _nodeIndex = State(initialValue: initialIndex)
        _cachedRows = State(initialValue: initialRows)
    }

    private var probeSummary: (completed: Int, succeeded: Int, total: Int) {
        let runnableNodes = nodeIndex.runnableNodes
        var completed = 0
        var succeeded = 0
        for node in runnableNodes {
            switch probeState.nodeTestState(subscriptionID: subscription.id, node: node) {
            case .success:
                completed += 1
                succeeded += 1
            case .failure:
                completed += 1
            case .queued, .running, nil:
                break
            }
        }
        return (completed, succeeded, runnableNodes.count)
    }

    private func rebuildIndexAndRows() {
        let updatedIndex = SubscriptionNodeIndex(nodes: subscription.nodes)
        nodeIndex = updatedIndex
        if let selectedProtocol, !updatedIndex.availableProtocols.contains(selectedProtocol) {
            self.selectedProtocol = nil
        }
        recomputeRows(using: updatedIndex)
    }

    private func recomputeRows(using index: SubscriptionNodeIndex? = nil) {
        let activeIndex = index ?? nodeIndex
        cachedRows = activeIndex.makeSortedRows(
            query: searchQuery,
            protocolFilter: selectedProtocol,
            sortOrder: sortOrder
        ) { node in
            probeState.nodeTestState(subscriptionID: subscription.id, node: node)
        }.rows
    }

    var body: some View {
        VStack(spacing: 0) {
            tableToolbar
            Divider()
            if cachedRows.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的节点", systemImage: "magnifyingglass")
                } description: {
                    Text("没有找到符合当前关键词或协议筛选条件的节点。")
                } actions: {
                    Button("重置筛选") {
                        searchQuery = ""
                        selectedProtocol = nil
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(cachedRows, selection: $selectedNodeID, sortOrder: $sortOrder) {
                    TableColumn("名称") { row in
                        let entry = nodeIndex.entryByID[row.id]
                        let isSelected = selectedNodeID == row.id
                        let blockedReason = entry?.runtimeBlockReason
                        tableCell {
                            HStack(spacing: 6) {
                                Text(row.node.name)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(1)
                                    .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                                    .help(entry?.duplicateTag.map { "\(row.node.name) · \($0)" } ?? row.node.name)
                                if let duplicateTag = entry?.duplicateTag {
                                    Text(verbatim: "· \(duplicateTag)")
                                        .font(.caption2)
                                        .monospaced()
                                        .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(duplicateTag)
                                }
                                if let error = blockedReason {
                                    Text(row.node.type == .socks && row.node.tls ? L10n.text("暂不支持 TLS") : L10n.text("不可运行"))
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(isSelected ? Color.white : palette.dangerBadgeText)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(
                                            Capsule().fill(
                                                isSelected
                                                    ? Color(red: 0.62, green: 0.06, blue: 0.06).opacity(0.92)
                                                    : palette.dangerBadgeFill
                                            )
                                        )
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .help(error)
                                }
                            }
                        }
                    }
                    .width(min: 136, ideal: 180)
                    TableColumn("协议") { row in
                        tableCell {
                            HStack(spacing: 4) {
                                ProtocolBadge(type: row.node.type)
                                if row.node.type == .mieru {
                                    MieruTunnelLimitationBadgeView(
                                        policy: hostVPNPolicy,
                                        hasActiveTunnel: hasActiveTunnel,
                                        nodeType: row.node.type,
                                        style: .compactBadge
                                    )
                                }
                            }
                            .help(DisplayText.nodeType(row.node.type))
                        }
                    }
                    .width(min: 78, ideal: 140, max: 220)
                    TableColumn("服务器") { row in
                        let endpoint = nodeIndex.entryByID[row.id]?.endpoint ?? "\(row.node.server):\(row.node.serverPort)"
                        let isSelected = selectedNodeID == row.id
                        tableCell {
                            Text(verbatim: endpoint)
                                .monospaced()
                                .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(endpoint)
                        }
                    }
                    .width(min: 140, ideal: 185)
                    TableColumn("传输") { row in
                        let transport = row.node.transport ?? "tcp"
                        let isSelected = selectedNodeID == row.id
                        tableCell {
                            Text(verbatim: transport)
                                .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .help(transport)
                        }
                    }
                    .width(min: 68, ideal: 80, max: 112)
                    TableColumn("TLS") { row in
                        let node = row.node
                        let isSelected = selectedNodeID == row.id
                        let blockedReason = nodeIndex.entryByID[row.id]?.runtimeBlockReason
                        tableCell {
                            if node.tls {
                                Image(systemName: "lock.fill")
                                    .foregroundStyle(isSelected ? palette.selectedRowText : (node.type == .socks ? palette.dangerBadgeText : palette.positiveBadgeText))
                                    .help(blockedReason ?? (node.serverName ?? "TLS"))
                                    .accessibilityLabel(node.type == .socks ? L10n.text("暂不支持 TLS") : L10n.text("已启用 TLS"))
                            } else {
                                Text("—")
                                    .lineLimit(1)
                                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
                            }
                        }
                    }
                    .width(min: 44, ideal: 50, max: 66)
                    TableColumn("HTTPS 延迟", sortUsing: SubscriptionLatencyComparator()) { row in
                        let blockedReason = nodeIndex.entryByID[row.id]?.runtimeBlockReason
                        let isSelected = selectedNodeID == row.id
                        tableCell {
                            HStack(spacing: 4) {
                                if let blockedReason {
                                    Text("不可运行")
                                        .font(.caption.weight(isSelected ? .medium : .regular))
                                        .foregroundStyle(isSelected ? Color.white : palette.dangerBadgeText)
                                        .padding(.horizontal, isSelected ? 6 : 0)
                                        .padding(.vertical, isSelected ? 1 : 0)
                                        .background(
                                            Capsule().fill(
                                                isSelected
                                                    ? Color(red: 0.62, green: 0.06, blue: 0.06).opacity(0.92)
                                                    : Color.clear
                                            )
                                        )
                                        .lineLimit(1)
                                        .help(blockedReason)
                                } else {
                                    ContrastAwareLatencyView(state: row.testState, isHighlighted: isSelected)
                                }
                                Spacer(minLength: 4)
                                Button {
                                    model.testNodes([row.node], subscriptionID: subscription.id)
                                } label: {
                                    Image(systemName: "speedometer")
                                        .foregroundStyle(isSelected ? palette.selectedRowText : palette.primaryText)
                                }
                                .buttonStyle(.borderless)
                                .help(blockedReason ?? L10n.text("测试延迟"))
                                .accessibilityLabel(L10n.text("测试延迟"))
                                .disabled(blockedReason != nil || row.testState == .running || row.testState == .queued)
                            }
                        }
                    }
                    .width(min: 128, ideal: 152, max: 215)
                    TableColumn("绑定环境") { row in
                        let profiles = usage[row.node.name] ?? []
                        let isSelected = selectedNodeID == row.id
                        tableCell {
                            if profiles.isEmpty {
                                Text("—")
                                    .lineLimit(1)
                                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.tertiaryText)
                            } else if profiles.count == 1, let single = profiles.first {
                                SingleLineTableLinkButton(
                                    title: single.name,
                                    foreground: isSelected ? palette.selectedRowText : palette.accentColor,
                                    isSelected: isSelected
                                ) {
                                    model.selection = .profile(single.id)
                                }
                            } else {
                                Menu(L10n.text("%lld 个环境", profiles.count)) {
                                    ForEach(profiles) { profile in
                                        Button(profile.name) { model.selection = .profile(profile.id) }
                                    }
                                }
                                .menuStyle(.borderlessButton)
                                .lineLimit(1)
                                .help(profiles.map(\.name).joined(separator: L10n.text("、")))
                            }
                        }
                    }
                    .width(min: 88, ideal: 120)
                    TableColumn("用作前置") { row in
                        let proxies = upstreamUsage[row.node.name] ?? []
                        let isSelected = selectedNodeID == row.id
                        tableCell {
                            if proxies.isEmpty {
                                Text("—")
                                    .lineLimit(1)
                                    .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.tertiaryText)
                            } else if proxies.count == 1, let single = proxies.first {
                                SingleLineTableLinkButton(
                                    title: single.name,
                                    foreground: isSelected ? palette.selectedRowText : palette.accentColor,
                                    isSelected: isSelected
                                ) {
                                    model.selection = .proxy(single.id)
                                }
                            } else {
                                Menu(L10n.text("%lld 个代理", proxies.count)) {
                                    ForEach(proxies) { proxy in
                                        Button(proxy.name) { model.selection = .proxy(proxy.id) }
                                    }
                                }
                                .menuStyle(.borderlessButton)
                                .lineLimit(1)
                                .help(proxies.map(\.name).joined(separator: L10n.text("、")))
                            }
                        }
                    }
                    .width(min: 100, ideal: 138)
                }
                .environment(\.defaultMinListRowHeight, Self.tableRowHeight)
            }
        }
        .onChange(of: subscription.nodes) { rebuildIndexAndRows() }
        .onChange(of: searchQuery) { recomputeRows() }
        .onChange(of: selectedProtocol) { recomputeRows() }
        .onChange(of: sortOrder) { recomputeRows() }
        .onChange(of: probeState.nodeTests) { recomputeRows() }
    }

    private func tableCell<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, minHeight: Self.rowContentHeight, maxHeight: Self.rowContentHeight, alignment: .leading)
    }

    private var tableToolbar: some View {
        let summary = probeSummary
        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("搜索节点名称或服务器…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchQuery.isEmpty {
                    Button { searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("清空")
                    .accessibilityLabel(L10n.text("清空搜索"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderColor, lineWidth: 1))
            .frame(minWidth: 160, idealWidth: 210, maxWidth: 250)

            if nodeIndex.availableProtocols.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        protocolFilterPill(title: L10n.text("全部"), type: nil)
                        ForEach(nodeIndex.availableProtocols, id: \.self) { type in
                            protocolFilterPill(title: DisplayText.nodeType(type), type: type)
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            if summary.completed > 0 || probeState.isTestingNodes(subscriptionID: subscription.id) {
                let text = L10n.text("已测 %lld / %lld · 可用 %lld", summary.completed, summary.total, summary.succeeded)
                Text(text)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(text)
            } else if !searchQuery.isEmpty || selectedProtocol != nil {
                let text = L10n.text("显示 %lld / %lld", cachedRows.count, subscription.nodes.count)
                Text(text)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(text)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(palette.cardSecondaryBackground)
    }

    private func protocolFilterPill(title: String, type: SubscriptionNodeType?) -> some View {
        let isActive = selectedProtocol == type
        return Button {
            selectedProtocol = type
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isActive ? palette.accentForeground : palette.secondaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(isActive ? palette.accentColor : palette.cardBackground))
                .overlay(Capsule().strokeBorder(isActive ? palette.accentColor : palette.borderColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// 添加订阅：分三模式（远程链接 / 粘贴节点或 YAML / 本地 Clash 文件），支持自动命名、可中止拉取与完整诊断展开。
struct SubscriptionEditorView: View {
    enum SourceMode: String, CaseIterable {
        case remoteURL
        case inlineText
        case localFile

        var title: String {
            switch self {
            case .remoteURL: return L10n.text("远程订阅链接")
            case .inlineText: return L10n.text("粘贴节点 / YAML")
            case .localFile: return L10n.text("本地文件")
            }
        }
    }

    @ObservedObject var model: ManagerModel
    var selectSavedSubscription: Bool = true
    var onSaved: ((Subscription) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @State private var mode: SourceMode = .remoteURL
    @State private var name = ""
    @State private var remoteURL = ""
    @State private var inlineText = ""
    @State private var localFileURL: URL?
    @State private var draftSubscriptionID = UUID()
    @State private var busy = false
    @State private var fetchTask: Task<Void, Never>?
    @State private var fetchGeneration: UInt64 = 0
    @State private var filePickerGeneration: UInt64 = 0
    @State private var errorText: String?
    @State private var showFullError = false
    @State private var copiedError = false

    private static let maxNameLength = Subscription.maxNameLength

    /// 按当前导入模式校验输入语义，避免远程链接与内联节点跨模式静默误判。
    static func validateInput(_ raw: String, for mode: SourceMode) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .remoteURL:
            guard let url = InlineSubscription.subscriptionURL(from: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty else {
                return L10n.text("请输入以 http:// 或 https:// 开头的有效订阅链接；若要粘贴节点或 Clash YAML，请切换到「粘贴节点 / YAML」。")
            }
            return nil
        case .inlineText:
            if let url = InlineSubscription.subscriptionURL(from: trimmed) {
                if url.isFileURL {
                    return L10n.text("检测到本地文件路径，请切换到「本地文件」模式选择导入。")
                }
                return L10n.text("检测到远程订阅链接，请切换到「远程订阅链接」模式导入。")
            }
            return nil
        case .localFile:
            guard let url = InlineSubscription.subscriptionURL(from: trimmed),
                  url.isFileURL else {
                return L10n.text("请选择有效的本地 Clash YAML 文件。")
            }
            return nil
        }
    }

    private var sourceInputMode: SubscriptionSourceInputMode {
        switch mode {
        case .remoteURL: return .remoteURL
        case .inlineText: return .inlineContent
        case .localFile: return .localFile
        }
    }

    private var inlineDirectory: URL {
        InlineSubscription.directory(in: model.workspace.root)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isNameTooLong: Bool { trimmedName.count > Self.maxNameLength }

    private var currentRawInput: String {
        switch mode {
        case .remoteURL: return remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        case .inlineText: return inlineText.trimmingCharacters(in: .whitespacesAndNewlines)
        case .localFile: return localFileURL?.absoluteString ?? ""
        }
    }

    private var hasUnsavedInput: Bool {
        !trimmedName.isEmpty
            || !remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !inlineText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || localFileURL != nil
    }

    private var canSubmit: Bool {
        !busy && !trimmedName.isEmpty && !isNameTooLong && !currentRawInput.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Picker("导入方式", selection: $mode) {
                    ForEach(SourceMode.allCases, id: \.self) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(busy)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            TextField("名称", text: $name, prompt: Text("例如：机场 A（填写来源后可自动建议）"))
                            Text(verbatim: "\(trimmedName.count)/\(Self.maxNameLength)")
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(isNameTooLong ? palette.dangerBadgeText : palette.tertiaryText)
                        }
                        if isNameTooLong {
                            Text("订阅名称不能超过 128 个字符。")
                                .font(.caption)
                                .foregroundStyle(palette.dangerBadgeText)
                        }
                    }

                    switch mode {
                    case .remoteURL:
                        TextField("订阅网址", text: $remoteURL, prompt: Text("https://example.com/subscribe?token=…"))
                            .autocorrectionDisabled()
                            .onChange(of: remoteURL) { _, next in
                                suggestNameIfNeeded(fromRemoteInput: next)
                            }
                    case .inlineText:
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("节点链接或 Clash YAML")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    if let raw = NSPasteboard.general.string(forType: .string) {
                                        inlineText = raw
                                        suggestNameIfNeeded(fromInlineText: raw)
                                    }
                                } label: {
                                    Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            TextEditor(text: $inlineText)
                                .font(.system(.callout, design: .monospaced))
                                .frame(height: 120)
                                .scrollContentBackground(.hidden)
                                .padding(6)
                                .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardBackground))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.strongBorderColor, lineWidth: 1))
                                .onChange(of: inlineText) { _, next in
                                    suggestNameIfNeeded(fromInlineText: next)
                                }
                        }
                    case .localFile:
                        HStack {
                            if let file = localFileURL {
                                Label(file.lastPathComponent, systemImage: "doc.text")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(DisplayText.sanitizeDiagnosticText(file.path))
                            } else {
                                Text("尚未选择文件")
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(localFileURL == nil ? L10n.text("选择 Clash YAML 文件…") : L10n.text("重新选择…")) {
                                chooseFile()
                            }
                            .buttonStyle(.bordered)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                } header: {
                    Text("添加订阅")
                } footer: {
                    Text("支持 HTTP / HTTPS、SOCKS5、Shadowsocks / SS2022、VMess、Trojan、AnyTLS、VLESS / Reality、Mieru 和 Hysteria2；只导入节点，不应用文件中的路由或 DNS 设置。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let errorText {
                    Section {
                        SubscriptionErrorDiagnosticCard(
                            message: errorText,
                            expanded: $showFullError,
                            copied: $copiedError
                        )
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(busy)

            Divider()
            HStack(spacing: 10) {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(mode == .remoteURL ? L10n.text("正在拉取并解析节点…") : L10n.text("正在解析节点…"))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button(busy ? L10n.text("中止拉取") : L10n.text("取消"), role: .cancel) {
                    cancelAndDismiss()
                }
                .keyboardShortcut(.cancelAction)
                .fixedSize(horizontal: true, vertical: false)
                Button("添加") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!canSubmit)
            }
            .padding(16)
        }
        .frame(width: 600, height: mode == .inlineText ? 480 : 410)
        .interactiveDismissDisabled(busy || hasUnsavedInput)
        .outsideClickDismissDisabled(busy || hasUnsavedInput)
        .onDisappear {
            filePickerGeneration &+= 1
            cancelActiveFetch()
        }
        .onChange(of: [name, remoteURL, inlineText]) {
            errorText = nil
            showFullError = false
            copiedError = false
        }
        .onChange(of: mode) {
            filePickerGeneration &+= 1
            cancelActiveFetch()
            errorText = nil
            showFullError = false
            copiedError = false
        }
    }

    private func chooseFile() {
        guard mode == .localFile, !busy, !SubscriptionFilePicker.isPresenting else { return }
        filePickerGeneration &+= 1
        let expectedGeneration = filePickerGeneration
        SubscriptionFilePicker.present { file in
            guard expectedGeneration == filePickerGeneration, mode == .localFile, !busy else { return }
            if let validationError = ManagerModel.validateSubscriptionSourceInput(
                file.absoluteString,
                mode: .localFile,
                subscriptionID: draftSubscriptionID,
                inlineDirectory: inlineDirectory
            ) {
                errorText = validationError
                showFullError = false
                copiedError = false
                return
            }
            do {
                try ManagerModel.validateImportFileSize(at: file)
            } catch {
                errorText = DisplayText.describe(error)
                showFullError = false
                copiedError = false
                return
            }
            localFileURL = file
            errorText = nil
            showFullError = false
            copiedError = false
            if trimmedName.isEmpty {
                name = file.deletingPathExtension().lastPathComponent
            }
        }
    }

    private func suggestNameIfNeeded(fromRemoteInput raw: String) {
        guard trimmedName.isEmpty else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = parsed.host, !host.isEmpty else { return }
        name = host
    }

    private func suggestNameIfNeeded(fromInlineText raw: String) {
        guard trimmedName.isEmpty else { return }
        let lines = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return }
        if let hash = first.firstIndex(of: "#") {
            let tag = String(first[first.index(after: hash)...])
            let decoded = (tag.removingPercentEncoding ?? tag).trimmingCharacters(in: .whitespacesAndNewlines)
            if !decoded.isEmpty {
                name = String(decoded.prefix(48))
            }
        }
    }

    private func cancelActiveFetch() {
        fetchGeneration &+= 1
        fetchTask?.cancel()
        fetchTask = nil
        busy = false
    }

    private func cancelAndDismiss() {
        filePickerGeneration &+= 1
        cancelActiveFetch()
        dismiss()
    }

    private func submit() {
        let raw = currentRawInput
        let finalName = trimmedName
        if let validationError = Self.validateInput(raw, for: mode)
            ?? ManagerModel.validateSubscriptionSourceInput(
                raw,
                mode: sourceInputMode,
                subscriptionID: draftSubscriptionID,
                inlineDirectory: inlineDirectory
            ) {
            errorText = validationError
            showFullError = false
            copiedError = false
            return
        }
        if mode == .localFile, let fileURL = InlineSubscription.subscriptionURL(from: raw), fileURL.isFileURL {
            do {
                try ManagerModel.validateImportFileSize(at: fileURL)
            } catch {
                errorText = DisplayText.describe(error)
                showFullError = false
                copiedError = false
                return
            }
        }
        errorText = nil
        showFullError = false
        copiedError = false
        fetchGeneration &+= 1
        let gen = fetchGeneration
        fetchTask?.cancel()
        fetchTask = nil
        busy = true
        fetchTask = Task { @MainActor in
            defer {
                if gen == fetchGeneration {
                    busy = false
                    fetchTask = nil
                }
            }
            do {
                let added = try await model.addSubscription(
                    name: finalName,
                    input: raw,
                    selectSavedSubscription: selectSavedSubscription
                )
                guard gen == fetchGeneration, !Task.isCancelled else { return }
                onSaved?(added)
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                guard gen == fetchGeneration, !Task.isCancelled else { return }
                errorText = DisplayText.describe(error)
            }
        }
    }
}

/// 原位修改订阅来源：远程订阅改链接、本地文件改路径、本机粘贴改节点文本；先拉取/解析成功再覆盖，保留订阅 ID 与全部环境绑定。
struct SubscriptionSourceEditorView: View {
    @ObservedObject var model: ManagerModel
    let subscription: Subscription

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @State private var inputText: String
    @State private var initialTrimmedInput: String
    @State private var isLoadingInlineContent: Bool
    @State private var liveValidationError: String?
    @State private var busy = false
    @State private var updateTask: Task<Void, Never>?
    @State private var updateGeneration: UInt64 = 0
    @State private var filePickerGeneration: UInt64 = 0
    @State private var errorText: String?
    @State private var showFullError = false
    @State private var copiedError = false

    private let isInline: Bool
    private let isFile: Bool

    init(model: ManagerModel, subscription: Subscription) {
        self.model = model
        self.subscription = subscription
        let inline = model.isInline(subscription)
        self.isInline = inline
        self.isFile = !inline && subscription.url.isFileURL
        // 非内联模式同步设置初值避免界面闪烁；内联大文件改由 `.task(id:)` 离主线程异步加载。
        let initial = inline ? "" : subscription.url.absoluteString
        _inputText = State(initialValue: initial)
        _initialTrimmedInput = State(initialValue: initial.trimmingCharacters(in: .whitespacesAndNewlines))
        _isLoadingInlineContent = State(initialValue: inline)
        _liveValidationError = State(initialValue: nil)
    }

    private var trimmedInput: String { inputText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var inputMode: SubscriptionSourceInputMode {
        if isInline { return .inlineContent }
        if isFile { return .localFile }
        return .remoteURL
    }

    private var inlineDirectory: URL {
        InlineSubscription.directory(in: model.workspace.root)
    }

    private var hasUnsavedInput: Bool {
        !isLoadingInlineContent && trimmedInput != initialTrimmedInput
    }

    private func refreshLiveValidationError(for rawInput: String? = nil) {
        guard !isLoadingInlineContent, errorText == nil else {
            liveValidationError = nil
            return
        }
        let candidate = (rawInput ?? inputText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard candidate != initialTrimmedInput, !candidate.isEmpty else {
            liveValidationError = nil
            return
        }
        liveValidationError = ManagerModel.validateSubscriptionSourceInput(
            candidate,
            mode: inputMode,
            subscriptionID: subscription.id,
            inlineDirectory: inlineDirectory
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if isInline {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("节点链接或 Clash YAML")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    if let raw = NSPasteboard.general.string(forType: .string) {
                                        inputText = raw
                                    }
                                } label: {
                                    Label("从剪贴板替换", systemImage: "doc.on.clipboard")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .fixedSize(horizontal: true, vertical: false)
                            }
                            TextEditor(text: $inputText)
                                .font(.system(.callout, design: .monospaced))
                                .frame(height: 180)
                                .scrollContentBackground(.hidden)
                                .padding(6)
                                .background(RoundedRectangle(cornerRadius: 7).fill(palette.cardBackground))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.strongBorderColor, lineWidth: 1))
                        }
                    } else if isFile {
                        let safeDisplayPath = DisplayText.sanitizeDiagnosticText(trimmedInput)
                        HStack {
                            Text(safeDisplayPath)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(safeDisplayPath)
                            Spacer()
                            Button("选择文件…") { chooseFile() }
                                .buttonStyle(.bordered)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        TextField("订阅网址", text: $inputText, prompt: Text("https://…"))
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text(isInline
                         ? L10n.text("编辑「%@」的节点内容", subscription.name)
                         : (isFile ? L10n.text("更改「%@」的本地文件", subscription.name) : L10n.text("编辑「%@」的订阅链接", subscription.name)))
                } footer: {
                    Text("会先拉取或解析验证通过再覆盖；保留订阅 ID 与全部环境的同名节点绑定，不会断开已有环境。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let activeError = errorText ?? liveValidationError {
                    Section {
                        SubscriptionErrorDiagnosticCard(
                            message: activeError,
                            expanded: $showFullError,
                            copied: $copiedError
                        )
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(busy || isLoadingInlineContent)

            Divider()
            HStack(spacing: 10) {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(isInline ? L10n.text("正在解析并保存…") : L10n.text("正在验证新来源并拉取节点…"))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if isLoadingInlineContent {
                    ProgressView().controlSize(.small)
                }
                Spacer(minLength: 0)
                Button(busy ? L10n.text("中止") : L10n.text("取消"), role: .cancel) {
                    filePickerGeneration &+= 1
                    cancelActiveUpdate()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .fixedSize(horizontal: true, vertical: false)
                Button("验证并保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(busy || isLoadingInlineContent || trimmedInput.isEmpty || liveValidationError != nil)
            }
            .padding(16)
        }
        .frame(width: 580, height: isInline ? 440 : 340)
        .interactiveDismissDisabled(busy || hasUnsavedInput)
        .outsideClickDismissDisabled(busy || hasUnsavedInput)
        .task(id: subscription.id) {
            guard isInline else { return }
            isLoadingInlineContent = true
            let fileURL = subscription.url
            let loadResult: Result<String, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    try ManagerModel.validateImportFileSize(at: fileURL)
                    let content = try String(contentsOf: fileURL, encoding: .utf8)
                    return .success(content)
                } catch {
                    return .failure(error)
                }
            }.value
            guard !Task.isCancelled else { return }
            switch loadResult {
            case .success(let loaded):
                initialTrimmedInput = loaded.trimmingCharacters(in: .whitespacesAndNewlines)
                inputText = loaded
                isLoadingInlineContent = false
                refreshLiveValidationError(for: loaded)
            case .failure(let error):
                initialTrimmedInput = ""
                inputText = ""
                isLoadingInlineContent = false
                liveValidationError = nil
                errorText = DisplayText.describe(error)
                showFullError = false
                copiedError = false
            }
        }
        .onDisappear {
            filePickerGeneration &+= 1
            cancelActiveUpdate()
        }
        .onChange(of: inputText) { _, next in
            errorText = nil
            showFullError = false
            copiedError = false
            refreshLiveValidationError(for: next)
        }
    }

    private func cancelActiveUpdate() {
        updateGeneration &+= 1
        updateTask?.cancel()
        updateTask = nil
        busy = false
    }

    private func chooseFile() {
        guard isFile, !busy, !SubscriptionFilePicker.isPresenting else { return }
        filePickerGeneration &+= 1
        let expectedGeneration = filePickerGeneration
        SubscriptionFilePicker.present { file in
            guard expectedGeneration == filePickerGeneration, isFile, !busy else { return }
            if let validationError = ManagerModel.validateSubscriptionSourceInput(
                file.absoluteString,
                mode: .localFile,
                subscriptionID: subscription.id,
                inlineDirectory: inlineDirectory
            ) {
                errorText = validationError
                liveValidationError = nil
                showFullError = false
                copiedError = false
                return
            }
            do {
                try ManagerModel.validateImportFileSize(at: file)
            } catch {
                errorText = DisplayText.describe(error)
                liveValidationError = nil
                showFullError = false
                copiedError = false
                return
            }
            inputText = file.absoluteString
            errorText = nil
            showFullError = false
            copiedError = false
            refreshLiveValidationError(for: file.absoluteString)
        }
    }

    private func save() {
        guard !isLoadingInlineContent else { return }
        let raw = trimmedInput
        if let validationError = ManagerModel.validateSubscriptionSourceInput(
            raw,
            mode: inputMode,
            subscriptionID: subscription.id,
            inlineDirectory: inlineDirectory
        ) {
            errorText = validationError
            liveValidationError = nil
            showFullError = false
            copiedError = false
            return
        }
        if inputMode == .localFile, let fileURL = InlineSubscription.subscriptionURL(from: raw), fileURL.isFileURL {
            do {
                try ManagerModel.validateImportFileSize(at: fileURL)
            } catch {
                errorText = DisplayText.describe(error)
                liveValidationError = nil
                showFullError = false
                copiedError = false
                return
            }
        }
        errorText = nil
        showFullError = false
        copiedError = false
        updateGeneration &+= 1
        let gen = updateGeneration
        updateTask?.cancel()
        updateTask = nil
        busy = true
        let modeForSave = inputMode
        updateTask = Task { @MainActor in
            defer {
                if gen == updateGeneration {
                    busy = false
                    updateTask = nil
                }
            }
            do {
                try await model.updateSubscriptionSource(subscription, input: raw, mode: modeForSave)
                guard gen == updateGeneration, !Task.isCancelled else { return }
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                guard gen == updateGeneration, !Task.isCancelled else { return }
                errorText = DisplayText.describe(error)
            }
        }
    }
}

/// 可展开、可复制全文的订阅错误诊断卡片，避免双通道拉取错误被 2 行截断；展示与剪贴板内容强制脱敏。
private struct SubscriptionErrorDiagnosticCard: View {
    let message: String
    @Binding var expanded: Bool
    @Binding var copied: Bool
    @Environment(\.managerAppearancePalette) private var palette

    private var sanitizedMessage: String { DisplayText.sanitizeDiagnosticText(message) }
    private var isLong: Bool { sanitizedMessage.count > 90 || sanitizedMessage.contains("\n") }

    var body: some View {
        let safeText = sanitizedMessage
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.dangerBadgeText)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                Text(safeText)
                    .font(.caption)
                    .foregroundStyle(palette.dangerBadgeText)
                    .lineLimit(expanded ? nil : 3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                if isLong {
                    Button(expanded ? L10n.text("收起详情") : L10n.text("展开全部")) {
                        expanded.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .fixedSize(horizontal: true, vertical: false)
                }
                Spacer()
                Button {
                    let sanitizedForPasteboard = DisplayText.sanitizeDiagnosticText(message)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sanitizedForPasteboard, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? L10n.text("已复制诊断") : L10n.text("复制错误详情"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(palette.dangerBadgeFill))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.dangerBadgeStroke, lineWidth: 1))
        .onChange(of: message) { copied = false }
    }
}

/// 重命名已添加的订阅：只改显示名称，不动订阅来源、节点和环境绑定。
struct SubscriptionRenameView: View {
    @ObservedObject var model: ManagerModel
    let subscription: Subscription

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @FocusState private var isNameFocused: Bool
    @State private var name: String
    @State private var errorText: String?

    private static let maxNameLength = Subscription.maxNameLength

    init(model: ManagerModel, subscription: Subscription) {
        self.model = model
        self.subscription = subscription
        _name = State(initialValue: subscription.name)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isTooLong: Bool { trimmedName.count > Self.maxNameLength }
    private var hasUnsavedInput: Bool { trimmedName != subscription.name }
    private var canSave: Bool { !trimmedName.isEmpty && hasUnsavedInput && !isTooLong }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "pencil.line")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.accentColor)
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.accentSoftBackground))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("重命名订阅")
                            .font(.headline)
                        Text(L10n.text("仅更新显示名称；原链接、已导入的 %lld 个节点与环境绑定均保持不变。", subscription.nodes.count))
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("订阅名称")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.secondaryText)
                        Spacer()
                        Text(verbatim: "\(trimmedName.count) / \(Self.maxNameLength)")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(isTooLong ? palette.dangerBadgeText : palette.tertiaryText)
                    }

                    HStack(spacing: 6) {
                        TextField("输入新的订阅名称", text: $name)
                            .textFieldStyle(.plain)
                            .focused($isNameFocused)
                            .onSubmit {
                                if canSave { save() }
                            }
                        if !name.isEmpty {
                            Button {
                                name = ""
                                isNameFocused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(palette.tertiaryText)
                            }
                            .buttonStyle(.plain)
                            .help(L10n.text("清空"))
                            .accessibilityLabel(L10n.text("清空"))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(
                                isTooLong ? palette.dangerBadgeStroke : (isNameFocused ? palette.accentColor : palette.strongBorderColor),
                                lineWidth: isNameFocused ? 1.5 : 1
                            )
                    )

                    if let errorText {
                        Label(DisplayText.sanitizeDiagnosticText(errorText), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.dangerBadgeText)
                            .lineLimit(2)
                    } else if isTooLong {
                        Label("订阅名称不能超过 128 个字符。", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.dangerBadgeText)
                    }
                }
            }
            .padding(20)

            Divider()

            HStack(spacing: 10) {
                Spacer(minLength: 0)
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize(horizontal: true, vertical: false)
                Button("保存名称") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!canSave)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(palette.cardSecondaryBackground)
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(hasUnsavedInput)
        .outsideClickDismissDisabled(hasUnsavedInput)
        .onChange(of: name) { errorText = nil }
        .task {
            await Task.yield()
            isNameFocused = true
        }
    }

    private func save() {
        guard canSave else { return }
        do {
            try model.renameSubscription(subscription, to: trimmedName)
            dismiss()
        } catch {
            errorText = DisplayText.describe(error)
        }
    }
}

/// 订阅删除确认弹窗：展示受影响环境、下游代理及间接环境，并支持默认迁移到其他订阅/独立代理或解绑切直连。
struct SubscriptionDeletionSheet: View {
    enum ActionMode: String, CaseIterable {
        case migrateSubscription
        case migrateProxy
        case detach
    }

    /// 弹窗打开期间迁移候选变化时同步修正模式与选中项，防止候选消失后界面无选中项且确认按钮被锁死。
    static func reconciledSelection(
        actionMode: ActionMode,
        targetSubscriptionID: UUID?,
        targetProxyID: UUID?,
        subscriptionCandidateIDs: [UUID],
        proxyCandidateIDs: [UUID]
    ) -> (actionMode: ActionMode, targetSubscriptionID: UUID?, targetProxyID: UUID?) {
        let nextSubID = targetSubscriptionID.flatMap { id in subscriptionCandidateIDs.contains(id) ? id : nil } ?? subscriptionCandidateIDs.first
        let nextProxyID = targetProxyID.flatMap { id in proxyCandidateIDs.contains(id) ? id : nil } ?? proxyCandidateIDs.first
        let nextMode: ActionMode
        switch actionMode {
        case .migrateSubscription:
            if !subscriptionCandidateIDs.isEmpty {
                nextMode = .migrateSubscription
            } else if !proxyCandidateIDs.isEmpty {
                nextMode = .migrateProxy
            } else {
                nextMode = .detach
            }
        case .migrateProxy:
            if !proxyCandidateIDs.isEmpty {
                nextMode = .migrateProxy
            } else if !subscriptionCandidateIDs.isEmpty {
                nextMode = .migrateSubscription
            } else {
                nextMode = .detach
            }
        case .detach:
            nextMode = .detach
        }
        return (nextMode, nextSubID, nextProxyID)
    }

    @ObservedObject var model: ManagerModel
    let subscription: Subscription

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @State private var actionMode: ActionMode
    @State private var targetSubscriptionID: UUID?
    @State private var targetProxyID: UUID?
    @State private var errorText: String?

    init(model: ManagerModel, subscription: Subscription) {
        self.model = model
        self.subscription = subscription
        let candidateSubscriptions = model.migrationSubscriptions(excluding: subscription)
        let candidateProxies = model.proxies
        let hasReferences = model.subscriptionDeletionPlan(for: subscription).hasReferences
        if hasReferences, let firstSub = candidateSubscriptions.first {
            _actionMode = State(initialValue: .migrateSubscription)
            _targetSubscriptionID = State(initialValue: firstSub.id)
            _targetProxyID = State(initialValue: candidateProxies.first?.id)
        } else if hasReferences, let firstProxy = candidateProxies.first {
            _actionMode = State(initialValue: .migrateProxy)
            _targetSubscriptionID = State(initialValue: candidateSubscriptions.first?.id)
            _targetProxyID = State(initialValue: firstProxy.id)
        } else {
            _actionMode = State(initialValue: .detach)
            _targetSubscriptionID = State(initialValue: candidateSubscriptions.first?.id)
            _targetProxyID = State(initialValue: candidateProxies.first?.id)
        }
    }

    private var boundProfiles: [Profile] { model.directProfiles(using: subscription) }
    private var downstreamProxies: [ProxySettings] { model.proxies(using: subscription) }
    private var indirectProfiles: [(exit: ProxySettings, profile: Profile)] { model.indirectProfiles(using: subscription) }
    private var candidateSubscriptions: [Subscription] { model.migrationSubscriptions(excluding: subscription) }
    private var candidateProxies: [ProxySettings] { model.proxies }
    private var plan: ManagerModel.SubscriptionDeletionPlan { model.subscriptionDeletionPlan(for: subscription) }

    private var selectedTargetSubscription: Subscription? {
        targetSubscriptionID.flatMap { id in candidateSubscriptions.first { $0.id == id } }
    }
    private var selectedTargetProxy: ProxySettings? {
        targetProxyID.flatMap { id in candidateProxies.first { $0.id == id } }
    }

    private var confirmTitle: String {
        guard plan.hasReferences else { return L10n.text("删除") }
        switch actionMode {
        case .migrateSubscription: return L10n.text("迁移并删除")
        case .migrateProxy: return L10n.text("改绑并删除")
        case .detach:
            return downstreamProxies.isEmpty ? L10n.text("切回直连并删除") : L10n.text("解除引用并删除")
        }
    }

    private var canConfirm: Bool {
        guard plan.hasReferences else { return true }
        switch actionMode {
        case .migrateSubscription: return selectedTargetSubscription != nil
        case .migrateProxy: return selectedTargetProxy != nil
        case .detach: return true
        }
    }

    var body: some View {
        let safeSourceSubtitle = model.isInline(subscription)
            ? L10n.text("本机粘贴")
            : DisplayText.sanitizeDiagnosticText(subscription.url.absoluteString)
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(palette.dangerBadgeFill)
                        .frame(width: 38, height: 38)
                    Image(systemName: plan.hasReferences ? "exclamationmark.triangle.fill" : "trash.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.dangerBadgeText)
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("删除订阅「%@」？", subscription.name))
                        .font(.headline)
                        .lineLimit(2)
                    Text(L10n.text("%lld 个节点 · %@", subscription.nodes.count, safeSourceSubtitle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(safeSourceSubtitle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if plan.hasReferences {
                        VStack(alignment: .leading, spacing: 0) {
                            if !boundProfiles.isEmpty {
                                profileImpactSection
                            }
                            if !boundProfiles.isEmpty && !downstreamProxies.isEmpty {
                                Divider()
                            }
                            if !downstreamProxies.isEmpty {
                                downstreamImpactSection
                            }
                            if !indirectProfiles.isEmpty {
                                Divider()
                                indirectImpactSection
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardBackground))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))

                        actionSelectionCard
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        if plan.hasRunningAffectedProfiles {
                            Label("已运行的环境将在下次启动时生效。", systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(model.isInline(subscription)
                             ? L10n.text("订阅记录与保存在本机的节点文件将被永久删除，此操作无法撤销。")
                             : L10n.text("订阅记录与已缓存的节点列表将被永久删除，此操作无法撤销。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let errorText {
                        Text(DisplayText.sanitizeDiagnosticText(errorText))
                            .font(.caption)
                            .foregroundStyle(palette.dangerBadgeText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .frame(
                minHeight: plan.hasReferences ? 260 : 96,
                idealHeight: plan.hasReferences ? 420 : 120,
                maxHeight: 540
            )

            Divider()

            HStack(spacing: 10) {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize(horizontal: true, vertical: false)
                Button(confirmTitle, role: .destructive) { confirmDelete() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!canConfirm)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(palette.cardSecondaryBackground)
        }
        .frame(width: 520)
        .onAppear { reconcileTargets() }
        .onChange(of: candidateSubscriptions.map(\.id)) { reconcileTargets() }
        .onChange(of: candidateProxies.map(\.id)) { reconcileTargets() }
        .onChange(of: actionMode) { errorText = nil }
        .onChange(of: targetSubscriptionID) { errorText = nil }
        .onChange(of: targetProxyID) { errorText = nil }
    }

    private func reconcileTargets() {
        let reconciled = Self.reconciledSelection(
            actionMode: actionMode,
            targetSubscriptionID: targetSubscriptionID,
            targetProxyID: targetProxyID,
            subscriptionCandidateIDs: candidateSubscriptions.map(\.id),
            proxyCandidateIDs: candidateProxies.map(\.id)
        )
        actionMode = reconciled.actionMode
        targetSubscriptionID = reconciled.targetSubscriptionID
        targetProxyID = reconciled.targetProxyID
    }

    private var actionSelectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("处理受影响的关联")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if !candidateSubscriptions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        actionMode = .migrateSubscription
                        if targetSubscriptionID == nil {
                            targetSubscriptionID = candidateSubscriptions.first?.id
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: actionMode == .migrateSubscription ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(actionMode == .migrateSubscription ? palette.accentColor : palette.secondaryText)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("迁移到其他订阅后再删除")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(palette.primaryText)
                                    impactTag("推荐", foreground: palette.positiveBadgeText, background: palette.positiveBadgeBackground)
                                }
                                Text("优先匹配同名可运行节点，否则改绑目标订阅首个可运行节点，保留跟随代理地区设置。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(actionMode == .migrateSubscription ? .isSelected : [])

                    if actionMode == .migrateSubscription {
                        Picker("目标订阅", selection: $targetSubscriptionID) {
                            ForEach(candidateSubscriptions) { candidate in
                                let runnable = candidate.nodes.filter { (try? $0.validateForRuntime()) != nil }.count
                                Text(L10n.text("%@（%lld 个可用节点）", candidate.name, runnable))
                                    .tag(UUID?.some(candidate.id))
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                        .padding(.leading, 24)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(actionMode == .migrateSubscription ? palette.accentSoftBackground : palette.cardSecondaryBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(actionMode == .migrateSubscription ? palette.accentColor.opacity(0.6) : palette.borderColor, lineWidth: 1)
                )
            }

            if !candidateProxies.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        actionMode = .migrateProxy
                        if targetProxyID == nil {
                            targetProxyID = candidateProxies.first?.id
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: actionMode == .migrateProxy ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(actionMode == .migrateProxy ? palette.accentColor : palette.secondaryText)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("改绑到独立代理后再删除")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(palette.primaryText)
                                    if candidateSubscriptions.isEmpty {
                                        impactTag("推荐", foreground: palette.positiveBadgeText, background: palette.positiveBadgeBackground)
                                    }
                                }
                                Text("保留直接环境的「跟随代理语言/时区」设置，避免切回直连。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(actionMode == .migrateProxy ? .isSelected : [])

                    if actionMode == .migrateProxy {
                        VStack(alignment: .leading, spacing: 6) {
                            Picker("目标独立代理", selection: $targetProxyID) {
                                ForEach(candidateProxies) { candidate in
                                    Text("\(candidate.name) (\(DisplayText.proxyKind(candidate.kind)) · \(candidate.host):\(candidate.port))")
                                        .tag(UUID?.some(candidate.id))
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)

                            if !downstreamProxies.isEmpty, let target = selectedTargetProxy, target.upstream != nil {
                                Text("所选独立代理本身已配前置，受影响的下游出口代理将移除前置并降为单跳。")
                                    .font(.caption)
                                    .foregroundStyle(palette.warningBadgeText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.leading, 24)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(actionMode == .migrateProxy ? palette.accentSoftBackground : palette.cardSecondaryBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(actionMode == .migrateProxy ? palette.accentColor.opacity(0.6) : palette.borderColor, lineWidth: 1)
                )
            }

            Button {
                actionMode = .detach
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: actionMode == .detach ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(actionMode == .detach ? palette.dangerBadgeText : palette.secondaryText)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(downstreamProxies.isEmpty ? L10n.text("切回直连并删除") : L10n.text("解除引用并删除"))
                            .font(.callout.weight(.medium))
                            .foregroundStyle(palette.primaryText)
                        Text(plan.clearsFollowProxyRegion
                             ? L10n.text("直接环境将切回本机直连并关闭跟随代理语言/时区；下游代理将移除前置连接。")
                             : L10n.text("直接环境将切回本机直连，下游代理将移除前置连接。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(actionMode == .detach ? .isSelected : [])
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(actionMode == .detach ? palette.dangerBadgeFill.opacity(0.6) : palette.cardSecondaryBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(actionMode == .detach ? palette.dangerBadgeStroke : palette.borderColor, lineWidth: 1)
            )
        }
    }

    private var profileImpactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(actionMode == .detach ? L10n.text("这些环境将切回直连") : L10n.text("直接绑定此订阅的环境"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.text("%lld 个", boundProfiles.count))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(boundProfiles) { profile in
                        Button {
                            dismiss()
                            model.selection = .profile(profile.id)
                        } label: {
                            HStack(spacing: 8) {
                                ProfileAvatar(profile: profile, size: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(profile.name)
                                        .font(.callout)
                                        .foregroundStyle(palette.primaryText)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if let node = profile.nodeName, !node.isEmpty {
                                        Text(node)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                Spacer(minLength: 6)
                                if profile.mode == .ephemeral {
                                    impactTag("临时", foreground: palette.ephemeralPillText, background: palette.ephemeralPillBackground)
                                }
                                if model.runState(profile.id) != .stopped {
                                    impactTag("运行中", foreground: palette.positiveBadgeText, background: palette.positiveBadgeBackground)
                                }
                                if profile.followProxyLanguages || profile.followProxyTimeZone {
                                    impactTag("跟随代理", foreground: palette.secondaryText, background: palette.cardSecondaryBackground)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("跳转到该环境")
                    }
                }
            }
            .frame(height: min(max(CGFloat(boundProfiles.count) * 34 - 4, 28), 132))
        }
        .padding(12)
    }

    private var downstreamImpactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("将此订阅节点用作前置的代理")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.text("%lld 个", downstreamProxies.count))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(downstreamProxies) { exit in
                        Button {
                            dismiss()
                            model.selection = .proxy(exit.id)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "network")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 20)
                                Text(exit.name)
                                    .font(.callout)
                                    .foregroundStyle(palette.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let nodeName = exit.upstream?.nodeName {
                                    Text(nodeName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 6)
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("跳转到该代理")
                    }
                }
            }
            .frame(height: min(max(CGFloat(downstreamProxies.count) * 30 - 4, 26), 100))
        }
        .padding(12)
    }

    private var indirectImpactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("通过下游出口间接经过的环境")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.text("%lld 个", indirectProfiles.count))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(indirectProfiles, id: \.profile.id) { item in
                        Button {
                            dismiss()
                            model.selection = .profile(item.profile.id)
                        } label: {
                            HStack(spacing: 8) {
                                ProfileAvatar(profile: item.profile, size: 20)
                                Text(item.profile.name)
                                    .font(.callout)
                                    .foregroundStyle(palette.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(L10n.text("经「%@」", item.exit.name))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                if model.runState(item.profile.id) != .stopped {
                                    impactTag("运行中", foreground: palette.positiveBadgeText, background: palette.positiveBadgeBackground)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("跳转到该环境")
                    }
                }
            }
            .frame(height: min(max(CGFloat(indirectProfiles.count) * 30 - 4, 26), 96))
        }
        .padding(12)
    }

    private func impactTag(_ title: LocalizedStringKey, foreground: Color, background: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(background))
            .fixedSize()
    }

    private func confirmDelete() {
        do {
            let strategy: ManagerModel.SubscriptionDeletionStrategy
            if !plan.hasReferences {
                strategy = .forbidIfReferenced
            } else {
                switch actionMode {
                case .migrateSubscription:
                    guard let targetID = selectedTargetSubscription?.id else {
                        throw ProxyManagementError.invalidMigrationTarget
                    }
                    strategy = .migrateToSubscription(targetID)
                case .migrateProxy:
                    guard let targetID = selectedTargetProxy?.id else {
                        throw ProxyManagementError.invalidMigrationTarget
                    }
                    strategy = .migrateToProxy(targetID)
                case .detach:
                    strategy = .detachToDirect
                }
            }
            try model.deleteSubscription(subscription, strategy: strategy)
            dismiss()
        } catch {
            model.reload()
            errorText = DisplayText.describe(error)
        }
    }
}

/// 非阻塞原生本地订阅文件选择器：带防重入守卫，优先以 Sheet 挂载未占用窗口，避免 `runModal()` 卡住主事件循环。
@MainActor
private enum SubscriptionFilePicker {
    private(set) static var isPresenting = false

    static var allowedContentTypes: [UTType] {
        var types: [UTType] = [.plainText]
        for ext in ["yaml", "yml", "conf"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        for fallback in [UTType.json, .text] where !types.contains(fallback) {
            types.append(fallback)
        }
        return types
    }

    private static func preferredPresentationWindow() -> NSWindow? {
        if let keyWindow = NSApp.keyWindow, keyWindow.attachedSheet == nil {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow, mainWindow.attachedSheet == nil {
            return mainWindow
        }
        return nil
    }

    static func present(onSelect: @escaping @MainActor (URL) -> Void) {
        guard !isPresenting else { return }
        isPresenting = true

        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = allowedContentTypes

        let deliver: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            isPresenting = false
            guard response == .OK, let url = panel.url else { return }
            onSelect(url)
        }

        if let targetWindow = preferredPresentationWindow() {
            panel.beginSheetModal(for: targetWindow) { response in
                Task { @MainActor in
                    deliver(response)
                }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in
                    deliver(response)
                }
            }
        }
    }
}

/// 重命名已添加的订阅：只改显示名称，不动订阅来源、节点和环境绑定。
struct SubscriptionRenameView: View {
    @ObservedObject var model: ManagerModel
    let subscription: Subscription

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var errorText: String?

    init(model: ManagerModel, subscription: Subscription) {
        self.model = model
        self.subscription = subscription
        _name = State(initialValue: subscription.name)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("名称", text: $name)
                        .onSubmit(save)
                } header: {
                    Text("重命名订阅")
                } footer: {
                    Text("只修改显示名称，订阅链接、已导入的节点和环境绑定保持不变。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 10) {
                if let errorText {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedName.isEmpty || trimmedName == subscription.name)
            }
            .padding(16)
        }
        .frame(width: 440, height: 200)
        .onChange(of: name) { errorText = nil }
    }

    private func save() {
        guard !trimmedName.isEmpty, trimmedName != subscription.name else { return }
        do {
            try model.renameSubscription(subscription, to: trimmedName)
            dismiss()
        } catch {
            errorText = DisplayText.describe(error)
        }
    }
}

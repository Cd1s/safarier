import SwiftUI
import SafarierCore

/// 管理窗口：左边环境、代理和订阅列表，右边详情。
struct SafarierAppView: View {
    @ObservedObject var model: ManagerModel
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            ManagerSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 240, ideal: 270, max: 360)
        } detail: {
            VStack(spacing: 0) {
                if let release = model.availableUpdate, !model.isUpdateBannerDismissed {
                    UpdateBannerView(model: model, release: release)
                    Divider()
                }
                detail
            }
        }
        .sheet(item: $model.showingUpdateNotes) { release in
            UpdateNotesSheet(model: model, release: release)
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .newProfile(let group): ProfileEditorView(model: model, original: nil, group: group)
            case .newSubscription: SubscriptionEditorView(model: model)
            case .renameSubscription(let subscription): SubscriptionRenameView(model: model, subscription: subscription)
            case .newProxy: ProxyEditorView(model: model, original: nil)
            case .editProxy(let proxy): ProxyEditorView(model: model, original: proxy)
            case .importCookies(let profile): CookieImportView(model: model, profile: profile)
            case .newGroup(let members): ProfileGroupEditor(model: model, original: nil, members: members)
            case .editGroup(let group): ProfileGroupEditor(model: model, original: group)
            case .bulk(let action, let ids): BulkActionSheet(model: model, action: action, ids: ids)
            case .assignOutbound(let ids): BulkActionSheet(model: model, action: nil, ids: ids)
            }
        }
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }),
            presenting: model.confirmation,
            actions: confirmationActions,
            message: confirmationMessage
        )
        .alert(
            model.message?.title ?? "",
            isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } }),
            presenting: model.message,
            actions: { _ in Button("好") {} },
            message: { Text($0.detail) }
        )
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { ManagerGUI.showAgentSetup() } label: {
                    Label("AI Agent 接入", systemImage: "sparkles")
                }
                .help("同步 Skill 并查看 AI Agent 接入指南")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { AboutAndUpdateController.openGitHub() } label: {
                    Label("查看 GitHub 项目", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                .help("打开 Safarier 的 GitHub 项目页")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { AboutAndUpdateController.checkForUpdates() } label: {
                    Label("检查更新…", systemImage: "arrow.triangle.2.circlepath")
                }
                .help("检查是否有新版本")
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("关于 Safarier") { AboutAndUpdateController.showAbout() }
                    Button("检查更新…") { AboutAndUpdateController.checkForUpdates() }
                    Divider()
                    Button("Safarier GitHub 主页") { AboutAndUpdateController.openGitHub() }
                    Button("查看最新版本 (GitHub Releases)") { AboutAndUpdateController.openReleases() }
                } label: {
                    Label("关于 / GitHub", systemImage: "info.circle")
                }
                .menuIndicator(.hidden)
                .help("关于 Safarier、检查更新、打开 GitHub 页面")
            }
        }
        .onAppear {
            model.startMonitoring()
            model.undoManager = undoManager
        }
        .onChange(of: undoManager) { _, manager in model.undoManager = manager }
        // ⌘F with a hidden sidebar has to show the search field first.
        .onChange(of: model.wantsSearchFocus) { _, wantsFocus in
            if wantsFocus { columnVisibility = .all }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.selection {
        case .proxy(let id):
            if let proxy = model.proxy(id) {
                ProxyDetailView(model: model, proxy: proxy)
            } else {
                placeholder
            }
        case .profile(let id):
            if let profile = model.profile(id) {
                ProfileDetailView(model: model, profile: profile)
            } else {
                placeholder
            }
        case .subscription(let id):
            if let subscription = model.subscription(id) {
                SubscriptionDetailView(model: model, subscription: subscription)
            } else {
                placeholder
            }
        case nil:
            if model.selectedProfileIDs.count > 1 {
                BulkSelectionView(model: model, ids: model.selectedProfileIDs)
            } else {
                placeholder
            }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        if model.profiles.isEmpty {
            ContentUnavailableView {
                Label("还没有环境", systemImage: "square.stack.3d.up")
            } description: {
                Text("每个环境有独立的 Cookie、存储、语言、时区和代理，在自己的窗口里运行。")
            } actions: {
                Button("新建环境…") { model.sheet = .newProfile(group: nil) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        } else {
            ContentUnavailableView("选择环境、代理或订阅", systemImage: "sidebar.left", description: Text("在左侧列表里选择要查看的项目。"))
        }
    }

    // MARK: - 确认框

    private var confirmationTitle: String {
        switch model.confirmation {
        case .deleteProfile(let profile): return L10n.text("删除环境「%@」？", profile.name)
        case .purgeProfile(let profile): return L10n.text("清理「%@」的沙盒数据？", profile.name)
        case .deleteSubscription(let subscription): return L10n.text("删除订阅「%@」？", subscription.name)
        case .deleteProxy(let proxy): return L10n.text("删除代理「%@」？", proxy.name)
        case .removeExtension(let record): return L10n.text("删除扩展「%@」？", record.name)
        case .deleteGroup(let group): return L10n.text("删除组「%@」？", group.name)
        case nil: return ""
        }
    }

    @ViewBuilder
    private func confirmationActions(_ confirmation: ManagerModel.Confirmation) -> some View {
        switch confirmation {
        case .deleteProfile(let profile):
            if profile.mode == .persistent {
                Button("删除并清除网站数据", role: .destructive) { model.delete(profile, purgeData: true) }
                Button("只删除环境，保留数据") { model.delete(profile, purgeData: false) }
            } else {
                Button("删除", role: .destructive) { model.delete(profile, purgeData: false) }
            }
        case .purgeProfile(let profile):
            Button("清理", role: .destructive) { model.purgeData(profile) }
        case .deleteSubscription(let subscription):
            Button("删除", role: .destructive) { model.delete(subscription) }
        case .deleteProxy(let proxy):
            Button("删除", role: .destructive) {
                do { try model.deleteProxy(proxy) }
                catch { model.message = .init(title: L10n.text("删除代理失败"), detail: DisplayText.describe(error)) }
            }
        case .removeExtension(let record):
            Button("删除", role: .destructive) { model.removeExtension(record) }
        case .deleteGroup(let group):
            Button("删除组", role: .destructive) { model.deleteGroup(group) }
        }
        Button("取消", role: .cancel) {}
    }

    private func confirmationMessage(_ confirmation: ManagerModel.Confirmation) -> some View {
        switch confirmation {
        case .deleteProfile(let profile):
            return Text(L10n.text(profile.mode == .persistent
                ? "环境配置会被删除。网站数据（Cookie、登录状态、缓存）可以一起清除，也可以留在磁盘上。"
                : "临时环境没有保存在磁盘上的网站数据。"))
        case .purgeProfile:
            return Text("会删除这个环境的 Cookie、登录状态、本地存储和缓存，环境配置保留。此操作不能撤销。")
        case .deleteSubscription:
            return Text("只删除本地保存的订阅链接和节点缓存。")
        case .deleteProxy:
            return Text("删除代理配置及钥匙串中的密码。被环境或其他代理引用的代理不能删除。")
        case .removeExtension:
            return Text("会从所有环境移除这个扩展。它在各环境里保存的数据，会在环境下次启动时清除。")
        case .deleteGroup:
            return Text("只删除组。组里的环境和它们的数据都保留，会列在「其他环境」里。")
        }
    }
}

// MARK: - 更新提醒

/// 详情区域顶部的新版本横幅。
struct UpdateBannerView: View {
    @ObservedObject var model: ManagerModel
    let release: ReleaseInfo

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("发现新版本 %@（当前 v%@）", release.tagName, AboutAndUpdateController.currentVersion))
                    .font(.headline)
                if let status = model.updateStatusText {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if model.isInstallingUpdate {
                ProgressView().controlSize(.small)
            }
            Button("点一下重启更新") { model.installAvailableUpdate() }
                .buttonStyle(.borderedProminent)
                .disabled(model.isInstallingUpdate)
            Button("查看更新内容") { model.showingUpdateNotes = release }
                .disabled(model.isInstallingUpdate)
            Button("查看 GitHub 项目") { AboutAndUpdateController.openGitHub() }
            Button { model.isUpdateBannerDismissed = true } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("隐藏本次提醒")
            .disabled(model.isInstallingUpdate)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(0.12))
    }
}

/// 完整的版本更新说明（纯文本，不渲染 Markdown）。
struct UpdateNotesSheet: View {
    @ObservedObject var model: ManagerModel
    let release: ReleaseInfo
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("%@ 更新内容", release.tagName)).font(.title3.bold())
            ScrollView {
                Text(release.body.isEmpty ? release.name : release.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 200, maxHeight: 360)
            if let status = model.updateStatusText {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("查看 GitHub 项目") { AboutAndUpdateController.openGitHub() }
                Spacer()
                if model.isInstallingUpdate { ProgressView().controlSize(.small) }
                Button("立即更新并重启") { model.installAvailableUpdate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isInstallingUpdate)
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

// MARK: - 侧边栏

struct ManagerSidebar: View {
    @ObservedObject var model: ManagerModel
    @State private var query = ""

    private var isSearching: Bool { !ProfileSearch.isBlank(query) }

    var body: some View {
        let hits = model.searchProfiles(query)
        VStack(spacing: 0) {
            ProfileSearchField(
                text: $query, prompt: L10n.text("搜索环境、账号或备注"),
                wantsFocus: model.wantsSearchFocus, onFocused: { model.wantsSearchFocus = false },
                onCommand: { perform($0, on: isSearching ? hits.map(\.id) : visibleIDs) }
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            ScrollViewReader { scroll in
                list(hits)
                    .onChange(of: model.selection) { _, selection in
                        // Arrow keys in the search field do not make the list scroll by itself.
                        if case .profile(let id) = selection, hits.contains(where: { $0.id == id }) { scroll.scrollTo(id) }
                    }
            }
        }
        // Return opens the best match right after typing, and the list shows which one that is.
        .onChange(of: query) { _, query in
            guard !ProfileSearch.isBlank(query) else {
                // Back in the grouped list, where the environment that was found may be in a collapsed group.
                if case .profile(let id) = model.selection { model.revealInSidebar(id) }
                return
            }
            if let best = model.searchProfiles(query).first { model.selectedItems = [.profile(best.id)] }
        }
    }

    /// In the order of the list, without those in collapsed groups.
    private var visibleIDs: [UUID] {
        let hidden = model.hiddenProfileIDs
        return model.sections.flatMap(\.profiles).map(\.id).filter { !hidden.contains($0) }
    }

    private func perform(_ command: ProfileSearchField.Command, on ids: [UUID]) -> Bool {
        var selected: UUID?
        if case .profile(let id) = model.selection { selected = id }
        switch command {
        case .next, .previous:
            if let id = ResultNavigation.neighbor(of: selected, in: ids, offset: command == .next ? 1 : -1) {
                // Not `selection`, which would expand the group of every result on the way.
                model.selectedItems = [.profile(id)]
            }
        case .open:
            if let id = ResultNavigation.target(selected: selected, in: ids), let profile = model.profile(id) {
                model.openOrBringToFront(profile)
            } else {
                NSSound.beep()
            }
        case .cancel:
            // The second Esc is the system's: it leaves the field.
            guard !query.isEmpty else { return false }
            query = ""
        }
        return true
    }

    private func list(_ hits: [ProfileSearchHit]) -> some View {
        List(selection: $model.selectedItems) {
            // The search covers environments only; the other lists would just push the results apart.
            if isSearching {
                Section("环境") {
                    // Best match first, whatever the group; the row says which group it is.
                    ForEach(hits) { hit in row(hit.profile, match: hit.match, showsGroup: true) }
                    if hits.isEmpty { NoSearchResults(query: query) }
                }
            } else {
                ForEach(model.sections, id: \.section) { section($0) }
                exitSections
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand { model.request(.delete, for: model.selectedProfileIDs) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if !model.launchQueue.isEmpty { LaunchQueueBar(model: model) }
                Divider()
                HStack(spacing: 12) {
                    // 英文文案比中文长：缩一点字宽，别在侧边栏底栏折成两行。
                    Button { model.sheet = .newProfile(group: model.groupOfSelection?.id) } label: {
                        Label("新建环境", systemImage: "plus")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Button { model.sheet = .newSubscription } label: {
                        Label("添加订阅", systemImage: "plus")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: 0)
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
    }

    @ViewBuilder
    private var exitSections: some View {
        Section("代理") {
            ForEach(model.proxies) { proxy in
                ProxyRow(proxy: proxy, testState: model.proxyTests[proxy.id])
                    .tag(ManagerModel.Selection.proxy(proxy.id))
                    .contextMenu {
                        Button("编辑代理…") { model.sheet = .editProxy(proxy) }
                        Button("删除代理…", role: .destructive) { model.confirmation = .deleteProxy(proxy) }
                            .disabled(!model.profiles(using: proxy).isEmpty || !model.proxies(using: proxy).isEmpty)
                    }
            }
            if model.proxies.isEmpty { Text("还没有代理").foregroundStyle(.tertiary) }
            Button { model.sheet = .newProxy } label: {
                Label("添加代理…", systemImage: "plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        Section("订阅") {
            ForEach(model.subscriptions) { subscription in
                SubscriptionRow(subscription: subscription, refreshing: model.refreshing.contains(subscription.id))
                    .tag(ManagerModel.Selection.subscription(subscription.id))
                    .contextMenu {
                        Button("刷新订阅") { model.refresh(subscription) }
                        Button("重命名订阅…") { model.sheet = .renameSubscription(subscription) }
                        Divider()
                        Button("删除订阅…", role: .destructive) { model.confirmation = .deleteSubscription(subscription) }
                    }
            }
            if model.subscriptions.isEmpty {
                Text("还没有订阅").foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Environments

    @ViewBuilder
    private func section(_ content: ProfileSectionContent) -> some View {
        if case .group(let id) = content.section, let group = model.group(id) {
            Section(isExpanded: Binding(
                get: { !model.collapsedGroups.contains(id) },
                set: { model.setCollapsed(!$0, groups: [id]) }
            )) {
                rows(content)
                if content.profiles.isEmpty {
                    Text("把环境拖到这里")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .profileDropTarget(model: model, section: content.section)
                }
            } header: {
                ProfileGroupHeader(model: model, group: group, count: content.profiles.count)
            }
        } else {
            Section {
                rows(content)
                if model.profiles.isEmpty { Text("还没有环境").foregroundStyle(.tertiary) }
            } header: {
                Text(title(of: content.section))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .profileDropTarget(model: model, section: content.section)
            }
        }
    }

    private func title(of section: ProfileSection) -> String {
        if section == .pinned { return L10n.text("已固定") }
        return model.sections.count == 1 ? L10n.text("环境") : L10n.text("其他环境")
    }

    private func rows(_ content: ProfileSectionContent) -> some View {
        ForEach(content.profiles) { profile in
            row(profile, showsGroup: content.section == .pinned)
                .itemProvider { ProfileDrag.provider(for: profile.id) }
        }
        .onInsert(of: [ProfileDrag.contentType]) { index, providers in
            let anchor = content.profiles.indices.contains(index) ? content.profiles[index].id : nil
            ProfileDrag.drop(providers, on: model, section: content.section, before: anchor)
        }
    }

    private func row(_ profile: Profile, match: ProfileSearch.Result? = nil, showsGroup: Bool) -> some View {
        ProfileRow(profile: profile, proxy: model.proxyBinding(for: profile), state: model.runState(profile.id),
                   match: match, group: showsGroup ? model.group(of: profile) : nil)
            .tag(ManagerModel.Selection.profile(profile.id))
            .contextMenu { ProfileActionsMenu(model: model, clicked: profile.id) }
            // The menu bar has the same commands; these save the way there with VoiceOver.
            .accessibilityAction(named: Text(profile.isPinned ? L10n.text("取消固定") : L10n.text("固定到顶部"))) {
                model.request(profile.isPinned ? .unpin : .pin, for: [profile.id])
            }
            .accessibilityAction(named: Text("上移")) { model.stepAndAnnounce([profile.id], by: -1) }
            .accessibilityAction(named: Text("下移")) { model.stepAndAnnounce([profile.id], by: 1) }
    }
}

struct ProfileRow: View {
    let profile: Profile
    let proxy: ProxyBinding
    let state: RunState
    /// Set in search results: emphasizes what matched.
    var match: ProfileSearch.Result?
    /// Set where the list does not already say it.
    var group: ProfileGroup?

    var body: some View {
        HStack(spacing: 10) {
            ProfileAvatar(profile: profile, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(SearchHighlight.attributed(profile.name, ranges: match?.nameRanges ?? []))
                        .fontWeight(.medium)
                        .lineLimit(1)
                    ModeBadge(mode: profile.mode)
                    // A search that found the group says so below, with the matching part marked.
                    if let group, match?.otherMatches.contains(where: { $0.field == .group }) != true { ProfileGroupBadge(group: group) }
                    RunStateDot(state: state)
                }
                HStack(spacing: 10) {
                    Label(DisplayText.proxyName(proxy), systemImage: proxySymbol)
                        .foregroundStyle(proxyForegroundStyle)
                    Label(DisplayText.shortTimeZone(of: profile), systemImage: "clock")
                }
                .labelStyle(CompactLabelStyle())
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                ForEach(Array((match?.otherMatches ?? []).prefix(2).enumerated()), id: \.offset) { _, reason in
                    SearchMatchReason(match: reason)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var proxyForegroundStyle: Color {
        switch proxy {
        case .localDirect(.automatic(let isAvailable)):
            return isAvailable ? .secondary : .red
        case .localDirect(.pinned(_, _, _, let isOnline)):
            return isOnline ? .secondary : .red
        default:
            return .secondary
        }
    }

    private var proxySymbol: String {
        switch proxy {
        case .direct: return "arrow.up.right"
        case .localDirect(.automatic(let isAvailable)):
            return isAvailable ? "laptopcomputer" : "exclamationmark.triangle"
        case .localDirect(.pinned(_, _, let kind, let isOnline)):
            return DisplayText.interfaceSymbol(for: kind, isOnline: isOnline)
        case .proxy, .custom: return "network"
        case .node: return "antenna.radiowaves.left.and.right"
        case .missing, .missingNode: return "exclamationmark.triangle"
        }
    }
}

struct SubscriptionRow: View {
    let subscription: Subscription
    let refreshing: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.indigo.gradient))
            VStack(alignment: .leading, spacing: 3) {
                Text(subscription.name).fontWeight(.medium).lineLimit(1)
                Text(L10n.text("%lld 个节点", subscription.nodes.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if refreshing {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - 小部件

/// 名字首字母 + 按 id 固定的颜色，方便在多个窗口之间认出同一个环境。
struct ProfileAvatar: View {
    let profile: Profile
    let size: CGFloat

    private static let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .green, .indigo, .mint, .brown]

    var body: some View {
        let color = Self.palette[Int(profile.id.uuid.0) % Self.palette.count]
        Text(profile.name.first.map { String($0).uppercased() } ?? "?")
            .font(.system(size: size * 0.48, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.24).fill(color.gradient))
    }
}

struct ModeBadge: View {
    let mode: ProfileMode
    var large = false

    var body: some View {
        let color: Color = mode == .persistent ? .blue : .orange
        Text(DisplayText.mode(mode))
            .font(large ? .callout.weight(.semibold) : .caption2.weight(.semibold))
            .padding(.horizontal, large ? 8 : 5)
            .padding(.vertical, large ? 2 : 1)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct RunStateDot: View {
    let state: RunState

    var body: some View {
        switch state {
        case .stopped:
            EmptyView()
        case .starting:
            Circle().fill(.orange).frame(width: 7, height: 7).help("正在启动").accessibilityLabel("正在启动")
        case .running:
            Circle().fill(.green).frame(width: 7, height: 7).help("运行中").accessibilityLabel("运行中")
        }
    }
}

struct ProtocolBadge: View {
    let type: SubscriptionNodeType

    var body: some View {
        let color = DisplayText.nodeColor(type)
        Text(DisplayText.nodeType(type))
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}

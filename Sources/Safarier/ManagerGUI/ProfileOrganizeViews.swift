import Accessibility
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore

extension ProfileGroupColor {
    var swiftUI: Color {
        switch self {
        case .blue: return .blue
        case .purple: return .purple
        case .pink: return .pink
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .teal: return .teal
        case .gray: return .gray
        }
    }

    /// Colors alone say nothing to VoiceOver.
    var title: String {
        switch self {
        case .blue: return L10n.text("蓝色")
        case .purple: return L10n.text("紫色")
        case .pink: return L10n.text("粉色")
        case .red: return L10n.text("红色")
        case .orange: return L10n.text("橙色")
        case .yellow: return L10n.text("黄色")
        case .green: return L10n.text("绿色")
        case .teal: return L10n.text("青色")
        case .gray: return L10n.text("灰色")
        }
    }
}

// MARK: - Drag and drop

/// Environments and groups dragged inside the sidebar. Types of their own, so that text fields and other apps do not take them.
@MainActor
enum ProfileDrag {
    /// Declared in the Info.plist that `scripts/build-app.sh` writes.
    static let contentType = UTType(exportedAs: "sh.safarier.environment", conformingTo: .data)
    static let groupType = UTType(exportedAs: "sh.safarier.group", conformingTo: .data)

    static func provider(for id: UUID) -> NSItemProvider { provider(for: id, as: contentType) }
    static func provider(forGroup id: UUID) -> NSItemProvider { provider(for: id, as: groupType) }

    private static func provider(for id: UUID, as type: UTType) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = Data(id.uuidString.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    static func ids(from providers: [NSItemProvider], as type: UTType? = nil) async -> Set<UUID> {
        let type = type ?? contentType
        var ids = Set<UUID>()
        for provider in providers {
            let data: Data? = await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                    continuation.resume(returning: data)
                }
            }
            if let data, let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) { ids.insert(id) }
        }
        return ids
    }

    static func drop(_ providers: [NSItemProvider], on model: ManagerModel, section: ProfileSection, before anchor: UUID? = nil) {
        Task {
            let ids = await ids(from: providers)
            if !ids.isEmpty { model.drop(ids, in: section, before: anchor) }
        }
    }

    /// On a header, which takes environments and groups.
    static func drop(_ providers: [NSItemProvider], onHeaderOf section: ProfileSection, model: ManagerModel) {
        Task {
            if let group = await ids(from: providers, as: groupType).first {
                model.dropGroup(group, on: section)
            } else {
                let ids = await ids(from: providers)
                if !ids.isEmpty { model.drop(ids, in: section) }
            }
        }
    }
}

private struct ProfileDropTarget: ViewModifier {
    let model: ManagerModel
    let section: ProfileSection
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(isTargeted ? 0.3 : 0)))
            .onDrop(of: [ProfileDrag.contentType, ProfileDrag.groupType], isTargeted: $isTargeted) { providers in
                ProfileDrag.drop(providers, onHeaderOf: section, model: model)
                return true
            }
    }
}

extension View {
    /// Accepts environments, which go to the end of the section, and groups, which take its place. For headers, which also
    /// stand for collapsed groups.
    func profileDropTarget(model: ManagerModel, section: ProfileSection) -> some View {
        modifier(ProfileDropTarget(model: model, section: section))
    }
}

// MARK: - Groups in the sidebar

struct ProfileGroupBadge: View {
    let group: ProfileGroup

    var body: some View {
        HStack(spacing: 3) {
            Circle().fill(group.color.swiftUI).frame(width: 6, height: 6)
            Text(group.name).lineLimit(1)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(L10n.text("组：%@", group.name)))
    }
}

struct ProfileGroupHeader: View {
    @ObservedObject var model: ManagerModel
    let group: ProfileGroup
    let count: Int

    var body: some View {
        let isCollapsed = model.collapsedGroups.contains(group.id)
        let isSelected = model.selectedGroup == group.id
        HStack(spacing: 6) {
            Circle().fill(group.color.swiftUI).frame(width: 8, height: 8)
            Text(group.name).lineLimit(1)
            Text(verbatim: "\(count)").foregroundStyle(.tertiary).monospacedDigit()
            Spacer(minLength: 0)
        }
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(isSelected ? 0.12 : 0)).padding(.horizontal, -4))
        .profileDropTarget(model: model, section: .group(group.id))
        .onTapGesture { model.selectGroup(group.id) }
        .onDrag { ProfileDrag.provider(forGroup: group.id) }
        .contextMenu { ProfileGroupMenu(model: model, group: group) }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(isSelected ? [.isHeader, .isSelected] : .isHeader)
        .accessibilityAction { model.selectGroup(group.id) }
        .accessibilityLabel(Text(L10n.text("组「%@」，%lld 个环境", group.name, count)))
        .accessibilityValue(Text(isCollapsed ? L10n.text("已折叠") : L10n.text("已展开")))
        .accessibilityAction(named: Text(isCollapsed ? L10n.text("展开") : L10n.text("折叠"))) {
            model.setCollapsed(!isCollapsed, groups: [group.id])
        }
        .accessibilityAction(named: Text("在组内新建环境…")) { model.sheet = .newProfile(group: group.id) }
        .accessibilityAction(named: Text("组上移")) { model.moveGroup(group, by: -1) }
        .accessibilityAction(named: Text("组下移")) { model.moveGroup(group, by: 1) }
        .accessibilityAction(named: Text("编辑组…")) { model.sheet = .editGroup(group) }
        .accessibilityAction(named: Text("选择组内全部环境")) { model.select(Set(model.members(of: group).map(\.id))) }
    }
}

/// The commands of one group, in its context menu and in the menu bar.
struct ProfileGroupMenu: View {
    @ObservedObject var model: ManagerModel
    let group: ProfileGroup

    var body: some View {
        let members = Set(model.members(of: group).map(\.id))
        let isCollapsed = model.collapsedGroups.contains(group.id)
        Button(isCollapsed ? L10n.text("展开") : L10n.text("折叠")) { model.setCollapsed(!isCollapsed, groups: [group.id]) }
        Button("选择组内全部环境") { model.select(members) }
            .disabled(members.isEmpty)
        Button("在组内新建环境…") { model.sheet = .newProfile(group: group.id) }
        Divider()
        Button("启动组内环境…") { model.sheet = .bulk(.start, members) }
            .disabled(members.isEmpty)
        Button("结束组内环境…") { model.sheet = .bulk(.stop, members) }
            .disabled(members.isEmpty)
        Divider()
        Button("编辑组…") { model.sheet = .editGroup(group) }
        Button("组上移") { model.moveGroup(group, by: -1) }
            .disabled(!model.canMoveGroup(group, by: -1))
        Button("组下移") { model.moveGroup(group, by: 1) }
            .disabled(!model.canMoveGroup(group, by: 1))
        Menu("合并到") {
            ForEach(model.groups.filter { $0.id != group.id }) { target in
                Button(target.name) { model.mergeGroup(group, into: target) }
            }
        }
        .disabled(model.groups.count < 2)
        Divider()
        Button("删除组…", role: .destructive) { model.confirmation = .deleteGroup(group) }
    }
}

// MARK: - Commands for environments

private struct MoveToGroupMenu: View {
    @ObservedObject var model: ManagerModel
    let ids: Set<UUID>

    var body: some View {
        let targets = model.profiles.filter { ids.contains($0.id) }
        Menu("移动到组") {
            ForEach(model.groups) { group in
                Toggle(group.name, isOn: Binding(
                    get: { targets.allSatisfy { $0.groupID == group.id } },
                    set: { if $0 { model.request(.move(to: group.id), for: ids) } }
                ))
            }
            if !model.groups.isEmpty { Divider() }
            Button("移出组") { model.request(.move(to: nil), for: ids) }
                .disabled(targets.allSatisfy { model.group(of: $0) == nil })
            Button("新建组…") { model.sheet = .newGroup(members: ids) }
        }
    }
}

private struct PinButton: View {
    @ObservedObject var model: ManagerModel
    let ids: Set<UUID>

    var body: some View {
        let targets = model.profiles.filter { ids.contains($0.id) }
        let unpins = !targets.isEmpty && targets.allSatisfy(\.isPinned)
        Button(unpins ? L10n.text("取消固定") : L10n.text("固定到顶部")) { model.request(unpins ? .unpin : .pin, for: ids) }
    }
}

/// Context menu of an environment. In a selection of several it acts on all of them.
struct ProfileActionsMenu: View {
    @ObservedObject var model: ManagerModel
    let clicked: UUID

    var body: some View {
        let ids = model.targets(at: clicked)
        let single = ids.count == 1 ? model.profile(clicked) : nil
        let state = model.runState(clicked)
        if let single {
            if state == .running {
                Button("切换到窗口") { model.bringToFront(single) }
                Button("结束运行") { model.stop(single) }
            } else if model.launchQueue.pending.contains(clicked) {
                Button("取消启动") { model.cancelQueuedLaunches(ids) }
            } else {
                Button("启动浏览器") { model.launch(single) }
                    .disabled(state != .stopped)
            }
        } else {
            Button("启动所选环境…") { model.request(.start, for: ids) }
            Button("结束所选环境…") { model.request(.stop, for: ids) }
        }
        Button("复制环境") { model.request(.duplicate, for: ids) }
        if let single {
            Button("导入 Cookie…") { model.sheet = .importCookies(single) }
                .disabled(single.mode == .ephemeral || state != .stopped)
        }
        Divider()
        PinButton(model: model, ids: ids)
        MoveToGroupMenu(model: model, ids: ids)
        Button("指定代理或节点…") { model.sheet = .assignOutbound(ids) }
        Button("上移") { model.step(ids, by: -1) }
            .disabled(!model.canStep(ids, by: -1))
        Button("下移") { model.step(ids, by: 1) }
            .disabled(!model.canStep(ids, by: 1))
        Divider()
        if let single {
            Button("清理沙盒数据…") { model.confirmation = .purgeProfile(single) }
                .disabled(single.mode == .ephemeral || state != .stopped)
        }
        Button("删除环境…", role: .destructive) { model.request(.delete, for: ids) }
            .disabled(single != nil && state != .stopped)
    }
}

/// The same for the selection, in the menu bar: everything the mouse can do in the sidebar has a key or a menu item here.
struct ProfileCommands: View {
    @ObservedObject var model: ManagerModel

    var body: some View {
        // With a sheet open the selection is not what the user is working on.
        let ids = model.sheet == nil ? model.selectedProfileIDs : []
        let state = ids.count == 1 ? ids.first.map(model.runState) : nil
        Button("启动浏览器") { model.request(.start, for: ids) }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(ids.isEmpty || (state ?? .stopped) != .stopped)
        Button("结束运行") { model.request(.stop, for: ids) }
            .disabled(ids.isEmpty || state == .stopped)
        Button("复制环境") { model.request(.duplicate, for: ids) }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(ids.isEmpty)
        Button("指定代理或节点…") { model.sheet = .assignOutbound(ids) }
            .disabled(ids.isEmpty)
        // No shortcut: ⌘⌫ deletes text in every field. The list itself takes the Delete key.
        Button("删除环境…") { model.request(.delete, for: ids) }
            .disabled(ids.isEmpty || (state ?? .stopped) != .stopped)
        Divider()
        PinButton(model: model, ids: ids)
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(ids.isEmpty)
        MoveToGroupMenu(model: model, ids: ids)
            .disabled(ids.isEmpty)
        Button("上移") { model.stepAndAnnounce(ids, by: -1) }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(!model.canStep(ids, by: -1))
        Button("下移") { model.stepAndAnnounce(ids, by: 1) }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(!model.canStep(ids, by: 1))
        Divider()
        Button("新建组…") { model.sheet = .newGroup(members: ids.count > 1 ? ids : []) }
            .keyboardShortcut("g", modifiers: [.command, .option])
            .disabled(model.sheet != nil)
        Menu("组") {
            ForEach(model.groups) { group in
                Menu(group.name) { ProfileGroupMenu(model: model, group: group) }
            }
            Divider()
            Button("全部展开") { model.setCollapsed(false, groups: Set(model.groups.map(\.id))) }
            Button("全部折叠") { model.setCollapsed(true, groups: Set(model.groups.map(\.id))) }
        }
        .disabled(model.groups.isEmpty || model.sheet != nil)
    }
}

extension ManagerModel {
    /// For the keyboard and VoiceOver, where nothing else tells that a row moved, or that it cannot.
    func stepAndAnnounce(_ ids: Set<UUID>, by offset: Int) {
        guard canStep(ids, by: offset) else { return NSSound.beep() }
        step(ids, by: offset)
        guard let section = sections.first(where: { $0.profiles.contains { ids.contains($0.id) } }),
              let index = section.profiles.firstIndex(where: { ids.contains($0.id) }) else { return }
        AccessibilityNotification.Announcement(L10n.text("第 %lld 位，共 %lld 位", index + 1, section.profiles.count)).post()
    }
}

// MARK: - Sheets

struct ProfileGroupEditor: View {
    @ObservedObject var model: ManagerModel
    let original: ProfileGroup?
    let members: Set<UUID>

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var color: ProfileGroupColor
    @State private var errorText: String?

    init(model: ManagerModel, original: ProfileGroup?, members: Set<UUID> = []) {
        self.model = model
        self.original = original
        self.members = members
        _name = State(initialValue: original?.name ?? "")
        _color = State(initialValue: original?.color ?? ProfileGroup.suggestedColor(for: model.groups))
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("名称", text: $name)
                        .onSubmit(save)
                    LabeledContent("颜色") {
                        HStack(spacing: 8) {
                            ForEach(ProfileGroupColor.allCases, id: \.self) { swatch($0) }
                        }
                    }
                } header: {
                    Text(original == nil ? L10n.text("新建组") : L10n.text("编辑组"))
                } footer: {
                    if !members.isEmpty {
                        Text(L10n.text("所选的 %lld 个环境会移到这个组。", members.count))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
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
                    .disabled(trimmedName.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 440, height: 230)
        .onChange(of: name) { errorText = nil }
    }

    private func swatch(_ option: ProfileGroupColor) -> some View {
        Button { color = option } label: {
            Circle()
                .fill(option.swiftUI)
                .frame(width: 18, height: 18)
                .overlay {
                    if option == color {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(option.title)
        .accessibilityLabel(Text(option.title))
        .accessibilityAddTraits(option == color ? .isSelected : [])
    }

    private func save() {
        guard !trimmedName.isEmpty else { return }
        do {
            if let original {
                try model.updateGroup(original, name: trimmedName, color: color)
            } else {
                try model.createGroup(name: trimmedName, color: color, members: members)
            }
            dismiss()
        } catch {
            errorText = DisplayText.describe(error)
        }
    }
}

/// Says what an action will change and which environments it leaves out, and why, before it does anything.
struct BulkActionSheet: View {
    @ObservedObject var model: ManagerModel
    /// nil: the proxy or node is chosen in the sheet.
    let action: BulkAction?
    let ids: Set<UUID>

    @Environment(\.dismiss) private var dismiss
    @State private var usesNode = false
    @State private var proxyID: UUID?
    @State private var subscriptionID: UUID?
    @State private var nodeName: String?
    @State private var showNodePicker = false

    private var chosen: BulkAction? {
        if let action { return action }
        if usesNode {
            guard let subscriptionID, let nodeName else { return nil }
            return .assignNode(subscriptionID: subscriptionID, nodeName: nodeName)
        }
        return proxyID.map(BulkAction.assignProxy)
    }

    var body: some View {
        let plan = chosen.map { model.bulkPlan($0, for: ids) }
        VStack(spacing: 0) {
            Form {
                if action == nil { outboundPicker }
                if let plan {
                    Section {
                        ForEach(plan.affected) { profile in
                            LabeledContent(profile.name, value: detail(profile, plan.action))
                                .lineLimit(1)
                        }
                    } header: {
                        Text(BulkText.title(plan.action, count: plan.affected.count, model: model))
                    } footer: {
                        if !plan.affected.isEmpty, let note = BulkText.note(plan) {
                            let bookmarks = plan.action == .delete ? model.bookmarksNote(deleting: plan.affected) : nil
                            Text([note, bookmarks].compactMap { $0 }.joined(separator: "\n")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !plan.skipped.isEmpty {
                        Section(L10n.text("跳过 %lld 个环境", plan.skipped.count)) {
                            ForEach(plan.skippedByReason, id: \.reason) { group in
                                LabeledContent(BulkText.reason(group.reason), value: group.profiles.map(\.name).joined(separator: L10n.text("、")))
                                    .lineLimit(3)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if let plan {
                    buttons(plan)
                } else {
                    // Shown from the start, so that it is clear what choosing a proxy leads to.
                    Button("更换出站") {}.disabled(true)
                }
            }
            .padding(16)
        }
        .frame(width: 520, height: action == nil ? 520 : 440)
    }

    @ViewBuilder
    private func buttons(_ plan: BulkPlan) -> some View {
        if plan.action == .delete {
            // The same choice as for one environment. Neither is the default button.
            if plan.affected.contains(where: { $0.mode == .persistent }) {
                Button("只删除环境，保留数据") { run(plan.action) }
                Button("删除并清除网站数据", role: .destructive) { run(plan.action, purgeData: true) }
            } else {
                Button("删除", role: .destructive) { run(plan.action) }
                    .disabled(plan.affected.isEmpty)
            }
        } else {
            Button(BulkText.button(plan.action)) { run(plan.action) }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.affected.isEmpty)
        }
    }

    private func run(_ action: BulkAction, purgeData: Bool = false) {
        dismiss()
        // An alert about a failure cannot appear while the sheet is still there.
        DispatchQueue.main.async { model.perform(action, on: ids, purgeData: purgeData) }
    }

    @ViewBuilder
    private var outboundPicker: some View {
        Section {
            Picker("出站", selection: $usesNode) {
                Text("独立代理").tag(false)
                Text("订阅节点").tag(true)
            }
            .pickerStyle(.segmented)
            if usesNode {
                let subscription = subscriptionID.flatMap(model.subscription)
                Picker("订阅", selection: $subscriptionID) {
                    Text("请选择").tag(UUID?.none)
                    ForEach(model.subscriptions) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                .onChange(of: subscriptionID) { nodeName = nil }
                LabeledContent("节点") {
                    Button(nodeName ?? L10n.text("选择节点…")) { showNodePicker = true }
                        .disabled(subscription == nil)
                        .popover(isPresented: $showNodePicker, arrowEdge: .trailing) {
                            NodePickerView(model: model, subscriptionID: subscriptionID, nodes: subscription?.nodes ?? [], selection: nodeName) { name in
                                nodeName = name
                                showNodePicker = false
                            }
                        }
                }
            } else {
                Picker("代理", selection: $proxyID) {
                    Text("请选择").tag(UUID?.none)
                    ForEach(model.proxies) { Text($0.name).tag(UUID?.some($0.id)) }
                }
            }
        } header: {
            Text(L10n.text("为所选的 %lld 个环境指定代理或节点", ids.count))
        }
    }

    /// Before and after, where they differ between environments.
    private func detail(_ profile: Profile, _ action: BulkAction) -> String {
        switch action {
        case .move(let id):
            let old = model.group(of: profile)?.name ?? L10n.text("不分组")
            return "\(old) → \(id.flatMap(model.group)?.name ?? L10n.text("不分组"))"
        case .assignProxy, .assignNode:
            let new = model.proxyBinding(for: action.applied(to: profile))
            return "\(DisplayText.proxyName(model.proxyBinding(for: profile))) → \(DisplayText.proxyName(new))"
        case .delete:
            return DisplayText.mode(profile.mode)
        case .start, .stop, .pin, .unpin, .duplicate:
            return model.group(of: profile)?.name ?? ""
        }
    }
}

@MainActor
enum BulkText {
    static func title(_ action: BulkAction, count: Int, model: ManagerModel) -> String {
        guard count > 0 else { return L10n.text("所选环境都不需要改动，或暂时不能操作") }
        switch action {
        case .start: return L10n.text("启动 %lld 个环境", count)
        case .stop: return L10n.text("结束 %lld 个环境", count)
        case .move(let id):
            guard let group = id.flatMap(model.group) else { return L10n.text("把 %lld 个环境移出组", count) }
            return L10n.text("把 %lld 个环境移到「%@」", count, group.name)
        case .pin: return L10n.text("固定 %lld 个环境", count)
        case .unpin: return L10n.text("取消固定 %lld 个环境", count)
        case .assignProxy, .assignNode: return L10n.text("更换 %lld 个环境的出站", count)
        case .duplicate: return L10n.text("复制 %lld 个环境", count)
        case .delete: return L10n.text("删除 %lld 个环境", count)
        }
    }

    static func note(_ plan: BulkPlan) -> String? {
        switch plan.action {
        case .start: return L10n.text("环境会按可用内存和进程数依次启动，可以随时取消剩下的。")
        case .stop: return L10n.text("和在浏览器里按 ⌘Q 一样正常退出。")
        case .duplicate: return L10n.text("复制全部设置，新环境不带 Cookie 和登录状态")
        case .delete:
            return plan.affected.contains { $0.mode == .persistent }
                ? L10n.text("环境配置会被删除。网站数据（Cookie、登录状态、缓存）可以一起清除，也可以留在磁盘上。")
                : L10n.text("临时环境没有保存在磁盘上的网站数据。")
        case .assignProxy, .assignNode:
            let undo = L10n.text("可以用 ⌘Z 撤销。")
            guard plan.affected.contains(where: { !$0.hasOutboundProxy }) else { return undo }
            return L10n.text("原来直连的环境会同时关闭 WebRTC，防止泄露真实 IP。") + undo
        case .move, .pin, .unpin: return L10n.text("可以用 ⌘Z 撤销。")
        }
    }

    static func button(_ action: BulkAction) -> String {
        switch action {
        case .start: return L10n.text("启动")
        case .stop: return L10n.text("结束运行")
        case .move(nil): return L10n.text("移出组")
        case .move: return L10n.text("移动")
        case .pin: return L10n.text("固定到顶部")
        case .unpin: return L10n.text("取消固定")
        case .assignProxy, .assignNode: return L10n.text("更换出站")
        case .duplicate: return L10n.text("复制")
        case .delete: return L10n.text("删除")
        }
    }

    static func reason(_ reason: BulkSkipReason) -> String {
        switch reason {
        case .running: return L10n.text("正在运行")
        case .starting: return L10n.text("正在启动")
        case .notRunning: return L10n.text("未运行")
        case .purging: return L10n.text("正在清理数据")
        case .unsavedChanges: return L10n.text("有未保存的修改")
        case .brokenOutbound: return L10n.text("代理或节点已失效")
        case .unchanged: return L10n.text("不需要改动")
        }
    }
}

// MARK: - A group or several environments selected

struct ProfileGroupDetailView: View {
    @ObservedObject var model: ManagerModel
    let group: ProfileGroup

    var body: some View {
        let members = model.members(of: group)
        let ids = Set(members.map(\.id))
        Form {
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 10) {
                    Button { model.sheet = .newProfile(group: group.id) } label: { Label("在组内新建环境…", systemImage: "plus") }
                    Button { model.sheet = .bulk(.start, ids) } label: { Label("启动组内环境…", systemImage: "play.fill") }
                        .disabled(members.isEmpty)
                    Button { model.sheet = .bulk(.stop, ids) } label: { Label("结束组内环境…", systemImage: "stop.fill") }
                        .disabled(members.isEmpty)
                    Button { model.select(ids) } label: { Label("选择组内全部环境", systemImage: "checklist") }
                        .disabled(members.isEmpty)
                    Button { model.sheet = .editGroup(group) } label: { Label("编辑组…", systemImage: "pencil") }
                    Button(role: .destructive) { model.confirmation = .deleteGroup(group) } label: { Label("删除组…", systemImage: "trash") }
                }
                .padding(.vertical, 4)
            } header: {
                HStack(spacing: 6) {
                    Circle().fill(group.color.swiftUI).frame(width: 10, height: 10)
                    Text(L10n.text("组「%@」，%lld 个环境", group.name, members.count))
                }
            }
            Section("环境") {
                ForEach(members) { profile in
                    ProfileRow(profile: profile, proxy: model.proxyBinding(for: profile), state: model.runState(profile.id))
                }
                if members.isEmpty { Text("还没有环境").foregroundStyle(.tertiary) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(group.name)
        .navigationSubtitle("")
    }
}

struct BulkSelectionView: View {
    @ObservedObject var model: ManagerModel
    let ids: Set<UUID>

    var body: some View {
        let selected = model.sections.flatMap(\.profiles).filter { ids.contains($0.id) }
        let running = selected.filter { model.runState($0.id) == .running }.count
        Form {
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 10) {
                    Button { model.request(.start, for: ids) } label: { Label("启动", systemImage: "play.fill") }
                        .disabled(running == selected.count)
                    Button { model.request(.stop, for: ids) } label: { Label("结束运行", systemImage: "stop.fill") }
                    PinButton(model: model, ids: ids)
                    MoveToGroupMenu(model: model, ids: ids)
                        .fixedSize()
                    Button { model.sheet = .assignOutbound(ids) } label: { Label("指定代理或节点…", systemImage: "network") }
                    Button { model.request(.duplicate, for: ids) } label: { Label("复制环境", systemImage: "plus.square.on.square") }
                    Button(role: .destructive) { model.request(.delete, for: ids) } label: { Label("删除…", systemImage: "trash") }
                }
                .padding(.vertical, 4)
            } header: {
                Text(L10n.text("已选择 %lld 个环境，其中 %lld 个正在运行", selected.count, running))
            } footer: {
                Text("每项操作都会先列出将要改动和跳过的环境。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("所选环境") {
                ForEach(selected) { profile in
                    ProfileRow(profile: profile, proxy: model.proxyBinding(for: profile), state: model.runState(profile.id),
                               group: model.group(of: profile))
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(L10n.text("已选择 %lld 个环境", selected.count))
        .navigationSubtitle("")
    }
}

/// Progress of environments that start one after the other.
struct LaunchQueueBar: View {
    @ObservedObject var model: ManagerModel

    var body: some View {
        let queue = model.launchQueue
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.text("已启动 %lld / %lld", queue.startedCount, queue.total))
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                    Text(reason(queue.waitReason))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button { model.advanceLaunchQueue(force: true) } label: { Image(systemName: "forward.fill") }
                    .help("不等待，立即启动下一个")
                    .accessibilityLabel("不等待，立即启动下一个")
                Button { model.cancelQueuedLaunches() } label: { Image(systemName: "xmark.circle.fill") }
                    .help("取消剩下的启动")
                    .accessibilityLabel("取消剩下的启动")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
    }

    private func reason(_ reason: LaunchPacing.WaitReason?) -> String {
        switch reason {
        case .memory: return L10n.text("等待可用内存")
        case .processes: return L10n.text("等待系统进程数下降")
        case .previousLaunches, nil: return L10n.text("等待前面的环境启动完成")
        }
    }
}

import AppKit
import SwiftUI
import SafarierCore

/// 环境详情里的「扩展」分组：每个已安装的扩展一个开关，开启前先列出它申请的权限请用户确认。
/// 启用记录在扩展列表里而不是环境配置里，所以开关直接保存，不走下方的「保存」。
struct ProfileExtensionsSection: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile
    /// 等用户确认的扩展和展示给用户的那一份权限（确认后按它记录同意）。
    @State private var pending: Pending?
    /// 本机 App 自带的 Safari 扩展。进入页面和切回 Safarier 时在后台重新查找，刚装好或更新的 App 也能列出来。
    @State private var safariExtensions: [InstalledSafariExtension] = []
    /// 只采用最近一次扫描的结果，较早、较慢的扫描不能把菜单改回旧状态。
    @State private var scanGeneration = 0

    private struct Pending {
        let record: SafarierExtensionRecord
        let summary: ExtensionPermissionSummary
    }

    var body: some View {
        Section {
            ForEach(model.extensions) { record in
                HStack {
                    Toggle(isOn: binding(for: record)) {
                        Text(record.name)
                        Text(L10n.text("版本 %@", record.version))
                    }
                    Button { model.confirmation = .removeExtension(record) } label: {
                        Label("删除扩展…", systemImage: "trash").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("删除扩展…")
                }
            }
            let available = model.notInstalled(safariExtensions)
            if available.isEmpty {
                Button("安装扩展…") { chooseAndInstall() }
            } else {
                Menu("安装扩展") {
                    Section("本机的 Safari 扩展") {
                        ForEach(available) { item in
                            Button(item.title) { install(from: item.bundleURL) }
                        }
                    }
                    Button("选择扩展文件夹或 .appex…") { chooseAndInstall() }
                }
            }
        } header: {
            Text("扩展")
        } footer: {
            Text("扩展的数据和后台请求只属于这个环境。开关立即保存，下次启动环境时生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .alert(
            pending.map { L10n.text("在「%@」启用「%@」？", profile.name, $0.record.name) } ?? "",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { pending in
            Button("启用") { model.enableExtension(pending.record, for: profile, consentedTo: pending.summary) }
            Button("取消", role: .cancel) {}
        } message: { pending in
            Text(ExtensionConsentText.lines(pending.summary, ephemeral: profile.mode == .ephemeral).joined(separator: "\n"))
        }
        .task { await scanSafariExtensions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await scanSafariExtensions() }
        }
    }

    private func scanSafariExtensions() async {
        scanGeneration += 1
        let generation = scanGeneration
        let found = await Task.detached(priority: .utility) { SafariExtensionCatalog.installed() }.value
        if generation == scanGeneration { safariExtensions = found }
    }

    private func binding(for record: SafarierExtensionRecord) -> Binding<Bool> {
        Binding(
            get: { model.isExtension(record, enabledFor: profile.id) },
            set: { enabled in
                if enabled {
                    pending = Pending(record: record, summary: model.extensionPermissions(record))
                } else {
                    model.disableExtension(record, for: profile)
                }
            }
        )
    }

    private func chooseAndInstall() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("加载扩展")
        panel.message = L10n.text("选择包含 manifest.json 的扩展目录或 .appex 扩展包")
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        install(from: url)
    }

    private func install(from url: URL) {
        guard let record = model.installExtension(from: url) else { return }
        pending = Pending(record: record, summary: model.extensionPermissions(record))
    }
}

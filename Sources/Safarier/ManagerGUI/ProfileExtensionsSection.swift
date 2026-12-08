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

    private struct Pending {
        let record: SafarierExtensionRecord
        let summary: ExtensionPermissionSummary
    }

    var body: some View {
        Section {
            ForEach(model.extensions) { record in
                Toggle(isOn: binding(for: record)) {
                    Text(record.name)
                    Text(L10n.text("版本 %@", record.version))
                }
            }
            Button("安装扩展…") { install() }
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

    private func install() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("加载扩展")
        panel.message = L10n.text("选择包含 manifest.json 的扩展目录或 .appex 扩展包")
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let record = model.installExtension(from: url) else { return }
        pending = Pending(record: record, summary: model.extensionPermissions(record))
    }
}

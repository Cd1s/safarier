import AppKit
import SwiftUI
import SafarierCore

/// 环境详情页中的「扩展与油猴脚本」管理区块：支持导入、按环境启停（运行中自动热重载）、全局切换与移除。
struct ProfileExtensionsScriptsSection: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile
    /// The extension waiting for the user's answer, with the exact permissions on display: agreeing records this list.
    @State private var pending: Pending?
    /// Safari extensions included with apps on this Mac. Looked up again when the page opens and when Safarier becomes
    /// active, so an app that was just installed or updated shows up.
    @State private var safariExtensions: [InstalledSafariExtension] = []
    /// Only the latest scan counts: an earlier, slower one must not put the menu back.
    @State private var scanGeneration = 0

    private struct Pending {
        let record: SafarierExtensionRecord
        let summary: ExtensionPermissionSummary
    }

    var body: some View {
        Section {
            if model.userScripts.isEmpty {
                Text("还没有安装油猴脚本。可导入 .user.js 文件并按环境独立启停。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.userScripts) { script in
                    userScriptRow(script)
                }
            }

            if !model.extensions.isEmpty {
                ForEach(model.extensions) { ext in
                    extensionRow(ext)
                }
            }

            HStack(spacing: 10) {
                Button {
                    model.importUserScript(for: profile)
                } label: {
                    Label("导入油猴脚本…", systemImage: "doc.badge.plus")
                }
                installExtensionControl
                Spacer()
            }
        } header: {
            Text("扩展与油猴脚本")
        } footer: {
            Text("油猴脚本和扩展默认关闭，按环境分别启用；扩展启用前会列出它申请的权限，数据和后台请求只属于这个环境。运行中的环境会自动同步，刷新网页即可生效。")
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

    @ViewBuilder
    private var installExtensionControl: some View {
        let available = model.notInstalled(safariExtensions)
        if available.isEmpty {
            Button { chooseAndInstall() } label: { Label("安装扩展…", systemImage: "puzzlepiece.extension") }
        } else {
            Menu {
                Section("本机的 Safari 扩展") {
                    ForEach(available) { item in
                        Button(item.title) { install(from: item.bundleURL) }
                    }
                }
                Button("选择扩展文件夹或 .appex…") { chooseAndInstall() }
            } label: {
                Label("安装扩展", systemImage: "puzzlepiece.extension")
            }
            .fixedSize()
        }
    }

    private func scanSafariExtensions() async {
        scanGeneration += 1
        let generation = scanGeneration
        let found = await Task.detached(priority: .utility) { SafariExtensionCatalog.installed() }.value
        if generation == scanGeneration { safariExtensions = found }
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
        askToEnable(record)
    }

    private func askToEnable(_ record: SafarierExtensionRecord) {
        guard let summary = model.extensionPermissions(record) else { return }
        pending = Pending(record: record, summary: summary)
    }

    private func userScriptRow(_ script: SafarierUserScriptRecord) -> some View {
        let enabled = script.isEnabled(for: profile.id)
        let scopeTag: String = {
            if script.enabledForAllProfiles {
                return script.disabledProfileIDs.contains(profile.id) ? L10n.text("全局已排除") : L10n.text("全部环境")
            }
            return enabled ? L10n.text("当前环境") : L10n.text("未启用")
        }()
        let matchPreview = (script.matches + script.includes).prefix(2).joined(separator: ", ")

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: "\(script.name) v\(script.version)")
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(scopeTag)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(enabled ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.12))
                        .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                        .clipShape(Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
                Text(verbatim: "\(script.runAt.rawValue) · \(matchPreview.isEmpty ? "-" : matchPreview)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { script.isEnabled(for: profile.id) },
                set: { model.setUserScriptEnabled(script, enabled: $0, for: profile) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .help(enabled ? L10n.text("为当前环境停用此脚本") : L10n.text("为当前环境启用此脚本"))

            Menu {
                Button(script.enabledForAllProfiles ? L10n.text("取消全局启用") : L10n.text("设为全部环境启用")) {
                    model.setUserScriptGlobal(script, enabled: !script.enabledForAllProfiles)
                }
                Divider()
                Button(L10n.text("卸载脚本"), role: .destructive) {
                    model.removeUserScript(script)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("更多脚本操作")
        }
        .padding(.vertical, 2)
    }

    private func extensionRow(_ ext: SafarierExtensionRecord) -> some View {
        let enabled = model.isExtension(ext, enabledFor: profile.id)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: "\(ext.name) v\(ext.version)")
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(L10n.text("扩展 MV%lld", Int(ext.manifestVersion)))
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12))
                        .foregroundStyle(.secondary)
                        .clipShape(Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
                // On the list without a valid consent: imported from a backup, or the extension asks for other permissions now.
                Text(enabled ? L10n.text("当前环境已启用")
                    : ext.enabledProfileIDs.contains(profile.id) ? L10n.text("当前环境未启用，打开开关并确认权限后生效") : L10n.text("当前环境未启用"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { model.isExtension(ext, enabledFor: profile.id) },
                set: { if $0 { askToEnable(ext) } else { model.disableExtension(ext, for: profile) } }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            Button { model.confirmation = .removeExtension(ext) } label: {
                Label("删除扩展…", systemImage: "trash").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("删除扩展…")
        }
        .padding(.vertical, 2)
    }
}

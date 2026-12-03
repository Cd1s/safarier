import SwiftUI
import SafarierCore

/// 环境详情页中的「扩展与油猴脚本」管理区块：支持导入、按环境启停（运行中自动热重载）、全局切换与移除。
struct ProfileExtensionsScriptsSection: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile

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
                Button {
                    model.importExtension(for: profile)
                } label: {
                    Label("导入扩展…", systemImage: "puzzlepiece.extension")
                }
                Spacer()
            }
        } header: {
            Text("扩展与油猴脚本")
        } footer: {
            Text("油猴脚本默认关闭，仅在已启用的环境中生效；运行中的环境切换开关后会自动热重载，刷新网页即可生效。扩展变更在下次启动环境时生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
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
        let enabled = ext.enabledProfileIDs.contains(profile.id)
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
                Text(
                    (enabled ? L10n.text("当前环境已启用") : L10n.text("当前环境未启用"))
                        + (ext.allowInPrivateBrowsing ? " · " + L10n.text("允许无痕访问") : "")
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { ext.enabledProfileIDs.contains(profile.id) },
                set: { model.setExtensionEnabled(ext, enabled: $0, for: profile) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            Menu {
                Button(ext.allowInPrivateBrowsing ? L10n.text("禁止在临时无痕环境运行") : L10n.text("允许在临时无痕环境运行")) {
                    model.setExtensionPrivateBrowsing(ext, allowed: !ext.allowInPrivateBrowsing)
                }
                Divider()
                Button(L10n.text("卸载扩展"), role: .destructive) {
                    model.removeExtension(ext)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("更多扩展操作")
        }
        .padding(.vertical, 2)
    }
}

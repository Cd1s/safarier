import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierBackup
import SafarierCore

extension ManagerModel {
    static let backupFileExtension = "safarierbackup"

    func chooseBackupToImport() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("导入备份")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: Self.backupFileExtension) ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sheet = .importBackup(url)
    }

    /// Environments whose website data can be copied: it must not be in use.
    func runningNames(in ids: Set<UUID>) -> [String] {
        profiles.filter { ids.contains($0.id) && $0.mode == .persistent && runState($0.id) != .stopped }.map(\.name)
    }

    func exportBackup(to url: URL, options: BackupOptions) async throws -> Message {
        let manifest = try await BackupExporter(workspace: workspace, credentials: credentials).export(to: url, options: options, replacing: true)
        return Message(title: L10n.text("备份已保存"), detail: ([url.lastPathComponent] + manifest.notes.compactMap(\.message)).joined(separator: "\n\n"))
    }

    func importBackup(_ plan: BackupImportPlan, from archive: BackupArchive) async throws -> Message {
        let known = Set(profiles.map(\.id))
        // Also after a failure, which may have found something changed.
        defer { reload() }
        try await BackupImporter(workspace: workspace, credentials: credentials).perform(plan, from: archive)
        reload()
        if let first = profiles.first(where: { !known.contains($0.id) }) { selection = .profile(first.id) }
        return Message(title: L10n.text("导入成功"), detail: BackupText.result(plan))
    }
}

struct BackupExportView: View {
    @ObservedObject var model: ManagerModel
    @State var selected: Set<UUID>
    @Environment(\.dismiss) private var dismiss

    @State private var isEncrypted = true
    @State private var passphrase = ""
    @State private var repeated = ""
    @State private var includesPasswords = false
    @State private var includesWebsiteData = false
    @State private var errorText: String?
    @State private var task: Task<Void, Never>?

    private var problem: String? {
        if selected.isEmpty { return L10n.text("没有选择要备份的环境。") }
        guard isEncrypted else { return nil }
        if passphrase.count < BackupPassphrase.minimumLength { return L10n.text("备份密码至少要 %lld 个字符。", BackupPassphrase.minimumLength) }
        if passphrase != repeated { return L10n.text("两次输入的备份密码不一致。") }
        let running = includesWebsiteData ? model.runningNames(in: selected) : []
        return running.isEmpty ? nil : BackupError.environmentRunning(running).localizedDescription
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("要备份的环境") {
                    ForEach(model.profiles) { profile in
                        Toggle(isOn: Binding(
                            get: { selected.contains(profile.id) },
                            set: { if $0 { selected.insert(profile.id) } else { selected.remove(profile.id) } }
                        )) { Text(verbatim: profile.name) }
                    }
                    HStack {
                        Button("全选") { selected = Set(model.profiles.map(\.id)) }
                        Button("全不选") { selected = [] }
                    }
                    .buttonStyle(.link)
                }
                Section {
                    Toggle("用密码加密", isOn: $isEncrypted)
                    if isEncrypted {
                        SecureField("备份密码", text: $passphrase)
                        SecureField("再输入一次", text: $repeated)
                    }
                } footer: {
                    Text(isEncrypted
                        ? L10n.text("忘记密码后无法恢复备份，Safarier 也无法找回。")
                        : L10n.text("任何人都能读取这个文件。代理登录信息、订阅地址和节点、环境备注、浏览历史、扩展和油猴脚本都不会写进去，导入后需要重新填写。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Toggle(isOn: $includesPasswords) {
                        Text("代理密码")
                        Text("从钥匙串读取。拿到备份和备份密码的人可以使用你的代理。")
                    }
                    Toggle(isOn: $includesWebsiteData) {
                        Text("网站数据")
                        Text("Cookie、本地存储和 IndexedDB。拿到备份和备份密码的人不需要登录就能使用你的账号。备份前要关闭这些环境。")
                    }
                } header: {
                    Text("敏感内容")
                }
                .disabled(!isEncrypted)
            }
            .formStyle(.grouped)
            .disabled(task != nil)

            Divider()
            HStack(spacing: 10) {
                if let text = errorText ?? problem {
                    Text(text)
                        .font(.caption)
                        .foregroundStyle(errorText == nil ? Color.secondary : Color.red)
                        .lineLimit(3)
                }
                Spacer()
                if task != nil { ProgressView().controlSize(.small) }
                Button("取消", role: .cancel) {
                    task?.cancel()
                    if task == nil { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                Button("存储备份…") { chooseDestination() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(task != nil || problem != nil)
            }
            .padding(16)
        }
        .frame(width: 520, height: 600)
        .onChange(of: isEncrypted) {
            guard !isEncrypted else { return }
            includesPasswords = false
            includesWebsiteData = false
        }
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.title = L10n.text("存储备份")
        panel.nameFieldStringValue = "Safarier \(Date().formatted(.iso8601.year().month().day())).\(ManagerModel.backupFileExtension)"
        panel.allowedContentTypes = [UTType(filenameExtension: ManagerModel.backupFileExtension) ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let options = BackupOptions(profileIDs: Array(selected), passphrase: isEncrypted ? passphrase : nil,
                                    includesPasswords: includesPasswords, includesWebsiteData: includesWebsiteData)
        errorText = nil
        task = Task {
            defer { task = nil }
            do {
                let message = try await model.exportBackup(to: url, options: options)
                // First: a window shows no alert while it has a sheet.
                dismiss()
                model.message = message
            } catch is CancellationError {
                return
            } catch {
                errorText = DisplayText.describe(error)
            }
        }
    }
}

struct BackupImportView: View {
    @ObservedObject var model: ManagerModel
    let url: URL
    @Environment(\.dismiss) private var dismiss

    private struct Loaded {
        let archive: BackupArchive
        var plan: BackupImportPlan
    }

    @State private var passphrase = ""
    @State private var needsPassphrase = false
    @State private var loaded: Loaded?
    @State private var replacesStartPage = false
    @State private var errorText: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    LabeledContent("文件") { Text(verbatim: url.lastPathComponent) }
                    if let loaded {
                        ForEach(BackupText.summary(of: loaded.archive), id: \.self) { Text(verbatim: $0) }
                    } else if needsPassphrase {
                        SecureField("备份密码", text: $passphrase)
                            .onSubmit { open() }
                    }
                }
                if let loaded {
                    lines(L10n.text("将要新建的环境"), BackupText.environmentLines(loaded.plan))
                    lines(L10n.text("代理、订阅和其它内容"), BackupText.itemLines(loaded.plan))
                    if loaded.archive.manifest.entries.contains(where: { $0.path.hasSuffix("start-page.json") }) {
                        Toggle("用备份里的起始页设置替换现有的", isOn: $replacesStartPage)
                    }
                    lines(L10n.text("请注意"), BackupText.noteLines(loaded.plan))
                }
            }
            .formStyle(.grouped)
            .disabled(task != nil)

            Divider()
            HStack(spacing: 10) {
                if let errorText {
                    Text(errorText).font(.caption).foregroundStyle(.red).lineLimit(4)
                } else if loaded != nil {
                    Text("不会改动已有的环境。").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if task != nil { ProgressView().controlSize(.small) }
                Button("取消", role: .cancel) {
                    task?.cancel()
                    if task == nil { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                if loaded == nil {
                    Button("打开备份") { open() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(task != nil || !needsPassphrase || passphrase.isEmpty)
                } else {
                    Button("导入") { runImport() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(task != nil)
                }
            }
            .padding(16)
        }
        .frame(width: 540, height: loaded == nil ? 240 : 560)
        .onAppear {
            do {
                needsPassphrase = try BackupArchive.isEncrypted(url)
                if !needsPassphrase { open() }
            } catch {
                errorText = DisplayText.describe(error)
            }
        }
        .onChange(of: replacesStartPage) { updatePlan() }
    }

    @ViewBuilder
    private func lines(_ title: String, _ lines: [String]) -> some View {
        if !lines.isEmpty {
            Section(title) {
                ForEach(Array(lines.enumerated()), id: \.offset) { Text(verbatim: $0.element) }
            }
        }
    }

    private var importer: BackupImporter { BackupImporter(workspace: model.workspace, credentials: model.credentials) }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        errorText = nil
        task = Task {
            defer { task = nil }
            do { try await body() } catch is CancellationError {} catch { errorText = DisplayText.describe(error) }
        }
    }

    private func open() {
        let passphrase = needsPassphrase ? self.passphrase : nil
        let url = url
        run {
            let archive = try await Task.detached { try BackupArchive(url: url, passphrase: passphrase) }.value
            loaded = Loaded(archive: archive, plan: try await importer.plan(for: archive))
            self.passphrase = ""
        }
    }

    private func updatePlan() {
        guard let archive = loaded?.archive else { return }
        let replaces = replacesStartPage
        run { loaded?.plan = try await importer.plan(for: archive, replacingStartPage: replaces) }
    }

    private func runImport() {
        guard let loaded else { return }
        run {
            let message = try await model.importBackup(loaded.plan, from: loaded.archive)
            dismiss()
            model.message = message
        }
    }
}

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore
import SafarierNetwork

enum ProxyManagementError: Error, LocalizedError {
    case emptyName
    case emptyHost
    case emptyUsername
    case missingPassword
    case invalidPort
    case inUse([String])
    case usedAsUpstream([String])
    case credentialRollbackFailed
    case credentialCleanupFailed(count: Int, reason: String)

    var errorDescription: String? {
        switch self {
        case .emptyName: return L10n.text("请填写代理名称。")
        case .emptyHost: return L10n.text("请填写服务器主机名或 IP 地址。")
        case .emptyUsername: return L10n.text("开启认证后请填写用户名。")
        case .missingPassword: return L10n.text("请填写认证密码。编辑已有代理时留空可保留原密码。")
        case .invalidPort: return L10n.text("端口必须是 1–65535 之间的整数。")
        case .inUse(let names):
            return L10n.text("这些环境仍在使用此代理：%@。请先在环境中更换出站。",
                             names.joined(separator: L10n.text("、")))
        case .usedAsUpstream(let names):
            return L10n.text("这些代理仍将它用作前置：%@。请先更换前置连接。",
                             names.joined(separator: L10n.text("、")))
        case .credentialRollbackFailed: return L10n.text("配置保存失败，且原密码未能恢复。请重新设置该代理的认证密码。")
        case .credentialCleanupFailed(let count, let reason):
            return L10n.text("%@ 另外，刚写入钥匙串的 %lld 条密码未能删除，请在“钥匙串访问”中搜索 app.safarier.proxy 手动清理。", reason, count)
        }
    }
}

struct ProxyEditorView: View {
    private enum EditorMode: String, CaseIterable {
        case single
        case batch

        var title: String {
            switch self {
            case .single: return L10n.text("单条添加")
            case .batch: return L10n.text("批量导入")
            }
        }
    }

    enum UpstreamKind: String, CaseIterable {
        case proxy = "已保存代理"
        case node = "订阅节点"
        case custom = "自定义"

        /// raw value 只做标识，界面显示用本地化标题。
        var title: String {
            switch self {
            case .proxy: return L10n.text("已保存代理")
            case .node: return L10n.text("订阅节点")
            case .custom: return L10n.text("自定义")
            }
        }
    }

    @ObservedObject var model: ManagerModel
    let original: ProxySettings?
    var onSaved: ((ProxySettings) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var editorMode: EditorMode = .single
    @State private var name: String
    @State private var kind: ProxyKind
    @State private var host: String
    @State private var port: String
    @State private var authenticated: Bool
    @State private var username: String
    @State private var password = ""
    @State private var errorText: String?
    @State private var upstreamEnabled: Bool
    @State private var upstreamKind: UpstreamKind
    @State private var upstreamProxyID: UUID?
    @State private var subscriptionID: UUID?
    @State private var nodeName: String?
    @State private var customJSON: String
    @State private var showNodes = false
    @State private var showNewProxy = false
    @State private var isSaving = false
    @State private var isImportingBatch = false

    // 批量导入态
    @State private var batchText = ""
    @State private var cachedBatchLines: [BatchProxyParseLine] = []
    @State private var batchDefaultKind: ProxyKind = .socks5
    @State private var batchReportText: String?
    @State private var preserveBatchReportOnNextTextChange = false
    @State private var filePickerLifecycle = BatchFilePickerLifecycle()

    init(model: ManagerModel, original: ProxySettings?, onSaved: ((ProxySettings) -> Void)? = nil) {
        self.model = model
        self.original = original
        self.onSaved = onSaved
        _name = State(initialValue: original?.name ?? "")
        _kind = State(initialValue: original?.kind ?? .socks5)
        _host = State(initialValue: original?.host ?? "127.0.0.1")
        _port = State(initialValue: original.map { String($0.port) } ?? "1080")
        _authenticated = State(initialValue: original?.username != nil)
        _username = State(initialValue: original?.username ?? "")
        _upstreamEnabled = State(initialValue: original?.upstream != nil)
        var kind: UpstreamKind = .proxy
        var proxyID: UUID?
        var subscriptionID: UUID?
        var nodeName: String?
        var json = CustomOutbound.defaultJSON
        switch original?.upstream {
        case .proxy(let id): kind = .proxy; proxyID = id
        case .node(let id, let name): kind = .node; subscriptionID = id; nodeName = name
        case .custom(let value): kind = .custom; json = value
        case nil: break
        }
        _upstreamKind = State(initialValue: kind)
        _upstreamProxyID = State(initialValue: proxyID)
        _subscriptionID = State(initialValue: subscriptionID)
        _nodeName = State(initialValue: nodeName)
        _customJSON = State(initialValue: json)
    }

    private var supportsBatchMode: Bool { original == nil && onSaved == nil }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isBusy: Bool { isSaving || isImportingBatch }

    private var sheetHeight: CGFloat {
        if supportsBatchMode && editorMode == .batch {
            return 608
        }
        return upstreamEnabled ? (upstreamKind == .custom ? 760 : 650) : 540
    }

    static func isBatchLineReady(_ line: BatchProxyParseLine) -> Bool {
        guard let parsed = line.parsed else { return false }
        let trimmedHost = parsed.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty,
              !trimmedHost.contains(where: \.isWhitespace),
              !trimmedHost.contains("://"),
              !trimmedHost.contains("/"),
              (1...65535).contains(parsed.port) else {
            return false
        }
        if let rawUsername = parsed.username {
            let trimmedUsername = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedUsername.isEmpty, parsed.password?.isEmpty == false else {
                return false
            }
        }
        return true
    }

    static func isBatchLineMissingPassword(_ line: BatchProxyParseLine) -> Bool {
        guard let parsed = line.parsed,
              let rawUsername = parsed.username else { return false }
        let trimmedUsername = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUsername.isEmpty else { return false }
        return parsed.password?.isEmpty ?? true
    }

    /// 按提交顺序与 `result.imported` 逐条对齐，定位本次成功落盘的原始物理行号（1-based）。
    static func importedLineNumbers(
        submitted: [(lineNumber: Int, proxy: ProxySettings, password: String?)],
        imported: [ProxySettings]
    ) -> Set<Int> {
        guard !imported.isEmpty else { return [] }
        var matched: Set<Int> = []
        var importIndex = 0
        for entry in submitted where importIndex < imported.count {
            let candidateHost = entry.proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateUser = entry.proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidateUser?.isEmpty == true { continue }
            if candidateUser != nil, entry.password?.isEmpty != false { continue }

            let saved = imported[importIndex]
            guard entry.proxy.kind == saved.kind,
                  candidateHost == saved.host,
                  entry.proxy.port == saved.port,
                  candidateUser == saved.username else {
                continue
            }

            let baseName = entry.proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let expectedBaseName = baseName.isEmpty
                ? "\(DisplayText.proxyKind(entry.proxy.kind)) · \(candidateHost)"
                : baseName
            guard saved.name == expectedBaseName || saved.name.hasPrefix("\(expectedBaseName) (") else {
                continue
            }

            matched.insert(entry.lineNumber)
            importIndex += 1
        }
        return matched
    }

    /// 按与 `ProxyStringParser.parseBatch` 一致的物理行号切分，精准剔除指定行并保留注释与失败行。
    static func removingPhysicalLines(_ lineNumbers: Set<Int>, from raw: String) -> String {
        guard !lineNumbers.isEmpty else { return raw }
        var text = raw
        while text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{0085}", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let remaining = lines.enumerated().compactMap { index, line in
            lineNumbers.contains(index + 1) ? nil : line
        }
        return remaining.joined(separator: "\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            if supportsBatchMode {
                HStack {
                    Picker("", selection: $editorMode) {
                        ForEach(EditorMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(isBusy)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 10)
                Divider()
            }

            if supportsBatchMode && editorMode == .batch {
                batchImportBody
            } else {
                singleEditorBody
            }
        }
        .frame(width: 560, height: sheetHeight)
        .interactiveDismissDisabled(isBusy)
        .onAppear {
            filePickerLifecycle.isActive = true
        }
        .onDisappear {
            filePickerLifecycle.isActive = false
            filePickerLifecycle.generation &+= 1
        }
        .onChange(of: editorMode) { _, _ in
            filePickerLifecycle.generation &+= 1
        }
        .onChange(of: [name, host, port, username, password]) { errorText = nil }
        .onChange(of: subscriptionID) { nodeName = nil; errorText = nil }
        .onChange(of: upstreamEnabled) { errorText = nil }
        .onChange(of: upstreamKind) { errorText = nil }
        .onChange(of: upstreamProxyID) { errorText = nil }
        .onChange(of: nodeName) { errorText = nil }
        .onChange(of: customJSON) { errorText = nil }
        .onChange(of: batchText) { _, next in
            cachedBatchLines = ProxyStringParser.parseBatch(next)
            if preserveBatchReportOnNextTextChange {
                preserveBatchReportOnNextTextChange = false
            } else {
                batchReportText = nil
            }
        }
        .sheet(isPresented: $showNewProxy) {
            ProxyEditorView(model: model, original: nil) { saved in
                upstreamProxyID = saved.id
            }
        }
    }

    private var singleEditorBody: some View {
        VStack(spacing: 0) {
            Form {
                Section("出口代理") {
                    TextField("名称", text: $name, prompt: Text("例如：本地代理"))
                    Picker("协议", selection: $kind) {
                        Text("SOCKS5").tag(ProxyKind.socks5)
                        Text("HTTP CONNECT").tag(ProxyKind.httpConnect)
                    }
                    TextField("服务器", text: $host, prompt: Text("主机名或 IP（支持粘贴 ip:端口:用户名:密码）"))
                        .autocorrectionDisabled()
                        .onChange(of: host) { oldValue, newValue in
                            applyParsedProxyIfNeeded(oldValue: oldValue, newValue: newValue)
                        }
                    TextField("端口", text: $port)
                        .autocorrectionDisabled()
                }
                Section {
                    Toggle("用户名和密码认证", isOn: $authenticated)
                    if authenticated {
                        TextField("用户名", text: $username)
                            .autocorrectionDisabled()
                        SecureField("密码", text: $password, prompt: Text(
                            original?.username == nil ? L10n.text("请输入密码") : L10n.text("留空保留原密码")
                        ))
                    }
                } footer: {
                    Text("密码保存在 macOS 钥匙串中。保存后可供多个环境选择；已运行的环境需要重启后才会使用新设置。")
                }
                upstreamSection.disabled(onSaved != nil)
            }
            .formStyle(.grouped)
            .disabled(isSaving)
            VStack(alignment: .leading, spacing: 4) {
                Text("连接路径").font(.caption).foregroundStyle(.secondary)
                Text(connectionPath).textSelection(.enabled)
                if original != nil {
                    Text("重启环境后生效。").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()
            HStack {
                if let errorText { Text(errorText).foregroundStyle(.red).lineLimit(3) }
                Spacer()
                if isSaving { ProgressView().controlSize(.small) }
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
                Button("保存") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(isSaving || trimmedName.isEmpty || trimmedHost.isEmpty)
            }
            .padding(16)
        }
    }

    private var batchImportBody: some View {
        let parsedLines = cachedBatchLines
        let validLines = parsedLines.filter(Self.isBatchLineReady)
        let invalidCount = parsedLines.count - validLines.count
        let draftNames = validLines.compactMap { $0.parsed?.defaultDisplayName(fallbackKind: batchDefaultKind) }
        let resolvedNames = ManagerModel.resolveBatchProxyNames(
            draftNames: draftNames,
            existingNames: model.proxies.map(\.name)
        )
        let previewNameByLineID = Dictionary(uniqueKeysWithValues: zip(validLines.map(\.id), resolvedNames))

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("未标明协议时默认", selection: $batchDefaultKind) {
                        Text("SOCKS5").tag(ProxyKind.socks5)
                        Text("HTTP CONNECT").tag(ProxyKind.httpConnect)
                    }
                    .disabled(isBusy)

                    HStack(spacing: 8) {
                        Button {
                            chooseBatchFile()
                        } label: {
                            Label("选择文件…", systemImage: "doc.text")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(isBusy)

                        Button {
                            if let raw = NSPasteboard.general.string(forType: .string) {
                                batchText = raw
                                batchReportText = nil
                            }
                        } label: {
                            Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(isBusy)

                        Spacer(minLength: 8)

                        if !batchText.isEmpty {
                            Button("清空") {
                                batchText = ""
                                batchReportText = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)
                            .disabled(isBusy)
                        }
                    }
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $batchText)
                        .font(.system(.callout, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                        .frame(height: 146)
                        .disabled(isBusy)

                    if batchText.isEmpty {
                        Text("每行一条代理，支持：\nsocks5://user:pass@198.51.100.10:1080#US-1\n192.0.2.10:8080:alice:secret\nhttp://203.0.113.2:3128")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .allowsHitTesting(false)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("解析预览")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !parsedLines.isEmpty {
                            Text(L10n.text("有效 %lld 条", validLines.count))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.14)))
                                .fixedSize()
                            if invalidCount > 0 {
                                Text(L10n.text("无法识别 %lld 行", invalidCount))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.red.opacity(0.14)))
                                    .fixedSize()
                            }
                        }
                    }

                    if parsedLines.isEmpty {
                        Text("粘贴或输入多行代理后，这里会实时显示解析结果与重名自动编号预览。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, minHeight: 150, alignment: .center)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(parsedLines) { line in
                                    if let parsed = line.parsed, Self.isBatchLineReady(line) {
                                        let effectiveKind = parsed.kind ?? batchDefaultKind
                                        let resolvedDisplayName = previewNameByLineID[line.id]
                                            ?? parsed.defaultDisplayName(fallbackKind: batchDefaultKind)
                                        HStack(spacing: 8) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(.green)
                                                .font(.caption)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(resolvedDisplayName)
                                                    .font(.callout.weight(.medium))
                                                    .lineLimit(1)
                                                Text(verbatim: "\(DisplayText.proxyKind(effectiveKind)) · \(parsed.host):\(parsed.port)")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .monospacedDigit()
                                            }
                                            Spacer()
                                            if parsed.username != nil {
                                                Text("含认证")
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Capsule().fill(Color(nsColor: .controlBackgroundColor)))
                                                    .fixedSize()
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                                    } else {
                                        let failureMessage = Self.isBatchLineMissingPassword(line)
                                            ? L10n.text("第 %lld 行缺少认证密码：%@", line.lineNumber, line.rawLine)
                                            : L10n.text("第 %lld 行无法识别：%@", line.lineNumber, line.rawLine)
                                        HStack(spacing: 8) {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .foregroundStyle(.red)
                                                .font(.caption)
                                            Text(failureMessage)
                                                .font(.caption)
                                                .foregroundStyle(.red)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.08)))
                                    }
                                }
                            }
                            .padding(8)
                        }
                        .frame(height: 164)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                    }
                }

                if let batchReportText {
                    Text(batchReportText)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)

            Spacer(minLength: 0)
            Divider()
            HStack(spacing: 10) {
                Text("无认证代理不会访问钥匙串；同名项会自动追加序号。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy)
                Button(L10n.text("导入 %lld 条代理", validLines.count)) {
                    importBatch(validLines)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(validLines.isEmpty || isBusy)
            }
            .padding(16)
        }
    }

    private func chooseBatchFile() {
        guard !isBusy else { return }
        let lifecycle = filePickerLifecycle
        let expectedGeneration = lifecycle.generation
        let message = L10n.text("选择包含代理列表的文本文件（最大 %lld MB）", ManagerModel.maxImportFileBytes / (1024 * 1024))
        BatchProxyFilePicker.present(message: message) { url in
            guard lifecycle.isActive,
                  lifecycle.generation == expectedGeneration,
                  editorMode == .batch,
                  !isBusy else {
                return
            }
            loadBatchFile(at: url)
        }
    }

    private func loadBatchFile(at url: URL) {
        do {
            try ManagerModel.validateImportFileSize(at: url)
            let data = try Data(contentsOf: url)
            guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
                batchReportText = L10n.text("无法将所选文件解析为文本，请使用 UTF-8 编码的文本文件。")
                return
            }
            batchText = content
            batchReportText = nil
        } catch {
            batchReportText = DisplayText.describe(error)
        }
    }

    private func importBatch(_ validLines: [BatchProxyParseLine]) {
        guard !isBusy else { return }
        isImportingBatch = true
        let submitted: [(lineNumber: Int, proxy: ProxySettings, password: String?)] = validLines.compactMap { line in
            guard let parsed = line.parsed else { return nil }
            let effectiveKind = parsed.kind ?? batchDefaultKind
            let proxy = ProxySettings(
                name: parsed.defaultDisplayName(fallbackKind: batchDefaultKind),
                kind: effectiveKind,
                host: parsed.host,
                port: parsed.port,
                username: parsed.username
            )
            return (lineNumber: line.lineNumber, proxy: proxy, password: parsed.password)
        }
        let result = model.importProxiesBatch(
            submitted.map { (proxy: $0.proxy, password: $0.password) },
            selectFirstImported: true
        )
        if result.skipped.isEmpty {
            dismiss()
        } else {
            isImportingBatch = false
            if !result.imported.isEmpty {
                let importedLines = Self.importedLineNumbers(submitted: submitted, imported: result.imported)
                let updatedText = Self.removingPhysicalLines(importedLines, from: batchText)
                if updatedText != batchText {
                    preserveBatchReportOnNextTextChange = true
                    batchText = updatedText
                    cachedBatchLines = ProxyStringParser.parseBatch(updatedText)
                }
            }
            let details = result.skipped.prefix(3)
                .map { L10n.text("%@：%@", $0.name, $0.reason) }
                .joined(separator: L10n.text("；"))
            batchReportText = L10n.text("已导入 %lld 条，跳过 %lld 条（%@）。",
                                        result.imported.count,
                                        result.skipped.count,
                                        details)
        }
    }

    private var availableProxies: [ProxySettings] {
        model.proxies.filter { $0.id != original?.id && $0.upstream == nil }
    }

    private var selectedSubscription: Subscription? { subscriptionID.flatMap(model.subscription) }

    private var connectionPath: String {
        let exit = trimmedName.isEmpty ? L10n.text("当前出口代理") : trimmedName
        guard upstreamEnabled else { return L10n.text("本机 → %@ → 网站", exit) }
        let entry: String
        switch upstreamKind {
        case .proxy: entry = upstreamProxyID.flatMap(model.proxy)?.name ?? L10n.text("选择前置代理")
        case .node: entry = nodeName ?? L10n.text("选择前置节点")
        case .custom: entry = L10n.text("自定义前置")
        }
        return L10n.text("本机 → %@ → %@ → 网站", entry, exit)
    }

    /// 已被其它代理用作前置时不能再加前置（只支持两跳），保存前就禁用选择。
    private var downstreamExits: [ProxySettings] {
        original.map(model.proxies(using:)) ?? []
    }

    private var upstreamSection: some View {
        Section {
            Toggle("前置连接", isOn: $upstreamEnabled)
                .disabled(!downstreamExits.isEmpty && !upstreamEnabled)
            if !downstreamExits.isEmpty {
                Text(L10n.text("此代理已被「%@」用作前置，不能再添加前置。",
                               downstreamExits.map(\.name).joined(separator: L10n.text("、"))))
                    .foregroundStyle(.secondary)
            }
            if upstreamEnabled {
                Picker("来源", selection: $upstreamKind) {
                    ForEach(UpstreamKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                upstreamOptions
            }
        } footer: {
            if upstreamEnabled {
                Text("先连接前置，再连接当前代理。")
            }
        }
    }

    @ViewBuilder
    private var upstreamOptions: some View {
        switch upstreamKind {
        case .proxy:
            Picker("前置代理", selection: $upstreamProxyID) {
                Text("选择代理").tag(UUID?.none)
                ForEach(availableProxies) { proxy in
                    Text(proxy.name).tag(UUID?.some(proxy.id))
                }
                if let id = upstreamProxyID, !availableProxies.contains(where: { $0.id == id }) {
                    Text("前置代理已删除或不可用").tag(UUID?.some(id))
                }
            }
            Button("新增代理…") { showNewProxy = true }
            if let entry = upstreamProxyID.flatMap(model.proxy) {
                HStack {
                    ProxyLatencyView(state: model.proxyTests[entry.id])
                    if model.proxyTests[entry.id] == .running {
                        Button("取消测试") { model.cancelProxyTest(entry.id) }
                    } else {
                        Button("测试前置延迟") { model.testProxy(entry) }
                    }
                }
            }
        case .node:
            Picker("订阅", selection: $subscriptionID) {
                Text("选择订阅").tag(UUID?.none)
                ForEach(model.subscriptions) { Text($0.name).tag(UUID?.some($0.id)) }
                if let id = subscriptionID, model.subscription(id) == nil {
                    Text("订阅已删除").tag(UUID?.some(id))
                }
            }
            LabeledContent("前置节点") {
                Button {
                    showNodes = true
                } label: {
                    Text(nodeName ?? L10n.text("选择节点…")).lineLimit(1)
                }
                .disabled(selectedSubscription == nil)
                .popover(isPresented: $showNodes) {
                    NodePickerView(model: model, subscriptionID: subscriptionID, nodes: selectedSubscription?.nodes ?? [], selection: nodeName) { name in
                        nodeName = name
                        showNodes = false
                    }
                }
            }
            if let subscriptionID, let node = selectedSubscription?.nodes.first(where: { $0.name == nodeName }) {
                HStack {
                    ProxyLatencyView(state: model.nodeTestState(subscriptionID: subscriptionID, node: node))
                    Button("测试前置延迟") { model.testNodes([node], subscriptionID: subscriptionID) }
                        .disabled(model.nodeTestState(subscriptionID: subscriptionID, node: node) == .running
                                  || model.nodeTestState(subscriptionID: subscriptionID, node: node) == .queued)
                }
            }
            if let nodeName, selectedSubscription?.nodes.contains(where: { $0.name == nodeName }) != true {
                Text("此节点已不在订阅中，请重新选择。").foregroundStyle(.orange)
            }
        case .custom:
            CustomOutboundJSONEditor(json: $customJSON)
        }
    }

    private func applyParsedProxyIfNeeded(oldValue: String, newValue: String) {
        guard let parsed = ProxyStringParser.parseForAutoFill(oldValue: oldValue, newValue: newValue) else { return }
        if host != parsed.host {
            host = parsed.host
        }
        port = String(parsed.port)
        let effectiveKind = parsed.kind ?? kind
        if let parsedKind = parsed.kind {
            kind = parsedKind
        }
        if trimmedName.isEmpty {
            name = parsed.defaultDisplayName(fallbackKind: effectiveKind)
        }
        if let parsedUser = parsed.username {
            authenticated = true
            username = parsedUser
            if let parsedPassword = parsed.password {
                password = parsedPassword
            }
        }
    }

    private func save() {
        do {
            guard let port = Int(port), (1...65535).contains(port) else { throw ProxyManagementError.invalidPort }
            var proxy = original ?? ProxySettings(name: name, kind: kind, host: host, port: port)
            proxy.name = name
            proxy.kind = kind
            proxy.host = host
            proxy.port = port
            proxy.username = authenticated ? username : nil
            if !upstreamEnabled {
                proxy.upstream = nil
            } else {
                switch upstreamKind {
                case .proxy:
                    guard let id = upstreamProxyID else { throw ProxyChainError.missingProxy }
                    proxy.upstream = .proxy(id)
                case .node:
                    guard let id = subscriptionID else { throw ProxyChainError.missingSubscription }
                    guard let nodeName else { throw ProxyChainError.missingNode }
                    proxy.upstream = .node(subscriptionID: id, name: nodeName)
                case .custom: proxy.upstream = .custom(customJSON)
                }
            }
            let draft = proxy
            let password = password.isEmpty ? nil : password
            isSaving = true
            Task { @MainActor in
                defer { isSaving = false }
                do {
                    try await model.saveProxyValidated(draft, password: password, isNew: original == nil)
                    onSaved?(model.proxy(draft.id) ?? draft)
                    dismiss()
                } catch { errorText = DisplayText.describe(error) }
            }
        } catch { errorText = DisplayText.describe(error) }
    }
}

struct ProxyDetailView: View {
    @ObservedObject var model: ManagerModel
    let proxy: ProxySettings

    var body: some View {
        Form {
            Section {
                HStack {
                    Label(proxy.name, systemImage: "network").font(.title2.weight(.semibold))
                    Spacer()
                    Button("编辑…") { model.sheet = .editProxy(proxy) }
                    Button("删除…", role: .destructive) { model.confirmation = .deleteProxy(proxy) }
                        .disabled(!model.profiles(using: proxy).isEmpty || !model.proxies(using: proxy).isEmpty)
                }
                LabeledContent("协议", value: DisplayText.proxyKind(proxy.kind))
                LabeledContent("服务器", value: proxy.host)
                LabeledContent("端口", value: String(proxy.port))
                LabeledContent("认证", value: proxy.username.map { L10n.text("用户名：%@ · 密码保存在钥匙串", $0) } ?? L10n.text("无认证"))
                if proxy.upstream != nil {
                    LabeledContent("连接路径", value: model.connectionPath(proxy))
                }
            } footer: {
                Text(proxy.upstream == nil
                     ? L10n.text("无前置时由 WebKit 直接连接。修改在关联环境下次启动时生效。")
                     : L10n.text("通过前置连接当前出口，任一跳失败都会阻止访问。修改在关联环境下次启动时生效。"))
            }
            Section {
                HStack {
                    Text("连通性")
                    Spacer()
                    if model.proxyTests[proxy.id] == .running {
                        ProgressView().controlSize(.small)
                        Button("取消测试") { model.cancelProxyTest(proxy.id) }
                    } else {
                        Button("测试连接") { model.testProxy(proxy) }
                    }
                }
                switch model.proxyTests[proxy.id] {
                case .queued, .running:
                    Text(proxy.upstream == nil
                         ? L10n.text("正在通过此代理请求 HTTPS…")
                         : L10n.text("正在通过完整两跳链路请求 HTTPS…")).foregroundStyle(.secondary)
                case .success(let result):
                    Label("HTTPS 连接成功", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    LabeledContent("出口 IP", value: result.exitIP)
                    LabeledContent("请求耗时", value: L10n.text("%lld ms", Int(result.duration * 1000)))
                    LabeledContent("测试时间", value: result.testedAt.formatted(date: .omitted, time: .standard))
                case .failure(let message):
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                case nil:
                    Text("尚未测试").foregroundStyle(.secondary)
                }
            } footer: {
                Text(L10n.text("通过所选代理访问 Cloudflare HTTPS，最多等待 %lld 秒，不回退直连。结果仅代表此测试站点，不修改代理配置。", Int(ProxyConnectionTester.timeout)))
            }
            Section("使用此代理的环境") {
                if model.profiles(using: proxy).isEmpty {
                    Text("尚未关联环境。在新建或编辑环境的「独立代理」中选择此代理。")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.profiles(using: proxy)) { profile in
                    Button(profile.name) { model.selection = .profile(profile.id) }
                }
            }
            if !model.proxies(using: proxy).isEmpty {
                Section("将此代理用作前置的代理") {
                    ForEach(model.proxies(using: proxy)) { exit in
                        Button(exit.name) { model.selection = .proxy(exit.id) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(proxy.name)
    }
}

struct ProxyRow: View {
    let proxy: ProxySettings
    var testState: ManagerModel.ProxyTestState? = nil
    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(proxy.name).fontWeight(.medium)
                Text(verbatim: "\(DisplayText.proxyKind(proxy.kind)) · \(proxy.host):\(proxy.port)")
                    .font(.caption).foregroundStyle(.secondary)
                if proxy.upstream != nil { Text("已配置前置连接").font(.caption).foregroundStyle(.secondary) }
                if testState != nil { ProxyLatencyView(state: testState).font(.caption) }
            }.lineLimit(1)
        } icon: { Image(systemName: "network").foregroundStyle(.blue) }
    }
}

@MainActor
private final class BatchFilePickerLifecycle {
    var isActive = true
    var generation: UInt64 = 0

    nonisolated init() {}
}

@MainActor
private enum BatchProxyFilePicker {
    private static var isPresenting = false

    static var allowedContentTypes: [UTType] {
        var types: [UTType] = [.plainText, .text, .json]
        for ext in ["yaml", "yml", "conf"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    static func present(message: String, onSelect: @escaping @MainActor (URL) -> Void) {
        guard !isPresenting else { return }
        isPresenting = true

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = allowedContentTypes
        panel.message = message

        let deliver: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            defer { isPresenting = false }
            guard response == .OK, let url = panel.url else { return }
            onSelect(url)
        }

        let targetWindow: NSWindow? = {
            if let key = NSApp.keyWindow, key.attachedSheet == nil {
                return key
            }
            if let main = NSApp.mainWindow, main.attachedSheet == nil {
                return main
            }
            return nil
        }()

        if let targetWindow {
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

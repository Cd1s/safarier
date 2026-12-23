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
    case passwordForChangedLogin
    case invalidPort
    case inUse([String])
    case usedAsUpstream([String])
    case credentialRollbackFailed
    /// `keys` are the account names of the items that are still in the keychain.
    case credentialCleanupFailed(keys: [String], reason: String)

    var errorDescription: String? {
        switch self {
        case .emptyName: return L10n.text("请填写代理名称。")
        case .emptyHost: return L10n.text("请填写服务器主机名或 IP 地址。")
        case .emptyUsername: return L10n.text("开启认证后请填写用户名。")
        case .missingPassword: return L10n.text("请填写认证密码。编辑已有代理时留空可保留原密码。")
        case .passwordForChangedLogin: return L10n.text("服务器或用户名已更换，请重新填写密码。")
        case .invalidPort: return L10n.text("端口必须是 1–65535 之间的整数。")
        case .inUse(let names):
            return L10n.text("这些环境仍在使用此代理：%@。请先在环境中更换出站。",
                             names.joined(separator: L10n.text("、")))
        case .usedAsUpstream(let names):
            return L10n.text("这些代理仍将它用作前置：%@。请先更换前置连接。",
                             names.joined(separator: L10n.text("、")))
        case .credentialRollbackFailed: return L10n.text("配置保存失败，且原密码未能恢复。请重新设置该代理的认证密码。")
        case .credentialCleanupFailed(let keys, let reason):
            return reason + " " + Self.remainingCredentials(keys)
        }
    }
}

extension ProxyManagementError {
    /// Tells the user which keychain items an import could not remove again.
    static func remainingCredentials(_ keys: [String]) -> String {
        let accounts = keys.prefix(5).joined(separator: L10n.text("、")) + (keys.count > 5 ? "…" : "")
        return L10n.text("刚写入钥匙串的 %lld 条密码未能删除。请在“钥匙串访问”中搜索 app.safarier.proxy，删除这些账户：%@", keys.count, accounts)
    }
}

/// The login fields of the proxy form. A login belongs to the server it was entered for.
struct ProxyFormLogin: Equatable {
    var isOn: Bool
    var username: String
    var password = ""
    /// The saved password belongs to another server or user, so an empty field may no longer stand for it.
    private(set) var needsNewPassword = false
    /// What the last filled-in line removed, for the note in the form.
    private(set) var cleared: Cleared?

    private let hasSavedPassword: Bool

    enum Cleared { case login, password }

    init(username: String?) {
        hasSavedPassword = username != nil
        isOn = username != nil
        self.username = username ?? ""
    }

    /// Takes over a complete proxy line. `previousHost` is the server the fields belong to, nil when there is none yet.
    mutating func fill(from parsed: ParsedProxyString, previousHost: String?) {
        cleared = nil
        let hadLogin = isOn && !username.isEmpty
        let isOtherHost = previousHost.map { Self.normalize($0) != Self.normalize(parsed.host) } ?? false
        guard let newUsername = parsed.username else {
            guard isOtherHost else { return }
            if hadLogin || !password.isEmpty { cleared = .login }
            (isOn, username, password, needsNewPassword) = (false, "", "", true)
            return
        }
        let isOtherUser = username != newUsername
        isOn = true
        username = newUsername
        if isOtherHost || isOtherUser { needsNewPassword = true }
        if let newPassword = parsed.password, !newPassword.isEmpty {
            password = newPassword
        } else if isOtherHost || isOtherUser {
            if hadLogin || !password.isEmpty { cleared = .password }
            password = ""
        }
    }

    /// nil keeps the saved password.
    func passwordToSave() throws -> String? {
        guard isOn, password.isEmpty else { return isOn ? password : nil }
        if hasSavedPassword, needsNewPassword { throw ProxyManagementError.passwordForChangedLogin }
        return nil
    }

    private static func normalize(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).withoutIPv6Brackets.lowercased()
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
    @State private var login: ProxyFormLogin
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
    @StateObject private var batch = BatchProxyImportSession()
    @State private var filePickerLifecycle = BatchFilePickerLifecycle()

    init(model: ManagerModel, original: ProxySettings?, onSaved: ((ProxySettings) -> Void)? = nil) {
        self.model = model
        self.original = original
        self.onSaved = onSaved
        _name = State(initialValue: original?.name ?? "")
        _kind = State(initialValue: original?.kind ?? .socks5)
        _host = State(initialValue: original?.host ?? "127.0.0.1")
        _port = State(initialValue: original.map { String($0.port) } ?? "1080")
        _login = State(initialValue: ProxyFormLogin(username: original?.username))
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

    var body: some View {
        VStack(spacing: 0) {
            if supportsBatchMode {
                HStack {
                    Picker("添加方式", selection: $editorMode) {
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
            batch.cancelLoading()
        }
        .onChange(of: editorMode) { _, _ in
            filePickerLifecycle.generation &+= 1
            batch.cancelLoading()
        }
        .onChange(of: [name, host, port, login.username, login.password]) { errorText = nil }
        .onChange(of: subscriptionID) { nodeName = nil; errorText = nil }
        .onChange(of: upstreamEnabled) { errorText = nil }
        .onChange(of: upstreamKind) { errorText = nil }
        .onChange(of: upstreamProxyID) { errorText = nil }
        .onChange(of: nodeName) { errorText = nil }
        .onChange(of: customJSON) { errorText = nil }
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
                    Toggle("用户名和密码认证", isOn: $login.isOn)
                    if let cleared = login.cleared, login.password.isEmpty {
                        Text(cleared == .login
                             ? L10n.text("服务器已更换，原来的用户名和密码已清除。")
                             : L10n.text("服务器或用户名已更换，请重新填写密码。"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if login.isOn {
                        TextField("用户名", text: $login.username)
                            .autocorrectionDisabled()
                        SecureField("密码", text: $login.password, prompt: Text(
                            original?.username == nil || login.needsNewPassword ? L10n.text("请输入密码") : L10n.text("留空保留原密码")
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
        let rows = batch.rows(existingNames: model.proxies.map(\.name))
        let readyCount = rows.filter { if case .ready = $0.state { return true } else { return false } }.count
        let rejectedCount = rows.filter { if case .rejected = $0.state { return true } else { return false } }.count
        let isWorking = batch.isLoadingFile || batch.isParsing

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Picker("未标明协议时默认", selection: $batch.defaultKind) {
                    Text("SOCKS5").tag(ProxyKind.socks5)
                    Text("HTTP CONNECT").tag(ProxyKind.httpConnect)
                }
                .disabled(isBusy)

                HStack(spacing: 8) {
                    Button { chooseBatchFile() } label: { Label("选择文件…", systemImage: "doc.text") }
                        .fixedSize()
                        .disabled(isBusy || batch.isLoadingFile)
                    Button {
                        if let raw = NSPasteboard.general.string(forType: .string) { batch.setText(raw) }
                    } label: {
                        Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                    }
                    .fixedSize()
                    .disabled(isBusy || batch.isLoadingFile)
                    if isWorking {
                        ProgressView().controlSize(.small).accessibilityLabel(Text("正在读取代理列表"))
                    }
                    if batch.isLoadingFile {
                        Button("停止读取") { batch.cancelLoading() }.fixedSize()
                    }
                    Spacer(minLength: 8)
                    if !batch.text.isEmpty {
                        Button("清空") { batch.setText("") }
                            .fixedSize()
                            .disabled(isBusy || batch.isLoadingFile)
                    }
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .controlSize(.small)

                ZStack(alignment: .topLeading) {
                    TextEditor(text: Binding(get: { batch.text }, set: { batch.setText($0) }))
                        .font(.system(.callout, design: .monospaced))
                        .autocorrectionDisabled()
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                        .frame(height: 146)
                        .disabled(isBusy || batch.isLoadingFile)
                        .accessibilityLabel(Text("代理列表，每行一条"))

                    if batch.text.isEmpty {
                        Text("每行一条代理，支持：\nsocks5://user:pass@198.51.100.10:1080#US-1\n192.0.2.10:8080:alice:secret\n192.0.2.11, 8080, alice, secret, US-2\nhttp://203.0.113.2:3128")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }

                HStack(spacing: 8) {
                    Text("解析预览")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !rows.isEmpty {
                        batchBadge(L10n.text("有效 %lld 条", readyCount), color: .green)
                        if rejectedCount > 0 { batchBadge(L10n.text("无法识别 %lld 行", rejectedCount), color: .red) }
                    }
                }

                if rows.isEmpty {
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
                            ForEach(rows) { BatchProxyRowView(row: $0) }
                        }
                        .padding(8)
                    }
                    .frame(height: 164)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                }

                if let report = batch.report {
                    Text(report)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(3)
                        .help(report)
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
                if isImportingBatch { ProgressView().controlSize(.small) }
                // Stays enabled while a file loads: closing the sheet drops the load.
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
                    .disabled(isBusy)
                // Return has to stay a line break in the text above, so importing takes Command-Return.
                Button(L10n.text("导入 %lld 条代理", readyCount)) { importBatch() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .help("按 ⌘↩ 导入")
                    .disabled(readyCount == 0 || isBusy || isWorking)
            }
            .padding(16)
        }
    }

    private func batchBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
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
            batch.load(url)
        }
    }

    private func importBatch() {
        guard !isBusy else { return }
        isImportingBatch = true
        Task { @MainActor in
            // Lets the progress indicator appear before the Keychain writes occupy the main thread.
            await Task.yield()
            let isFinished = batch.importAll(into: model)
            isImportingBatch = false
            if isFinished { dismiss() }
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
        // An emptied field does not make the login belong to nobody.
        let previousHost = oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? original?.host : oldValue
        fill(from: parsed, previousHost: previousHost)
    }

    private func fill(from parsed: ParsedProxyString, previousHost: String?) {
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
        login.fill(from: parsed, previousHost: previousHost)
    }

    private func save() {
        // Typing never fills in the other fields, so a complete proxy may still be in the host field.
        if let parsed = ProxyStringParser.parse(host) {
            fill(from: parsed, previousHost: original?.host)
            // Show what was removed before anything is saved.
            if login.cleared != nil { return }
        }
        do {
            guard let port = Int(port), (1...65535).contains(port) else { throw ProxyManagementError.invalidPort }
            var proxy = original ?? ProxySettings(name: name, kind: kind, host: host, port: port)
            proxy.name = name
            proxy.kind = kind
            proxy.host = host
            proxy.port = port
            proxy.username = login.isOn ? login.username : nil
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
            let password = try login.passwordToSave()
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

private struct BatchProxyRowView: View {
    let row: BatchProxyImportSession.Row

    var body: some View {
        HStack(spacing: 8) {
            content
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(background))
        .accessibilityElement(children: .combine)
    }

    private var background: Color {
        if case .rejected = row.state { return .red.opacity(0.08) }
        return Color(nsColor: .textBackgroundColor)
    }

    @ViewBuilder
    private var content: some View {
        switch row.state {
        case .ready(let name, let detail, let hasLogin):
            icon("checkmark.circle.fill", .green)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.callout.weight(.medium)).lineLimit(1)
                Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            Spacer()
            if hasLogin {
                Text("含认证")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color(nsColor: .controlBackgroundColor)))
                    .fixedSize()
            }
        case .duplicate(let line):
            icon("equal.circle", .secondary)
            Text(L10n.text("第 %lld 行：与第 %lld 行重复，不会导入。", row.id, line)).font(.caption).foregroundStyle(.secondary)
        case .rejected(let failure):
            icon("exclamationmark.triangle.fill", .red)
            Text(L10n.text("第 %lld 行：%@", row.id, DisplayText.proxyParseFailure(failure)))
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The text next to it says the same.
    private func icon(_ name: String, _ color: Color) -> some View {
        Image(systemName: name).foregroundStyle(color).font(.caption).accessibilityHidden(true)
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

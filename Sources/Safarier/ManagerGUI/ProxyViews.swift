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
    case invalidReplacementProxy
    case invalidMigrationTarget
    case subscriptionRefreshing
    case credentialRollbackFailed
    case credentialCleanupFailed(count: Int, reason: String)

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
        case .invalidReplacementProxy:
            return L10n.text("请选择一个有效的替代代理。")
        case .invalidMigrationTarget:
            return L10n.text("所选迁移目标不可用或没有可运行节点，请重新选择。")
        case .subscriptionRefreshing:
            return L10n.text("该订阅正在刷新节点，请等待刷新完成后再操作。")
        case .credentialRollbackFailed: return L10n.text("配置保存失败，且原密码未能恢复。请重新设置该代理的认证密码。")
        case .credentialCleanupFailed(let count, let reason):
            return reason + " " + L10n.text("此外，本次临时写入的 %lld 条凭据未能自动清理；已有代理不受影响，请勿手动删除整个钥匙串条目。", count)
        }
    }

    /// 并发跳过项的临时凭据清理失败时的安全提示（严禁引导删除聚合钥匙串条目）。
    static func unusedCredentialsCleanupWarning(count: Int) -> String {
        L10n.text("另外，%lld 条已跳过代理的临时凭据未能自动清理；已有代理不受影响，请勿手动删除整个钥匙串条目。", count)
    }
}

/// 代理表单登录态：凭据只属于录入时的服务器，更换服务器或用户名后禁止静默沿用已保存或已填写的密码。
struct ProxyFormLogin: Equatable {
    var isOn: Bool
    var username: String
    var password = ""
    /// 已保存的密码属于旧服务器或旧用户名，留空时不得继续代表原密码。
    private(set) var needsNewPassword = false
    /// 最近一次自动填充或切换服务器清除了哪些旧凭据，用于在表单内提示用户。
    private(set) var cleared: Cleared?
    /// 当前表单凭据（已保存或已填写密码）所归属的规范化服务器地址。
    private(set) var ownerHost: String?

    let originalHost: String?
    let originalUsername: String?
    private let hasSavedPassword: Bool

    enum Cleared { case login, password }

    init(host: String? = nil, username: String?) {
        let normalizedHost = host.flatMap(Self.normalizedNonEmptyHost)
        let normalizedUser = username.flatMap(Self.normalizedNonEmptyUsername)
        originalHost = normalizedHost
        originalUsername = normalizedUser
        hasSavedPassword = normalizedUser != nil
        isOn = normalizedUser != nil
        self.username = username ?? ""
        ownerHost = normalizedUser != nil ? normalizedHost : nil
    }

    /// 接管解析出的完整代理条目；`previousHost` 为兜底参照服务器，优先使用已追踪的 `ownerHost`。
    mutating func fill(from parsed: ParsedProxyString, previousHost: String? = nil) {
        cleared = nil
        let hadLogin = isOn && !username.isEmpty
        let normalizedParsedHost = Self.normalizeHost(parsed.host)
        let referenceHost = ownerHost
            ?? previousHost.flatMap(Self.normalizedNonEmptyHost)
            ?? (hasSavedPassword ? originalHost : nil)
        let isOtherHost = referenceHost.map { $0 != normalizedParsedHost } ?? false
        if hasSavedPassword, let originalHost, normalizedParsedHost != originalHost {
            needsNewPassword = true
        }
        guard let newUsername = parsed.username else {
            guard isOtherHost else { return }
            if hadLogin || !password.isEmpty { cleared = .login }
            (isOn, username, password, needsNewPassword, ownerHost) = (false, "", "", true, nil)
            return
        }
        let isOtherUser = Self.normalizeUsername(username) != Self.normalizeUsername(newUsername)
        if hasSavedPassword, let originalUsername, Self.normalizeUsername(newUsername) != originalUsername {
            needsNewPassword = true
        }
        isOn = true
        username = newUsername
        if isOtherHost || isOtherUser { needsNewPassword = true }
        if let newPassword = parsed.password, !newPassword.isEmpty {
            password = newPassword
            ownerHost = normalizedParsedHost
        } else if isOtherHost || isOtherUser {
            if hadLogin || !password.isEmpty { cleared = .password }
            password = ""
            ownerHost = nil
        } else if !password.isEmpty || (hasSavedPassword && !needsNewPassword) {
            ownerHost = normalizedParsedHost
        }
    }

    /// 手动修改服务器地址或粘贴纯域名时校验凭据归属，跨主机立即清空已有密码并禁止静默沿用旧密码。
    mutating func hostDidChange(to newHost: String) {
        guard let normalized = Self.normalizedNonEmptyHost(newHost) else { return }
        if hasSavedPassword, let originalHost, normalized != originalHost {
            needsNewPassword = true
        }
        if let ownerHost, normalized != ownerHost {
            if hasSavedPassword { needsNewPassword = true }
            if !password.isEmpty {
                password = ""
                cleared = .password
                self.ownerHost = nil
            } else if hasSavedPassword && isOn {
                cleared = .password
                self.ownerHost = nil
            } else if !isOn {
                self.ownerHost = nil
            }
        } else if !password.isEmpty {
            self.ownerHost = normalized
        }
    }

    /// 手动修改用户名时与原记录比对；若偏离原用户名则禁止留空复用旧钥匙串密码。
    mutating func usernameDidChange(to newUsername: String) {
        if hasSavedPassword, let originalUsername, Self.normalizeUsername(newUsername) != originalUsername {
            needsNewPassword = true
        }
    }

    /// 密码输入变化时同步追踪当前凭据归属主机。
    mutating func passwordDidChange(forHost currentHost: String) {
        if !password.isEmpty {
            ownerHost = Self.normalizedNonEmptyHost(currentHost)
            cleared = nil
        } else if !hasSavedPassword || needsNewPassword {
            ownerHost = nil
        } else {
            ownerHost = originalHost
        }
    }

    /// 当前是否必须重新填写密码（用于界面提示与底层 `allowExistingPassword` 判定）。
    func requiresNewPassword(forHost currentHost: String) -> Bool {
        guard hasSavedPassword else { return true }
        if needsNewPassword { return true }
        if let originalHost, Self.normalizeHost(currentHost) != originalHost {
            return true
        }
        if let originalUsername, Self.normalizeUsername(username) != originalUsername {
            return true
        }
        return false
    }

    /// 返回应保存的密码；返回 `nil` 表示留空保留原密码（或未开启认证）。
    func passwordToSave(forHost currentHost: String? = nil) throws -> String? {
        guard isOn else { return nil }
        let normalizedCurrentHost = currentHost.flatMap(Self.normalizedNonEmptyHost)
        if password.isEmpty {
            let hostChanged = normalizedCurrentHost.flatMap { current in
                originalHost.map { current != $0 }
            } ?? false
            let userChanged = originalUsername.map { Self.normalizeUsername(username) != $0 } ?? false
            if hasSavedPassword && (needsNewPassword || hostChanged || userChanged) {
                throw ProxyManagementError.passwordForChangedLogin
            }
            return nil
        }
        if let ownerHost, let normalizedCurrentHost, ownerHost != normalizedCurrentHost {
            throw ProxyManagementError.passwordForChangedLogin
        }
        return password
    }

    private static func normalizeHost(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).withoutIPv6Brackets.lowercased()
    }

    private static func normalizedNonEmptyHost(_ host: String) -> String? {
        let normalized = normalizeHost(host)
        return normalized.isEmpty ? nil : normalized
    }

    private static func normalizeUsername(_ username: String) -> String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedNonEmptyUsername(_ username: String) -> String? {
        let normalized = normalizeUsername(username)
        return normalized.isEmpty ? nil : normalized
    }
}

struct SubscriptionDeletionBlockedError: Error, LocalizedError {
    let referencerNames: [String]

    var errorDescription: String? {
        L10n.text("以下环境或代理仍引用此订阅：%@。请先更换出站或前置连接。",
                  referencerNames.joined(separator: L10n.text("、")))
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

    private enum FieldFocus: Hashable {
        case passwordPlain
        case passwordSecure
    }

    @ObservedObject var model: ManagerModel
    let original: ProxySettings?
    let allowUpstream: Bool
    let selectSavedProxy: Bool
    var onSaved: ((ProxySettings) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRaw = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRaw = ManagerColorTheme.defaultTheme.rawValue
    @FocusState private var focusedField: FieldFocus?
    @State private var editorMode: EditorMode = .single
    @State private var name: String
    @State private var kind: ProxyKind
    @State private var host: String
    @State private var port: String
    @State private var login: ProxyFormLogin
    @State private var showPassword = false
    @State private var errorText: String?
    @State private var autoFillNotice: String?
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
    @State private var draftTestState: ManagerModel.ProxyTestState?
    @State private var draftTestTask: Task<Void, Never>?
    @State private var draftTestGeneration: UInt64 = 0
    @StateObject private var batch = BatchProxyImportSession()
    @State private var filePickerLifecycle = BatchFilePickerLifecycle()

    init(
        model: ManagerModel,
        original: ProxySettings?,
        allowUpstream: Bool = true,
        selectSavedProxy: Bool = true,
        onSaved: ((ProxySettings) -> Void)? = nil
    ) {
        self.model = model
        self.original = original
        self.allowUpstream = allowUpstream
        self.selectSavedProxy = selectSavedProxy
        self.onSaved = onSaved
        _name = State(initialValue: original?.name ?? "")
        _kind = State(initialValue: original?.kind ?? .socks5)
        _host = State(initialValue: original?.host ?? "127.0.0.1")
        _port = State(initialValue: original.map { String($0.port) } ?? "1080")
        _login = State(initialValue: ProxyFormLogin(host: original?.host, username: original?.username))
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

    private var supportsBatchMode: Bool { original == nil && onSaved == nil && allowUpstream }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedPort: String { port.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isDraftTesting: Bool { draftTestState == .running }
    private var isBusy: Bool { isSaving || isImportingBatch }
    private var needsNewPasswordPrompt: Bool {
        login.requiresNewPassword(forHost: host)
    }

    private var sheetHeight: CGFloat {
        if supportsBatchMode && editorMode == .batch {
            return 608
        }
        if upstreamEnabled {
            return upstreamKind == .custom ? 660 : 620
        }
        return 540
    }

    private var hasUnsavedBatchInput: Bool {
        !batch.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || batch.isLoadingFile
    }

    private var hasUnsavedSingleInput: Bool {
        if let original {
            if trimmedName != original.name
                || kind != original.kind
                || trimmedHost != original.host
                || trimmedPort != String(original.port)
                || login.isOn != (original.username != nil)
                || (login.isOn && login.username != (original.username ?? ""))
                || !login.password.isEmpty {
                return true
            }
            let initialUpstreamEnabled = (original.upstream != nil)
            if upstreamEnabled != initialUpstreamEnabled {
                return true
            }
            if upstreamEnabled {
                switch original.upstream {
                case .proxy(let id):
                    return upstreamKind != .proxy || upstreamProxyID != id
                case .node(let subID, let nName):
                    return upstreamKind != .node || subscriptionID != subID || nodeName != nName
                case .custom(let json):
                    return upstreamKind != .custom || customJSON != json
                case nil:
                    return true
                }
            }
            return false
        } else {
            return !trimmedName.isEmpty
                || trimmedHost != "127.0.0.1"
                || trimmedPort != "1080"
                || kind != .socks5
                || login.isOn
                || !login.username.isEmpty
                || !login.password.isEmpty
                || upstreamEnabled
        }
    }

    private var hasUnsavedInput: Bool {
        if supportsBatchMode {
            return hasUnsavedSingleInput || hasUnsavedBatchInput
        }
        return hasUnsavedSingleInput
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
                    .frame(minWidth: 220, maxWidth: 380)
                    .disabled(isBusy)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 14)
                .padding(.bottom, 6)
                Divider()
            }

            if supportsBatchMode && editorMode == .batch {
                batchImportBody
            } else {
                singleEditorBody
            }
        }
        .frame(width: 600, height: sheetHeight)
        .interactiveDismissDisabled(isBusy)
        .outsideClickDismissDisabled(isBusy || hasUnsavedInput)
        .onAppear {
            filePickerLifecycle.isActive = true
        }
        .onDisappear {
            filePickerLifecycle.isActive = false
            filePickerLifecycle.generation &+= 1
            batch.cancelLoading()
            batch.cancelParsing()
            cancelDraftTest()
        }
        .onChange(of: editorMode) { _, nextMode in
            filePickerLifecycle.generation &+= 1
            batch.cancelLoading()
            if nextMode == .batch {
                batch.reparseIfNeeded()
            } else {
                batch.cancelParsing()
            }
            cancelDraftTest()
        }
        .onChange(of: login.username) { _, nextUsername in
            login.usernameDidChange(to: nextUsername)
        }
        .onChange(of: login.password) { _, _ in
            login.passwordDidChange(forHost: host)
        }
        .onChange(of: [name, host, port, login.username, login.password]) {
            errorText = nil
            clearDraftTestResult()
        }
        .onChange(of: kind) { clearDraftTestResult() }
        .onChange(of: login.isOn) { clearDraftTestResult() }
        .onChange(of: subscriptionID) { _, nextID in
            if let nextID, let sub = model.subscription(nextID) {
                let runnableNodes = sub.nodes.filter { (try? $0.validateForRuntime()) != nil }
                nodeName = runnableNodes.count == 1 ? runnableNodes.first?.name : nil
            } else {
                nodeName = nil
            }
            errorText = nil
            clearDraftTestResult()
        }
        .onChange(of: upstreamEnabled) { errorText = nil; clearDraftTestResult() }
        .onChange(of: upstreamKind) { errorText = nil; clearDraftTestResult() }
        .onChange(of: upstreamProxyID) { errorText = nil; clearDraftTestResult() }
        .onChange(of: nodeName) { errorText = nil; clearDraftTestResult() }
        .onChange(of: customJSON) { errorText = nil; clearDraftTestResult() }
        .sheet(isPresented: $showNewProxy) {
            ManagerAppearanceProvider(
                sidebarStyle: ManagerSidebarStyle.resolve(sidebarStyleRaw),
                colorTheme: ManagerColorTheme.resolve(colorThemeRaw)
            ) {
                ProxyEditorView(
                    model: model,
                    original: nil,
                    allowUpstream: false,
                    selectSavedProxy: false
                ) { saved in
                    upstreamProxyID = saved.id
                }
                .dismissOnOutsideClick()
            }
        }
    }

    private var singleEditorBody: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if let autoFillNotice {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.positiveBadgeText)
                            Text(autoFillNotice)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(palette.positiveBadgeText)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 6)
                            Button {
                                self.autoFillNotice = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.positiveBadgeText.opacity(0.8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("关闭提示"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.positiveBadgeBackground))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.positiveBadgeBorder, lineWidth: 1))
                    }
                    TextField("名称", text: $name, prompt: Text("例如：本地代理（粘贴后可自动命名）"))
                    Picker("协议", selection: $kind) {
                        Text("SOCKS5").tag(ProxyKind.socks5)
                        Text("HTTP CONNECT").tag(ProxyKind.httpConnect)
                    }
                    TextField("服务器", text: $host, prompt: Text("主机名或 IP（支持粘贴 ip:端口:用户名:密码）"))
                        .autocorrectionDisabled()
                        .onChange(of: host) { oldValue, newValue in
                            if !applyParsedProxyIfNeeded(oldValue: oldValue, newValue: newValue) {
                                login.hostDidChange(to: newValue)
                                if login.cleared != nil {
                                    autoFillNotice = nil
                                }
                            }
                        }
                    TextField("端口", text: $port)
                        .autocorrectionDisabled()
                } header: {
                    HStack {
                        Text("出口代理")
                        Spacer()
                        Button {
                            pasteProxyFromClipboard()
                        } label: {
                            Label("粘贴并识别", systemImage: "doc.on.clipboard")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("从剪贴板识别 ip:端口:用户名:密码 或 socks5://…#备注 等代理字符串")
                    }
                }
                Section {
                    Toggle("用户名和密码认证", isOn: $login.isOn)
                    if let cleared = login.cleared, login.password.isEmpty {
                        Text(cleared == .login
                             ? L10n.text("服务器已更换，原来的用户名和密码已清除。")
                             : L10n.text("服务器或用户名已更换，请重新填写密码。"))
                            .font(.caption)
                            .foregroundStyle(palette.warningBadgeText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if login.isOn {
                        TextField("用户名", text: $login.username)
                            .autocorrectionDisabled()
                        LabeledContent("密码") {
                            HStack(spacing: 6) {
                                Group {
                                    if showPassword {
                                        TextField("", text: $login.password, prompt: Text(
                                            needsNewPasswordPrompt
                                                ? L10n.text("请输入密码")
                                                : L10n.text("留空保留原密码")
                                        ))
                                        .autocorrectionDisabled()
                                        .focused($focusedField, equals: .passwordPlain)
                                    } else {
                                        SecureField("", text: $login.password, prompt: Text(
                                            needsNewPasswordPrompt
                                                ? L10n.text("请输入密码")
                                                : L10n.text("留空保留原密码")
                                        ))
                                        .focused($focusedField, equals: .passwordSecure)
                                    }
                                }
                                .labelsHidden()
                                Button {
                                    let wasFocused = (focusedField == .passwordPlain || focusedField == .passwordSecure)
                                    showPassword.toggle()
                                    if wasFocused {
                                        let nextFocus: FieldFocus = showPassword ? .passwordPlain : .passwordSecure
                                        Task { @MainActor in
                                            focusedField = nextFocus
                                        }
                                    }
                                } label: {
                                    Image(systemName: showPassword ? "eye.slash" : "eye")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(showPassword ? L10n.text("隐藏密码") : L10n.text("显示密码"))
                                .accessibilityLabel(showPassword ? L10n.text("隐藏密码") : L10n.text("显示密码"))
                            }
                        }
                    }
                } footer: {
                    Text("密码保存在 macOS 钥匙串中。保存后可供多个环境选择；已运行的环境需要重启后才会使用新设置。")
                }
                if !allowUpstream {
                    Section("前置连接") {
                        Label("当前正在新建前置代理；Safarier 仅支持最多两跳链路，前置代理不可再叠加前置。", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    upstreamSection
                }
            }
            .formStyle(.grouped)
            .disabled(isBusy)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("连接路径").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if original != nil {
                        Text("重启环境后生效").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(connectionPath)
                    .font(.callout)
                    .textSelection(.enabled)
                if let draftTestState {
                    draftTestStatusRow(draftTestState)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Divider()
            HStack(spacing: 10) {
                if isDraftTesting {
                    Button("取消测试") { cancelDraftTest() }
                        .buttonStyle(.bordered)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(isBusy)
                } else {
                    Button {
                        runDraftTest()
                    } label: {
                        Label("测试连接", systemImage: "bolt")
                    }
                    .buttonStyle(.bordered)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy || trimmedHost.isEmpty || trimmedPort.isEmpty)
                    .help("保存前验证当前配置的连通性与出口 IP，不写入配置文件")
                }
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(palette.dangerBadgeText)
                        .lineLimit(2)
                        .help(errorText)
                }
                Spacer(minLength: 8)
                if isSaving { ProgressView().controlSize(.small) }
                Button("取消", role: .cancel) {
                    cancelDraftTest()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(isBusy)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isBusy || trimmedName.isEmpty || trimmedHost.isEmpty)
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func draftTestStatusRow(_ state: ManagerModel.ProxyTestState) -> some View {
        switch state {
        case .queued, .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在测试当前草稿连通性…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .success(let result):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(palette.positiveBadgeText)
                Text(L10n.text("连通成功 · %lld ms · 出口 IP %@", Int(result.duration * 1000), result.exitIP))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(palette.positiveBadgeText)
                    .textSelection(.enabled)
            }
        case .failure(let message):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.dangerBadgeText)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(palette.dangerBadgeText)
                    .lineLimit(2)
                    .help(message)
            }
        }
    }

    private var batchImportBody: some View {
        let preview = batch.preview(existingNames: model.proxies.map(\.name))
        let rows = preview.rows
        let readyCount = preview.readyCount
        let rejectedCount = preview.rejectedCount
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
                        ProgressView().controlSize(.small).accessibilityLabel(L10n.text("正在读取代理列表"))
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
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardBackground))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.strongBorderColor, lineWidth: 1))
                        .frame(height: 146)
                        .disabled(isBusy || batch.isLoadingFile)
                        .accessibilityLabel(L10n.text("代理列表，每行一条"))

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

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("解析预览")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !rows.isEmpty {
                            batchBadge(
                                L10n.text("有效 %lld 条", readyCount),
                                foreground: palette.positiveBadgeText,
                                background: palette.positiveBadgeBackground
                            )
                            if rejectedCount > 0 {
                                batchBadge(
                                    L10n.text("无法识别 %lld 行", rejectedCount),
                                    foreground: palette.dangerBadgeText,
                                    background: palette.dangerBadgeFill
                                )
                            }
                        }
                    }

                    if rows.isEmpty {
                        Text("粘贴或输入多行代理后，这里会实时显示解析结果与重名自动编号预览。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, minHeight: 150, alignment: .center)
                            .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(rows) { BatchProxyRowView(row: $0) }
                            }
                            .padding(8)
                        }
                        .frame(height: 164)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.cardSecondaryBackground))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 1))
                    }
                }

                if let report = batch.report {
                    Text(report)
                        .font(.caption)
                        .foregroundStyle(palette.warningBadgeText)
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
                // 读取文件期间保持可用，关闭弹窗会自动取消读取。
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
                    .disabled(isBusy)
                // TextEditor 内回车需保留换行，导入快捷键使用 ⌘↩。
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

    private func batchBadge(_ text: String, foreground: Color, background: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(background))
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
            // 先让进度指示器渲染出来，再执行批量落盘与钥匙串写入。
            await Task.yield()
            let isFinished = batch.importAll(into: model)
            isImportingBatch = false
            if isFinished { dismiss() }
        }
    }

    private var availableProxies: [ProxySettings] {
        model.proxies.filter { $0.id != original?.id && $0.upstream == nil }
    }

    private var filteredOutChainedCount: Int {
        model.proxies.filter { $0.id != original?.id && $0.upstream != nil }.count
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
                    Text("\(proxy.name) (\(DisplayText.proxyKind(proxy.kind)) · \(proxy.host):\(proxy.port))")
                        .tag(UUID?.some(proxy.id))
                }
                if let id = upstreamProxyID, !availableProxies.contains(where: { $0.id == id }) {
                    Text("前置代理已删除或不可用").tag(UUID?.some(id))
                }
            }
            if availableProxies.isEmpty {
                Text(filteredOutChainedCount > 0
                     ? L10n.text("现有 %lld 个代理均已配置前置；为保持最多两跳，请点击下方新增单跳前置代理。", filteredOutChainedCount)
                     : L10n.text("暂无可用的单跳前置代理，点击下方可就地新增。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("新增前置代理…") { showNewProxy = true }
            if let entry = upstreamProxyID.flatMap(model.proxy) {
                UpstreamProxyLatencyRow(model: model, probeState: model.probeState, entry: entry)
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
                    NodePickerView(
                        model: model,
                        probeState: model.probeState,
                        subscriptionID: subscriptionID,
                        nodes: selectedSubscription?.nodes ?? [],
                        selection: nodeName
                    ) { name in
                        nodeName = name
                        showNodes = false
                    }
                }
            }
            if let subscriptionID, let node = selectedSubscription?.nodes.first(where: { $0.name == nodeName }) {
                UpstreamNodeLatencyRow(
                    model: model,
                    probeState: model.probeState,
                    subscriptionID: subscriptionID,
                    node: node
                )
            }
            if let nodeName, selectedSubscription?.nodes.contains(where: { $0.name == nodeName }) != true {
                Text("此节点已不在订阅中，请重新选择。").foregroundStyle(palette.warningBadgeText)
            }
        case .custom:
            CustomOutboundJSONEditor(json: $customJSON)
        }
    }

    private func pasteProxyFromClipboard() {
        guard let raw = NSPasteboard.general.string(forType: .string),
              let parsed = ProxyStringParser.parse(raw) else {
            autoFillNotice = nil
            errorText = L10n.text("剪贴板中没有可识别的代理字符串（支持 ip:端口:用户名:密码 或 socks5://…）。")
            return
        }
        let previousHost = trimmedHost.isEmpty ? original?.host : host
        fill(from: parsed, previousHost: previousHost)
    }

    private func applyParsedProxyIfNeeded(oldValue: String, newValue: String) -> Bool {
        guard let parsed = ProxyStringParser.parseForAutoFill(oldValue: oldValue, newValue: newValue) else { return false }
        // 清空输入框后再粘贴不能令原登录态失去归属服务器。
        let previousHost = oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? original?.host : oldValue
        fill(from: parsed, previousHost: previousHost)
        return true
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
        errorText = nil
        if login.cleared != nil {
            autoFillNotice = nil
        } else {
            let kindLabel = DisplayText.proxyKind(effectiveKind)
            autoFillNotice = login.isOn
                ? L10n.text("已自动识别 %@ · %@:%lld（含认证）", kindLabel, parsed.host, parsed.port)
                : L10n.text("已自动识别 %@ · %@:%lld", kindLabel, parsed.host, parsed.port)
        }
    }

    private func buildDraftProxy() throws -> ProxySettings {
        guard let parsedPort = Int(trimmedPort), (1...65535).contains(parsedPort) else {
            throw ProxyManagementError.invalidPort
        }
        var proxy = original ?? ProxySettings(name: trimmedName, kind: kind, host: trimmedHost, port: parsedPort)
        proxy.name = trimmedName
        proxy.kind = kind
        proxy.host = trimmedHost
        proxy.port = parsedPort
        proxy.username = login.isOn ? login.username : nil
        if !upstreamEnabled || !allowUpstream {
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
        return proxy
    }

    private func runDraftTest() {
        guard !isBusy else { return }
        // 逐字输入不会触发自动识别，测试前若服务器栏内是完整代理字符串则先拆解填充。
        if let parsed = ProxyStringParser.parse(host) {
            fill(from: parsed, previousHost: original?.host)
            if login.cleared != nil { return }
        }
        cancelDraftTest()
        errorText = nil
        do {
            let draft = try buildDraftProxy()
            let secret = try login.passwordToSave(forHost: draft.host)
            let allowExisting = !login.requiresNewPassword(forHost: draft.host)
            let isNew = (original == nil)
            draftTestGeneration &+= 1
            let gen = draftTestGeneration
            draftTestState = .running
            draftTestTask = Task { @MainActor in
                defer {
                    if gen == draftTestGeneration {
                        draftTestTask = nil
                        if draftTestState == .running || draftTestState == .queued {
                            draftTestState = nil
                        }
                    }
                }
                do {
                    let result = try await model.testDraftProxy(
                        draft,
                        password: secret,
                        isNew: isNew,
                        allowExistingPassword: allowExisting
                    )
                    guard !Task.isCancelled, gen == draftTestGeneration else { return }
                    draftTestState = .success(result)
                } catch is CancellationError {
                    guard gen == draftTestGeneration else { return }
                    draftTestState = nil
                } catch {
                    guard !Task.isCancelled, gen == draftTestGeneration else { return }
                    draftTestState = .failure(DisplayText.describe(error))
                }
            }
        } catch {
            draftTestState = .failure(DisplayText.describe(error))
        }
    }

    private func cancelDraftTest() {
        draftTestGeneration &+= 1
        draftTestTask?.cancel()
        draftTestTask = nil
        draftTestState = nil
    }

    private func clearDraftTestResult() {
        cancelDraftTest()
    }

    private func save() {
        guard !isBusy else { return }
        // 逐字输入不会触发自动识别，保存前若服务器栏内仍是完整代理字符串则先拆解填充。
        if let parsed = ProxyStringParser.parse(host) {
            fill(from: parsed, previousHost: original?.host)
            // 先向用户展示被清除的旧凭据提示，不立即落盘。
            if login.cleared != nil { return }
        }
        do {
            let draft = try buildDraftProxy()
            let secret = try login.passwordToSave(forHost: draft.host)
            let allowExistingPassword = !login.requiresNewPassword(forHost: draft.host)
            cancelDraftTest()
            isSaving = true
            Task { @MainActor in
                defer { isSaving = false }
                do {
                    try await model.saveProxyValidated(
                        draft,
                        password: secret,
                        isNew: original == nil,
                        allowExistingPassword: allowExistingPassword,
                        selectSavedProxy: selectSavedProxy
                    )
                    onSaved?(model.proxy(draft.id) ?? draft)
                    dismiss()
                } catch { errorText = DisplayText.describe(error) }
            }
        } catch { errorText = DisplayText.describe(error) }
    }
}

struct ProxyDetailView: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.managerAppearancePalette) private var palette
    let proxy: ProxySettings

    private var directProfiles: [Profile] { model.directProfiles(using: proxy) }
    private var indirectProfiles: [(exit: ProxySettings, profile: Profile)] { model.indirectProfiles(using: proxy) }

    var body: some View {
        Form {
            Section {
                HStack {
                    Label(proxy.name, systemImage: "network")
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button("编辑…") { model.sheet = .editProxy(proxy) }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .fixedSize()
                    Button("删除…", role: .destructive) { model.requestDeleteProxy(proxy) }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .fixedSize()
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
            ProxyConnectivitySection(model: model, probeState: model.probeState, proxy: proxy)
            Section("使用此代理的环境") {
                if directProfiles.isEmpty && indirectProfiles.isEmpty {
                    Text("尚未关联环境。在新建或编辑环境的「独立代理」中选择此代理。")
                        .foregroundStyle(.secondary)
                }
                ForEach(directProfiles) { profile in
                    Button {
                        model.selection = .profile(profile.id)
                    } label: {
                        HStack(spacing: 8) {
                            Text(profile.name)
                            Spacer()
                            Text("直接绑定")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.persistentPillText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.persistentPillBackground))
                        }
                    }
                    .buttonStyle(.plain)
                }
                ForEach(indirectProfiles, id: \.profile.id) { item in
                    Button {
                        model.selection = .profile(item.profile.id)
                    } label: {
                        HStack(spacing: 8) {
                            Text(item.profile.name)
                            Spacer()
                            Text(L10n.text("经「%@」间接", item.exit.name))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.cardSecondaryBackground))
                        }
                    }
                    .buttonStyle(.plain)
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
    }
}

/// 独立代理删除确认弹窗：展示直接环境、下游代理及间接经过环境，并支持一键替换为其他代理（默认优先迁移）或解绑切直连。
struct ProxyDeletionSheet: View {
    enum ActionMode: String, CaseIterable {
        case replace
        case detach
    }

    /// 候选代理列表在弹窗打开期间变化时同步修正模式与目标，防止无可选替换项时确认按钮被锁死。
    static func reconciledSelection(
        actionMode: ActionMode,
        replacementProxyID: UUID?,
        candidateIDs: [UUID]
    ) -> (actionMode: ActionMode, replacementProxyID: UUID?) {
        guard !candidateIDs.isEmpty else {
            return (actionMode == .replace ? .detach : actionMode, nil)
        }
        let nextID = replacementProxyID.flatMap { id in candidateIDs.contains(id) ? id : nil } ?? candidateIDs.first
        return (actionMode, nextID)
    }

    @ObservedObject var model: ManagerModel
    let proxy: ProxySettings

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette
    @State private var actionMode: ActionMode
    @State private var replacementProxyID: UUID?
    @State private var errorText: String?

    init(model: ManagerModel, proxy: ProxySettings) {
        self.model = model
        self.proxy = proxy
        let candidates = model.replacementProxies(excluding: proxy)
        let hasReferences = model.proxyDeletionPlan(for: proxy).hasReferences
        if hasReferences, let first = candidates.first {
            _actionMode = State(initialValue: .replace)
            _replacementProxyID = State(initialValue: first.id)
        } else {
            _actionMode = State(initialValue: .detach)
            _replacementProxyID = State(initialValue: candidates.first?.id)
        }
    }

    private var directProfiles: [Profile] { model.directProfiles(using: proxy) }
    private var downstreamProxies: [ProxySettings] { model.proxies(using: proxy) }
    private var indirectProfiles: [(exit: ProxySettings, profile: Profile)] { model.indirectProfiles(using: proxy) }
    private var replacementCandidates: [ProxySettings] { model.replacementProxies(excluding: proxy) }
    private var selectedReplacement: ProxySettings? {
        replacementProxyID.flatMap { id in replacementCandidates.first { $0.id == id } }
    }
    private var plan: ManagerModel.ProxyDeletionPlan { model.proxyDeletionPlan(for: proxy) }

    private var confirmTitle: String {
        guard plan.hasReferences else { return L10n.text("删除") }
        switch actionMode {
        case .replace: return L10n.text("替换并删除")
        case .detach: return plan.confirmButtonTitle
        }
    }

    private var canConfirm: Bool {
        if !plan.hasReferences { return true }
        switch actionMode {
        case .replace: return selectedReplacement != nil
        case .detach: return true
        }
    }

    var body: some View {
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
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("删除代理「%@」？", proxy.name))
                        .font(.headline)
                        .lineLimit(2)
                    Text(verbatim: "\(DisplayText.proxyKind(proxy.kind)) · \(proxy.host):\(proxy.port)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if plan.hasReferences {
                        VStack(alignment: .leading, spacing: 0) {
                            if !directProfiles.isEmpty {
                                profileImpactSection
                            }
                            if !directProfiles.isEmpty && !downstreamProxies.isEmpty {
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
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(palette.cardBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(palette.borderColor, lineWidth: 1)
                        )

                        actionSelectionCard
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        if plan.hasRunningAffectedProfiles {
                            Label("已运行的环境将在下次启动时生效。", systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("代理配置与钥匙串中的密码将被永久删除，此操作无法撤销。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(palette.dangerBadgeText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }
            .frame(
                minHeight: plan.hasReferences ? 260 : 88,
                idealHeight: plan.hasReferences ? 420 : 104,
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
        }
        .frame(width: 500)
        .onAppear { reconcileReplacementSelection() }
        .onChange(of: replacementCandidates.map(\.id)) { reconcileReplacementSelection() }
        .onChange(of: actionMode) { errorText = nil }
        .onChange(of: replacementProxyID) { errorText = nil }
    }

    private func reconcileReplacementSelection() {
        let reconciled = Self.reconciledSelection(
            actionMode: actionMode,
            replacementProxyID: replacementProxyID,
            candidateIDs: replacementCandidates.map(\.id)
        )
        actionMode = reconciled.actionMode
        replacementProxyID = reconciled.replacementProxyID
    }

    private var actionSelectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("处理受影响的关联")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if !replacementCandidates.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        actionMode = .replace
                        if replacementProxyID == nil {
                            replacementProxyID = replacementCandidates.first?.id
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: actionMode == .replace ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(actionMode == .replace ? palette.accentColor : palette.secondaryText)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("替换为其他代理后再删除")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(palette.primaryText)
                                    impactTag("推荐", foreground: palette.positiveBadgeText, background: palette.positiveBadgeBackground)
                                }
                                Text("保留直接环境的「跟随代理语言/时区」设置，避免暴露本机 IP。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(actionMode == .replace ? .isSelected : [])

                    if actionMode == .replace {
                        VStack(alignment: .leading, spacing: 6) {
                            Picker("替代代理", selection: $replacementProxyID) {
                                ForEach(replacementCandidates) { candidate in
                                    Text(candidateLabel(candidate)).tag(UUID?.some(candidate.id))
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)

                            if !downstreamProxies.isEmpty, let replacement = selectedReplacement {
                                if replacement.upstream != nil {
                                    Text("所选替代代理本身已配前置，为保持最多两跳，受影响的下游出口代理将移除前置并降为单跳。")
                                        .font(.caption)
                                        .foregroundStyle(palette.warningBadgeText)
                                        .fixedSize(horizontal: false, vertical: true)
                                } else {
                                    Text(L10n.text("下游出口代理的前置将同步替换为「%@」（自环项将移除前置）。", replacement.name))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(.leading, 24)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(actionMode == .replace ? palette.accentSoftBackground : palette.cardSecondaryBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(actionMode == .replace ? palette.accentColor.opacity(0.6) : palette.borderColor, lineWidth: 1)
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
                             ? L10n.text("直接环境切回直连且关闭跟随代理语言/时区；下游代理将移除前置连接。")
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

    private func candidateLabel(_ candidate: ProxySettings) -> String {
        let count = model.directProfiles(using: candidate).count
        let suffix = count > 0 ? L10n.text(" · %lld 个环境", count) : ""
        return "\(candidate.name) (\(DisplayText.proxyKind(candidate.kind)) · \(candidate.host):\(candidate.port)\(suffix))"
    }

    private var profileImpactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(actionMode == .replace ? L10n.text("直接绑定的环境（将同步换绑）") : L10n.text("这些环境将切回直连"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.text("%lld 个", directProfiles.count))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(directProfiles) { profile in
                        Button {
                            dismiss()
                            model.selection = .profile(profile.id)
                        } label: {
                            HStack(spacing: 8) {
                                ProfileAvatar(profile: profile, size: 20)
                                Text(profile.name)
                                    .font(.callout)
                                    .foregroundStyle(palette.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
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
            .frame(height: min(max(CGFloat(directProfiles.count) * 30 - 4, 26), 130))

            if plan.clearsFollowProxyRegion && actionMode == .detach {
                Text("跟随代理的语言/时区设置将一并关闭。")
                    .font(.caption)
                    .foregroundStyle(palette.warningBadgeText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
    }

    private var downstreamImpactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(actionMode == .replace ? L10n.text("将此代理用作前置的出口代理") : L10n.text("这些代理将移除前置连接"))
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
                                Spacer(minLength: 6)
                                Text(verbatim: "\(exit.host):\(exit.port)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .truncationMode(.middle)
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
            let strategy: ManagerModel.ProxyDeletionStrategy
            if !plan.hasReferences {
                strategy = .forbidIfReferenced
            } else {
                switch actionMode {
                case .replace:
                    guard let replacementID = selectedReplacement?.id else {
                        throw ProxyManagementError.invalidReplacementProxy
                    }
                    strategy = .replaceWithProxy(replacementID)
                case .detach:
                    strategy = .detachToDirect
                }
            }
            try model.deleteProxy(proxy, strategy: strategy)
            dismiss()
        } catch {
            model.reload()
            errorText = DisplayText.describe(error)
        }
    }
}

/// 仅订阅 `probeState` 的前置独立代理延迟行，避免测速期间重绘整个 `ProxyEditorView`。
private struct UpstreamProxyLatencyRow: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let entry: ProxySettings

    var body: some View {
        HStack {
            ProxyLatencyView(state: probeState.proxyTests[entry.id])
            if probeState.proxyTests[entry.id] == .running {
                Button("取消测试") { model.cancelProxyTest(entry.id) }
            } else {
                Button("测试前置延迟") { model.testProxy(entry) }
            }
        }
    }
}

/// 仅订阅 `probeState` 的前置订阅节点延迟行。
private struct UpstreamNodeLatencyRow: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let subscriptionID: UUID
    let node: SubscriptionNode

    var body: some View {
        let state = probeState.nodeTestState(subscriptionID: subscriptionID, node: node)
        HStack {
            ProxyLatencyView(state: state)
            Button("测试前置延迟") { model.testNodes([node], subscriptionID: subscriptionID) }
                .disabled(state == .running || state == .queued)
        }
    }
}

/// 仅订阅 `probeState` 的独立代理连通性分区，避免测速进度更新引发整个详情页刷新。
private struct ProxyConnectivitySection: View {
    let model: ManagerModel
    @ObservedObject var probeState: ManagerProbeState
    let proxy: ProxySettings

    var body: some View {
        Section {
            HStack {
                Text("连通性")
                Spacer()
                if probeState.proxyTests[proxy.id] == .running {
                    ProgressView().controlSize(.small)
                    Button("取消测试") { model.cancelProxyTest(proxy.id) }
                } else {
                    Button("测试连接") { model.testProxy(proxy) }
                }
            }
            switch probeState.proxyTests[proxy.id] {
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
    }
}

private struct BatchProxyRowView: View {
    @Environment(\.managerAppearancePalette) private var palette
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
        if case .rejected = row.state { return palette.dangerBadgeFill.opacity(0.5) }
        return palette.cardBackground
    }

    @ViewBuilder
    private var content: some View {
        switch row.state {
        case .ready(let name, let detail, let hasLogin):
            icon("checkmark.circle.fill", palette.positiveBadgeText)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.callout.weight(.medium)).lineLimit(1)
                Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            Spacer()
            if hasLogin {
                Text("含认证")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(palette.cardSecondaryBackground))
                    .fixedSize()
            }
        case .duplicate(let line):
            icon("equal.circle", palette.secondaryText)
            Text(L10n.text("第 %lld 行：与第 %lld 行重复，不会导入。", row.id, line))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .rejected(let failure):
            icon("exclamationmark.triangle.fill", palette.dangerBadgeText)
            Text(L10n.text("第 %lld 行：%@", row.id, DisplayText.proxyParseFailure(failure)))
                .font(.caption)
                .foregroundStyle(palette.dangerBadgeText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 图标与紧邻文字表达同一语义，向辅助功能隐藏重复朗读。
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

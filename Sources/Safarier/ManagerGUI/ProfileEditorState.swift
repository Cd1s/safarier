import SwiftUI
import SafarierCore
import SafarierNetwork

/// 新建与详情页共用的表单值；未完成或无效的输入只留在内存中。
struct ProfileEditorValues: Equatable {
    var name: String
    var mode: ProfileMode
    var languageSource: ProfileEditorView.RegionSource
    var languages: String
    var timeZoneSource: ProfileEditorView.RegionSource
    var timeZone: String
    var startupTabs: [StartupTabDraft]
    var outboundKind: ProfileEditorView.OutboundKind
    var proxyID: UUID?
    var subscriptionID: UUID?
    var nodeName: String?
    var deviceModel: String?
    var spi: SPIFeatures
    var hideApplePayCardStatus: Bool
    var allowsLocalNetworkAccess: Bool
    var notes: String
    var customJSON: String
    var bypassSystemProxy: Bool
    var localNetworkInterface: LocalNetworkInterfacePin?

    init(original: Profile?) {
        name = original?.name ?? ""
        mode = original?.mode ?? .persistent
        languageSource = original.map {
            $0.followProxyLanguages ? .proxy : $0.languages.isEmpty ? .system : .custom
        } ?? .system
        languages = original?.languages.joined(separator: ", ") ?? ""
        timeZoneSource = original.map {
            $0.followProxyTimeZone ? .proxy : $0.timeZoneIdentifier == nil ? .system : .custom
        } ?? .system
        timeZone = original?.timeZoneIdentifier ?? ""
        startupTabs = original?.startupTabs.map(StartupTabDraft.init) ?? []
        customJSON = original?.customOutboundJSON ?? CustomOutbound.defaultJSON
        switch original?.outbound {
        case .customSingbox:
            outboundKind = .custom
            bypassSystemProxy = false
            localNetworkInterface = nil
        case .subscriptionNode:
            outboundKind = .node
            bypassSystemProxy = false
            localNetworkInterface = nil
        case .proxy:
            outboundKind = .proxy
            bypassSystemProxy = false
            localNetworkInterface = nil
        case .direct(let bypass, let localInterface):
            outboundKind = .direct
            bypassSystemProxy = bypass
            localNetworkInterface = bypass ? localInterface : nil
        case nil:
            outboundKind = .direct
            bypassSystemProxy = false
            localNetworkInterface = nil
        }
        proxyID = original?.proxyID
        subscriptionID = original?.subscriptionID
        nodeName = original?.nodeName
        deviceModel = original?.deviceModel
        spi = original?.spi ?? ProfileEditorView.defaultSPI(for: .persistent)
        hideApplePayCardStatus = original?.hideApplePayCardStatus ?? true
        allowsLocalNetworkAccess = original?.allowsLocalNetworkAccess ?? false
        notes = original?.notes ?? ""
    }

    /// 直连没有出口 IP 可跟随：把「跟随代理」的语言和时区改回跟随系统。
    mutating func resetFollowProxyRegion() {
        if languageSource == .proxy { languageSource = .system }
        if timeZoneSource == .proxy { timeZoneSource = .system }
    }

    func profile(original: Profile?) throws -> Profile {
        let tabs = try startupTabs.enumerated().map { try $0.element.validatedTab(at: $0.offset) }

        if outboundKind == .direct, languageSource == .proxy || timeZoneSource == .proxy {
            throw ProfileEditorError.invalid(L10n.text("「跟随代理」需要选择独立代理或订阅节点。"))
        }
        if let message = ProfileEditorView.customRegionError(languageSource: languageSource, languages: languages, timeZoneSource: timeZoneSource, timeZone: timeZone) {
            throw ProfileEditorError.invalid(message)
        }

        var profile = original ?? Profile(name: name, mode: mode)
        profile.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.followProxyLanguages = languageSource == .proxy
        profile.languages = languageSource != .custom ? [] : languages.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        profile.followProxyTimeZone = timeZoneSource == .proxy
        let zone = timeZone.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.timeZoneIdentifier = timeZoneSource != .custom || zone.isEmpty ? nil : zone
        profile.startupTabs = tabs
        switch outboundKind {
        case .custom:
            profile.setOutbound(.customSingbox(customJSON))
        case .direct:
            profile.setOutbound(.direct(
                bypassSystemProxy: bypassSystemProxy,
                localInterface: bypassSystemProxy ? localNetworkInterface?.normalized : nil
            ))
        case .proxy:
            guard let proxyID else {
                throw ProfileEditorError.invalid(L10n.text("请选择代理。"))
            }
            profile.setOutbound(.proxy(proxyID))
        case .node:
            guard let subscriptionID, let nodeName else {
                throw ProfileEditorError.invalid(L10n.text("请选择订阅和节点。"))
            }
            profile.setOutbound(.subscriptionNode(subscriptionID: subscriptionID, nodeName: nodeName))
        }
        profile.deviceModel = deviceModel
        profile.spi = spi
        profile.hideApplePayCardStatus = hideApplePayCardStatus
        profile.allowsLocalNetworkAccess = allowsLocalNetworkAccess
        profile.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)

        try profile.validate()
        return profile
    }
}

enum ProfileEditorError: LocalizedError {
    case invalid(String)
    case changedExternally

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .changedExternally: return L10n.text("环境已在其他位置修改，请先还原为最新设置，再重新编辑。")
        }
    }
}

/// 由管理器按环境 ID 保留，切换详情页不会丢失草稿；新建表单独立持有。
@MainActor
final class ProfileEditorState: ObservableObject {
    @Published var values: ProfileEditorValues
    @Published private(set) var original: Profile?
    @Published var errorText: String?
    @Published private(set) var isSaving = false
    var userToggledWebRTC = false
    /// Only for a new environment. Existing ones are filed in the sidebar, where it applies without saving the form.
    @Published var newGroupID: UUID?

    init(original: Profile?, group: UUID? = nil) {
        self.original = original
        newGroupID = group
        values = ProfileEditorValues(original: original)
    }

    var hasChanges: Bool {
        guard let original else { return true }
        return (try? values.profile(original: original)) != original
    }

    func receive(_ profile: Profile) {
        guard !isSaving, profile != original else { return }
        guard hasChanges else { return reset(to: profile) }
        // Groups and pins are not part of the form: they change under a draft without making it outdated.
        original?.organization = profile.organization
    }

    func reset(to profile: Profile) {
        guard !isSaving else { return }
        accept(profile)
    }

    private func accept(_ profile: Profile) {
        original = profile
        values = ProfileEditorValues(original: profile)
        userToggledWebRTC = false
        errorText = nil
    }

    @discardableResult
    func save(using model: ManagerModel, selectSavedProfile: Bool,
              executableURL: URL = SingboxProcessManager.defaultExecutableURL) async -> Bool {
        guard !isSaving else { return false }
        errorText = nil
        isSaving = true
        defer { isSaving = false }
        do {
            var draftValues = values
            if draftValues.outboundKind == .direct, draftValues.bypassSystemProxy {
                // 显式保存时自动同步同 serviceID 的最新展示名与 BSD 接口名（不静默写盘）。
                draftValues.localNetworkInterface = model.refreshedLocalInterfacePin(draftValues.localNetworkInterface)
            }
            var profile = try draftValues.profile(original: original)
            // The group may have been deleted while the form was open.
            if original == nil { profile.groupID = newGroupID.flatMap(model.group)?.id }
            try await model.saveValidated(profile, isNew: original == nil, executableURL: executableURL,
                                          expectedProfile: original, selectSavedProfile: selectSavedProfile)
            accept(model.profile(profile.id) ?? profile)
            return true
        } catch ProfileEditorError.changedExternally {
            model.reload()
            errorText = ProfileEditorError.changedExternally.localizedDescription
            return false
        } catch {
            errorText = DisplayText.describe(error)
            return false
        }
    }
}

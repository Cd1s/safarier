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
    var disableTrackingPrevention: Bool
    var allowAutomaticPopups: Bool
    var ignoreGlobalExtensions: Bool
    var cleanDisposable: Bool
    var notes: String
    var customJSON: String
    var bypassSystemProxy: Bool
    var localNetworkInterface: LocalNetworkInterfacePin?
    var allowsLocalNetworkAccess: Bool
    var groupID: UUID?

    init(original: Profile?, defaultGroupID: UUID? = nil) {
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
        disableTrackingPrevention = original?.disableTrackingPrevention ?? false
        allowAutomaticPopups = original?.allowAutomaticPopups ?? true
        ignoreGlobalExtensions = original?.ignoreGlobalExtensions ?? false
        cleanDisposable = original?.isCleanDisposablePersistent ?? false
        allowsLocalNetworkAccess = original?.allowsLocalNetworkAccess ?? false
        notes = original?.notes ?? ""
        groupID = original?.groupID ?? defaultGroupID
    }

    /// 切到代理时自动选上的「跟随代理」，切回直连时恢复默认的跟随系统。
    mutating func resetFollowProxyRegion() {
        if languageSource == .proxy { languageSource = .system }
        if timeZoneSource == .proxy { timeZoneSource = .system }
    }

    func profile(original: Profile?) throws -> Profile {
        let tabs = try startupTabs.enumerated().map { try $0.element.validatedTab(at: $0.offset) }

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
        profile.disableTrackingPrevention = disableTrackingPrevention
        profile.allowAutomaticPopups = allowAutomaticPopups
        profile.ignoreGlobalExtensions = ignoreGlobalExtensions
        profile.cleanDisposable = profile.mode == .persistent ? cleanDisposable : false
        profile.allowsLocalNetworkAccess = allowsLocalNetworkAccess
        profile.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.groupID = groupID

        try profile.validate()
        return profile
    }

    /// 当前表单草稿对应的强类型出站（尚未选完代理或节点时返回 `nil`）。
    var draftOutbound: Profile.Outbound? {
        switch outboundKind {
        case .custom:
            return .customSingbox(customJSON)
        case .direct:
            return .direct(
                bypassSystemProxy: bypassSystemProxy,
                localInterface: bypassSystemProxy ? localNetworkInterface?.normalized : nil
            )
        case .proxy:
            return proxyID.map(Profile.Outbound.proxy)
        case .node:
            guard let subscriptionID, let nodeName else { return nil }
            return .subscriptionNode(subscriptionID: subscriptionID, nodeName: nodeName)
        }
    }

    /// 仅同步外部迁移后的出站字段（及解绑切回直连时伴随清零的跟随代理语言/时区），保留用户草稿里的其余未保存字段。
    mutating func applyOutbound(from profile: Profile, syncClearedFollowRegionFrom old: Profile) {
        switch profile.outbound {
        case .customSingbox(let json):
            outboundKind = .custom
            customJSON = json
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
        }
        proxyID = profile.proxyID
        subscriptionID = profile.subscriptionID
        nodeName = profile.nodeName

        if old.followProxyLanguages, !profile.followProxyLanguages, languageSource == .proxy {
            languageSource = languages.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .system : .custom
        }
        if old.followProxyTimeZone, !profile.followProxyTimeZone, timeZoneSource == .proxy {
            timeZoneSource = timeZone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .system : .custom
        }
    }

    /// 套用强风控注册 / 支付验证兼容配置（如甲骨文云注册、3DS 绑卡验证）：
    /// - 新建环境时将临时无痕自动切为洁净持久环境以避开无痕存储检测（编辑已有环境保持原模式不变）；
    /// - 关闭高级隐私保护（afp）与智能防跟踪（ITP），保留 Safari 专有接口、引擎时区与字体白名单；
    /// - 允许异步自动弹窗并忽略全局扩展；若当前使用代理/副网卡隔离或存在活跃虚拟隧道，一并关闭 WebRTC。
    /// 返回是否将新建环境的模式从临时切换为了持久。
    @discardableResult
    mutating func applyStrictSignupPreset(isNew: Bool, shouldDisableWebRTC: Bool) -> Bool {
        var switchedToPersistent = false
        if isNew && mode == .ephemeral {
            mode = .persistent
            switchedToPersistent = true
        }
        if isNew && mode == .persistent {
            cleanDisposable = true
        }
        spi.remove(.fingerprintingProtections)
        spi.formUnion([.engineTimeZone, .safariAPIs, .fontAllowlist])
        if shouldDisableWebRTC {
            spi.insert(.disableWebRTC)
        }
        disableTrackingPrevention = true
        allowAutomaticPopups = true
        ignoreGlobalExtensions = true
        allowsLocalNetworkAccess = false
        return switchedToPersistent
    }

    /// 当前草稿是否已满足强风控注册 / 支付兼容核心配置。
    func matchesStrictSignupPreset(isNew: Bool, shouldDisableWebRTC: Bool) -> Bool {
        let modeOK = !isNew || mode == .persistent
        let webRTCOK = !shouldDisableWebRTC || spi.contains(.disableWebRTC)
        return modeOK
            && !spi.contains(.fingerprintingProtections)
            && spi.contains(.engineTimeZone)
            && spi.contains(.safariAPIs)
            && spi.contains(.fontAllowlist)
            && disableTrackingPrevention
            && allowAutomaticPopups
            && ignoreGlobalExtensions
            && !allowsLocalNetworkAccess
            && webRTCOK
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

    init(original: Profile?, defaultGroupID: UUID? = nil) {
        self.original = original
        values = ProfileEditorValues(original: original, defaultGroupID: defaultGroupID)
    }

    var hasChanges: Bool {
        guard let original else { return true }
        return (try? values.profile(original: original)) != original
    }

    func receive(_ profile: Profile) {
        guard !isSaving, profile != original else { return }
        if hasChanges {
            guard var currentOriginal = original else { return }
            // 1) 若外部仅修改了 groupID（例如在侧边栏拖拽换组或详情页快捷切换分组），同步基准而不打断未保存草稿。
            var groupCompared = profile
            groupCompared.groupID = currentOriginal.groupID
            if groupCompared == currentOriginal {
                currentOriginal.groupID = profile.groupID
                original = currentOriginal
                values.groupID = profile.groupID
                return
            }

            // 2) 若外部仅修改了出站配置（例如在代理/订阅工作台删除资源后自动迁移或切回直连），
            //    保留用户未保存的非出站草稿（名称、备注、语言、时区等），并按草稿出站状态精确同步。
            if Self.onlyOutboundChanged(from: currentOriginal, to: profile) {
                let draftMatchesOriginalOutbound = (values.draftOutbound == currentOriginal.outbound)
                let draftStillReferencesRemovedOutbound = Self.draftReferencesRemovedOutbound(
                    values: values,
                    oldOriginal: currentOriginal,
                    migratedProfile: profile
                )
                original = profile
                if draftMatchesOriginalOutbound || draftStillReferencesRemovedOutbound {
                    values.applyOutbound(from: profile, syncClearedFollowRegionFrom: currentOriginal)
                }
            }
            return
        }
        reset(to: profile)
    }

    private static func onlyOutboundChanged(from old: Profile, to new: Profile) -> Bool {
        guard new.outbound != old.outbound else { return false }
        var compared = new
        compared.setOutbound(old.outbound)
        // 解绑切回直连时会同时关闭「跟随代理」语言和时区，视为同一次外部迁移的连带字段。
        if case .direct(bypassSystemProxy: false, localInterface: nil) = new.outbound {
            if old.followProxyLanguages && !new.followProxyLanguages {
                compared.followProxyLanguages = old.followProxyLanguages
            }
            if old.followProxyTimeZone && !new.followProxyTimeZone {
                compared.followProxyTimeZone = old.followProxyTimeZone
            }
        }
        return compared == old
    }

    private static func draftReferencesRemovedOutbound(
        values: ProfileEditorValues,
        oldOriginal: Profile,
        migratedProfile: Profile
    ) -> Bool {
        switch oldOriginal.outbound {
        case .proxy(let oldProxyID):
            return migratedProfile.proxyID != oldProxyID
                && values.outboundKind == .proxy
                && values.proxyID == oldProxyID
        case .subscriptionNode(let oldSubscriptionID, _):
            return migratedProfile.subscriptionID != oldSubscriptionID
                && values.outboundKind == .node
                && values.subscriptionID == oldSubscriptionID
        case .direct, .customSingbox:
            return false
        }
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
            let profile = try draftValues.profile(original: original)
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

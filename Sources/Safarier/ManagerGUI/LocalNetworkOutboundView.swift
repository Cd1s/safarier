import SwiftUI
import SafarierCore
import SafarierNetwork

/// 「直连 → 强制使用本机网络」下的出网网卡选择器、四态语义摘要卡与 Clash TUN WebRTC 提醒条。
/// 全部展示逻辑严格消费 `LocalNetworkInterfaceResolver.evaluate(from:pinned:)` 单一真源。
struct LocalNetworkOutboundView: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var editor: ProfileEditorState
    @Environment(\.colorScheme) private var colorScheme

    private var positiveTextColor: Color {
        colorScheme == .dark ? .green : Color(red: 0.08, green: 0.48, blue: 0.22)
    }

    private var warningAccentColor: Color {
        colorScheme == .dark ? .orange : Color(red: 0.72, green: 0.36, blue: 0.0)
    }

    private var resolution: LocalDirectResolution {
        LocalNetworkInterfaceResolver.evaluate(
            from: model.localNetworkSnapshot,
            pinned: editor.values.localNetworkInterface
        )
    }

    private var showsClashTUNWebRTCHint: Bool {
        editor.values.outboundKind == .direct
            && editor.values.bypassSystemProxy
            && model.localNetworkSnapshot.hasActiveTunnel
            && !editor.values.spi.contains(.disableWebRTC)
            && resolution.onlineService != nil
    }

    var body: some View {
        localInterfacePickerRow
            .onAppear {
                model.ensureLocalNetworkExitIPsLoaded()
            }
        localInterfaceStatusCard
        if showsClashTUNWebRTCHint {
            clashTUNWebRTCHintBanner
        }
    }

    // MARK: - 网卡下拉与手动刷新

    private var localInterfacePickerRow: some View {
        let snapshot = model.localNetworkSnapshot
        let physicalServices = snapshot.physicalServices
        let primaryOnline = snapshot.primaryOnlinePhysicalService
        let savedPin = editor.values.localNetworkInterface
        let selectedServiceID = savedPin?.trimmedServiceID
        let hasOrphanSavedPin = selectedServiceID.map { id in
            !id.isEmpty && !physicalServices.contains(where: { $0.id == id })
        } ?? false

        let autoTitle: String = {
            if let primaryOnline {
                return L10n.text("自动（当前主网：%@ · %@）", primaryOnline.resolvedDisplayName, primaryOnline.interfaceName)
            }
            return L10n.text("自动（当前主网络）")
        }()

        let selection = Binding<String?>(
            get: {
                guard let id = editor.values.localNetworkInterface?.trimmedServiceID, !id.isEmpty else {
                    return nil
                }
                return id
            },
            set: { newServiceID in
                guard let newServiceID else {
                    editor.values.localNetworkInterface = nil
                    return
                }
                if let matched = physicalServices.first(where: { $0.id == newServiceID }) {
                    editor.values.localNetworkInterface = matched.pin
                }
            }
        )

        return LabeledContent {
            HStack(spacing: 6) {
                Picker("出网网卡", selection: selection) {
                    Text(autoTitle).tag(String?.none)
                    ForEach(physicalServices) { service in
                        Text(Self.interfaceOptionLabel(
                            for: service,
                            isPrimary: snapshot.isPrimaryOnlineService(service),
                            exitIPState: model.localNetworkExitIPState(for: service)
                        ))
                            .tag(String?.some(service.id))
                    }
                    if hasOrphanSavedPin, let savedPin {
                        let normalized = savedPin.normalized
                        Text(L10n.text("%@（%@ · 未找到）", normalized.resolvedDisplayName, normalized.trimmedInterfaceName))
                            .tag(String?.some(normalized.trimmedServiceID))
                    }
                }
                .labelsHidden()
                Button {
                    model.refreshLocalNetworks(forceExitIPRefresh: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(model.isRefreshingLocalNetworks)
                .help("重新扫描本机物理网卡并刷新公网出口 IP")
                .accessibilityLabel(Text("重新扫描本机物理网卡并刷新公网出口 IP"))
            }
        } label: {
            Text("出网网卡")
            Text("默认跟随主网络；可锁定到 Wi-Fi 热点或副网卡")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func interfaceOptionLabel(
        for service: NetworkServiceState,
        isPrimary: Bool,
        exitIPState: LocalNetworkExitIPState
    ) -> String {
        guard service.isOnline else {
            return L10n.text("%@（%@ · 未连接）", service.resolvedDisplayName, service.interfaceName)
        }
        switch exitIPState {
        case .resolved(let exitIP):
            if isPrimary {
                return L10n.text("%@（%@ · 出口 %@ · 主网）", service.resolvedDisplayName, service.interfaceName, exitIP)
            }
            return L10n.text("%@（%@ · 出口 %@）", service.resolvedDisplayName, service.interfaceName, exitIP)
        case .loading:
            if isPrimary {
                return L10n.text("%@（%@ · 检测出口 IP… · 主网）", service.resolvedDisplayName, service.interfaceName)
            }
            return L10n.text("%@（%@ · 检测出口 IP…）", service.resolvedDisplayName, service.interfaceName)
        case .failed:
            if isPrimary {
                return L10n.text("%@（%@ · 公网不可达 · 主网）", service.resolvedDisplayName, service.interfaceName)
            }
            return L10n.text("%@（%@ · 公网不可达）", service.resolvedDisplayName, service.interfaceName)
        }
    }

    // MARK: - 四态语义摘要卡

    @ViewBuilder
    private var localInterfaceStatusCard: some View {
        if model.isRefreshingLocalNetworks {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在重新读取本机物理网卡状态…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1))
        } else {
            switch resolution {
            case .automaticOnline(let service):
                onlineStatusCard(service: service, isolatedFromPrimary: nil)
            case .pinnedOnline(let service, let primaryService):
                let isolatedPrimary = (primaryService != nil && primaryService?.id != service.id) ? primaryService : nil
                onlineStatusCard(service: service, isolatedFromPrimary: isolatedPrimary)
            case .pinnedOffline(let service):
                dangerStatusCard(
                    title: L10n.text("已锁定的 %@（%@）当前未连接", service.resolvedDisplayName, service.interfaceName),
                    detail: L10n.text("启动时将严格拦截，绝不会偷偷切回主网或代理软件。请先连接目标网络后点击右侧刷新按钮。")
                )
            case .pinnedMissing(let pin):
                dangerStatusCard(
                    title: L10n.text("已锁定的 %@（%@）在系统中未找到", pin.resolvedDisplayName, pin.trimmedInterfaceName),
                    detail: L10n.text("启动时将严格拦截，绝不会偷偷切回主网或代理软件。请先连接目标网络后点击右侧刷新按钮。")
                )
            case .pinnedInvalid(let error):
                dangerStatusCard(
                    title: L10n.text("锁定的本机物理网卡配置无效，请重新选择出网网卡。"),
                    detail: error.description
                )
            case .automaticUnavailable:
                dangerStatusCard(
                    title: L10n.text("当前找不到可用的物理网络接口"),
                    detail: L10n.text("请先连接 Wi-Fi 或有线网卡，再点击右侧刷新按钮重试。")
                )
            }
        }
    }

    private func onlineStatusCard(service: NetworkServiceState, isolatedFromPrimary: NetworkServiceState?) -> some View {
        let isIsolated = isolatedFromPrimary != nil
        let exitIPState = model.localNetworkExitIPState(for: service)
        let candidates = LocalNetworkInterfaceResolver.candidateDNSServers(for: service)
        let dnsSummary = candidates.prefix(2).joined(separator: " / ")
        let bgColor = isIsolated ? Color.green.opacity(colorScheme == .dark ? 0.14 : 0.10) : Color.secondary.opacity(0.08)
        let borderColor = isIsolated ? Color.green.opacity(colorScheme == .dark ? 0.36 : 0.32) : Color.secondary.opacity(0.22)
        let titleColor: Color = isIsolated ? positiveTextColor : .primary
        let detailColor: Color = .secondary

        var technicalParts: [String] = []
        if let lanIP = service.primaryIPv4 {
            technicalParts.append(L10n.text("内网 %@", lanIP))
        }
        if let router = service.validRouter {
            technicalParts.append(L10n.text("网关 %@", router))
        }
        technicalParts.append(L10n.text("DNS %@（探活兜底）", dnsSummary))
        technicalParts.append(L10n.text("localhost 放行"))

        let headerLabel = Label {
            switch exitIPState {
            case .resolved(let exitIP):
                Text(L10n.text("%@（%@ · 出口 %@）", service.resolvedDisplayName, service.interfaceName, exitIP))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
            case .loading:
                HStack(spacing: 6) {
                    Text(L10n.text("%@（%@）", service.resolvedDisplayName, service.interfaceName))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    ProgressView().controlSize(.mini)
                    Text("正在检测公网出口 IP…")
                        .font(.caption)
                        .foregroundStyle(detailColor)
                        .lineLimit(1)
                }
            case .failed:
                Text(L10n.text("%@（%@ · 公网出口未获取到）", service.resolvedDisplayName, service.interfaceName))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } icon: {
            Image(systemName: DisplayText.interfaceSymbol(for: service.kind, isOnline: true))
                .font(.caption)
        }
        .foregroundStyle(titleColor)

        let badgeView = Group {
            if let primary = isolatedFromPrimary {
                statusPill(
                    title: L10n.text("已与主网 %@ 隔离", primary.interfaceName),
                    systemImage: "checkmark.shield",
                    tint: positiveTextColor
                )
            } else {
                statusPill(
                    title: L10n.text("当前主网络"),
                    systemImage: "network",
                    tint: .secondary
                )
            }
        }

        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    headerLabel
                    Spacer(minLength: 8)
                    badgeView
                }
                VStack(alignment: .leading, spacing: 5) {
                    headerLabel
                    badgeView
                }
            }

            Text(technicalParts.joined(separator: " · "))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(detailColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(bgColor))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(borderColor, lineWidth: 1))
    }

    private func statusPill(title: String, systemImage: String, tint: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(tint.opacity(0.12)))
            .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.75))
            .lineLimit(1)
            .fixedSize()
    }

    private func dangerStatusCard(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "xmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.28), lineWidth: 1))
    }

    // MARK: - Clash TUN 下 WebRTC 出口分裂一键关闭提醒

    private var clashTUNWebRTCHintBanner: some View {
        let messageRow = HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(warningAccentColor)
            Text("检测到本机运行虚拟隧道（如 Clash TUN），网页 WebRTC 的 UDP 流量默认不走代理；建议关闭 WebRTC 防止出口分裂。")
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }

        let actionButton = Button("一键关闭 WebRTC") {
            editor.userToggledWebRTC = true
            editor.values.spi.insert(.disableWebRTC)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .lineLimit(1)
        .fixedSize()

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                messageRow
                Spacer(minLength: 6)
                actionButton
            }
            VStack(alignment: .leading, spacing: 8) {
                messageRow
                HStack {
                    Spacer(minLength: 0)
                    actionButton
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.32), lineWidth: 1))
    }
}

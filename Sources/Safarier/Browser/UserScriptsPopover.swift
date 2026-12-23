import AppKit
import SafarierCore
import SafarierWebKit

/// 浏览器工具栏「油猴脚本与扩展」弹出面板（类 Violentmonkey 交互风格）：
/// 展示当前页面匹配的油猴脚本、提供按环境一键启停开关、即时热重载与刷新、导入脚本及扩展状态管理。
@MainActor
final class UserScriptsPopoverController: NSViewController {
    static let popoverWidth: CGFloat = 396

    private weak var windowController: BrowserWindowController?
    private var session: BrowserSession? { windowController?.session }
    private var statusBannerText: String?

    private let rootStack = NSStackView()
    private let scrollView = NSScrollView()
    private var scrollHeightConstraint: NSLayoutConstraint?
    private let listStack = NSStackView()
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private var scriptSwitchMap: [ObjectIdentifier: SafarierUserScriptRecord] = [:]
    private var extensionSwitchMap: [ObjectIdentifier: SafarierExtensionRecord] = [:]
    private var connectButtonMap: [ObjectIdentifier: UUID] = [:]
    private var commandButtonMap: [ObjectIdentifier: UserScriptMenuItem] = [:]

    init(windowController: BrowserWindowController) {
        self.windowController = windowController
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: Self.popoverWidth, height: 360))
        container.translatesAutoresizingMaskIntoConstraints = false

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10
        rootStack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        let innerWidth = Self.popoverWidth - 28

        // 顶部标题栏
        let iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: "puzzlepiece.extension.fill", accessibilityDescription: L10n.text("油猴脚本与扩展"))
        iconView.symbolConfiguration = .init(pointSize: 20, weight: .semibold)
        iconView.contentTintColor = .controlAccentColor
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: L10n.text("油猴脚本与扩展"))
        titleLabel.font = .boldSystemFont(ofSize: 14)
        titleLabel.textColor = .labelColor
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleStack = NSStackView(views: [titleLabel, subtitleLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        titleStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badgeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        badgeLabel.textColor = .secondaryLabelColor
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [iconView, titleStack, headerSpacer, badgeLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        // 列表滚动区（宽度锚定到 scrollView.contentView，避免经典滚动条裁切右侧开关）
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 8
        listStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedContainerView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(listStack)
        NSLayoutConstraint.activate([
            listStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: docView.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
        ])

        scrollView.documentView = docView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(scrollView)

        let heightConstraint = scrollView.heightAnchor.constraint(equalToConstant: 120)
        scrollHeightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            scrollView.widthAnchor.constraint(equalToConstant: innerWidth),
            heightConstraint,
            docView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
        ])

        // 状态提示栏
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.preferredMaxLayoutWidth = innerWidth
        statusLabel.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(statusLabel)
        statusLabel.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        // 底部快捷操作栏
        let importButton = NSButton(
            title: L10n.text("导入脚本…"),
            target: self,
            action: #selector(importScriptClicked(_:))
        )
        importButton.bezelStyle = .rounded
        importButton.controlSize = .small
        importButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: L10n.text("导入脚本…"))
        importButton.imagePosition = .imageLeading

        let reloadButton = NSButton(
            title: L10n.text("重载并刷新"),
            target: self,
            action: #selector(reloadAndRefreshClicked(_:))
        )
        reloadButton.bezelStyle = .rounded
        reloadButton.controlSize = .small
        reloadButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L10n.text("重载并刷新"))
        reloadButton.imagePosition = .imageLeading

        let managerButton = NSButton(
            title: L10n.text("环境管理器"),
            target: self,
            action: #selector(openManagerClicked(_:))
        )
        managerButton.bezelStyle = .rounded
        managerButton.controlSize = .small

        let updateButton = NSButton(title: "", target: self, action: #selector(checkForUpdatesClicked(_:)))
        updateButton.bezelStyle = .rounded
        updateButton.controlSize = .small
        updateButton.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: L10n.text("检查脚本更新"))
        updateButton.imagePosition = .imageOnly
        updateButton.toolTip = L10n.text("检查脚本更新")

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerRow = NSStackView(views: [importButton, reloadButton, updateButton, footerSpacer, managerButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 6
        footerRow.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        container.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: container.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.widthAnchor.constraint(equalToConstant: Self.popoverWidth),
        ])

        self.view = container
        rebuildContent()
    }

    func rebuildContent() {
        guard let windowController, let session else { return }
        let currentURL = windowController.displayURL
        let profileID = session.profile.id
        let hostText = currentURL?.host ?? L10n.text("起始页面")
        subtitleLabel.stringValue = L10n.text("当前环境：%@ · %@", session.profile.name, hostText)

        for arranged in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }
        scriptSwitchMap.removeAll()
        extensionSwitchMap.removeAll()
        connectButtonMap.removeAll()
        commandButtonMap.removeAll()
        let commands = session.userScriptRuntime?.menuItems(in: windowController.webView) ?? []

        let scripts = (try? session.workspace.userScriptRecords()) ?? []
        let extensions = (try? session.workspace.extensionRecords()) ?? []
        let loadedScriptIDs = Set(session.userScriptRuntime?.loadedScripts.map(\.id) ?? [])
        let needsPageRefresh = currentURL != nil && windowController.committedScriptGeneration < session.userScriptReloadGeneration

        let sortedScripts = scripts.sorted { lhs, rhs in
            let lMatch = currentURL.map { UserScriptMatcher.matches(url: $0, metadata: lhs.metadata) } ?? false
            let rMatch = currentURL.map { UserScriptMatcher.matches(url: $0, metadata: rhs.metadata) } ?? false
            if lMatch != rMatch { return lMatch }
            let lEnabled = lhs.isEnabled(for: profileID)
            let rEnabled = rhs.isEnabled(for: profileID)
            if lEnabled != rEnabled { return lEnabled }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        let matchedEnabledCount = sortedScripts.filter { script in
            script.isEnabled(for: profileID) && (currentURL.map { UserScriptMatcher.matches(url: $0, metadata: script.metadata) } ?? false)
        }.count
        if matchedEnabledCount > 0 && needsPageRefresh {
            badgeLabel.stringValue = L10n.text("当前页匹配 %lld（待刷新）", matchedEnabledCount)
        } else {
            badgeLabel.stringValue = L10n.text("当前页匹配 %lld", matchedEnabledCount)
        }

        if sortedScripts.isEmpty {
            let emptyLabel = NSTextField(wrappingLabelWithString: L10n.text("还没有安装油猴脚本。点击下方「导入脚本…」添加 .user.js 文件。"))
            emptyLabel.font = .systemFont(ofSize: 12)
            emptyLabel.textColor = .secondaryLabelColor
            emptyLabel.preferredMaxLayoutWidth = Self.popoverWidth - 28
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            listStack.addArrangedSubview(emptyLabel)
            emptyLabel.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        } else {
            let sectionLabel = makeSectionHeader(L10n.text("油猴脚本（%lld）", sortedScripts.count))
            listStack.addArrangedSubview(sectionLabel)
            for script in sortedScripts {
                let isMatched = currentURL.map { UserScriptMatcher.matches(url: $0, metadata: script.metadata) } ?? false
                let isEnabled = script.isEnabled(for: profileID)
                let isLoaded = loadedScriptIDs.contains(script.id)
                let row = makeScriptRow(
                    script,
                    profileID: profileID,
                    isEnabled: isEnabled,
                    isMatched: isMatched,
                    isLoaded: isLoaded,
                    needsPageRefresh: needsPageRefresh
                )
                listStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
                for item in commands where item.scriptID == script.id {
                    let button = makeCommandButton(item)
                    listStack.addArrangedSubview(button)
                    button.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
                }
            }
            if session.userScriptRuntime?.notificationsRefused == true {
                let hint = NSTextField(wrappingLabelWithString: L10n.text("系统没有允许 Safarier 显示通知，脚本的通知不会出现。可以在「系统设置 → 通知」里打开。"))
                hint.font = .systemFont(ofSize: 11)
                hint.textColor = .systemOrange
                hint.preferredMaxLayoutWidth = Self.popoverWidth - 28
                listStack.addArrangedSubview(hint)
            }
        }

        if !extensions.isEmpty {
            let extHeader = makeSectionHeader(L10n.text("已安装扩展（%lld）", extensions.count))
            listStack.addArrangedSubview(extHeader)
            for ext in extensions {
                // Off until the user has confirmed the permissions it asks for now.
                let isEnabled = session.workspace.isExtensionEnabled(ext, for: profileID)
                let loadState = session.extensionRuntime?.states[ext.id]
                let row = makeExtensionRow(ext, isEnabled: isEnabled, loadState: loadState)
                listStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
            }
        }

        if let statusBannerText, !statusBannerText.isEmpty {
            statusLabel.stringValue = statusBannerText
            statusLabel.isHidden = false
        } else {
            statusLabel.isHidden = true
        }

        listStack.layoutSubtreeIfNeeded()
        let contentHeight = min(280, max(72, listStack.fittingSize.height + 4))
        scrollHeightConstraint?.constant = contentHeight

        rootStack.layoutSubtreeIfNeeded()
        let totalHeight = max(180, rootStack.fittingSize.height)
        preferredContentSize = NSSize(width: Self.popoverWidth, height: totalHeight)
    }

    /// A command the script registered for this page (`GM_registerMenuCommand`).
    private func makeCommandButton(_ item: UserScriptMenuItem) -> NSButton {
        let button = NSButton(title: item.name, target: self, action: #selector(commandClicked(_:)))
        button.isBordered = false
        button.alignment = .left
        button.font = .systemFont(ofSize: 12)
        button.image = NSImage(systemSymbolName: "chevron.right.circle", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.lineBreakMode = .byTruncatingTail
        button.toolTip = item.title.isEmpty ? item.name : item.title
        button.keyEquivalent = item.accessKey
        button.keyEquivalentModifierMask = []
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        commandButtonMap[ObjectIdentifier(button)] = item
        return button
    }

    @objc private func commandClicked(_ sender: NSButton) {
        guard let item = commandButtonMap[ObjectIdentifier(sender)] else { return }
        session?.userScriptRuntime?.run(item)
        // While the panel is shown, this closes it.
        if item.closesPanel { windowController?.showUserScriptsPopover(nil) }
    }

    private func makeSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func makeScriptRow(
        _ record: SafarierUserScriptRecord,
        profileID: UUID,
        isEnabled: Bool,
        isMatched: Bool,
        isLoaded: Bool,
        needsPageRefresh: Bool
    ) -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.cornerRadius = 8
        card.layer?.cornerCurve = .continuous
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        let dot = NSImageView()
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        dot.symbolConfiguration = .init(pointSize: 8, weight: .regular)
        if !isEnabled {
            dot.contentTintColor = .tertiaryLabelColor
        } else if !isLoaded || (isMatched && needsPageRefresh) {
            dot.contentTintColor = .systemOrange
        } else if isMatched {
            dot.contentTintColor = .systemGreen
        } else {
            dot.contentTintColor = .systemBlue
        }
        dot.setContentHuggingPriority(.required, for: .horizontal)
        dot.setContentCompressionResistancePriority(.required, for: .horizontal)

        let nameLabel = NSTextField(labelWithString: "\(record.name) v\(record.version)")
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = isEnabled ? .labelColor : .secondaryLabelColor
        nameLabel.maximumNumberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var detailParts: [String] = []
        detailParts.append(isMatched ? L10n.text("匹配当前页") : L10n.text("未匹配当前页"))
        if !isEnabled {
            detailParts.append(record.enabledForAllProfiles && record.disabledProfileIDs.contains(profileID) ? L10n.text("全局已排除") : L10n.text("未启用"))
        } else if !isLoaded {
            switch session?.userScriptRuntime?.dependencyStates[record.id] {
            case .downloading?: detailParts.append(L10n.text("正在下载所需文件"))
            case .failed(let reason)?: detailParts.append(L10n.text("所需文件下载失败：%@", reason))
            case nil: detailParts.append(L10n.text("已启用待重载"))
            }
        } else if isMatched && needsPageRefresh {
            detailParts.append(L10n.text("已启用待刷新"))
        } else {
            detailParts.append(L10n.text("运行时已加载"))
        }
        if record.enabledForAllProfiles && !record.disabledProfileIDs.contains(profileID) {
            detailParts.append(L10n.text("全部环境"))
        }
        if let host = session?.userScriptRuntime?.refusedHosts[record.id] {
            detailParts.append(L10n.text("已拒绝访问 %@", host))
        }
        let matchPreview = (record.matches + record.includes).first ?? ""
        if !matchPreview.isEmpty {
            detailParts.append(matchPreview)
        }

        let detailLabel = NSTextField(labelWithString: detailParts.joined(separator: " · "))
        detailLabel.font = .systemFont(ofSize: 10)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 1
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [nameLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let toggle = NSSwitch()
        toggle.controlSize = .small
        toggle.state = isEnabled ? .on : .off
        toggle.target = self
        toggle.action = #selector(scriptSwitchToggled(_:))
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)
        scriptSwitchMap[ObjectIdentifier(toggle)] = record

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var views: [NSView] = [dot, textStack, spacer]
        if let store = session?.userScriptRuntime?.connectStore, !store.decisions(profileID: profileID, scriptID: record.id).isEmpty {
            let button = NSButton(title: "", target: self, action: #selector(connectButtonClicked(_:)))
            button.image = NSImage(systemSymbolName: "network", accessibilityDescription: L10n.text("网站权限"))
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.toolTip = L10n.text("网站权限")
            button.setContentHuggingPriority(.required, for: .horizontal)
            connectButtonMap[ObjectIdentifier(button)] = record.id
            views.append(button)
        }
        let row = NSStackView(views: views + [toggle])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            row.topAnchor.constraint(equalTo: card.topAnchor),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        return card
    }

    private func makeExtensionRow(
        _ record: SafarierExtensionRecord,
        isEnabled: Bool,
        loadState: WebExtensionLoadState?
    ) -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.cornerRadius = 8
        card.layer?.cornerCurve = .continuous
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = NSTextField(labelWithString: "\(record.name) v\(record.version)")
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = isEnabled ? .labelColor : .secondaryLabelColor
        nameLabel.maximumNumberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusText: String
        switch loadState {
        case .loaded:
            statusText = isEnabled ? L10n.text("运行时已加载") : L10n.text("运行时已加载（配置已停用）")
        case .failed(let reason):
            statusText = L10n.text("加载失败：%@", reason)
        case .pending:
            statusText = L10n.text("加载中…")
        case nil:
            statusText = isEnabled ? L10n.text("已启用（重启生效）") : L10n.text("未启用")
        }

        let detailLabel = NSTextField(labelWithString: statusText)
        detailLabel.font = .systemFont(ofSize: 10)
        if case .failed = loadState {
            detailLabel.textColor = .systemRed
        } else {
            detailLabel.textColor = .secondaryLabelColor
        }
        detailLabel.maximumNumberOfLines = 1
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [nameLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let toggle = NSSwitch()
        toggle.controlSize = .small
        toggle.state = isEnabled ? .on : .off
        toggle.target = self
        toggle.action = #selector(extensionSwitchToggled(_:))
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)
        extensionSwitchMap[ObjectIdentifier(toggle)] = record

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [textStack, spacer, toggle])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            row.topAnchor.constraint(equalTo: card.topAnchor),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        return card
    }

    @objc private func scriptSwitchToggled(_ sender: NSSwitch) {
        guard let session, let record = scriptSwitchMap[ObjectIdentifier(sender)] else { return }
        let enable = sender.state == .on
        do {
            if enable {
                try session.workspace.enableUserScript(record.id, for: session.profile.id)
            } else {
                try session.workspace.disableUserScript(record.id, for: session.profile.id)
            }
            _ = session.reloadUserScripts()
            session.onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: session.workspace.root))
            statusBannerText = enable
                ? L10n.text("已启用「%@」并热重载，刷新网页后生效。", record.name)
                : L10n.text("已停用「%@」并热重载，刷新网页后生效。", record.name)
        } catch {
            statusBannerText = L10n.text("更新油猴脚本状态失败：%@", error.localizedDescription)
        }
        rebuildContent()
    }

    @objc private func connectButtonClicked(_ sender: NSButton) {
        guard let scriptID = connectButtonMap[ObjectIdentifier(sender)] else { return }
        connectMenu(for: scriptID).popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    /// Every remembered decision of one script; choosing one forgets it.
    func connectMenu(for scriptID: UUID) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let hint = NSMenuItem(title: L10n.text("点按一项可以撤销，脚本下次访问时会重新询问。"), action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        guard let session, let store = session.userScriptRuntime?.connectStore else { return menu }
        for (host, decision) in store.decisions(profileID: session.profile.id, scriptID: scriptID).sorted(by: { $0.key < $1.key }) {
            let title = host == UserScriptConnectStore.allHosts
                ? L10n.text("允许访问所有网站")
                : decision == .allow ? L10n.text("允许访问 %@", host) : L10n.text("禁止访问 %@", host)
            let item = NSMenuItem(title: title, action: #selector(forgetConnectDecision(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [scriptID.uuidString, host]
            menu.addItem(item)
        }
        return menu
    }

    @objc private func forgetConnectDecision(_ sender: NSMenuItem) {
        guard let session, let target = sender.representedObject as? [String], target.count == 2, let scriptID = UUID(uuidString: target[0]) else { return }
        do {
            try session.userScriptRuntime?.connectStore.set(nil, host: target[1], profileID: session.profile.id, scriptID: scriptID)
        } catch {
            statusBannerText = L10n.text("更新油猴脚本状态失败：%@", error.localizedDescription)
        }
        rebuildContent()
    }

    @objc private func extensionSwitchToggled(_ sender: NSSwitch) {
        guard let session, let record = extensionSwitchMap[ObjectIdentifier(sender)] else { return }
        guard sender.state == .off else {
            // Turning one on always asks first; the sheet belongs to the window because this panel may close meanwhile.
            windowController?.confirmEnablingExtension(record)
            return
        }
        do {
            try session.workspace.disableExtension(record.id, for: session.profile.id)
            session.onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: session.workspace.root))
            if let runtime = session.extensionRuntime {
                let result = runtime.unload(record)
                switch result {
                case .unloaded, .notLoaded:
                    statusBannerText = L10n.text("已停用扩展「%@」。", record.name)
                case .failed(let reason):
                    statusBannerText = L10n.text("扩展「%@」已从配置停用，但运行时卸载失败：%@（重启环境后生效）。", record.name, reason)
                }
            } else {
                statusBannerText = L10n.text("已停用扩展「%@」，重启环境后生效。", record.name)
            }
            session.refreshOpenUserScriptsPopovers()
            rebuildContent()
        } catch {
            statusBannerText = L10n.text("更新扩展状态失败：%@", error.localizedDescription)
            rebuildContent()
        }
    }

    @objc private func importScriptClicked(_ sender: Any?) {
        windowController?.loadUserScript(sender)
    }

    @objc private func checkForUpdatesClicked(_ sender: NSButton) {
        guard let windowController else { return }
        sender.isEnabled = false
        statusBannerText = L10n.text("正在检查脚本更新…")
        rebuildContent()
        Task { @MainActor [weak self, weak sender] in
            let result = await windowController.checkForUserScriptUpdates()
            sender?.isEnabled = true
            self?.statusBannerText = result
            self?.rebuildContent()
        }
    }

    @objc private func reloadAndRefreshClicked(_ sender: Any?) {
        guard let windowController, let session else { return }
        let count = session.reloadUserScripts().count
        if let extRuntime = session.extensionRuntime {
            Task { @MainActor [weak self, weak windowController] in
                _ = await extRuntime.reloadAll()
                windowController?.reloadPage(sender)
                self?.statusBannerText = L10n.text("已热重载 %lld 个油猴脚本与扩展并刷新当前页面。", count)
                self?.rebuildContent()
            }
        } else {
            windowController.reloadPage(sender)
            statusBannerText = L10n.text("已热重载 %lld 个油猴脚本并刷新当前页面。", count)
            rebuildContent()
        }
    }

    @objc private func openManagerClicked(_ sender: Any?) {
        NSApp.sendAction(#selector(BrowserActions.openManager(_:)), to: nil, from: sender)
    }
}

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

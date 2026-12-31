import AppKit
import SwiftUI
import XCTest
import SafarierCore
import SafarierNetwork
import SafarierWebKit
@testable import Safarier

@MainActor
final class InlineProfileEditorTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("inline-editor-\(UUID())")
        workspace = SafarierWorkspace(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func insert(_ name: String) throws -> Profile {
        let profile = Profile(name: name, mode: .persistent)
        try workspace.profiles.insert(profile)
        return profile
    }

    func testDraftSurvivesSelectionAndSavesOnlyItsProfile() async throws {
        let first = try insert("First")
        let second = try insert("Second")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: first)
        editor.values.name = "Renamed"
        editor.values.languageSource = .custom
        editor.values.languages = "en-US, en"
        editor.values.startupTabs = [StartupTabDraft(url: "example.com")]
        editor.values.notes = "A note"
        model.selection = .profile(second.id)
        XCTAssertTrue(model.editor(for: first) === editor)
        XCTAssertTrue(editor.hasChanges)
        XCTAssertEqual(try workspace.profiles.record(id: first.id), first, "草稿不自动写盘")
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let record = try XCTUnwrap(workspace.profiles.record(id: first.id))
        XCTAssertEqual(record.name, "Renamed")
        XCTAssertEqual(record.languages, ["en-US", "en"])
        XCTAssertEqual(record.startURL?.absoluteString, "https://example.com")
        XCTAssertEqual(record.notes, "A note")
        XCTAssertEqual(record.id, first.id)
        XCTAssertEqual(record.mode, first.mode)
        XCTAssertEqual(record.createdAt, first.createdAt)
        XCTAssertEqual(model.selection, .profile(second.id), "保存不把用户拉回原来的环境")
        XCTAssertEqual(try workspace.profiles.record(id: second.id), second)
        XCTAssertFalse(editor.hasChanges)
        XCTAssertFalse(editor.isSaving)
    }

    func testInvalidInputStaysInDraftAndResetUsesLatestRecord() async throws {
        let original = try insert("Original")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        editor.values.languageSource = .custom
        editor.values.languages = " , "
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(saved)
        XCTAssertNotNil(editor.errorText)
        XCTAssertEqual(editor.values.languages, " , ")
        XCTAssertEqual(try workspace.profiles.record(id: original.id), original)
        XCTAssertNil(model.duplicate(original), "不复制未保存草稿背后的旧设置")

        var external = original
        external.name = "External"
        try workspace.profiles.update(external)
        model.reload()
        XCTAssertEqual(editor.values.languages, " , ", "重新读取不覆盖未完成输入")
        editor.reset(to: try XCTUnwrap(model.profile(original.id)))
        XCTAssertEqual(editor.values.name, "External")
        XCTAssertFalse(editor.hasChanges)
        XCTAssertNil(editor.errorText)
    }

    func testExternalEditDuringValidationIsNotOverwritten() async throws {
        let original = try insert("Original")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        editor.values.outboundKind = .custom
        editor.values.customJSON = CustomOutbound.defaultJSON
        editor.values.name = "Draft"
        let validator = root.appendingPathComponent("validator")
        try Data("#!/bin/sh\n/bin/sleep 0.2\nexit 0\n".utf8).write(to: validator)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: validator.path)
        let saving = Task { await editor.save(using: model, selectSavedProfile: false, executableURL: validator) }
        while !editor.isSaving { await Task.yield() }
        var external = original
        external.notes = "Externally changed"
        try workspace.profiles.update(external)
        let saved = await saving.value
        XCTAssertFalse(saved)
        XCTAssertEqual(try workspace.profiles.record(id: original.id), external)
        XCTAssertEqual(editor.values.name, "Draft")
        XCTAssertEqual(model.profile(original.id), external)
        XCTAssertNotNil(editor.errorText)
        XCTAssertFalse(editor.isSaving)
    }

    func testCleanDraftTracksReloadAndDeletedProfileCannotBeResurrected() async throws {
        let original = try insert("Original")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        var external = original
        external.name = "Updated"
        try workspace.profiles.update(external)
        model.reload()
        XCTAssertEqual(editor.values.name, "Updated")
        XCTAssertFalse(editor.hasChanges)
        editor.values.name = "Draft"
        try workspace.profiles.delete(id: original.id)
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(saved)
        XCTAssertNil(try workspace.profiles.record(id: original.id))
        XCTAssertNil(model.profile(original.id))
    }

    func testCreationAndProxyValidationKeepExistingContracts() async throws {
        let model = ManagerModel(workspace: workspace)
        let editor = ProfileEditorState(original: nil)
        editor.values.name = "New"
        editor.values.mode = .ephemeral
        editor.values.outboundKind = .proxy
        let rejected = await editor.save(using: model, selectSavedProfile: true)
        XCTAssertFalse(rejected)
        XCTAssertTrue(try workspace.profiles.all().isEmpty)
        editor.values.outboundKind = .direct
        let saved = await editor.save(using: model, selectSavedProfile: true)
        XCTAssertTrue(saved)
        let profile = try XCTUnwrap(workspace.profiles.all().first)
        XCTAssertEqual(profile.mode, .ephemeral)
        XCTAssertEqual(model.selection, .profile(profile.id))
    }

    func testDirectProfileKeepsFollowExitRegion() throws {
        let proxyID = UUID()
        let original = Profile(name: "Bound", mode: .persistent, proxyID: proxyID,
                               followProxyLanguages: true, followProxyTimeZone: true)
        var values = ProfileEditorValues(original: original)
        values.outboundKind = .direct
        XCTAssertEqual(values.languageSource, .proxy)
        XCTAssertEqual(values.timeZoneSource, .proxy)
        let saved = try values.profile(original: original)
        XCTAssertTrue(saved.followProxyLanguages)
        XCTAssertTrue(saved.followProxyTimeZone)
        XCTAssertFalse(saved.hasOutboundProxy)
        try saved.validate()

        var fresh = ProfileEditorValues(original: nil)
        fresh.name = "VPN"
        fresh.timeZoneSource = .proxy
        let created = try fresh.profile(original: nil)
        XCTAssertTrue(created.followProxyTimeZone)
        XCTAssertEqual(DisplayText.timeZone(of: created), DisplayText.followExitIP)

        // A new environment follows by itself when a proxy is chosen. Back to direct, that ends; a custom value stays.
        fresh.languageSource = .custom
        fresh.resetFollowProxyRegion()
        XCTAssertEqual(fresh.timeZoneSource, .system)
        XCTAssertEqual(fresh.languageSource, .custom)
    }

    func testInlineEditPreservesChainedProxyAndConnectionPath() async throws {
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, upstream: .proxy(entry.id))
        try workspace.insertProxy(entry)
        try workspace.insertProxy(exit)
        let profile = Profile(name: "Chained", mode: .ephemeral, proxyID: exit.id)
        try workspace.profiles.insert(profile)
        let model = ManagerModel(workspace: workspace, credentials: InMemoryCredentialStore())
        let editor = model.editor(for: profile)
        XCTAssertEqual(editor.values.outboundKind, .proxy)
        let selected = try XCTUnwrap(editor.values.proxyID.flatMap(model.proxy))
        XCTAssertEqual(selected.upstream, .proxy(entry.id))
        XCTAssertEqual(model.connectionPath(selected), "Entry → Exit → 网站")

        editor.values.notes = "Edited inline"
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let record = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertEqual(record.proxyID, exit.id)
        XCTAssertEqual(record.notes, "Edited inline")
        XCTAssertEqual(try workspace.proxies.record(id: exit.id), exit)
        XCTAssertFalse(editor.hasChanges)
    }

    func testStartupTabsSaveOrderPauseResetAndDeletion() async throws {
        let original = try insert("Startup")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        let first = StartupTabDraft(url: "example.com/first")
        let paused = StartupTabDraft(url: "example.com/paused", isEnabled: false)
        let third = StartupTabDraft(url: "example.com/third")
        editor.values.startupTabs = [third, paused, first]
        XCTAssertTrue(editor.hasChanges)
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let record = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertEqual(record.startupTabs.map(\.id), [third.id, paused.id, first.id])
        XCTAssertEqual(record.startupTabs.map(\.isEnabled), [true, false, true])
        XCTAssertEqual(record.startupURLs.map(\.absoluteString), ["https://example.com/third", "https://example.com/first"])
        XCTAssertFalse(editor.hasChanges)
        editor.values.startupTabs.removeAll()
        editor.reset(to: record)
        XCTAssertEqual(editor.values.startupTabs.map(\.id), [third.id, paused.id, first.id])
        for index in editor.values.startupTabs.indices { editor.values.startupTabs[index].isEnabled = false }
        let pausedSaved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(pausedSaved)
        XCTAssertNil(try workspace.profiles.record(id: original.id)?.startURL)
        editor.values.startupTabs.removeAll()
        let cleared = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(cleared)
        XCTAssertEqual(try workspace.profiles.record(id: original.id)?.startupTabs, [])
    }

    func testInvalidPausedStartupTabKeepsDraftAndReportsRow() async throws {
        let original = try insert("Invalid startup")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        editor.values.startupTabs = [StartupTabDraft(url: "example.com"), StartupTabDraft(url: "not a URL", isEnabled: false)]
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(saved)
        XCTAssertTrue(editor.errorText?.contains("2") == true)
        XCTAssertEqual(editor.values.startupTabs[1].url, "not a URL")
        XCTAssertEqual(try workspace.profiles.record(id: original.id), original)
        editor.values.startupTabs[1].url = ""
        let emptySaved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(emptySaved, "新增的空行应提示填写或删除，不能静默丢弃")
    }

    func testStartupTabsSectionOrderPromoteReorderAndInlineValidation() {
        let first = StartupTabDraft(url: "https://example.com/1", isEnabled: false)
        let second = StartupTabDraft(url: "https://example.com/2", isEnabled: true)
        let third = StartupTabDraft(url: "https://example.com/3", isEnabled: true)
        var tabs = [first, second, third]

        XCTAssertEqual(StartupTabsSection.firstEnabledID(in: tabs), second.id)
        XCTAssertNil(StartupTabsSection.enabledOrder(of: first.id, in: tabs))
        XCTAssertEqual(StartupTabsSection.enabledOrder(of: second.id, in: tabs), 1)
        XCTAssertEqual(StartupTabsSection.enabledOrder(of: third.id, in: tabs), 2)

        StartupTabsSection.move(&tabs, id: third.id, by: -1)
        XCTAssertEqual(tabs.map(\.id), [first.id, third.id, second.id])
        StartupTabsSection.move(&tabs, id: first.id, by: -1)
        XCTAssertEqual(tabs.map(\.id), [first.id, third.id, second.id], "越界上移不应改变顺序")

        StartupTabsSection.reorder(&tabs, moving: second.id, to: first.id)
        XCTAssertEqual(tabs.map(\.id), [second.id, first.id, third.id])

        StartupTabsSection.moveToTop(&tabs, id: first.id)
        XCTAssertEqual(tabs.first?.id, first.id)
        XCTAssertEqual(tabs.first?.isEnabled, true, "设为首个主页时应同时启用该页签")
        XCTAssertEqual(StartupTabsSection.firstEnabledID(in: tabs), first.id)

        let typingInvalid = StartupTabDraft(url: "https://")
        XCTAssertFalse(
            StartupTabsSection.shouldShowInlineError(tab: typingInvalid, focusedID: typingInvalid.id, touchedIDs: [typingInvalid.id], showsAll: false),
            "正在输入且未失焦时不应中途报错"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldShowInlineError(tab: typingInvalid, focusedID: nil, touchedIDs: [typingInvalid.id], showsAll: false),
            "失焦后非空无效网址应显示行内提示"
        )
        let emptyPending = StartupTabDraft(url: "   ")
        XCTAssertFalse(
            StartupTabsSection.shouldShowInlineError(tab: emptyPending, focusedID: nil, touchedIDs: [emptyPending.id], pendingIDs: [emptyPending.id], showsAll: false),
            "未提交前新增空白行不主动标红"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldShowInlineError(tab: emptyPending, focusedID: nil, touchedIDs: [emptyPending.id], pendingIDs: [], showsAll: false),
            "已有页签被清空后失焦应标红提示"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldShowInlineError(tab: emptyPending, focusedID: emptyPending.id, touchedIDs: [], pendingIDs: [emptyPending.id], showsAll: true),
            "触发保存校验时空白行应标红提示"
        )
        XCTAssertFalse(
            StartupTabsSection.shouldShowInlineError(tab: second, focusedID: nil, touchedIDs: [second.id], showsAll: true),
            "合法网址任何时候都不应显示错误"
        )

        var pendingIDs: Set<UUID> = []
        var touchedIDs: Set<UUID> = []
        let addedID = StartupTabsSection.prepareAddTab(&tabs, pendingIDs: &pendingIDs)
        XCTAssertEqual(tabs.count, 4)
        XCTAssertEqual(
            StartupTabsSection.prepareAddTab(&tabs, pendingIDs: &pendingIDs),
            addedID,
            "已有未填写的新增空白行时应复用，不再重复堆叠空行"
        )
        XCTAssertEqual(tabs.count, 4)

        tabs[3].url = "   "
        XCTAssertTrue(
            StartupTabsSection.handleBlur(&tabs, pendingIDs: &pendingIDs, touchedIDs: &touchedIDs, blurredID: addedID),
            "未填地址的新增页签失焦时应自动撤销新增"
        )
        XCTAssertEqual(tabs.count, 3)
        XCTAssertFalse(pendingIDs.contains(addedID))

        let filledID = StartupTabsSection.prepareAddTab(&tabs, pendingIDs: &pendingIDs)
        tabs[3].url = "example.com/new"
        XCTAssertFalse(
            StartupTabsSection.handleBlur(&tabs, pendingIDs: &pendingIDs, touchedIDs: &touchedIDs, blurredID: filledID),
            "已填写地址的新增页签失焦时应保留"
        )
        XCTAssertEqual(tabs.count, 4)
        XCTAssertTrue(touchedIDs.contains(filledID))
        tabs.removeLast()

        let snapshot = StartupTabsSection.DeletedTabSnapshot(tab: third, index: 2, remainingIDs: [first.id, second.id])
        tabs.removeAll { $0.id == third.id }
        XCTAssertTrue(StartupTabsSection.restoreDeleted(&tabs, from: snapshot))
        XCTAssertEqual(tabs.map(\.id), [first.id, second.id, third.id])
        XCTAssertFalse(
            StartupTabsSection.restoreDeleted(&tabs, from: snapshot),
            "若该页签标识已存在（例如外部还原后），撤销删除不得插入重复项"
        )
        XCTAssertEqual(tabs.count, 3)

        // 回归：删除末行后，残留的 NSTextField 绑定回读或写入绝不能触发数组越界崩溃。
        let tabsBinding = Binding(get: { tabs }, set: { tabs = $0 })
        let lastTab = tabs[2]
        let safeURL = StartupTabsSection.urlBinding(for: lastTab.id, fallback: lastTab.url, in: tabsBinding)
        let safeEnabled = StartupTabsSection.enabledBinding(for: lastTab.id, fallback: lastTab.isEnabled, in: tabsBinding)
        tabs.removeLast()
        XCTAssertEqual(safeURL.wrappedValue, lastTab.url)
        safeURL.wrappedValue = "https://should-not-crash.example.com"
        XCTAssertEqual(safeEnabled.wrappedValue, lastTab.isEnabled)
        safeEnabled.wrappedValue = false
        XCTAssertEqual(tabs.count, 2, "写入已删除行的安全绑定不应改动剩余项")
    }

    @MainActor
    func testStartupTabsOutsideClickResignDecision() {
        let container = NSView()
        let activeField = NSTextField(string: "")
        activeField.isEditable = true
        let fieldEditor = NSTextView()
        fieldEditor.isEditable = true
        activeField.addSubview(fieldEditor)

        let staticLabel = NSTextField(labelWithString: "静态标签")
        let otherInput = NSTextField(string: "")
        otherInput.isEditable = true
        let emptyBackground = NSView()

        container.addSubview(activeField)
        container.addSubview(staticLabel)
        container.addSubview(otherInput)
        container.addSubview(emptyBackground)

        XCTAssertFalse(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: activeField),
            "点击当前输入框自身不应失焦"
        )
        XCTAssertFalse(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: fieldEditor),
            "点击当前字段编辑器不应失焦"
        )
        XCTAssertFalse(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: otherInput),
            "点击另一个可编辑输入框应交由 AppKit 转移焦点"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: emptyBackground),
            "点击表单空白区域应主动结束编辑"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: staticLabel),
            "点击非可编辑静态文本标签也应主动结束编辑"
        )

        let filledTab = StartupTabDraft(url: "https://example.com", isEnabled: true)
        let emptyTab = StartupTabDraft(url: "", isEnabled: true)
        XCTAssertTrue(
            StartupTabsSection.canDragWholeRow(tab: filledTab, totalCount: 2, focusedID: nil),
            "多行且非编辑聚焦态时应允许按住整行任意区域拖拽排序"
        )
        XCTAssertFalse(
            StartupTabsSection.canDragWholeRow(tab: filledTab, totalCount: 2, focusedID: filledTab.id),
            "正在编辑该行网址时应保留原生文本选字，不启用整行拖拽"
        )
        XCTAssertFalse(
            StartupTabsSection.canDragWholeRow(tab: filledTab, totalCount: 1, focusedID: nil),
            "仅有单行启动页签时不应启用整行拖拽"
        )
        XCTAssertFalse(
            StartupTabsSection.canDragWholeRow(tab: emptyTab, totalCount: 2, focusedID: nil),
            "空白待输入行应保持输入框直接可编辑"
        )
    }

    func testInlineEditorSavesBypassSystemProxyAndClearsOnProxySwitch() async throws {
        let original = try insert("LocalDirect")
        let proxy = ProxySettings(name: "SOCKS", kind: .socks5, host: "192.0.2.1", port: 1080)
        try workspace.proxies.insert(proxy)

        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        XCTAssertFalse(editor.values.bypassSystemProxy)
        editor.values.bypassSystemProxy = true
        XCTAssertTrue(editor.hasChanges)

        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let stored = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertTrue(stored.bypassSystemProxy)
        if case .localDirect(.automatic) = model.proxyBinding(for: stored) {
            XCTAssertEqual(DisplayText.proxyName(.localDirect(.automatic(isAvailable: true))), "本机网络")
        } else {
            XCTFail("开启绕过系统代理后应展示为 localDirect(.automatic)")
        }

        editor.values.outboundKind = .proxy
        editor.values.proxyID = proxy.id
        let savedProxy = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(savedProxy)
        let afterProxy = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertEqual(afterProxy.proxyID, proxy.id)
        XCTAssertFalse(afterProxy.bypassSystemProxy, "切换到独立代理后应自动关闭本机网络直连标志")
        XCTAssertNil(afterProxy.localNetworkInterface, "切换到独立代理后应自动清除网卡锁定")
    }

    func testPinnedLocalInterfaceSidebarDisplayAndLaunchRecheckGuard() async throws {
        let wifiPin = LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "Wi-Fi", interfaceName: "en0")
        let profile = Profile(
            name: "热点业务号",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: wifiPin
        )
        try workspace.profiles.insert(profile)

        final class SnapshotBox: @unchecked Sendable {
            var snapshot: NetworkStateSnapshot
            init(_ snapshot: NetworkStateSnapshot) { self.snapshot = snapshot }
        }

        let onlineSnapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi"],
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1"),
                NetworkServiceState(id: "svc-wifi", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: ["172.20.10.2"], router: "172.20.10.1"),
            ],
            hasActiveTunnel: true
        )
        let offlineSnapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi"],
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1"),
                NetworkServiceState(id: "svc-wifi", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: []),
            ],
            hasActiveTunnel: true
        )

        let box = SnapshotBox(onlineSnapshot)
        let model = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { box.snapshot },
            syncInitialLocalNetworkSnapshot: true
        )

        // 1. 副网卡在线态：侧边栏区分展示 Wi-Fi (en0) 且目标可用；前后空白 serviceID 与正式匹配一致
        let onlineBinding = model.proxyBinding(for: profile)
        XCTAssertEqual(DisplayText.proxyName(onlineBinding), "本机 · Wi-Fi (en0)")
        XCTAssertTrue(model.isLocalDirectTargetAvailable(for: profile))
        XCTAssertTrue(model.localNetworkSnapshot.hasActiveTunnel)

        let paddedProfile = Profile(
            name: "空白服务ID",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: LocalNetworkInterfacePin(serviceID: " svc-wifi ", displayName: "Wi-Fi", interfaceName: " en0 ")
        )
        XCTAssertTrue(model.isLocalDirectTargetAvailable(for: paddedProfile))
        XCTAssertEqual(DisplayText.proxyName(model.proxyBinding(for: paddedProfile)), "本机 · Wi-Fi (en0)")

        // 1.5 默认异步首刷（1A）：不阻塞 init，后台完成后自动就绪
        let asyncModel = ManagerModel(workspace: workspace, localNetworkSnapshotProvider: { box.snapshot })
        let initDeadline = Date().addingTimeInterval(2)
        while asyncModel.isRefreshingLocalNetworks, Date() < initDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(asyncModel.localNetworkSnapshot, onlineSnapshot)

        // 2. 前台未刷新时热点突然断开 -> 点击 launch 瞬间异步实时复检拦截，绝不回退到在线主网 en5
        box.snapshot = offlineSnapshot
        model.launch(profile)
        let deadline = Date().addingTimeInterval(2)
        while model.runState(profile.id) == .starting, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.runState(profile.id), .stopped)
        XCTAssertNotNil(model.message, "锁定网卡离线时必须在启动瞬间弹出 Fail-Closed 拦截提示")
        XCTAssertTrue(model.message?.detail.contains("Wi-Fi") == true)
        XCTAssertFalse(model.isLocalDirectTargetAvailable(for: profile))
        XCTAssertEqual(DisplayText.proxyName(model.proxyBinding(for: profile)), "本机 · Wi-Fi（未连接）")

        // 2.5 异步刷新恢复在线（并模拟系统将该服务重排为 en6 / 改名「手机热点」）后，显式保存自动同步最新名称与接口名（2A）
        let renamedSnapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi"],
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1"),
                NetworkServiceState(id: "svc-wifi", interfaceName: "en6", displayName: "手机热点", kind: .wifi, ipv4Addresses: ["172.20.10.2"], router: "172.20.10.1"),
            ],
            hasActiveTunnel: true
        )
        box.snapshot = renamedSnapshot
        model.refreshLocalNetworks()
        let refreshDeadline = Date().addingTimeInterval(2)
        while model.isRefreshingLocalNetworks, Date() < refreshDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isLocalDirectTargetAvailable(for: profile))
        XCTAssertEqual(DisplayText.proxyName(model.proxyBinding(for: profile)), "本机 · 手机热点 (en6)")
        // 刷新本身不静默写盘，磁盘仍保留旧值直到用户显式保存
        XCTAssertEqual(try XCTUnwrap(workspace.profiles.record(id: profile.id)).localNetworkInterface?.interfaceName, "en0")

        // 3. 编辑器保存 WebRTC 修改时顺带同步最新网卡名/接口名，随后关闭 bypassSystemProxy 自动清除网卡锁定
        let editor = model.editor(for: profile)
        XCTAssertEqual(editor.values.localNetworkInterface, wifiPin)
        XCTAssertFalse(editor.values.spi.contains(.disableWebRTC))
        editor.userToggledWebRTC = true
        editor.values.spi.insert(.disableWebRTC)
        XCTAssertTrue(editor.hasChanges)
        let savedWebRTC = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(savedWebRTC)
        let updatedAfterSave = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertTrue(updatedAfterSave.spi.contains(.disableWebRTC))
        XCTAssertEqual(
            updatedAfterSave.localNetworkInterface,
            LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "手机热点", interfaceName: "en6"),
            "显式保存时应同步同 serviceID 的最新展示名与 BSD 接口名"
        )

        editor.values.bypassSystemProxy = false
        let savedDirect = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(savedDirect)
        let cleared = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertFalse(cleared.bypassSystemProxy)
        XCTAssertNil(cleared.localNetworkInterface, "关闭强制使用本机网络后保存应自动清除网卡锁定")
    }

    func testLocalNetworkExitIPProbingCacheAndOptionLabels() async throws {
        let eth = NetworkServiceState(
            id: "svc-eth",
            interfaceName: "en7",
            displayName: "USB LAN",
            kind: .ethernet,
            ipv4Addresses: ["192.168.1.42"],
            router: "192.168.1.1"
        )
        let wifi = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["172.20.10.2"],
            router: "172.20.10.1"
        )
        let offline = NetworkServiceState(
            id: "svc-off",
            interfaceName: "en9",
            displayName: "Thunderbolt",
            kind: .ethernet,
            ipv4Addresses: []
        )
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "en7",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi", "svc-off"],
            services: [eth, wifi, offline]
        )

        final class ProbeCounter: @unchecked Sendable {
            private let lock = NSLock()
            var counts: [String: Int] = [:]
            var wifiExitIP: String? = "198.51.100.42"

            func next(for service: NetworkServiceState) -> String? {
                lock.lock()
                defer { lock.unlock() }
                counts[service.id, default: 0] += 1
                if service.id == "svc-eth" { return "203.0.113.88" }
                if service.id == "svc-wifi" { return wifiExitIP }
                return nil
            }

            func count(for id: String) -> Int {
                lock.lock()
                defer { lock.unlock() }
                return counts[id, default: 0]
            }

            func setWifiExitIP(_ ip: String?) {
                lock.lock()
                defer { lock.unlock() }
                wifiExitIP = ip
            }
        }

        let counter = ProbeCounter()
        let model = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { snapshot },
            localNetworkExitIPProber: { service in counter.next(for: service) }
        )

        // 1. 启动仅刷新纯本地快照，未进入本机直连配置面板前绝不发起任何外部公网 IP 探测
        let initDeadline = Date().addingTimeInterval(2)
        while model.isRefreshingLocalNetworks, Date() < initDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(counter.count(for: "svc-eth"), 0, "启动管理器不应静默发起公网探测")
        XCTAssertEqual(counter.count(for: "svc-wifi"), 0, "启动管理器不应静默发起公网探测")

        // 2. 进入本机直连配置区块按需触发探测后，并发解析所有在线物理网卡的公网出口 IP
        model.ensureLocalNetworkExitIPsLoaded()
        let deadline = Date().addingTimeInterval(2)
        while (model.localNetworkExitIPState(for: eth) == .loading || model.localNetworkExitIPState(for: wifi) == .loading),
              Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(model.localNetworkExitIPState(for: eth), .resolved("203.0.113.88"))
        XCTAssertEqual(model.localNetworkExitIPState(for: wifi), .resolved("198.51.100.42"))
        XCTAssertEqual(model.localNetworkExitIPState(for: offline), .failed)
        XCTAssertEqual(counter.count(for: "svc-off"), 0, "离线网卡不应发起公网探测")

        // 验证下拉展示文案主显公网出口 IP 而非局域网内网 IP
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: wifi, isPrimary: false, exitIPState: .resolved("198.51.100.42")),
            "Wi-Fi（en0 · 出口 198.51.100.42）"
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: eth, isPrimary: true, exitIPState: .resolved("203.0.113.88")),
            "USB LAN（en7 · 出口 203.0.113.88 · 主网）"
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: wifi, isPrimary: false, exitIPState: .loading),
            "Wi-Fi（en0 · 检测出口 IP…）"
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: wifi, isPrimary: false, exitIPState: .failed),
            "Wi-Fi（en0 · 公网不可达）"
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: offline, isPrimary: false, exitIPState: .failed),
            "Thunderbolt（en9 · 未连接）"
        )

        // 普通刷新且网卡指纹未变时应复用已解析缓存，不重复打外网
        model.refreshLocalNetworks(forceExitIPRefresh: false)
        let quietDeadline = Date().addingTimeInterval(2)
        while model.isRefreshingLocalNetworks, Date() < quietDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(counter.count(for: "svc-wifi"), 1)

        // 点击刷新按钮（forceExitIPRefresh: true）后即便紧跟普通刷新，也不得吞掉强制刷新标记
        counter.setWifiExitIP("198.51.100.99")
        model.refreshLocalNetworks(forceExitIPRefresh: true)
        model.refreshLocalNetworks(forceExitIPRefresh: false)
        let forceDeadline = Date().addingTimeInterval(2)
        while model.isRefreshingLocalNetworks || model.localNetworkExitIPState(for: wifi) != .resolved("198.51.100.99"),
              Date() < forceDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.localNetworkExitIPState(for: wifi), .resolved("198.51.100.99"))
        XCTAssertEqual(counter.count(for: "svc-wifi"), 2)

        // 同步快照初始化且未请求按需探测时，不应永久卡在 .loading
        let noProberModel = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { snapshot },
            syncInitialLocalNetworkSnapshot: true
        )
        XCTAssertEqual(noProberModel.localNetworkExitIPState(for: wifi), .failed)

        // 正在进行慢探测时重复触发 ensureLocalNetworkExitIPsLoaded() 不得取消并重跑进行中的探测
        let probeStarted = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        let slowCounter = ProbeCounter()
        let slowModel = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { snapshot },
            localNetworkExitIPProber: { service in
                if service.id == "svc-wifi" {
                    probeStarted.signal()
                    _ = allowFinish.wait(timeout: .now() + 2)
                }
                return slowCounter.next(for: service)
            },
            syncInitialLocalNetworkSnapshot: true
        )
        slowModel.ensureLocalNetworkExitIPsLoaded()
        XCTAssertEqual(probeStarted.wait(timeout: .now() + 2), .success)
        slowModel.ensureLocalNetworkExitIPsLoaded()
        slowModel.ensureLocalNetworkExitIPsLoaded()
        allowFinish.signal()
        let slowDeadline = Date().addingTimeInterval(2)
        while slowModel.localNetworkExitIPState(for: wifi) == .loading, Date() < slowDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(slowModel.localNetworkExitIPState(for: wifi), .resolved("198.51.100.42"))
        XCTAssertEqual(slowCounter.count(for: "svc-wifi"), 1, "切环境重复触发按需加载不应取消并重跑进行中的同指纹探测")
    }

    @MainActor
    func testStrictSignupPresetAndSecondaryNICWebRTCWarning() throws {
        // 1. 新建临时环境套用强风控注册配置：自动切为洁净持久环境并补齐兼容开关
        var newValues = ProfileEditorValues(original: nil)
        newValues.name = "Oracle-US"
        newValues.mode = .ephemeral
        let switched = newValues.applyStrictSignupPreset(isNew: true, shouldDisableWebRTC: true)
        XCTAssertTrue(switched)
        XCTAssertEqual(newValues.mode, .persistent)
        XCTAssertFalse(newValues.spi.contains(.fingerprintingProtections))
        XCTAssertTrue(newValues.spi.contains(.safariAPIs))
        XCTAssertTrue(newValues.spi.contains(.disableWebRTC))
        XCTAssertTrue(newValues.disableTrackingPrevention)
        XCTAssertTrue(newValues.allowAutomaticPopups)
        XCTAssertTrue(newValues.ignoreGlobalExtensions)
        XCTAssertTrue(newValues.matchesStrictSignupPreset(isNew: true, shouldDisableWebRTC: true))

        // 手动关闭 fontAllowlist 或 engineTimeZone 后，不再被判为已完整适配预设
        var partialValues = newValues
        partialValues.spi.remove(.fontAllowlist)
        XCTAssertFalse(partialValues.matchesStrictSignupPreset(isNew: true, shouldDisableWebRTC: true))

        let built = try newValues.profile(original: nil)
        XCTAssertEqual(built.mode, .persistent)
        XCTAssertTrue(built.disableTrackingPrevention)
        XCTAssertTrue(built.allowAutomaticPopups)
        XCTAssertTrue(built.ignoreGlobalExtensions)

        // 2. 编辑已有临时环境套用强风控配置：不篡改原有 mode，仍开启兼容开关
        let existingEphemeral = Profile(name: "ExistingEph", mode: .ephemeral)
        var editValues = ProfileEditorValues(original: existingEphemeral)
        let switchedExisting = editValues.applyStrictSignupPreset(isNew: false, shouldDisableWebRTC: false)
        XCTAssertFalse(switchedExisting)
        XCTAssertEqual(editValues.mode, .ephemeral)
        XCTAssertFalse(editValues.spi.contains(.fingerprintingProtections))
        XCTAssertTrue(editValues.disableTrackingPrevention)
        XCTAssertTrue(editValues.allowAutomaticPopups)
        XCTAssertTrue(editValues.ignoreGlobalExtensions)

        // 3. 副网卡与主网隔离时（即使没有 Clash TUN）也必须触发 WebRTC 出口分裂警告
        let primary = NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.10"], router: "192.168.1.1")
        let hotspot = NetworkServiceState(id: "svc-wifi", interfaceName: "en0", displayName: "iPhone 热点", kind: .wifi, ipv4Addresses: ["172.20.10.2"], router: "172.20.10.1")
        let isolatedResolution = LocalDirectResolution.pinnedOnline(service: hotspot, primaryService: primary)

        XCTAssertEqual(
            LocalNetworkOutboundView.webRTCLeakWarning(
                outboundKind: .direct,
                bypassSystemProxy: true,
                hasActiveTunnel: false,
                resolution: isolatedResolution,
                spi: .defaultFeatures
            ),
            .isolatedSecondaryInterface(primaryName: "USB LAN")
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.webRTCLeakWarning(
                outboundKind: .direct,
                bypassSystemProxy: true,
                hasActiveTunnel: true,
                resolution: isolatedResolution,
                spi: .defaultFeatures
            ),
            .clashTUNAndIsolatedSecondaryInterface(primaryName: "USB LAN")
        )
        XCTAssertNil(
            LocalNetworkOutboundView.webRTCLeakWarning(
                outboundKind: .direct,
                bypassSystemProxy: true,
                hasActiveTunnel: false,
                resolution: isolatedResolution,
                spi: SPIFeatures.defaultFeatures.union([.disableWebRTC])
            )
        )

        // 4. 隐私报告在关闭 ITP 时应如实反映状态
        let items = PrivacyReportPopover.protectionItems(
            profile: built,
            report: PrivacyCapabilityReport(),
            outboundDescription: "直连"
        )
        XCTAssertTrue(items.contains { $0.detail.contains("已关闭智能防跟踪（ITP）") })

        // 5. 浏览器扩展行在 isGlobalIgnored == true 时：隐藏恢复全局按钮、禁用开关，但保持卸载按钮可用
        let ignoredRow = ExtensionManagementRowView(
            record: SafarierExtensionRecord(name: "GlobalBlocker", version: "1.0", manifestVersion: 3, isEnabledGlobally: true),
            scopeState: .globalDisabledForProfile,
            icon: nil,
            isEnabled: false,
            statusColor: .secondaryLabelColor,
            statusTextColor: .secondaryLabelColor,
            statusText: "已忽略全局扩展",
            statusToolTip: nil,
            canOpenOptions: false,
            isBusy: false,
            isGlobalIgnored: true
        )
        XCTAssertTrue(ignoredRow.restoreGlobalButton.isHidden)
        XCTAssertFalse(ignoredRow.enableSwitch.isEnabled)
        XCTAssertTrue(ignoredRow.uninstallButton.isEnabled)
    }

    @MainActor
    func testSheetOutsideClickDismissDecision() {
        let sheetFrame = NSRect(x: 260, y: 140, width: 580, height: 600)
        let outsideInParent = NSPoint(x: 150, y: 300)
        let insideSheet = NSPoint(x: 400, y: 300)

        XCTAssertTrue(
            SheetOutsideClickDismiss.shouldDismiss(
                eventWindowIsParent: true,
                clickPointInScreen: outsideInParent,
                sheetFrame: sheetFrame,
                hasChildSheet: false,
                isDisabled: false
            ),
            "点击父窗口内且在顶层弹窗之外的区域应关闭弹窗"
        )
        XCTAssertFalse(
            SheetOutsideClickDismiss.shouldDismiss(
                eventWindowIsParent: true,
                clickPointInScreen: insideSheet,
                sheetFrame: sheetFrame,
                hasChildSheet: false,
                isDisabled: false
            ),
            "点击弹窗内部不应关闭"
        )
        XCTAssertFalse(
            SheetOutsideClickDismiss.shouldDismiss(
                eventWindowIsParent: false,
                clickPointInScreen: outsideInParent,
                sheetFrame: sheetFrame,
                hasChildSheet: false,
                isDisabled: false
            ),
            "点击非父窗口区域不应关闭"
        )
        XCTAssertFalse(
            SheetOutsideClickDismiss.shouldDismiss(
                eventWindowIsParent: true,
                clickPointInScreen: outsideInParent,
                sheetFrame: sheetFrame,
                hasChildSheet: true,
                isDisabled: false
            ),
            "存在子弹窗或确认 Alert 时不应绕过关闭父弹窗"
        )
        XCTAssertFalse(
            SheetOutsideClickDismiss.shouldDismiss(
                eventWindowIsParent: true,
                clickPointInScreen: outsideInParent,
                sheetFrame: sheetFrame,
                hasChildSheet: false,
                hasVisibleChildWindow: true,
                isDisabled: false
            ),
            "弹窗展开了可见 Popover 等子窗口时不应误关底层编辑弹窗"
        )
        XCTAssertFalse(
            SheetOutsideClickDismiss.shouldDismiss(
                eventWindowIsParent: true,
                clickPointInScreen: outsideInParent,
                sheetFrame: sheetFrame,
                hasChildSheet: false,
                hasAppModalWindow: true,
                isDisabled: false
            ),
            "存在 NSOpenPanel 等应用级模态面板时不应误关底层弹窗"
        )
        XCTAssertFalse(
            SheetOutsideClickDismiss.shouldDismiss(
                eventWindowIsParent: true,
                clickPointInScreen: outsideInParent,
                sheetFrame: sheetFrame,
                hasChildSheet: false,
                isDisabled: true
            ),
            "保存或导入进行中禁用点外关闭时不得关闭"
        )
    }

    @MainActor
    func testStrictSignupPreflightAuditorAutoFixesAndDisposableActions() async throws {
        let wifi = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["192.168.1.20"],
            router: "192.168.1.1"
        )
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "en0",
            primaryServiceID: "svc-wifi",
            serviceOrder: ["svc-wifi"],
            services: [wifi],
            hasActiveTunnel: true
        )
        let adBlocker = SafarierExtensionRecord(
            name: "AdGuard for Safari",
            version: "1.0",
            manifestVersion: 3,
            isEnabledGlobally: true
        )
        let matchingBaseline = EngineBaselineDiagnostic(
            loadedWebKit: "20625.1.1.1",
            installedSafari: "27.0",
            safariStagedWebKit: "20625.1.1.1",
            relationship: .sharedEngine,
            mappedSafariVersion: "27.0",
            selectedSafariVersion: "27.0",
            matchesEngine: true,
            note: "ok"
        )

        // 1. 临时模式 + 开了 AFP/ITP + 本机直连有 TUN 但未关 WebRTC + 继承高风险扩展 + 实测 US 出口但系统 CN 时区
        var values = ProfileEditorValues(original: nil)
        values.name = "Oracle-Audit"
        values.mode = .ephemeral
        values.outboundKind = .direct
        values.bypassSystemProxy = true
        values.spi = [.fingerprintingProtections, .safariAPIs]
        values.disableTrackingPrevention = false
        values.allowAutomaticPopups = false
        values.ignoreGlobalExtensions = false
        values.languageSource = .custom
        values.languages = "zh-CN, zh"
        values.timeZoneSource = .custom
        values.timeZone = "Asia/Shanghai"

        let liveUS = LiveExitGeoSnapshot(
            exitIP: "198.51.100.8",
            countryCode: "US",
            languages: ["en-US", "en"],
            timeZoneIdentifier: "America/Los_Angeles",
            sourceLabel: "api.ip.sb"
        )
        let input = StrictSignupPreflightAuditor.AuditInput(
            values: values,
            isNew: true,
            localNetworkSnapshot: snapshot,
            installedExtensions: [adBlocker],
            engineBaseline: matchingBaseline,
            liveGeo: liveUS,
            systemRegionCode: "CN",
            systemTimeZoneIdentifier: "Asia/Shanghai"
        )
        let before = StrictSignupPreflightAuditor.audit(input)
        XCTAssertEqual(before.overallSeverity, .critical)
        XCTAssertEqual(before.criticalCount, 5, "存储、AFP/ITP、WebRTC、高风险扩展、跨国地理 5 项均应标红")
        XCTAssertTrue(before.hasAutoFixableIssues)

        // 2. 一键修复后应全部收敛为通过（且本机直连支持切为 .proxy 跟随出口并开启 cleanDisposable）
        let changed = StrictSignupPreflightAuditor.applyAutoFixes(to: &values, input: input)
        XCTAssertTrue(changed)
        XCTAssertEqual(values.mode, .persistent)
        XCTAssertTrue(values.cleanDisposable)
        XCTAssertFalse(values.spi.contains(.fingerprintingProtections))
        XCTAssertTrue(values.spi.contains(.disableWebRTC))
        XCTAssertTrue(values.spi.contains(.engineTimeZone))
        XCTAssertTrue(values.disableTrackingPrevention)
        XCTAssertTrue(values.allowAutomaticPopups)
        XCTAssertTrue(values.ignoreGlobalExtensions)
        XCTAssertEqual(values.languageSource, .proxy)
        XCTAssertEqual(values.timeZoneSource, .proxy)

        let afterInput = StrictSignupPreflightAuditor.AuditInput(
            values: values,
            isNew: true,
            localNetworkSnapshot: snapshot,
            installedExtensions: [adBlocker],
            engineBaseline: matchingBaseline,
            liveGeo: liveUS,
            systemRegionCode: "CN",
            systemTimeZoneIdentifier: "Asia/Shanghai"
        )
        let after = StrictSignupPreflightAuditor.audit(afterInput)
        XCTAssertEqual(after.overallSeverity, .pass)
        XCTAssertEqual(after.criticalCount, 0)
        XCTAssertEqual(after.warningCount, 0)

        // 2b. 代理或本机直连下若用户自定义语言/时区与实测出口同国、仅漏开 engineTimeZone，一键修复不得抹掉自定义设置
        var customMatched = values
        customMatched.languageSource = .custom
        customMatched.languages = "en-US, en"
        customMatched.timeZoneSource = .custom
        customMatched.timeZone = "America/New_York"
        customMatched.spi.remove(.engineTimeZone)
        let customInput = StrictSignupPreflightAuditor.AuditInput(
            values: customMatched,
            isNew: true,
            localNetworkSnapshot: snapshot,
            installedExtensions: [adBlocker],
            engineBaseline: matchingBaseline,
            liveGeo: liveUS,
            systemRegionCode: "CN",
            systemTimeZoneIdentifier: "Asia/Shanghai"
        )
        XCTAssertTrue(StrictSignupPreflightAuditor.applyAutoFixes(to: &customMatched, input: customInput))
        XCTAssertEqual(customMatched.languageSource, .custom, "同国自定义语言不应被一键修复覆写")
        XCTAssertEqual(customMatched.timeZoneSource, .custom, "同国自定义时区不应被一键修复覆写")

        // 2c. 普通直连（未开启强制本机网络）默认保持跟随系统，未实测出口前不得催促或一键改成跟随出口
        var plainDirect = values
        plainDirect.outboundKind = .direct
        plainDirect.bypassSystemProxy = false
        plainDirect.languageSource = .system
        plainDirect.timeZoneSource = .system
        let plainDirectInput = StrictSignupPreflightAuditor.AuditInput(
            values: plainDirect,
            isNew: true,
            localNetworkSnapshot: snapshot,
            installedExtensions: [],
            engineBaseline: matchingBaseline,
            liveGeo: nil,
            systemRegionCode: "CN",
            systemTimeZoneIdentifier: "Asia/Shanghai"
        )
        let plainDirectReport = StrictSignupPreflightAuditor.audit(plainDirectInput)
        let regionItem = try XCTUnwrap(plainDirectReport.items.first { $0.id == .regionConsistency })
        XCTAssertEqual(regionItem.severity, .pass, "普通直连默认跟随系统且未实测出口时不应报提醒")
        XCTAssertFalse(StrictSignupPreflightAuditor.applyAutoFixes(to: &plainDirect, input: plainDirectInput))
        XCTAssertEqual(plainDirect.languageSource, .system)
        XCTAssertEqual(plainDirect.timeZoneSource, .system)
        XCTAssertEqual(customMatched.timeZone, "America/New_York")
        XCTAssertTrue(customMatched.spi.contains(.engineTimeZone), "应仅补开引擎层时区同步")

        // 3. 保存本机直连 + 跟随出口 + 洁净试用，再验证管理器一键转正与换新重建
        let model = ManagerModel(workspace: workspace)
        let editor = ProfileEditorState(original: nil)
        editor.values = values
        let saved = await editor.save(using: model, selectSavedProfile: true)
        XCTAssertTrue(saved, "本机直连配合跟随出口语言/时区应允许正常保存：\(editor.errorText ?? "")")

        let created = try XCTUnwrap(model.profiles.first { $0.name == "Oracle-Audit" })
        XCTAssertTrue(created.isCleanDisposablePersistent)
        XCTAssertTrue(created.followProxyLanguages)
        XCTAssertTrue(created.followProxyTimeZone)

        // 换新重建：ID 必须变化且保留洁净试用与配置
        await model.performRecreateCleanDisposableProfile(created)
        let recreated = try XCTUnwrap(model.profiles.first { $0.name == "Oracle-Audit" })
        XCTAssertNotEqual(recreated.id, created.id, "换新重试必须生成全新的隔离环境 ID")
        XCTAssertTrue(recreated.isCleanDisposablePersistent)
        XCTAssertTrue(recreated.bypassSystemProxy)

        // 一键转正
        model.promoteDisposableProfile(recreated)
        let promoted = try XCTUnwrap(workspace.profiles.record(id: recreated.id))
        XCTAssertFalse(promoted.cleanDisposable)
        XCTAssertFalse(promoted.isCleanDisposablePersistent)

        // 4. 放开本地网络访问时，强风控体检必须报 warning 且一键修复重置回默认拦截
        var openLocalValues = values
        openLocalValues.allowsLocalNetworkAccess = true
        let openLocalInput = StrictSignupPreflightAuditor.AuditInput(
            values: openLocalValues,
            isNew: false,
            localNetworkSnapshot: snapshot,
            installedExtensions: [],
            engineBaseline: matchingBaseline,
            liveGeo: liveUS,
            systemRegionCode: "CN",
            systemTimeZoneIdentifier: "Asia/Shanghai"
        )
        let openLocalReport = StrictSignupPreflightAuditor.audit(openLocalInput)
        let localGuardItem = try XCTUnwrap(openLocalReport.items.first { $0.id == .localNetworkGuard })
        XCTAssertEqual(localGuardItem.severity, .warning)
        XCTAssertTrue(localGuardItem.canAutoFix)
        XCTAssertTrue(StrictSignupPreflightAuditor.applyAutoFixes(to: &openLocalValues, input: openLocalInput))
        XCTAssertFalse(openLocalValues.allowsLocalNetworkAccess)
        let fixedReport = StrictSignupPreflightAuditor.audit(
            StrictSignupPreflightAuditor.AuditInput(
                values: openLocalValues,
                isNew: false,
                localNetworkSnapshot: snapshot,
                installedExtensions: [],
                engineBaseline: matchingBaseline,
                liveGeo: liveUS,
                systemRegionCode: "CN",
                systemTimeZoneIdentifier: "Asia/Shanghai"
            )
        )
        XCTAssertEqual(fixedReport.items.first { $0.id == .localNetworkGuard }?.severity, .pass)
    }

    @MainActor
    func testStrictSignupAuditEngineBaselineWithoutCryptex() {
        var values = ProfileEditorValues(original: nil)
        values.mode = .persistent
        values.cleanDisposable = true
        values.outboundKind = .direct
        values.bypassSystemProxy = true
        values.spi = [.safariAPIs, .disableWebRTC, .engineTimeZone]
        values.disableTrackingPrevention = true
        values.allowAutomaticPopups = true
        values.ignoreGlobalExtensions = true
        values.languageSource = .proxy
        values.timeZoneSource = .proxy

        let emptySnapshot = NetworkStateSnapshot(
            primaryInterface: nil,
            primaryServiceID: nil,
            serviceOrder: [],
            services: [],
            hasActiveTunnel: false
        )
        func engineItem(for baseline: EngineBaselineDiagnostic) -> StrictSignupPreflightAuditor.CheckItem? {
            let input = StrictSignupPreflightAuditor.AuditInput(
                values: values,
                isNew: false,
                localNetworkSnapshot: emptySnapshot,
                installedExtensions: [],
                engineBaseline: baseline,
                liveGeo: nil
            )
            return StrictSignupPreflightAuditor.audit(input).items.first { $0.id == .engineBaseline }
        }

        // 1. 原生 macOS 无独立 Cryptex 覆盖，且加载 WebKit 映射版本与已装 Safari 一致（含三段补丁号）-> 通过
        let nativeAligned = SafarierWebKitInfo.engineBaseline(
            loadedWebKit: "22625.2.8.11.9",
            installedSafari: "27.2",
            safariStagedWebKit: nil
        )
        XCTAssertEqual(nativeAligned.relationship, .unverified)
        XCTAssertEqual(engineItem(for: nativeAligned)?.severity, .pass)

        let nativePatchAligned = SafarierWebKitInfo.engineBaseline(
            loadedWebKit: "22625.2.8.11.9",
            installedSafari: "27.2.1",
            safariStagedWebKit: nil
        )
        XCTAssertEqual(engineItem(for: nativePatchAligned)?.severity, .pass)

        // 1b. 同前缀但不同次版本（如 27.2 vs 27.20）不得误放行 -> 提醒
        let minorVersionMismatch = SafarierWebKitInfo.engineBaseline(
            loadedWebKit: "22625.2.8.11.9",
            installedSafari: "27.20",
            safariStagedWebKit: nil
        )
        XCTAssertEqual(engineItem(for: minorVersionMismatch)?.severity, .warning)

        // 2. 无 Cryptex 覆盖但加载 WebKit 映射版本与已装 Safari 不一致 -> 提醒
        let versionDrift = SafarierWebKitInfo.engineBaseline(
            loadedWebKit: "20621.3.11.11.3",
            installedSafari: "27.0",
            safariStagedWebKit: nil
        )
        XCTAssertEqual(engineItem(for: versionDrift)?.severity, .warning)

        // 3. 存在独立 Cryptex 覆盖且构建号不同 -> 提醒
        let stagedMismatch = SafarierWebKitInfo.engineBaseline(
            loadedWebKit: "20621.3.11.11.3",
            installedSafari: "27.0",
            safariStagedWebKit: "20625.1.1.1"
        )
        XCTAssertTrue(stagedMismatch.hasStagedEngineMismatch)
        XCTAssertEqual(engineItem(for: stagedMismatch)?.severity, .warning)

        // 4. 加载 WebKit 无法映射到已知版本（matchesEngine == false）-> 提醒
        let unmapped = SafarierWebKitInfo.engineBaseline(
            loadedWebKit: "99999.1.1.1",
            installedSafari: "27.2",
            safariStagedWebKit: nil
        )
        XCTAssertFalse(unmapped.matchesEngine)
        XCTAssertEqual(engineItem(for: unmapped)?.severity, .warning)

        // 5. 存在非空但格式异常的 staged WebKit -> 仍按未核验提醒
        let malformedStaged = SafarierWebKitInfo.engineBaseline(
            loadedWebKit: "22625.2.8.11.9",
            installedSafari: "27.2",
            safariStagedWebKit: "invalid-build"
        )
        XCTAssertEqual(malformedStaged.relationship, .unverified)
        XCTAssertEqual(engineItem(for: malformedStaged)?.severity, .warning)
    }

    func testInlineEditorSavesBypassSystemProxyAndClearsOnProxySwitch() async throws {
        let original = try insert("LocalDirect")
        let proxy = ProxySettings(name: "SOCKS", kind: .socks5, host: "192.0.2.1", port: 1080)
        try workspace.proxies.insert(proxy)

        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        XCTAssertFalse(editor.values.bypassSystemProxy)
        editor.values.bypassSystemProxy = true
        XCTAssertTrue(editor.hasChanges)

        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let stored = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertTrue(stored.bypassSystemProxy)
        if case .localDirect(.automatic) = model.proxyBinding(for: stored) {
            XCTAssertEqual(DisplayText.proxyName(.localDirect(.automatic(isAvailable: true))), "本机网络")
        } else {
            XCTFail("开启绕过系统代理后应展示为 localDirect(.automatic)")
        }

        editor.values.outboundKind = .proxy
        editor.values.proxyID = proxy.id
        let savedProxy = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(savedProxy)
        let afterProxy = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertEqual(afterProxy.proxyID, proxy.id)
        XCTAssertFalse(afterProxy.bypassSystemProxy, "切换到独立代理后应自动关闭本机网络直连标志")
        XCTAssertNil(afterProxy.localNetworkInterface, "切换到独立代理后应自动清除网卡锁定")
    }

    func testPinnedLocalInterfaceSidebarDisplayAndLaunchRecheckGuard() async throws {
        let wifiPin = LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "Wi-Fi", interfaceName: "en0")
        let profile = Profile(
            name: "热点业务号",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: wifiPin
        )
        try workspace.profiles.insert(profile)

        final class SnapshotBox: @unchecked Sendable {
            var snapshot: NetworkStateSnapshot
            init(_ snapshot: NetworkStateSnapshot) { self.snapshot = snapshot }
        }

        let onlineSnapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi"],
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1"),
                NetworkServiceState(id: "svc-wifi", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: ["172.20.10.2"], router: "172.20.10.1"),
            ],
            hasActiveTunnel: true
        )
        let offlineSnapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi"],
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1"),
                NetworkServiceState(id: "svc-wifi", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: []),
            ],
            hasActiveTunnel: true
        )

        let box = SnapshotBox(onlineSnapshot)
        let model = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { box.snapshot },
            syncInitialLocalNetworkSnapshot: true
        )

        // 1. 副网卡在线态：侧边栏区分展示 Wi-Fi (en0) 且目标可用；前后空白 serviceID 与正式匹配一致
        let onlineBinding = model.proxyBinding(for: profile)
        XCTAssertEqual(DisplayText.proxyName(onlineBinding), "本机 · Wi-Fi (en0)")
        XCTAssertTrue(model.isLocalDirectTargetAvailable(for: profile))
        XCTAssertTrue(model.localNetworkSnapshot.hasActiveTunnel)

        let paddedProfile = Profile(
            name: "空白服务ID",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: LocalNetworkInterfacePin(serviceID: " svc-wifi ", displayName: "Wi-Fi", interfaceName: " en0 ")
        )
        XCTAssertTrue(model.isLocalDirectTargetAvailable(for: paddedProfile))
        XCTAssertEqual(DisplayText.proxyName(model.proxyBinding(for: paddedProfile)), "本机 · Wi-Fi (en0)")

        // 1.5 默认异步首刷（1A）：不阻塞 init，后台完成后自动就绪
        let asyncModel = ManagerModel(workspace: workspace, localNetworkSnapshotProvider: { box.snapshot })
        let initDeadline = Date().addingTimeInterval(2)
        while asyncModel.isRefreshingLocalNetworks, Date() < initDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(asyncModel.localNetworkSnapshot, onlineSnapshot)

        // 2. 前台未刷新时热点突然断开 -> 点击 launch 瞬间异步实时复检拦截，绝不回退到在线主网 en5
        box.snapshot = offlineSnapshot
        model.launch(profile)
        let deadline = Date().addingTimeInterval(2)
        while model.runState(profile.id) == .starting, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.runState(profile.id), .stopped)
        XCTAssertNotNil(model.message, "锁定网卡离线时必须在启动瞬间弹出 Fail-Closed 拦截提示")
        XCTAssertTrue(model.message?.detail.contains("Wi-Fi") == true)
        XCTAssertFalse(model.isLocalDirectTargetAvailable(for: profile))
        XCTAssertEqual(DisplayText.proxyName(model.proxyBinding(for: profile)), "本机 · Wi-Fi（未连接）")

        // 2.5 异步刷新恢复在线（并模拟系统将该服务重排为 en6 / 改名「手机热点」）后，显式保存自动同步最新名称与接口名（2A）
        let renamedSnapshot = NetworkStateSnapshot(
            primaryInterface: "en5",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi"],
            services: [
                NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"], router: "192.168.1.1"),
                NetworkServiceState(id: "svc-wifi", interfaceName: "en6", displayName: "手机热点", kind: .wifi, ipv4Addresses: ["172.20.10.2"], router: "172.20.10.1"),
            ],
            hasActiveTunnel: true
        )
        box.snapshot = renamedSnapshot
        model.refreshLocalNetworks()
        let refreshDeadline = Date().addingTimeInterval(2)
        while model.isRefreshingLocalNetworks, Date() < refreshDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isLocalDirectTargetAvailable(for: profile))
        XCTAssertEqual(DisplayText.proxyName(model.proxyBinding(for: profile)), "本机 · 手机热点 (en6)")
        // 刷新本身不静默写盘，磁盘仍保留旧值直到用户显式保存
        XCTAssertEqual(try XCTUnwrap(workspace.profiles.record(id: profile.id)).localNetworkInterface?.interfaceName, "en0")

        // 3. 编辑器保存 WebRTC 修改时顺带同步最新网卡名/接口名，随后关闭 bypassSystemProxy 自动清除网卡锁定
        let editor = model.editor(for: profile)
        XCTAssertEqual(editor.values.localNetworkInterface, wifiPin)
        XCTAssertFalse(editor.values.spi.contains(.disableWebRTC))
        editor.userToggledWebRTC = true
        editor.values.spi.insert(.disableWebRTC)
        XCTAssertTrue(editor.hasChanges)
        let savedWebRTC = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(savedWebRTC)
        let updatedAfterSave = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertTrue(updatedAfterSave.spi.contains(.disableWebRTC))
        XCTAssertEqual(
            updatedAfterSave.localNetworkInterface,
            LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "手机热点", interfaceName: "en6"),
            "显式保存时应同步同 serviceID 的最新展示名与 BSD 接口名"
        )

        editor.values.bypassSystemProxy = false
        let savedDirect = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(savedDirect)
        let cleared = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertFalse(cleared.bypassSystemProxy)
        XCTAssertNil(cleared.localNetworkInterface, "关闭强制使用本机网络后保存应自动清除网卡锁定")
    }

    func testLocalNetworkExitIPProbingCacheAndOptionLabels() async throws {
        let eth = NetworkServiceState(
            id: "svc-eth",
            interfaceName: "en7",
            displayName: "USB LAN",
            kind: .ethernet,
            ipv4Addresses: ["192.168.1.42"],
            router: "192.168.1.1"
        )
        let wifi = NetworkServiceState(
            id: "svc-wifi",
            interfaceName: "en0",
            displayName: "Wi-Fi",
            kind: .wifi,
            ipv4Addresses: ["172.20.10.2"],
            router: "172.20.10.1"
        )
        let offline = NetworkServiceState(
            id: "svc-off",
            interfaceName: "en9",
            displayName: "Thunderbolt",
            kind: .ethernet,
            ipv4Addresses: []
        )
        let snapshot = NetworkStateSnapshot(
            primaryInterface: "en7",
            primaryServiceID: "svc-eth",
            serviceOrder: ["svc-eth", "svc-wifi", "svc-off"],
            services: [eth, wifi, offline]
        )

        final class ProbeCounter: @unchecked Sendable {
            private let lock = NSLock()
            var counts: [String: Int] = [:]
            var wifiExitIP: String? = "198.51.100.42"

            func next(for service: NetworkServiceState) -> String? {
                lock.lock()
                defer { lock.unlock() }
                counts[service.id, default: 0] += 1
                if service.id == "svc-eth" { return "203.0.113.88" }
                if service.id == "svc-wifi" { return wifiExitIP }
                return nil
            }

            func count(for id: String) -> Int {
                lock.lock()
                defer { lock.unlock() }
                return counts[id, default: 0]
            }

            func setWifiExitIP(_ ip: String?) {
                lock.lock()
                defer { lock.unlock() }
                wifiExitIP = ip
            }
        }

        let counter = ProbeCounter()
        let model = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { snapshot },
            localNetworkExitIPProber: { service in counter.next(for: service) }
        )

        // 1. 启动仅刷新纯本地快照，未进入本机直连配置面板前绝不发起任何外部公网 IP 探测
        let initDeadline = Date().addingTimeInterval(2)
        while model.isRefreshingLocalNetworks, Date() < initDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(counter.count(for: "svc-eth"), 0, "启动管理器不应静默发起公网探测")
        XCTAssertEqual(counter.count(for: "svc-wifi"), 0, "启动管理器不应静默发起公网探测")

        // 2. 进入本机直连配置区块按需触发探测后，并发解析所有在线物理网卡的公网出口 IP
        model.ensureLocalNetworkExitIPsLoaded()
        let deadline = Date().addingTimeInterval(2)
        while (model.localNetworkExitIPState(for: eth) == .loading || model.localNetworkExitIPState(for: wifi) == .loading),
              Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(model.localNetworkExitIPState(for: eth), .resolved("203.0.113.88"))
        XCTAssertEqual(model.localNetworkExitIPState(for: wifi), .resolved("198.51.100.42"))
        XCTAssertEqual(model.localNetworkExitIPState(for: offline), .failed)
        XCTAssertEqual(counter.count(for: "svc-off"), 0, "离线网卡不应发起公网探测")

        // 验证下拉展示文案主显公网出口 IP 而非局域网内网 IP
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: wifi, isPrimary: false, exitIPState: .resolved("198.51.100.42")),
            "Wi-Fi（en0 · 出口 198.51.100.42）"
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: eth, isPrimary: true, exitIPState: .resolved("203.0.113.88")),
            "USB LAN（en7 · 出口 203.0.113.88 · 主网）"
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: wifi, isPrimary: false, exitIPState: .loading),
            "Wi-Fi（en0 · 检测出口 IP…）"
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: wifi, isPrimary: false, exitIPState: .failed),
            "Wi-Fi（en0 · 公网不可达）"
        )
        XCTAssertEqual(
            LocalNetworkOutboundView.interfaceOptionLabel(for: offline, isPrimary: false, exitIPState: .failed),
            "Thunderbolt（en9 · 未连接）"
        )

        // 普通刷新且网卡指纹未变时应复用已解析缓存，不重复打外网
        model.refreshLocalNetworks(forceExitIPRefresh: false)
        let quietDeadline = Date().addingTimeInterval(2)
        while model.isRefreshingLocalNetworks, Date() < quietDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(counter.count(for: "svc-wifi"), 1)

        // 点击刷新按钮（forceExitIPRefresh: true）后即便紧跟普通刷新，也不得吞掉强制刷新标记
        counter.setWifiExitIP("198.51.100.99")
        model.refreshLocalNetworks(forceExitIPRefresh: true)
        model.refreshLocalNetworks(forceExitIPRefresh: false)
        let forceDeadline = Date().addingTimeInterval(2)
        while model.isRefreshingLocalNetworks || model.localNetworkExitIPState(for: wifi) != .resolved("198.51.100.99"),
              Date() < forceDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.localNetworkExitIPState(for: wifi), .resolved("198.51.100.99"))
        XCTAssertEqual(counter.count(for: "svc-wifi"), 2)

        // 同步快照初始化且未请求按需探测时，不应永久卡在 .loading
        let noProberModel = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { snapshot },
            syncInitialLocalNetworkSnapshot: true
        )
        XCTAssertEqual(noProberModel.localNetworkExitIPState(for: wifi), .failed)

        // 正在进行慢探测时重复触发 ensureLocalNetworkExitIPsLoaded() 不得取消并重跑进行中的探测
        let probeStarted = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        let slowCounter = ProbeCounter()
        let slowModel = ManagerModel(
            workspace: workspace,
            localNetworkSnapshotProvider: { snapshot },
            localNetworkExitIPProber: { service in
                if service.id == "svc-wifi" {
                    probeStarted.signal()
                    _ = allowFinish.wait(timeout: .now() + 2)
                }
                return slowCounter.next(for: service)
            },
            syncInitialLocalNetworkSnapshot: true
        )
        slowModel.ensureLocalNetworkExitIPsLoaded()
        XCTAssertEqual(probeStarted.wait(timeout: .now() + 2), .success)
        slowModel.ensureLocalNetworkExitIPsLoaded()
        slowModel.ensureLocalNetworkExitIPsLoaded()
        allowFinish.signal()
        let slowDeadline = Date().addingTimeInterval(2)
        while slowModel.localNetworkExitIPState(for: wifi) == .loading, Date() < slowDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(slowModel.localNetworkExitIPState(for: wifi), .resolved("198.51.100.42"))
        XCTAssertEqual(slowCounter.count(for: "svc-wifi"), 1, "切环境重复触发按需加载不应取消并重跑进行中的同指纹探测")
    }
}

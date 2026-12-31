import AppKit
import SwiftUI
import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ManagerWindowLifecycleTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("manager-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }

    func testManagerLauncherWakesRunningManagerInsteadOfSpawningNewInstance() {
        var notifiedScope: String?
        var activatedPID: Int32?
        var openedBundle: URL?
        var spawnedExecutable: URL?

        let env = ManagerLauncher.Environment(
            managerPID: { 4242 },
            isProcessAlive: { $0 == 4242 },
            postWakeupNotification: { notifiedScope = $0 },
            activateProcess: { activatedPID = $0; return true },
            bundleURL: { URL(fileURLWithPath: "/Applications/Safarier.app") },
            executableURL: { URL(fileURLWithPath: "/tmp/Safarier") },
            processEnvironment: { ["SAFARIER_HOME": self.root.path] },
            openAppBundle: { url, _ in openedBundle = url },
            spawnExecutable: { url, _ in spawnedExecutable = url }
        )

        let result = ManagerLauncher.openOrWakeManager(workspace: workspace, environment: env)

        XCTAssertEqual(result, .wokeRunningManager(pid: 4242))
        XCTAssertEqual(notifiedScope, workspace.managerWakeupScope)
        XCTAssertEqual(activatedPID, 4242)
        XCTAssertNil(openedBundle)
        XCTAssertNil(spawnedExecutable)
    }

    func testManagerLauncherOpensAppBundleWhenManagerIsNotRunning() {
        let appURL = URL(fileURLWithPath: "/Applications/Safarier.app")
        var openedBundle: URL?
        var passedEnv: [String: String]?
        var notified = false

        let env = ManagerLauncher.Environment(
            managerPID: { nil },
            isProcessAlive: { _ in false },
            postWakeupNotification: { _ in notified = true },
            activateProcess: { _ in false },
            bundleURL: { appURL },
            executableURL: { URL(fileURLWithPath: "/Applications/Safarier.app/Contents/MacOS/Safarier") },
            processEnvironment: { ["SAFARIER_HOME": self.root.path] },
            openAppBundle: { url, env in
                openedBundle = url
                passedEnv = env
            },
            spawnExecutable: { _, _ in XCTFail("打包成 .app 时不应走裸二进制回落") }
        )

        let result = ManagerLauncher.openOrWakeManager(workspace: workspace, environment: env)

        XCTAssertEqual(result, .launchedAppBundle(appURL))
        XCTAssertEqual(openedBundle, appURL)
        XCTAssertEqual(passedEnv?["SAFARIER_HOME"], root.path)
        XCTAssertFalse(notified)
    }

    func testManagerLauncherFallsBackToRawExecutableWhenNotInAppBundle() {
        let binaryURL = URL(fileURLWithPath: "/tmp/build/Safarier")
        var spawnedURL: URL?
        var spawnedEnv: [String: String]?

        let env = ManagerLauncher.Environment(
            managerPID: { 9999 },
            isProcessAlive: { _ in false },
            postWakeupNotification: { _ in XCTFail("进程已退出时不应只发唤醒通知") },
            activateProcess: { _ in false },
            bundleURL: { URL(fileURLWithPath: "/tmp/build") },
            executableURL: { binaryURL },
            processEnvironment: { ["SAFARIER_HOME": self.root.path] },
            openAppBundle: { _, _ in XCTFail("非 .app 包不应调 openApplication") },
            spawnExecutable: { url, env in
                spawnedURL = url
                spawnedEnv = env
            }
        )

        let result = ManagerLauncher.openOrWakeManager(workspace: workspace, environment: env)

        XCTAssertEqual(result, .launchedRawExecutable(binaryURL))
        XCTAssertEqual(spawnedURL, binaryURL)
        XCTAssertEqual(spawnedEnv?["SAFARIER_HOME"], root.path)
    }

    func testManagerAppDelegateStaysAliveAfterLastWindowClosedAndReopens() throws {
        _ = NSApplication.shared
        let delegate = ManagerAppDelegate()
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp), "关闭管理窗口后进程应保持运行")

        var reopenedCount = 0
        delegate.registerOpenWindow { reopenedCount += 1 }
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertEqual(reopenedCount, 1, "无可见窗口收到 reopen 时应唤出主窗口")

        // 程序坞右键菜单应提供「打开环境管理器」，且触发主窗唤出。
        let dockMenu = try XCTUnwrap(delegate.applicationDockMenu(NSApp))
        let openItem = try XCTUnwrap(dockMenu.items.first { $0.title == L10n.text("打开环境管理器") })
        XCTAssertEqual(openItem.action, #selector(ManagerAppDelegate.openManagerFromDock(_:)))
        XCTAssertTrue(openItem.target === delegate)
        delegate.openManagerFromDock(nil)
        XCTAssertEqual(reopenedCount, 2)
    }

    func testManagerAppDelegateRespondsOnlyToOwnWorkspaceWakeupNotification() throws {
        _ = NSApplication.shared
        let otherRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("manager-lifecycle-other-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: otherRoot) }

        let delegate = ManagerAppDelegate()
        var openedCount = 0
        delegate.registerOpenWindow { openedCount += 1 }
        delegate.startObservingWakeup(scope: workspace.managerWakeupScope)
        defer { delegate.stopObservingWakeup() }

        // 另一个工作目录的通知不应误触发当前管理器。
        ManagerLauncher.postWakeupNotification(scope: SafarierWorkspace(root: otherRoot).managerWakeupScope)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(openedCount, 0)

        // 同一工作目录的通知应准确唤醒。
        ManagerLauncher.postWakeupNotification(scope: workspace.managerWakeupScope)
        let deadline = Date().addingTimeInterval(2)
        while openedCount == 0 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(openedCount, 1)
    }

    func testManagerGUILockLifecycleAndRelaunchReleaseRollback() throws {
        defer { ManagerGUI.releaseManagerLock() }
        ManagerGUI.releaseManagerLock()

        XCTAssertTrue(ManagerGUI.acquireManagerLock(for: workspace))
        XCTAssertTrue(workspace.isManagerRunning())
        XCTAssertEqual(workspace.managerPID(), getpid())

        // 模拟重启过程：先释放锁，launch 期间另一个实例可以拿锁；若 launch 抛错则旧进程重新拿回锁。
        enum DummyError: Error { case boom }
        var lockHeldDuringLaunch: Bool?
        XCTAssertThrowsError(try ManagerGUI.withLockReleasedForRelaunch(workspace: workspace) {
            lockHeldDuringLaunch = workspace.isManagerRunning()
            throw DummyError.boom
        })
        XCTAssertEqual(lockHeldDuringLaunch, false, "拉起新实例前必须先释放单实例锁")
        XCTAssertTrue(workspace.isManagerRunning(), "拉起失败后旧实例应重新拿回锁")

        // 正常重启成功时保持释放状态，不阻止新实例拿锁。
        ManagerGUI.withLockReleasedForRelaunch(workspace: workspace) {
            XCTAssertFalse(workspace.isManagerRunning())
        }
        XCTAssertFalse(workspace.isManagerRunning())

        // 已有锁存在时，再次尝试抢锁应触发已运行回调并返回 false。
        let existingLock = try ManagerLock.acquire(in: workspace.locksDirectory)
        defer { existingLock.release() }
        var detectedPID: Int32?
        XCTAssertFalse(ManagerGUI.acquireManagerLock(for: workspace) { detectedPID = $0 })
        XCTAssertEqual(detectedPID, getpid())
    }

    /// 浏览器发来的快速切换请求会等待管理器就绪，因此切语言失败后重新拿回锁时必须再次上报就绪状态。
    func testManagerIsReadyAgainAfterFailedRelaunch() throws {
        defer { ManagerGUI.releaseManagerLock() }
        ManagerGUI.releaseManagerLock()
        XCTAssertTrue(ManagerGUI.acquireManagerLock(for: workspace))
        ManagerGUI.finishedStarting()
        XCTAssertEqual(ManagerLock.readyPID(in: workspace.locksDirectory), getpid())
        ManagerGUI.releaseManagerLock()
        XCTAssertTrue(ManagerGUI.acquireManagerLock(for: workspace))
        XCTAssertEqual(ManagerLock.readyPID(in: workspace.locksDirectory), getpid())
    }

    func testBrowserMenuAndDockMenuExposeOpenManagerEntry() throws {
        _ = NSApplication.shared
        let mainMenu = BrowserMenu.make()
        let windowMenu = try XCTUnwrap(mainMenu.items.first { $0.title == L10n.text("窗口") }?.submenu)
        let openItem = try XCTUnwrap(windowMenu.items.first { $0.action == #selector(BrowserActions.openManager(_:)) })
        XCTAssertEqual(openItem.title, L10n.text("打开环境管理器"))
        XCTAssertEqual(openItem.keyEquivalent, "0")
        XCTAssertEqual(openItem.keyEquivalentModifierMask, [.command, .option])

        // 即使当前没有任何可见浏览窗口，「打开环境管理器」菜单项也应保持可用，且 Dock 右键菜单有对应入口。
        let session = try BrowserFixesTests.makeSession(Profile(name: "dock", mode: .ephemeral))
        XCTAssertTrue(session.openControllers.isEmpty)
        XCTAssertTrue(session.validateMenuItem(openItem))

        let dockMenu = try XCTUnwrap(session.applicationDockMenu(NSApp))
        let dockItem = try XCTUnwrap(dockMenu.items.first { $0.title == L10n.text("打开环境管理器") })
        XCTAssertEqual(dockItem.action, #selector(BrowserSession.openManager(_:)))
        XCTAssertTrue(dockItem.target === session)
    }

    func testTerminateForRelaunchDismissesUIAndFallsBackWhenTerminateReturns() throws {
        defer { ManagerGUI.releaseManagerLock() }
        ManagerGUI.releaseManagerLock()
        XCTAssertTrue(ManagerGUI.acquireManagerLock(for: workspace))
        XCTAssertTrue(workspace.isManagerRunning())

        var events: [String] = []
        ManagerGUI.terminateForRelaunch(
            dismissUI: { events.append("dismiss") },
            terminate: { events.append("terminate") },
            fallbackExit: { events.append("fallback") }
        )

        XCTAssertEqual(events, ["dismiss", "terminate", "fallback"])
        XCTAssertFalse(workspace.isManagerRunning(), "兜底退出前必须确保单实例锁已释放")
    }

    func testDismissBlockingSheetsAndModalsDetachesAttachedSheet() {
        _ = NSApplication.shared
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let outerSheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let innerSheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 90),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        TestWindowPresentation.silenceIfTesting(outerSheet)
        TestWindowPresentation.silenceIfTesting(innerSheet)
        TestWindowPresentation.sendToBack(parent)
        defer {
            parent.orderOut(nil)
            outerSheet.orderOut(nil)
            innerSheet.orderOut(nil)
        }

        parent.beginSheet(outerSheet) { _ in }
        outerSheet.beginSheet(innerSheet) { _ in }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNotNil(parent.attachedSheet, "前置条件：父窗口应已挂上外层 sheet")
        XCTAssertNotNil(outerSheet.attachedSheet, "前置条件：外层 sheet 应已挂上嵌套内层 sheet")

        // 生产路径在摘除后立刻同步调用 NSApp.terminate(nil)，不转 RunLoop，因此这里必须同步立即断言。
        ManagerGUI.dismissBlockingSheetsAndModals(in: NSApp)

        XCTAssertNil(outerSheet.attachedSheet, "重启前应同步摘除嵌套内层 sheet")
        XCTAssertNil(parent.attachedSheet, "重启前应同步摘除父窗口附属 sheet，避免 NSApp.terminate(nil) 被静默拦截")
    }

    func testUpdateRelaunchShellArgumentsWaitForOldPIDAndForwardHome() throws {
        let withoutHome = AboutAndUpdateController.relaunchShellArguments(
            targetPath: "/Applications/Safarier.app",
            oldPID: 43210,
            safarierHome: nil
        )
        XCTAssertEqual(withoutHome.first, "-c")
        XCTAssertEqual(Array(withoutHome.dropFirst(2)), ["sh", "/Applications/Safarier.app", "43210", ""])
        XCTAssertTrue(withoutHome[1].contains("kill -0 \"$pid\""), "重启脚本应等待旧进程退出再拉起新版")
        XCTAssertTrue(withoutHome[1].contains("/usr/bin/open -n \"$target\""))

        let withHomeAndLang = AboutAndUpdateController.relaunchShellArguments(
            targetPath: "/Applications/Safarier 'Dev'.app",
            oldPID: 43210,
            safarierHome: "/tmp/custom home",
            launchArguments: ["-AppleLanguages", "(en)"]
        )
        XCTAssertEqual(
            Array(withHomeAndLang.dropFirst(2)),
            ["sh", "/Applications/Safarier 'Dev'.app", "43210", "/tmp/custom home", "-AppleLanguages", "(en)"]
        )
        XCTAssertTrue(withHomeAndLang[1].contains("--env \"SAFARIER_HOME=$home\""))
        XCTAssertTrue(withHomeAndLang[1].contains("--args \"$@\""))

        // 校验生成的脚本可通过 /bin/sh -n 语法检查。
        let syntaxCheck = Process()
        syntaxCheck.executableURL = URL(fileURLWithPath: "/bin/sh")
        syntaxCheck.arguments = ["-n", "-c", withHomeAndLang[1]]
        try syntaxCheck.run()
        syntaxCheck.waitUntilExit()
        XCTAssertEqual(syntaxCheck.terminationStatus, 0, "重启脚本应通过 /bin/sh 语法检查")
    }

    func testUILanguageLaunchPolicyRelaunchesOnlyWhenNeeded() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let relaunchDecision = UILanguageLaunchPolicy.decision(
            stored: "en",
            shipped: ["en", "zh-Hans"],
            active: "zh-Hans",
            requested: nil,
            lastAttempt: nil,
            now: now
        )
        XCTAssertEqual(relaunchDecision, .relaunch("en"), "启动期语言与当前生效语言不一致时应触发握手重启")

        let alreadyRequested = UILanguageLaunchPolicy.decision(
            stored: "en",
            shipped: ["en", "zh-Hans"],
            active: "zh-Hans",
            requested: UILanguageLaunchPolicy.requestedLanguage(in: ["/Applications/Safarier.app/Contents/MacOS/Safarier", "-AppleLanguages", "(en)"]),
            lastAttempt: .init(language: "en", date: now.addingTimeInterval(-1), count: 1),
            now: now
        )
        XCTAssertEqual(alreadyRequested, .proceed, "已携带目标 -AppleLanguages 参数时不应重复重启")
    }

    /// 3A 回归：GUI 侧全部 3 处新建持久环境入口（新建、复制、洁净重建）均自动打上 `.derivedPerProfile` 标记，
    /// 存量老持久环境（含编辑保存）保持 `.legacyRecordID`，临时环境保持 `.ephemeralRandom`。
    func testGUINewPersistentProfileEntriesMarkDerivedExtensionIdentityWithoutTouchingLegacy() async throws {
        // 1. 存量老持久环境（直接写盘，未登记 3A）
        var legacy = Profile(name: "存量老环境", mode: .persistent)
        try workspace.profiles.insert(legacy)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: legacy), .legacyRecordID)

        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)

        // 编辑存量老持久环境（isNew: false）绝不能误标为 .derivedPerProfile
        legacy.notes = "已编辑备注"
        try model.save(legacy, isNew: false)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: legacy), .legacyRecordID, "编辑存量老持久环境不得改变其遗留扩展身份策略")

        // 2. 入口一：save(..., isNew: true) 新建持久环境 -> .derivedPerProfile；新建临时环境 -> .ephemeralRandom
        let createdPersistent = Profile(name: "GUI 新建持久", mode: .persistent)
        try model.save(createdPersistent, isNew: true)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: createdPersistent), .derivedPerProfile)

        let createdEphemeral = Profile(name: "GUI 新建临时", mode: .ephemeral)
        try model.save(createdEphemeral, isNew: true)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: createdEphemeral), .ephemeralRandom)

        // 3. 入口二：duplicate(...) 复制持久环境 -> 新副本为 .derivedPerProfile，老源环境不变
        let duplicated = try XCTUnwrap(model.duplicate(legacy))
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: duplicated), .derivedPerProfile)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: legacy), .legacyRecordID)

        // 4. 入口三：performRecreateCleanDisposableProfile(...) 重建洁净持久环境 -> 新环境为 .derivedPerProfile
        let disposable = Profile(name: "洁净试用", mode: .persistent, cleanDisposable: true)
        try workspace.profiles.insert(disposable)
        model.reload()
        await model.performRecreateCleanDisposableProfile(disposable)
        let recreated = try XCTUnwrap(model.profiles.first { $0.name == "洁净试用" && $0.id != disposable.id })
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: recreated), .derivedPerProfile)
    }

    /// 回归测试：环境详情 / 代理与订阅 / 扩展中心三视图来回切换时，主窗口尺寸（宽高）必须严格稳定零跳变，且最小宽度不被子视图反推扩张。
    func testSwitchingBetweenProfileProxyAndExtensionsKeepsWindowSizeStable() throws {
        _ = NSApplication.shared
        let profileA = Profile(name: "个人 Muse", mode: .persistent)
        let profileB = Profile(name: "Muse 注册", mode: .persistent)
        try workspace.profiles.insert(profileA)
        try workspace.profiles.insert(profileB)

        let proxy = ProxySettings(name: "大聪明-CF2", kind: .socks5, host: "192.0.2.10", port: 1080)
        try workspace.proxies.insert(proxy)

        let sub1 = Subscription(
            name: "测试订阅 A",
            url: URL(string: "https://example.com/sub-a")!,
            nodes: [
                SubscriptionNode(name: "HK-01", type: .trojan, server: "hk1.example", serverPort: 443, password: "p", tls: true),
                SubscriptionNode(name: "US-01", type: .socks, server: "192.0.2.20", serverPort: 1080),
            ]
        )
        let sub2 = Subscription(
            name: "测试订阅 B",
            url: URL(string: "https://example.com/sub-b")!,
            nodes: [
                SubscriptionNode(name: "JP-01", type: .trojan, server: "jp1.example", serverPort: 443, password: "p", tls: true),
            ]
        )
        try workspace.subscriptions.insert(sub1)
        try workspace.subscriptions.insert(sub2)

        let extFixturesDir = root.appendingPathComponent("ext-fixtures", isDirectory: true)
        func importFixtureExtension(name: String, version: String, permissions: [String], hosts: [String]) throws -> SafarierExtensionRecord {
            let dir = extFixturesDir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let manifest: [String: Any] = [
                "manifest_version": 3,
                "name": name,
                "version": version,
                "description": "Fixture description for \(name)",
                "permissions": permissions,
                "host_permissions": hosts,
            ]
            let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
            try data.write(to: dir.appendingPathComponent("manifest.json"))
            return try workspace.importOrUpgradeExtension(from: dir).record
        }

        let ext1 = try importFixtureExtension(
            name: "Userscripts",
            version: "4.8.6",
            permissions: ["nativeMessaging", "storage", "scripting", "declarativeNetRequest", "webNavigation"],
            hosts: ["<all_urls>"]
        )
        let ext2 = try importFixtureExtension(
            name: "Cookie-Editor",
            version: "1.13.0",
            permissions: ["cookies", "storage", "tabs"],
            hosts: ["https://*/*"]
        )

        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)
        model.selection = .profile(profileA.id)
        model.selectedExtensionID = ext1.id

        for initialSize in [NSSize(width: 1080, height: 700), NSSize(width: 960, height: 640), NSSize(width: 860, height: 540)] {
            model.selection = .profile(profileA.id)
            model.extensionsWorkspaceTab = .installed
            model.selectedExtensionID = ext1.id

            let rootView = SafarierAppView(model: model)
                .frame(minWidth: 860, minHeight: 540)
            let hosting = NSHostingController(rootView: rootView)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: initialSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.toolbar = NSToolbar(identifier: "manager-window-stability-test-toolbar")
            window.toolbarStyle = .unified
            window.contentViewController = hosting
            window.setContentSize(initialSize)
            TestWindowPresentation.present(window, makeKey: false)
            defer { window.orderOut(nil) }

            func settleLayout() {
                for _ in 0..<4 {
                    window.layoutIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                }
                window.layoutIfNeeded()
            }

            func findSplitView(in view: NSView?) -> NSSplitView? {
                guard let view else { return nil }
                if let split = view as? NSSplitView { return split }
                for subview in view.subviews {
                    if let found = findSplitView(in: subview) { return found }
                }
                return nil
            }

            settleLayout()
            let baselineSize = window.frame.size

            let steps: [(String, () -> Void)] = [
                ("代理与订阅(独立代理)", { model.selection = .proxy(proxy.id) }),
                ("代理与订阅(订阅节点)", { model.selection = .subscription(sub1.id) }),
                ("扩展中心(已安装+详情抽屉)", {
                    model.extensionsWorkspaceTab = .installed
                    model.selectedExtensionID = ext1.id
                    model.selection = .extensions
                }),
                ("扩展中心(发现本机)", {
                    model.extensionsWorkspaceTab = .discover
                    model.selection = .extensions
                }),
                ("回到环境详情", { model.selection = .profile(profileA.id) }),
                ("再次进入扩展中心(切换扩展)", {
                    model.extensionsWorkspaceTab = .installed
                    model.selectedExtensionID = ext2.id
                    model.selection = .extensions
                }),
                ("再次进入代理与订阅", { model.selection = .proxy(proxy.id) }),
            ]

            for (label, action) in steps {
                action()
                settleLayout()
                let currentSize = window.frame.size
                XCTAssertEqual(
                    currentSize.width,
                    baselineSize.width,
                    accuracy: 0.5,
                    "初始尺寸 \(Int(initialSize.width))×\(Int(initialSize.height)) 下切到「\(label)」后窗口宽度发生跳变（baseline=\(baselineSize), current=\(currentSize), minSize=\(window.minSize)）"
                )
                XCTAssertEqual(
                    currentSize.height,
                    baselineSize.height,
                    accuracy: 0.5,
                    "初始尺寸 \(Int(initialSize.width))×\(Int(initialSize.height)) 下切到「\(label)」后窗口高度发生跳变（baseline=\(baselineSize), current=\(currentSize), minSize=\(window.minSize)）"
                )
                XCTAssertLessThanOrEqual(
                    window.minSize.width,
                    860.5,
                    "切到「\(label)」后窗口最小宽度被子视图反推扩张至 \(window.minSize.width)"
                )
                if let splitView = findSplitView(in: window.contentView) {
                    // 860.5 = rootView minWidth 860 + 0.5，是实体机上的实测阈值；macos-26 CI 运行器是虚拟机
                    // （半虚拟化显卡），字体度量更宽，同一代码实测拟合 868.0，故此处按第二台机器的实测值
                    // 868.5 = 868 + 0.5 放宽容纳。宽/高跳变与 minSize≤860.5 断言不受影响。
                    XCTAssertLessThanOrEqual(
                        splitView.fittingSize.width,
                        868.5,
                        "切到「\(label)」后 NSSplitView 拟合最小宽度 \(splitView.fittingSize.width) 超出阈值 868.5（实体机实测 ≤860.5，VM 运行器实测 868.0）"
                    )
                }
            }
        }
    }

    /// 回归测试：扩展中心与代理工作台在宽窗、默认窗与窄窗下均严格不超出详情区可用宽度，杜绝右侧裁切与反推撑窗。
    func testExtensionsWorkspaceResponsiveLayoutNeverOverflowsDetailWidth() throws {
        _ = NSApplication.shared

        // 1. 纯函数布局决策矩阵校验（宽窗 / 默认窗 / 阈值边界 / 窄窗 / 极窄边界）
        let wide = ExtensionsWorkspaceLayout.resolve(availableWidth: 1010)
        guard case .split(let wideList, let wideInspector) = wide.mode else {
            return XCTFail("宽窗 1010pt 应进入双栏并排模式，实际为 \(wide.mode)")
        }
        XCTAssertEqual(wideList, 380)
        XCTAssertEqual(wideInspector, 629)
        XCTAssertLessThanOrEqual(wide.totalWidth, 1010)

        let defaultDetail = ExtensionsWorkspaceLayout.resolve(availableWidth: 810)
        guard case .split(let defList, let defInspector) = defaultDetail.mode else {
            return XCTFail("默认窗详情区 810pt 应进入双栏并排模式，实际为 \(defaultDetail.mode)")
        }
        XCTAssertGreaterThanOrEqual(defList, ExtensionsWorkspaceLayout.minListWidth)
        XCTAssertLessThanOrEqual(defList, ExtensionsWorkspaceLayout.maxListWidth)
        XCTAssertGreaterThanOrEqual(defInspector, ExtensionsWorkspaceLayout.minInspectorWidth)
        XCTAssertLessThanOrEqual(defaultDetail.totalWidth, 810)

        let atBoundary = ExtensionsWorkspaceLayout.resolve(availableWidth: ExtensionsWorkspaceLayout.splitThresholdWidth)
        guard case .split(let boundaryList, let boundaryInspector) = atBoundary.mode else {
            return XCTFail("边界宽度 \(ExtensionsWorkspaceLayout.splitThresholdWidth)pt 应进入双栏并排模式")
        }
        XCTAssertGreaterThanOrEqual(boundaryList, ExtensionsWorkspaceLayout.minListWidth)
        XCTAssertGreaterThanOrEqual(boundaryInspector, ExtensionsWorkspaceLayout.minInspectorWidth)
        XCTAssertLessThanOrEqual(atBoundary.totalWidth, ExtensionsWorkspaceLayout.splitThresholdWidth)

        for narrowWidth in [CGFloat(679), 590, 500, 320, 0] {
            let layout = ExtensionsWorkspaceLayout.resolve(availableWidth: narrowWidth)
            XCTAssertEqual(layout.mode, .compact(contentWidth: floor(narrowWidth)))
            XCTAssertLessThanOrEqual(layout.totalWidth, narrowWidth)
        }

        for width in [CGFloat(810), 660, 590, 500, 360] {
            let listWidth = NetworkResourcesView.resolvedSplitListWidth(for: width)
            XCTAssertLessThanOrEqual(listWidth + 1, width, "代理工作台在宽度 \(width)pt 下左栏宽度超出边界")
        }

        // 2. 真实 SwiftUI 视图拟合宽度验证：三视图最小固有宽度 <= 500pt（侧栏最大 360 + 详情 500 = 860 最小窗宽），
        // 且在默认窗详情区 (810pt)、最小窗默认侧栏 (590pt)、最小窗最宽侧栏 (500pt) 下均零横向溢出。
        let profile = Profile(name: "Muse-测试环境", mode: .persistent)
        try workspace.profiles.insert(profile)
        let proxy = ProxySettings(name: "节点代理", kind: .socks5, host: "192.0.2.10", port: 1080)
        try workspace.proxies.insert(proxy)
        let sub1 = Subscription(
            name: "订阅一",
            url: URL(string: "https://example.com/s1")!,
            nodes: [SubscriptionNode(name: "HK-01", type: .trojan, server: "hk1.example", serverPort: 443, password: "p", tls: true)]
        )
        let sub2 = Subscription(
            name: "订阅二",
            url: URL(string: "https://example.com/s2")!,
            nodes: [SubscriptionNode(name: "SG-01", type: .trojan, server: "sg1.example", serverPort: 443, password: "p", tls: true)]
        )
        try workspace.subscriptions.insert(sub1)
        try workspace.subscriptions.insert(sub2)

        let extDir = root.appendingPathComponent("userscripts-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Userscripts",
            "version": "4.8.6",
            "description": "Manage userscripts and userstyles inside Safarier",
            "permissions": ["nativeMessaging", "storage", "scripting", "declarativeNetRequest", "webNavigation"],
            "host_permissions": ["<all_urls>", "https://*.example.com/*"],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: extDir.appendingPathComponent("manifest.json"))
        let record = try workspace.importOrUpgradeExtension(from: extDir).record

        let model = ManagerModel(workspace: workspace, syncInitialLocalNetworkSnapshot: true)
        model.selectedExtensionID = record.id

        let detailViews: [(String, AnyView)] = [
            ("ProfileDetailView", AnyView(ProfileDetailView(model: model, profile: profile))),
            ("NetworkResourcesView(proxy)", AnyView({
                model.selection = .proxy(proxy.id)
                return NetworkResourcesView(model: model)
            }())),
            ("NetworkResourcesView(sub)", AnyView({
                model.selection = .subscription(sub1.id)
                return NetworkResourcesView(model: model)
            }())),
            ("ExtensionsWorkspaceView(installed)", AnyView({
                model.selection = .extensions
                model.extensionsWorkspaceTab = .installed
                return ExtensionsWorkspaceView(model: model)
            }())),
            ("ExtensionsWorkspaceView(discover)", AnyView({
                model.selection = .extensions
                model.extensionsWorkspaceTab = .discover
                return ExtensionsWorkspaceView(model: model)
            }())),
            ("InstalledExtensionDetailDrawer", AnyView(InstalledExtensionDetailDrawer(model: model, record: record))),
        ]

        let targetSizes = [
            CGSize(width: 810, height: 700),
            CGSize(width: 590, height: 540),
            CGSize(width: 500, height: 540),
        ]

        for (name, view) in detailViews {
            let controller = NSHostingController(rootView: view)
            let minFit = controller.sizeThatFits(in: .zero)
            XCTAssertLessThanOrEqual(
                minFit.width,
                500.5,
                "\(name) 最小固有宽度 \(minFit.width)pt 超出 500pt 安全预算，会在窄窗或侧栏拉宽时反推撑大主窗"
            )
            for target in targetSizes {
                let fitted = controller.sizeThatFits(in: target)
                XCTAssertLessThanOrEqual(
                    fitted.width,
                    target.width + 0.5,
                    "\(name) 在可用宽度 \(Int(target.width))pt 下拟合宽度 \(fitted.width)pt 发生横向溢出"
                )
            }
        }
    }
}

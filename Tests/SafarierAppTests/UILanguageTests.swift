import AppKit
import XCTest
import SafarierCore
@testable import Safarier

/// 管理器界面语言：保存值、重启参数、菜单里的语言清单，以及 AppKit「语言」子菜单的条目/勾选；
/// 重启参数必须仍被当成图形管理器（而不是未知子命令）——第一版用自定义标记参数，重启后的进程直接退出了。
///
/// 菜单由 AppKit 构建（SwiftUI Commands 会摊平嵌套菜单），这里只检查菜单结构，不触发条目动作。
@MainActor
final class UILanguageTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var bundleRoot: URL!

    override func setUpWithError() throws {
        suiteName = "SafarierUILanguageTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        bundleRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ui-language-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        if let bundleRoot {
            try? FileManager.default.removeItem(at: bundleRoot)
        }
        bundleRoot = nil
    }

    /// 没存过语言返回 nil（跟随系统）；空值也按没存处理；其余原样返回，不做白名单校验。
    func testStoredReportsMissingEmptyAndRawValues() {
        XCTAssertNil(UILanguage.stored(in: defaults), "没存过语言")

        defaults.set("", forKey: UILanguage.defaultsKey)
        XCTAssertNil(UILanguage.stored(in: defaults), "空字符串按没存处理")

        for raw in ["en", "zh-Hans", "fr"] {
            defaults.set(raw, forKey: UILanguage.defaultsKey)
            XCTAssertEqual(UILanguage.stored(in: defaults), raw)
        }
    }

    /// 重启参数：跟随系统不带参数；显式语言带成对的 `-AppleLanguages` 和带括号的语言标签。
    func testLaunchArgumentsUseAppleLanguagesOnlyForExplicitChoice() {
        XCTAssertEqual(UILanguage.launchArguments(for: nil), [])
        XCTAssertEqual(UILanguage.launchArguments(for: "en"), ["-AppleLanguages", "(en)"])
        XCTAssertEqual(UILanguage.launchArguments(for: "zh-Hans"), ["-AppleLanguages", "(zh-Hans)"])
    }

    /// 菜单只列出真正带 `Localizable.strings` 的语言：空的 .lproj 不能出现在菜单里。
    func testAvailableListsOnlyLanguagesWithLocalizedTable() throws {
        let bundle = try makeBundle(localized: ["en", "zh-Hans"], empty: "fr")

        let languages = UILanguage.available(in: bundle)

        XCTAssertEqual(Set(languages.map(\.id)), Set(["en", "zh-Hans"]))
        XCTAssertEqual(languages.count, 2, "没有 Localizable.strings 的 .lproj 必须被排除")
        for language in languages {
            XCTAssertFalse(language.id.isEmpty)
            XCTAssertFalse(language.title.isEmpty, "\(language.id) 的菜单标题为空")
        }
        XCTAssertEqual(languages.first { $0.id == "en" }?.title, "English")
    }

    /// 一个带本地化表的都没有时，菜单为空而不是崩掉。
    func testAvailableIsEmptyWithoutLocalizedTables() throws {
        let bundle = try makeBundle(localized: [], empty: "en")

        XCTAssertEqual(UILanguage.available(in: bundle).map(\.id), [])
    }

    /// 标题是语言自称；未知代码退回显示原始代码，而不是空字符串。
    func testTitleUsesEndonymAndFallsBackToIdentifier() {
        XCTAssertEqual(UILanguage.title(for: "en"), "English")
        XCTAssertFalse(UILanguage.title(for: "zh-Hans").isEmpty)
        XCTAssertNotEqual(UILanguage.title(for: "zh-Hans"), "zh-Hans", "已知语言要用自称")
        XCTAssertEqual(UILanguage.title(for: "zz"), "zz")
    }

    /// 没有可选语言时只有一个「跟随系统」条目：不能多出分隔线，条目要能触发动作。
    func testSubmenuShowsOnlyFollowSystemWhenNoLanguages() throws {
        let menu = LanguageMenuController.makeSubmenu(languages: [], selected: nil)

        XCTAssertEqual(menu.items.count, 1, "空语言表不应出现分隔线或额外条目")
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertFalse(item.isSeparatorItem)
        XCTAssertEqual(item.title, L10n.text("跟随系统"))
        XCTAssertEqual(item.state, .on, "没存语言时跟随系统应勾上")
        XCTAssertNil(item.representedObject, "跟随系统用 nil 表示")
        XCTAssertNotNil(item.target)
        XCTAssertNotNil(item.action)

        let notFollowing = LanguageMenuController.makeSubmenu(languages: [], selected: "en")
        XCTAssertEqual(notFollowing.items.count, 1)
        XCTAssertEqual(notFollowing.items.first?.state, .off, "存了语言时跟随系统不勾")
    }

    /// 语言条目按传入顺序排列（不再排序），勾选只落在当前选择上，语言值放进 representedObject。
    func testSubmenuListsLanguagesInGivenOrderAndChecksSelection() throws {
        let languages = [UILanguage.Language(id: "zh-Hans"), UILanguage.Language(id: "en")]

        for selected in [nil, "en", "zh-Hans"] as [String?] {
            let menu = LanguageMenuController.makeSubmenu(languages: languages, selected: selected)

            XCTAssertEqual(menu.items.count, 4, "1 个跟随系统 + 1 条分隔线 + 2 个语言")
            let system = menu.items[0]
            XCTAssertEqual(system.title, L10n.text("跟随系统"))
            XCTAssertEqual(system.state, selected == nil ? .on : .off, "选中 \(selected ?? "nil")")
            XCTAssertTrue(menu.items[1].isSeparatorItem, "分隔线必须紧跟跟随系统")

            for (offset, language) in languages.enumerated() {
                let item = menu.items[offset + 2]
                XCTAssertEqual(item.title, language.title)
                XCTAssertEqual(item.representedObject as? String, language.id)
                XCTAssertEqual(
                    item.state,
                    selected == language.id ? .on : .off,
                    "选中 \(selected ?? "nil") 时检查 \(language.id) 的勾选"
                )
                XCTAssertFalse(item.isSeparatorItem)
                XCTAssertNotNil(item.target, "\(language.id) 必须能被点")
                XCTAssertNotNil(item.action, "\(language.id) 必须有选择动作")
            }
        }
    }

    /// 重启时带的参数要能穿过 `ExecutableRole.resolve` 回到图形管理器；
    /// 否则进程按命令行 Manager 解析参数并退出，界面根本不会出现。
    func testRelaunchArgumentsResolveToManager() {
        for identifier in [nil, "en", "zh-Hans"] as [String?] {
            let arguments = UILanguage.launchArguments(for: identifier)
            XCTAssertEqual(ExecutableRole.resolve(arguments), .manager, "\(arguments)")
        }
        XCTAssertEqual(ExecutableRole.resolve(["-AppleLanguages", "(en)", "-NSFoo", "bar"]), .manager)
    }

    /// 语言参数不能盖掉真正的子命令路由。
    func testSubcommandRoutingIsUnchanged() {
        XCTAssertEqual(ExecutableRole.resolve(["profile", "list"]), .cli)
        XCTAssertEqual(ExecutableRole.resolve(["run", "--profile", "X"]), .runner)
    }

    // MARK: - Decision at launch

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func decide(
        stored: String?,
        shipped: [String] = ["en", "ru", "tr", "zh-Hans"],
        active: String? = "en",
        requested: String? = nil,
        attempt: String? = nil,
        attemptAge: TimeInterval = 1,
        attemptCount: Int = 1
    ) -> UILanguageLaunchPolicy.Decision {
        UILanguageLaunchPolicy.decision(
            stored: stored,
            shipped: shipped,
            active: active,
            requested: requested,
            lastAttempt: attempt.map { .init(language: $0, date: now.addingTimeInterval(-attemptAge), count: attemptCount) },
            now: now
        )
    }

    func testLaunchRelaunchesOnlyWhenAnotherShippedLanguageIsWanted() {
        XCTAssertEqual(decide(stored: "ru"), .relaunch("ru"))
        XCTAssertEqual(decide(stored: "en"), .proceed, "already running in that language")
        XCTAssertEqual(decide(stored: nil), .proceed)
        XCTAssertEqual(decide(stored: "zh_hans"), .relaunch("zh-Hans"), "the shipped spelling is what the bundle finds")
    }

    /// Asking for a missing table would show the development language (Chinese) to somebody who never chose it.
    func testLaunchIgnoresLanguageThatIsNoLongerShipped() {
        XCTAssertEqual(decide(stored: "fr"), .proceed)
        XCTAssertEqual(decide(stored: "ru", shipped: ["en", "zh-Hans"]), .proceed)
        XCTAssertNil(UILanguageLaunchPolicy.effectiveLanguage(stored: "fr", shipped: ["en"]))
    }

    /// The argument arrived, but the process still runs in another language: starting over cannot change that.
    func testLaunchDoesNotLoopWhenArgumentHasNoEffect() {
        XCTAssertEqual(decide(stored: "ru", active: "en", requested: "ru", attempt: "ru"), .proceed)
    }

    /// The argument got lost on the way: the new process looks like a fresh start and must not try again and again.
    func testLaunchDoesNotLoopWhenArgumentIsLost() {
        XCTAssertEqual(decide(stored: "ru", active: "en", attempt: "ru", attemptCount: 2), .proceed)
        XCTAssertEqual(decide(stored: "ru", active: "en", attempt: "ru", attemptAge: 3600, attemptCount: 2), .relaunch("ru"),
                       "a later start by the user gets a new try")
        XCTAssertEqual(decide(stored: "ru", active: "en", attempt: "ru", attemptAge: -3600, attemptCount: 2), .relaunch("ru"),
                       "a record from the future (clock change) must not block forever")
    }

    /// The user or the updater started a manager while the lock was free for the relaunched one: it got the lock, so it
    /// has to be the one that applies the language.
    func testLaunchDuringHandoverStillAppliesLanguage() {
        XCTAssertEqual(decide(stored: "ru", active: "en", attempt: "ru", attemptCount: 1), .relaunch("ru"))
    }

    func testAttemptsAreCountedPerLanguageAndTime() {
        typealias Attempt = UILanguageLaunchPolicy.Attempt
        let first = Attempt.next("ru", after: nil, now: now)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(Attempt.next("ru", after: first, now: now.addingTimeInterval(5)).count, 2)
        XCTAssertEqual(Attempt.next("tr", after: first, now: now.addingTimeInterval(5)).count, 1)
        XCTAssertEqual(Attempt.next("ru", after: first, now: now.addingTimeInterval(500)).count, 1)
    }

    /// The user switched again while the first relaunch was under way.
    func testLaunchFollowsSecondQuickSwitch() {
        XCTAssertEqual(decide(stored: "tr", active: "ru", requested: "ru", attempt: "ru"), .relaunch("tr"))
        XCTAssertEqual(decide(stored: nil, active: "ru", requested: "ru", attempt: "ru"), .relaunch(nil))
    }

    func testLaunchRespectsLanguageGivenByHand() {
        XCTAssertEqual(decide(stored: "ru", active: "tr", requested: "tr"), .proceed)
    }

    /// Whatever the new process ends up with, a chain of relaunches has to stop.
    func testRelaunchChainAlwaysEnds() {
        for argumentArrives in [true, false] {
            for takesEffect in [true, false] {
                var requested: String?
                var active = "en"
                var attempt: UILanguageLaunchPolicy.Attempt?
                var relaunches = 0
                while case .relaunch(let language) = decide(
                    stored: "ru", active: active, requested: requested, attempt: attempt?.language, attemptCount: attempt?.count ?? 1
                ) {
                    relaunches += 1
                    guard relaunches < 5 else { break }
                    attempt = language.map { .next($0, after: attempt, now: now) }
                    requested = argumentArrives ? language : nil
                    if argumentArrives, takesEffect, let language { active = language }
                }
                XCTAssertEqual(relaunches, argumentArrives ? 1 : 2, "arrives \(argumentArrives), takes effect \(takesEffect)")
            }
        }
    }

    func testRequestedLanguageIsReadFromArguments() {
        XCTAssertEqual(UILanguageLaunchPolicy.requestedLanguage(in: ["Safarier"] + UILanguage.launchArguments(for: "zh-Hans")), "zh-Hans")
        XCTAssertEqual(UILanguageLaunchPolicy.requestedLanguage(in: ["-AppleLanguages", "(\"en-GB\", ru)"]), "en-GB")
        XCTAssertNil(UILanguageLaunchPolicy.requestedLanguage(in: ["Safarier"]))
        XCTAssertNil(UILanguageLaunchPolicy.requestedLanguage(in: ["-AppleLanguages"]))
        XCTAssertNil(UILanguageLaunchPolicy.requestedLanguage(in: ["-AppleLanguages", "()"]))
    }

    func testMenuChoiceRelaunchesOnlyWhenItChangesSomething() {
        XCTAssertTrue(UILanguageLaunchPolicy.needsRelaunch(wanted: "ru", active: "en", requested: nil))
        XCTAssertFalse(UILanguageLaunchPolicy.needsRelaunch(wanted: "en", active: "en", requested: nil))
        XCTAssertTrue(UILanguageLaunchPolicy.needsRelaunch(wanted: nil, active: "ru", requested: "ru"))
        XCTAssertFalse(UILanguageLaunchPolicy.needsRelaunch(wanted: nil, active: "en", requested: nil))
    }

    func testRelaunchRecordRoundTrips() {
        XCTAssertNil(UILanguage.lastAttempt(in: defaults))
        let attempt = UILanguageLaunchPolicy.Attempt(language: "ru", date: now, count: 2)
        UILanguage.recordAttempt(attempt, in: defaults)
        XCTAssertEqual(UILanguage.lastAttempt(in: defaults), attempt)
        UILanguage.recordAttempt(nil, in: defaults)
        XCTAssertNil(UILanguage.lastAttempt(in: defaults))
    }

    func testNewInstanceAnnouncesItself() {
        XCTAssertNil(UILanguage.announcedInstance("a", in: defaults))
        UILanguage.announceInstance(nil, pid: 1, in: defaults)
        UILanguage.announceInstance("a", pid: 4242, in: defaults)
        XCTAssertEqual(UILanguage.announcedInstance("a", in: defaults), 4242)
        XCTAssertNil(UILanguage.announcedInstance("b", in: defaults), "left by an earlier relaunch")
    }

    func testOnlyTheRevokedRelaunchIsStopped() {
        XCTAssertFalse(UILanguage.isRevoked("a", in: defaults))
        UILanguage.revokeRelaunch("a", in: defaults)
        XCTAssertTrue(UILanguage.isRevoked("a", in: defaults))
        XCTAssertFalse(UILanguage.isRevoked("b", in: defaults))
        UILanguage.revokeRelaunch("b", in: defaults)
        XCTAssertTrue(UILanguage.isRevoked("a", in: defaults), "a later one does not bring the first one back")
        XCTAssertTrue(UILanguage.isRevoked("b", in: defaults))
        for index in 0..<100 { UILanguage.revokeRelaunch("\(index)", in: defaults) }
        XCTAssertFalse(UILanguage.isRevoked("a", in: defaults), "the list does not grow forever")
        XCTAssertTrue(UILanguage.isRevoked("98", in: defaults))
        XCTAssertFalse(UILanguage.isRevoked(nil, in: defaults), "a normal start")
    }

    // MARK: - Handover

    /// Stands in for the other processes: who owns the lock, who is alive, how far the launch got.
    private final class FakeSystem {
        static let ownPID: Int32 = 100
        var wanted: String? = "ru"
        var lockWorks = true
        var holder: Int32? = FakeSystem.ownPID
        /// The manager that reported that it has finished starting.
        var ready: Int32?
        var openedIDs: [String] = []
        var revoked: [String] = []
        var terminated: [Int32] = []
        var killed: [Int32] = []
        var alive: Set<Int32> = [FakeSystem.ownPID]
        var state = UILanguageRelauncher.LaunchState.pending
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var opened: [String?] = []
        var holderWhenOpened: Int32?
        var attempt: UILanguageLaunchPolicy.Attempt?

        /// A new manager process that got the lock, the way `ManagerGUI.start()` does it.
        func startManager(pid: Int32) {
            alive.insert(pid)
            guard holder == nil else { alive.remove(pid); return }
            holder = pid
        }

        func exit(pid: Int32) {
            alive.remove(pid)
            if holder == pid { holder = nil }
        }

        var managers: Set<Int32> { alive }

        @MainActor
        func makeRelauncher() -> UILanguageRelauncher {
            UILanguageRelauncher(environment: .init(
                wantedLanguage: { self.wanted },
                ownsLock: { self.lockWorks },
                releaseLock: { if self.holder == Self.ownPID { self.holder = nil } },
                reclaimLock: {
                    guard self.holder == nil else { return false }
                    self.holder = Self.ownPID
                    return true
                },
                lockOwner: { self.holder },
                readyManager: { self.holder == self.ready ? self.ready : nil },
                isAlive: { self.alive.contains($0) },
                lastAttempt: { self.attempt },
                recordAttempt: { self.attempt = $0 },
                open: { language, id in
                    self.openedIDs.append(id)
                    self.opened.append(language)
                    self.holderWhenOpened = self.holder
                    return { self.state }
                },
                revoke: { self.revoked.append($0) },
                terminate: { pid, force in
                    if force { self.killed.append(pid) } else { self.terminated.append(pid) }
                },
                now: { self.now }
            ))
        }
    }

    /// The reported bug: the old process must neither keep the lock nor leave before the new one owns it.
    func testHandoverWaitsUntilNewInstanceIsReady() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        XCTAssertEqual(system.opened, ["ru"])
        XCTAssertNil(system.holderWhenOpened, "the new instance exits when it finds the lock taken")
        XCTAssertEqual(system.attempt?.language, "ru")
        XCTAssertEqual(relauncher.poll(), .waiting)

        system.alive.insert(200)
        system.state = .running(pid: 200)
        XCTAssertEqual(relauncher.poll(), .waiting, "running is not enough, it may still exit")

        system.startManager(pid: 200)
        XCTAssertEqual(relauncher.poll(), .waiting, "it has the lock, but no interface yet")

        system.ready = 200
        XCTAssertEqual(relauncher.poll(), .handedOver)
        XCTAssertFalse(relauncher.isBusy)
        XCTAssertEqual(system.holder, 200)
    }

    func testNewInstanceThatDiesWithTheLockKeepsThisManager() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .running(pid: 200)
        system.startManager(pid: 200)
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.exit(pid: 200)
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertEqual(system.holder, FakeSystem.ownPID)
    }

    /// It got the lock and hangs before it has an interface. Leaving would make it the only manager.
    func testNewInstanceThatHangsWithTheLockIsStopped() {
        for needsForce in [false, true] {
            let system = FakeSystem()
            let relauncher = system.makeRelauncher()
            relauncher.begin(language: "ru")
            system.state = .running(pid: 200)
            system.startManager(pid: 200)
            system.now += 29
            XCTAssertEqual(relauncher.poll(), .waiting)
            XCTAssertEqual(system.terminated, [], "a slow start gets its time")

            system.now += 2
            XCTAssertEqual(relauncher.poll(), .waiting)
            XCTAssertEqual(system.terminated, [200])
            XCTAssertEqual(relauncher.poll(), .waiting)
            XCTAssertEqual(system.killed, [])
            if needsForce {
                system.now += UILanguageRelauncher.terminationGrace
                XCTAssertEqual(relauncher.poll(), .waiting)
                XCTAssertEqual(system.killed, [200])
            }
            system.exit(pid: 200)
            XCTAssertEqual(relauncher.poll(), .failed)
            XCTAssertEqual(system.holder, FakeSystem.ownPID)
            XCTAssertEqual(system.terminated, [200], "asked once")
        }
    }

    func testManagerStaysEvenIfHangingInstanceCannotBeKilled() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .running(pid: 200)
        system.startManager(pid: 200)
        system.now += UILanguageRelauncher.handoverTimeout + 1
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.now += UILanguageRelauncher.terminationTimeout + 1
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertFalse(relauncher.isBusy)
    }

    /// Quitting while the new instance is on its way: it must not come up afterwards.
    func testQuittingStopsNewInstance() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.cancel()
        XCTAssertEqual(system.revoked, [], "nothing under way")

        relauncher.begin(language: nil)
        relauncher.cancel()
        XCTAssertEqual(system.revoked, system.openedIDs, "not running yet, so it has to stop by itself")
        XCTAssertEqual(system.revoked.count, 1)
        XCTAssertEqual(system.terminated, [])
        XCTAssertFalse(relauncher.isBusy)

        relauncher.begin(language: "ru")
        system.alive.insert(200)
        system.state = .running(pid: 200)
        relauncher.cancel()
        XCTAssertEqual(system.terminated, [200])
        XCTAssertNil(system.attempt)
    }

    func testFailedLaunchKeepsThisManager() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .failed
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertEqual(system.holder, FakeSystem.ownPID)
        XCTAssertNil(system.attempt, "the next start may try again")
        XCTAssertFalse(relauncher.isBusy)
    }

    func testNewInstanceThatDiesBeforeTakingLockKeepsThisManager() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .running(pid: 200)
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertEqual(system.holder, FakeSystem.ownPID)
    }

    func testHangingLaunchKeepsThisManagerAndLateInstanceLeaves() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.now += UILanguageRelauncher.handoverTimeout - 1
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.now += 2
        XCTAssertEqual(relauncher.poll(), .failed)
        XCTAssertEqual(system.holder, FakeSystem.ownPID)

        system.startManager(pid: 200)
        XCTAssertEqual(system.managers, [FakeSystem.ownPID], "exactly one manager is left")
    }

    func testSomebodyElseTakingLockIsGivenTimeToStart() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .failed
        system.startManager(pid: 300)
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.now += UILanguageRelauncher.handoverTimeout + 1
        XCTAssertEqual(relauncher.poll(), .handedOver, "there cannot be two managers")
        XCTAssertEqual(system.terminated, [], "this process did not start it")
        XCTAssertEqual(system.holder, 300)
    }

    /// The new instance replaced itself because the user had switched once more.
    func testHandoverAcceptsSuccessorOfNewInstance() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.state = .running(pid: 200)
        system.startManager(pid: 200)
        system.exit(pid: 200)
        system.startManager(pid: 201)
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.ready = 201
        XCTAssertEqual(relauncher.poll(), .handedOver)
    }

    func testSecondSwitchDoesNotOpenAnotherInstance() {
        let system = FakeSystem()
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: "ru")
        system.wanted = "tr"
        relauncher.begin(language: "tr")
        XCTAssertEqual(system.opened, ["ru"])
        XCTAssertEqual(system.attempt?.language, "ru", "the running instance compares its own language with this")
        XCTAssertTrue(relauncher.choiceChanged(since: "ru"))
        XCTAssertFalse(relauncher.choiceChanged(since: "tr"))

        system.state = .failed
        XCTAssertEqual(relauncher.poll(), .failed)
        relauncher.begin(language: "tr")
        XCTAssertEqual(system.opened, ["ru", "tr"])
    }

    func testUnusableLockFallsBackToLaunchResult() {
        let system = FakeSystem()
        system.lockWorks = false
        system.holder = nil
        let relauncher = system.makeRelauncher()
        relauncher.begin(language: nil)
        XCTAssertEqual(relauncher.poll(), .waiting)
        system.alive.insert(200)
        system.state = .running(pid: 200)
        XCTAssertEqual(relauncher.poll(), .handedOver)
    }

    // MARK: - Helpers

    /// 造一个最小 .app 结构：只把 `localized` 的语言放 `Localizable.strings`；
    /// `empty` 里的语言只有 .lproj 目录，用来证明菜单不按目录猜语言。
    private func makeBundle(localized: [String], empty: String) throws -> Bundle {
        let resources = bundleRoot.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        let info: [String: Any] = [
            "CFBundleIdentifier": "tests.safarier.ui-language",
            "CFBundleExecutable": "Safarier",
            "CFBundlePackageType": "APPL",
            "CFBundleDevelopmentRegion": "en",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: bundleRoot.appendingPathComponent("Contents/Info.plist"))

        for code in localized {
            let lproj = resources.appendingPathComponent("\(code).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
            try "\"greeting\" = \"hello\";\n".write(
                to: lproj.appendingPathComponent("Localizable.strings"),
                atomically: true,
                encoding: .utf8
            )
        }

        let emptyLproj = resources.appendingPathComponent("\(empty).lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyLproj, withIntermediateDirectories: true)

        return try XCTUnwrap(Bundle(path: bundleRoot.path))
    }
}

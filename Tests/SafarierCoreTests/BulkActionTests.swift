import XCTest
@testable import SafarierCore

/// What an action on several environments applies to, and when queued environments start.
final class BulkActionTests: XCTestCase {
    private let group = UUID()
    private let proxy = UUID()

    private func profiles(_ names: String...) -> [Profile] {
        names.map { Profile(name: $0, mode: .persistent) }
    }

    private func summary(_ plan: BulkPlan) -> String {
        "+" + plan.affected.map(\.name).joined() + plan.skipped.map { " \($0.profile.name):\($0.reason)" }.joined()
    }

    func testEachActionSkipsWhatItCannotDo() {
        let all = profiles("a", "b", "c", "d", "e", "f", "g")
        let id = all.map(\.id)
        let activity = ProfileActivity(running: [id[1]], starting: [id[2]], queued: [id[3]], purging: [id[4]], unsaved: [id[5]], brokenOutbound: [id[6]])
        func plan(_ action: BulkAction) -> String {
            summary(BulkPlan(action, selection: Set(id), profiles: all, activity: activity))
        }
        XCTAssertEqual(plan(.start), "+a b:running c:starting d:starting e:purging f:unsavedChanges g:brokenOutbound")
        XCTAssertEqual(plan(.stop), "+bd a:notRunning c:starting e:notRunning f:notRunning g:notRunning")
        XCTAssertEqual(plan(.delete), "+afg b:running c:starting d:starting e:purging")
        XCTAssertEqual(plan(.duplicate), "+abcdeg f:unsavedChanges")
        XCTAssertEqual(plan(.assignProxy(proxy)), "+ag b:running c:starting d:starting e:purging f:unsavedChanges")
        XCTAssertEqual(plan(.pin), "+abcdefg", "filing works in every state")
        XCTAssertEqual(plan(.move(to: group)), "+abcdefg")
        XCTAssertEqual(plan(.unpin), "+ " + all.map { "\($0.name):unchanged" }.joined(separator: " "))
    }

    func testPlanFollowsTheListAndIgnoresTheRest() {
        var all = profiles("a", "b", "c", "d")
        all[1].groupID = group
        all[3].setOutbound(.proxy(proxy))
        let selection: Set<UUID> = [all[3].id, all[1].id, all[0].id, UUID()]
        let move = BulkPlan(.move(to: group), selection: selection, profiles: all, activity: ProfileActivity())
        XCTAssertEqual(summary(move), "+ad b:unchanged")
        XCTAssertEqual(move.skippedByReason.map(\.reason), [.unchanged])
        XCTAssertEqual(summary(BulkPlan(.assignProxy(proxy), selection: selection, profiles: all, activity: ProfileActivity())), "+ab d:unchanged")
    }

    func testAssigningTheFirstExitTurnsWebRTCOff() {
        var direct = Profile(name: "direct", mode: .persistent)
        direct.setOutbound(.direct(bypassSystemProxy: true))
        XCTAssertFalse(direct.spi.contains(.disableWebRTC))
        let assigned = BulkAction.assignNode(subscriptionID: proxy, nodeName: "Tokyo").applied(to: direct)
        XCTAssertEqual(assigned.outbound, .subscriptionNode(subscriptionID: proxy, nodeName: "Tokyo"))
        XCTAssertTrue(assigned.spi.contains(.disableWebRTC))
        XCTAssertNoThrow(try assigned.validate())

        // Somebody who allowed WebRTC through a proxy decided that; a new exit does not change it.
        let allowed = Profile(name: "allowed", mode: .persistent, proxyID: UUID(), spi: [])
        XCTAssertFalse(BulkAction.assignProxy(proxy).applied(to: allowed).spi.contains(.disableWebRTC))
    }

    // MARK: - Launch queue

    private func load(availableMB: UInt64 = 16_000, pressure: Bool = false, processes: Int = 300, limit: Int = 2666) -> SystemLoad {
        SystemLoad(physicalMemory: 16 << 30, availableMemory: availableMB << 20, isUnderPressure: pressure, processCount: processes, processLimit: limit)
    }

    func testPacingWaitsForMemoryAndProcesses() {
        let pacing = LaunchPacing()
        XCTAssertNil(pacing.waitReason(load: load(), inFlight: 0))
        XCTAssertNil(pacing.waitReason(load: load(), inFlight: 2))
        XCTAssertEqual(pacing.waitReason(load: load(), inFlight: 3), .previousLaunches)
        XCTAssertEqual(pacing.waitReason(load: load(pressure: true), inFlight: 0), .memory)
        // 1 GB stays free of 16; every environment needs 400 MB.
        XCTAssertNil(pacing.waitReason(load: load(availableMB: 1424), inFlight: 0))
        XCTAssertEqual(pacing.waitReason(load: load(availableMB: 1423), inFlight: 0), .memory)
        XCTAssertEqual(pacing.waitReason(load: load(availableMB: 1424), inFlight: 1), .memory, "the one before has not used its memory yet")
        XCTAssertNil(pacing.waitReason(load: load(processes: 2558), inFlight: 0))
        XCTAssertEqual(pacing.waitReason(load: load(processes: 2559), inFlight: 0), .processes)
    }

    func testQueueStartsAFewAtATimeInOrder() {
        let ids = (0..<5).map { _ in UUID() }
        let start = Date()
        var queue = LaunchQueue()
        queue.enqueue(ids)
        queue.enqueue([ids[0]])
        XCTAssertEqual(queue.total, 5, "queued once")

        var started: [UUID] = []
        func run(at seconds: TimeInterval, starting: Set<UUID> = []) {
            while let id = queue.next(load: load(), starting: starting, now: start.addingTimeInterval(seconds)) { started.append(id) }
        }
        run(at: 0)
        XCTAssertEqual(started, Array(ids[..<3]))
        XCTAssertEqual(queue.waitReason, .previousLaunches)
        run(at: 4)
        XCTAssertEqual(started.count, 3, "they are up, but still loading")
        run(at: 6, starting: [ids[0], ids[1]])
        XCTAssertEqual(started, Array(ids[..<4]), "two are still starting")
        XCTAssertEqual(queue.startedCount, 4)
        run(at: 12)
        XCTAssertEqual(started, ids)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.waitReason)

        queue.enqueue([UUID()])
        XCTAssertEqual(queue.total, 1, "a new round counts from the start")
    }

    func testFirstLaunchIsNotHeldBackAndTheRestCanBeForcedOrCancelled() {
        let ids = (0..<4).map { _ in UUID() }
        let now = Date()
        let full = load(availableMB: 200, pressure: true)
        var queue = LaunchQueue()
        queue.enqueue(ids)
        XCTAssertEqual(queue.next(load: full, starting: [], now: now), ids[0], "a single click would start it as well")
        XCTAssertNil(queue.next(load: full, starting: [], now: now))
        XCTAssertEqual(queue.waitReason, .memory)
        XCTAssertNil(queue.next(load: full, starting: [], now: now.addingTimeInterval(60)), "waits as long as it takes")
        XCTAssertEqual(queue.next(load: full, starting: [], now: now.addingTimeInterval(60), force: true), ids[1])
        queue.remove([ids[2]])
        XCTAssertEqual(queue.pending, [ids[3]])
        XCTAssertEqual(queue.total, 3)
        XCTAssertEqual(queue.startedCount, 2)
        queue.removeAll()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.next(load: load(), starting: [], now: now, force: true))
    }

    func testSystemLoadReadsThisMac() {
        let load = SystemLoad.current()
        XCTAssertGreaterThan(load.availableMemory, 0)
        XCTAssertLessThan(load.availableMemory, load.physicalMemory)
        XCTAssertGreaterThan(load.processCount, 0)
        XCTAssertGreaterThan(load.processLimit, load.processCount)
    }
}

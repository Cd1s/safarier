import XCTest
@testable import SafarierCore

final class ProfileLockTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-lock-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testSecondAcquireFailsUntilReleased() throws {
        let id = UUID()
        XCTAssertFalse(ProfileLock.isHeld(profileID: id, in: directory))

        let lock = try ProfileLock.acquire(profileID: id, in: directory)
        XCTAssertTrue(ProfileLock.isHeld(profileID: id, in: directory))
        XCTAssertThrowsError(try ProfileLock.acquire(profileID: id, in: directory)) {
            XCTAssertEqual($0 as? ProfileLockError, .alreadyRunning(id))
        }

        lock.release()
        XCTAssertFalse(ProfileLock.isHeld(profileID: id, in: directory))
        XCTAssertNoThrow(try ProfileLock.acquire(profileID: id, in: directory))
    }

    /// The manager looks at every lock every two seconds. However often it looks, the lock has to stay free.
    func testLookingAtLocksNeverTakesThem() throws {
        let workspace = SafarierWorkspace(root: directory)
        let locks = workspace.locksDirectory
        let id = UUID()
        try ProfileLock.acquire(profileID: id, in: locks).release()
        try ManagerLock.acquire(in: locks).release()
        let watching = DispatchGroup()
        let deadline = Date().addingTimeInterval(0.5)
        for _ in 0..<3 {
            DispatchQueue.global().async(group: watching) {
                while Date() < deadline { _ = (workspace.isRunning(id), workspace.runnerPID(id), workspace.managerPID()) }
            }
        }
        // Without the patience of `acquire`, which would hide the collision.
        var refused = 0
        for url in [locks.appendingPathComponent("\(id.uuidString).lock"), ManagerLock.lockURL(in: locks)] {
            let fd = open(url.path, O_RDWR)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            for _ in 0..<50_000 {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN) } else { refused += 1 }
            }
        }
        watching.wait()
        XCTAssertEqual(refused, 0)
    }

    /// Managers of an older version still take the lock for an instant.
    func testStartSurvivesShortForeignLock() throws {
        let id = UUID()
        let url = try ProfileLock.acquire(profileID: id, in: directory).fileURL
        let probe = open(url.path, O_RDONLY)
        XCTAssertEqual(flock(probe, LOCK_SH | LOCK_NB), 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.015) { close(probe) }
        try ProfileLock.acquire(profileID: id, in: directory).release()
    }

    func testSecondRealStartIsRefusedQuickly() throws {
        let id = UUID()
        let lock = try ProfileLock.acquire(profileID: id, in: directory)
        defer { lock.release() }
        let start = Date()
        XCTAssertThrowsError(try ProfileLock.acquire(profileID: id, in: directory)) {
            XCTAssertEqual($0 as? ProfileLockError, .alreadyRunning(id))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertTrue(ProfileLock.isHeldByRunner(profileID: id, in: directory))
    }

    func testStartWaitsForCleanupInsteadOfFailing() throws {
        let workspace = SafarierWorkspace(root: directory)
        let id = UUID()
        let cleanup = try ProfileLock.acquire(profileID: id, in: workspace.locksDirectory, purpose: .cleanup)
        XCTAssertFalse(workspace.isRunning(id), "nothing runs, so launching must not be refused")
        XCTAssertNil(workspace.runnerPID(id))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { cleanup.release() }
        let runner = try ProfileLock.acquire(profileID: id, in: workspace.locksDirectory)
        defer { runner.release() }
        XCTAssertTrue(workspace.isRunning(id))
        XCTAssertEqual(workspace.runnerPID(id), getpid())
        XCTAssertThrowsError(try ProfileLock.acquire(profileID: id, in: workspace.locksDirectory, purpose: .cleanup),
                             "a cleanup never waits for a running environment")
    }

    func testDifferentProfilesDoNotBlockEachOther() throws {
        let a = try ProfileLock.acquire(profileID: UUID(), in: directory)
        let b = try ProfileLock.acquire(profileID: UUID(), in: directory)
        a.release()
        b.release()
    }

    func testManagerLockAcquireMutexPIDAndRelease() throws {
        let workspace = SafarierWorkspace(root: directory)
        XCTAssertFalse(workspace.isManagerRunning())
        XCTAssertNil(workspace.managerPID())

        let lock = try ManagerLock.acquire(in: workspace.locksDirectory)
        XCTAssertTrue(workspace.isManagerRunning())
        XCTAssertEqual(workspace.managerPID(), getpid())

        let attrs = try FileManager.default.attributesOfItem(atPath: lock.fileURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        XCTAssertThrowsError(try ManagerLock.acquire(in: workspace.locksDirectory)) {
            XCTAssertEqual($0 as? ManagerLockError, .alreadyRunning(pid: getpid()))
        }

        lock.release()
        XCTAssertFalse(workspace.isManagerRunning())
        XCTAssertNil(workspace.managerPID())

        let reacquired = try ManagerLock.acquire(in: workspace.locksDirectory)
        reacquired.release()
    }

    /// `isHeld` takes the lock for an instant. A manager that starts then must not take it for a running one and exit.
    func testManagerLockSurvivesAnotherProcessLookingAtIt() throws {
        let workspace = SafarierWorkspace(root: directory)
        try ManagerLock.acquire(in: workspace.locksDirectory).release()
        let probe = open(ManagerLock.lockURL(in: workspace.locksDirectory).path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(probe, 0)
        XCTAssertEqual(flock(probe, LOCK_SH | LOCK_NB), 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.015) { close(probe) }
        let lock = try ManagerLock.acquire(in: workspace.locksDirectory)
        lock.release()
    }

    func testManagerIsReadyOnlyAfterItSaysSo() throws {
        let locks = SafarierWorkspace(root: directory).locksDirectory
        let first = try ManagerLock.acquire(in: locks)
        XCTAssertNil(ManagerLock.readyPID(in: locks), "the lock is taken before there is an interface")
        first.markReady()
        XCTAssertEqual(ManagerLock.readyPID(in: locks), getpid())
        first.release()

        let second = try ManagerLock.acquire(in: locks)
        defer { second.release() }
        XCTAssertNil(ManagerLock.readyPID(in: locks), "a new owner with the same process ID starts over")
        second.markReady()
        try "4242\n".write(to: ManagerLock.lockURL(in: locks), atomically: false, encoding: .utf8)
        XCTAssertNil(ManagerLock.readyPID(in: locks), "somebody else owns the lock now")
    }

    /// A relaunching manager watches this to learn that its successor has taken over, so it must work after the
    /// release and must not take the lock itself, not even for a moment.
    func testManagerLockLastOwnerIsReadWithoutTouchingLock() throws {
        let workspace = SafarierWorkspace(root: directory)
        XCTAssertNil(ManagerLock.lastOwnerPID(in: workspace.locksDirectory))

        let lock = try ManagerLock.acquire(in: workspace.locksDirectory)
        XCTAssertEqual(ManagerLock.lastOwnerPID(in: workspace.locksDirectory), getpid())
        lock.release()
        XCTAssertEqual(ManagerLock.lastOwnerPID(in: workspace.locksDirectory), getpid())

        try "4242\n".write(to: ManagerLock.lockURL(in: workspace.locksDirectory), atomically: false, encoding: .utf8)
        XCTAssertEqual(ManagerLock.lastOwnerPID(in: workspace.locksDirectory), 4242)
        try "".write(to: ManagerLock.lockURL(in: workspace.locksDirectory), atomically: false, encoding: .utf8)
        XCTAssertNil(ManagerLock.lastOwnerPID(in: workspace.locksDirectory), "the new owner has not written its pid yet")
    }

    func testManagerLockDoesNotInterfereWithProfileLockOrCleanup() throws {
        let workspace = SafarierWorkspace(root: directory)
        let profileID = UUID()
        let managerLock = try ManagerLock.acquire(in: workspace.locksDirectory)
        defer { managerLock.release() }

        let profileLock = try ProfileLock.acquire(profileID: profileID, in: workspace.locksDirectory)
        XCTAssertTrue(workspace.isManagerRunning())
        XCTAssertTrue(workspace.isRunning(profileID))
        profileLock.release()

        workspace.removeRunnerArtifacts(for: profileID)
        XCTAssertTrue(workspace.isManagerRunning(), "清理环境残留文件不能误删管理器锁")
        XCTAssertTrue(FileManager.default.fileExists(atPath: managerLock.fileURL.path))
    }

    func testManagerWakeupScopeIsolatesDifferentWorkspaces() throws {
        let dirA = directory.appendingPathComponent("ws-a", isDirectory: true)
        let dirB = directory.appendingPathComponent("ws-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let linkToA = directory.appendingPathComponent("ws-a-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkToA, withDestinationURL: dirA)

        let scopeA = ManagerWakeup.workspaceScope(for: dirA)
        let scopeB = ManagerWakeup.workspaceScope(for: dirB)
        let scopeLink = ManagerWakeup.workspaceScope(for: linkToA)

        XCTAssertNotEqual(scopeA, scopeB, "不同工作目录的唤醒隔离键必须互不相等")
        XCTAssertEqual(scopeA, scopeLink, "指向同一工作目录的符号链接应归一化到同一个隔离键")
    }

    func testProfilesSyncNotificationScopeIsolatesDifferentWorkspaces() throws {
        let dirA = directory.appendingPathComponent("ws-a", isDirectory: true)
        let dirB = directory.appendingPathComponent("ws-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let linkToA = directory.appendingPathComponent("ws-a-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkToA, withDestinationURL: dirA)

        let scopeA = ProfilesSyncNotification.workspaceScope(for: dirA)
        let scopeB = ProfilesSyncNotification.workspaceScope(for: dirB)
        let scopeLink = ProfilesSyncNotification.workspaceScope(for: linkToA)

        XCTAssertNotEqual(scopeA, scopeB, "不同工作目录的同步隔离键必须互不相等")
        XCTAssertEqual(scopeA, scopeLink, "指向同一工作目录的符号链接应归一化到同一个隔离键")
    }
}

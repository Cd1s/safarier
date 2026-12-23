import Foundation

/// 同一个 profile 同时只允许一个 Runner 进程：两个进程打开同一个持久 DataStore 会互相踩数据。
/// 用 `flock` 实现，进程退出（包括崩溃）时内核自动释放。
public final class ProfileLock {
    public enum Purpose: Sendable {
        /// Runs the environment until the process exits.
        case runner
        /// Stops what a crashed Runner left behind, which takes a few seconds at most.
        case cleanup
    }

    public let fileURL: URL
    private var descriptor: Int32
    private let purpose: Purpose

    private init(fileURL: URL, descriptor: Int32, purpose: Purpose) {
        self.fileURL = fileURL
        self.descriptor = descriptor
        self.purpose = purpose
    }

    deinit {
        release()
    }

    /// 已被其它进程持有时抛 `ProfileLockError.alreadyRunning`。
    /// A Runner waits for a cleanup to finish instead of failing, and everybody waits for processes of an older version
    /// that only look at the lock.
    public static func acquire(profileID: UUID, in directory: URL, purpose: Purpose = .runner) throws -> ProfileLock {
        try acquire(profileID: profileID, in: directory, purpose: purpose, whileWaiting: {})
    }

    static func acquire(profileID: UUID, in directory: URL, purpose: Purpose, whileWaiting: () -> Void) throws -> ProfileLock {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = lockURL(for: profileID, in: directory)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProfileLockError.cannotOpen(url.path, errno) }
        let code = LockFile.lock(fd, isPassing: { purpose == .runner && !isRunnerRecorded(at: url) }, whileWaiting: whileWaiting)
        guard code == 0 else {
            close(fd)
            if code == EWOULDBLOCK { throw ProfileLockError.alreadyRunning(profileID) }
            throw ProfileLockError.cannotLock(url.path, code)
        }
        let pid = "\(getpid())" + (purpose == .cleanup ? cleanupMark : "") + "\n"
        _ = ftruncate(fd, 0)
        _ = pid.withCString { write(fd, $0, strlen($0)) }
        return ProfileLock(fileURL: url, descriptor: fd, purpose: purpose)
    }

    /// 只检查不加锁，供 Manager 显示运行状态、拒绝删除正在运行的 profile。
    public static func isHeld(profileID: UUID, in directory: URL) -> Bool {
        LockFile.isHeld(at: lockURL(for: profileID, in: directory))
    }

    /// Whether a Runner holds the lock. A cleanup does not count: the environment can be started, it only waits a little.
    public static func isHeldByRunner(profileID: UUID, in directory: URL) -> Bool {
        isHeld(profileID: profileID, in: directory) && !isCleanupRecorded(at: lockURL(for: profileID, in: directory))
    }

    public static func isHeldForCleanup(profileID: UUID, in directory: URL) -> Bool {
        isHeld(profileID: profileID, in: directory) && isCleanupRecorded(at: lockURL(for: profileID, in: directory))
    }

    private static let cleanupMark = " cleanup"

    /// False for a cleanup, and as long as the owner has not written down who it is: the file is empty then or names
    /// the process that had the lock before and has exited.
    private static func isRunnerRecorded(at url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func isCleanupRecorded(at url: URL) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.contains(cleanupMark) == true
    }

    private static func lockURL(for profileID: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(profileID.uuidString).lock")
    }

    /// 持有者写进锁文件的 pid；没被持有（或持有者还没写完）时返回 nil。
    public static func holderPID(profileID: UUID, in directory: URL) -> Int32? {
        guard isHeld(profileID: profileID, in: directory) else { return nil }
        let url = lockURL(for: profileID, in: directory)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func release() {
        guard descriptor >= 0 else { return }
        // The mark must not be taken for the state of the next holder.
        if purpose == .cleanup { ftruncate(descriptor, 0) }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }
}

public enum ProfileLockError: Error, Equatable {
    case alreadyRunning(UUID)
    case cannotOpen(String, Int32)
    case cannotLock(String, Int32)
}

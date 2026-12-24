import Foundation

enum LockFile {
    enum Holder {
        case none
        /// A shared lock: somebody who only looks. Managers and browsers of older versions do that for an instant.
        case observer
        /// An exclusive lock, which only processes that really use the lock take.
        case owner
        /// The volume cannot say (some network volumes).
        case unknown
    }

    /// Asks the kernel instead of trying to take the lock: a process that starts while somebody holds the lock just to
    /// look at it would conclude that another one is running and exit. On macOS `F_GETLK` reports `flock` locks too.
    static func holder(of fd: Int32) -> Holder {
        var query = flock()
        query.l_type = Int16(F_WRLCK)
        query.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_GETLK, &query) == 0 else { return .unknown }
        switch Int32(query.l_type) {
        case F_UNLCK: return .none
        case F_RDLCK: return .observer
        default: return .owner
        }
    }

    /// Whether a process owns the lock. Comparing the process ID in the file would be weaker, because it stays there
    /// after a crash and may be reused.
    static func isHeld(at url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        switch holder(of: fd) {
        case .none, .observer: return false
        case .owner: return true
        case .unknown:
            if flock(fd, LOCK_SH | LOCK_NB) == 0 {
                flock(fd, LOCK_UN)
                return false
            }
            return errno == EWOULDBLOCK
        }
    }

    /// A limit for holders that should be gone soon, not a measure for telling them from owners.
    static let patience: TimeInterval = 15

    /// Takes the lock and returns 0, or returns the error; `EWOULDBLOCK` when somebody else owns it.
    ///
    /// Who holds the lock decides whether to wait, not how long it takes: on a busy Mac an instant can last a second.
    /// - Parameters:
    ///   - isPassing: whether an owner is about to let go, or has not said yet what it is.
    ///   - whileWaiting: called before every pause, for tests.
    static func lock(_ fd: Int32, isPassing: () -> Bool, whileWaiting: () -> Void) -> Int32 {
        let start = ProcessInfo.processInfo.systemUptime
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK else { return code }
            let waited = ProcessInfo.processInfo.systemUptime - start
            switch holder(of: fd) {
            case .none: break // Gone in the meantime.
            case .observer: if waited > patience { return code }
            case .owner: if !isPassing() || waited > patience { return code }
            case .unknown: if waited > 0.5 { return code }
            }
            whileWaiting()
            usleep(10_000)
        }
        return 0
    }
}

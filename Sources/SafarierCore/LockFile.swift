import Foundation

enum LockFile {
    /// Whether some process holds an exclusive `flock` on the file.
    ///
    /// Asks the kernel instead of trying to take the lock: a process that starts while somebody holds the lock just to
    /// look at it would conclude that another one is running and exit. On macOS `F_GETLK` reports `flock` locks too.
    /// Comparing the process ID in the file would be weaker, because it stays there after a crash and may be reused.
    static func isHeld(at url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var query = flock()
        query.l_type = Int16(F_WRLCK)
        query.l_whence = Int16(SEEK_SET)
        if fcntl(fd, F_GETLK, &query) == 0 { return query.l_type != Int16(F_UNLCK) }
        // Some network volumes cannot answer that.
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }
}

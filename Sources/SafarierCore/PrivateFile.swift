import Darwin
import Foundation

/// Files and folders that only the user may read, from the moment they exist. `FileManager` creates them with the
/// default mode and changes it afterwards, which leaves a moment in which other accounts can open them.
public enum PrivateFile {
    /// Replaces `url` in one step; readers see the old or the new content.
    public static func write(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try create(temporary, contents: data)
            guard rename(temporary.path, url.path) == 0 else { throw failure(url) }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    /// Creates a new file; one that already exists, or a link, is an error.
    public static func create(_ url: URL, contents: Data = Data()) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure(url) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: contents)
        try handle.close()
    }

    /// Opens a log for appending. A log that an older version left readable for others is closed to them.
    public static func openForAppending(_ url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure(url) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        if info.st_mode & 0o077 != 0 { fchmod(descriptor, 0o600) }
        return handle
    }

    /// Creates `url` and its missing parents. With `closing`, a folder that already exists is closed to other accounts too;
    /// use that only for folders that belong to Safarier.
    public static func createDirectory(at url: URL, closing: Bool = true) throws {
        var info = stat()
        if stat(url.path, &info) != 0 {
            let parent = url.deletingLastPathComponent()
            if parent.path != url.path, access(parent.path, F_OK) != 0 { try createDirectory(at: parent, closing: false) }
            guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else { throw failure(url) }
            guard stat(url.path, &info) == 0 else { throw failure(url) }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: [NSFilePathErrorKey: url.path])
        }
        if closing, info.st_mode & 0o077 != 0, info.st_uid == geteuid() { chmod(url.path, 0o700) }
    }

    private static func failure(_ url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
    }
}

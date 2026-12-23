import Darwin
import Foundation

public enum FileImportError: Error, LocalizedError, Equatable {
    case notRegularFile(String)
    case tooLarge(megabytes: Int)
    case linkLeavesFolder(String)

    public var errorDescription: String? {
        switch self {
        case .notRegularFile(let name): return L10n.text("「%@」不是普通文件，无法导入。", name)
        case .tooLarge(let megabytes): return L10n.text("内容太大（上限 %lld MB），无法导入。", megabytes)
        case .linkLeavesFolder(let name): return L10n.text("「%@」是指向文件夹外面的链接，无法导入。", name)
        }
    }
}

/// Reads files that the user or a script pointed at. A device or a pipe has no end, and a huge file takes all the memory.
public enum BoundedFile {
    public static func read(_ url: URL, megabytes: Int) throws -> Data {
        guard let data = try read(url, upTo: megabytes << 20) else { throw FileImportError.tooLarge(megabytes: megabytes) }
        return data
    }

    /// nil when the file has more than `limit` bytes.
    public static func read(_ url: URL, upTo limit: Int) throws -> Data? {
        // Without O_NONBLOCK, opening a pipe waits until something writes to it.
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw FileImportError.notRegularFile(url.lastPathComponent)
        }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        return data.count <= limit ? data : nil
    }

    public static func readText(_ url: URL, megabytes: Int) throws -> String {
        guard let text = String(data: try read(url, megabytes: megabytes), encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: url.path])
        }
        return text
    }

    /// Checks a folder before it is copied. The copy keeps links, and a page of an extension could read through one
    /// whatever the link names; pipes and devices would stop the copy or the extension.
    public static func checkTree(_ root: URL, megabytes: Int = 512, maximumItems: Int = 50_000) throws {
        guard let base = canonicalPath(root.path), let enumerator = FileManager.default.enumerator(atPath: root.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }
        var items = 0, bytes = 0
        for case let name as String in enumerator {
            var info = stat()
            let path = root.path + "/" + name
            guard lstat(path, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: break
            case S_IFREG: bytes += Int(info.st_size)
            case S_IFLNK:
                let destination = try FileManager.default.destinationOfSymbolicLink(atPath: path)
                guard !destination.hasPrefix("/"), let target = canonicalPath(path), target.hasPrefix(base + "/") else {
                    throw FileImportError.linkLeavesFolder(name)
                }
            default: throw FileImportError.notRegularFile(name)
            }
            items += 1
            guard bytes <= megabytes << 20, items <= maximumItems else { throw FileImportError.tooLarge(megabytes: megabytes) }
        }
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

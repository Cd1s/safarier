import Foundation
import SafarierCore
import SafarierWebKit
import WebKit

/// Access to what WebKit stores for an environment. A protocol, so that tests can fail in the middle.
///
/// Callers hold the environment's `ProfileLock`, or use the ID of an environment that does not exist yet.
@MainActor
public protocol WebsiteDataTransferring: Sendable {
    /// Whether anything is stored under this ID.
    func hasData(for profileID: UUID) async -> Bool
    /// Copies the website data into a folder. Returns false when only cookies were found.
    func exportWebsiteData(for profileID: UUID, to folder: URL) async throws -> Bool
    func importWebsiteData(from folder: URL, for profileID: UUID) async throws
    /// Copies the storage of one extension. Returns false when it has none.
    nonisolated func exportExtensionData(_ extensionID: UUID, for profileID: UUID, to folder: URL) throws -> Bool
    nonisolated func importExtensionData(from folder: URL, _ extensionID: UUID, for profileID: UUID) throws
    func removeData(for profileID: UUID) async throws
}

/// What each part uses:
///
/// - Cookies: `WKHTTPCookieStore`, on every version of macOS.
/// - Local storage: `fetchData(of:)` and `restoreData(_:)`, which exist since macOS 26 and support nothing else.
/// - IndexedDB, and local storage where those two are missing: the files of the data store. WebKit has no public interface
///   for them. A folder that does not look as expected is left out and reported.
public struct WebKitWebsiteData: WebsiteDataTransferring {
    static let cookiesFile = "cookies.json"
    static let localStorageFile = "local-storage.bin"
    static let filesFolder = "files"
    static let originsFolder = "Origins"

    /// Tests turn this off on macOS 26, to go the way older versions go.
    var usesLocalStorageInterface = true

    nonisolated public init() {}

    /// Next to the extension storage, whose location `DataStoreManager` knows.
    nonisolated static func dataStoreFolder(for profileID: UUID) -> URL {
        DataStoreManager.extensionStorageDirectory(for: profileID).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WebsiteDataStore", isDirectory: true)
            .appendingPathComponent(profileID.uuidString.lowercased(), isDirectory: true)
    }

    public func hasData(for profileID: UUID) async -> Bool {
        let folders = [Self.dataStoreFolder(for: profileID), DataStoreManager.extensionStorageDirectory(for: profileID)]
        if folders.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return true }
        // On the command line this may be the first use of WebKit, which has to set up its main thread before it answers.
        _ = WKWebViewConfiguration()
        return await DataStoreManager().persistentIdentifiers().contains(profileID)
    }

    // MARK: - Export

    public func exportWebsiteData(for profileID: UUID, to folder: URL) async throws -> Bool {
        guard await hasData(for: profileID) else { return true }
        try PrivateFile.createDirectory(at: folder)
        // The files first: opening the data store may start to change them.
        let origins = Self.dataStoreFolder(for: profileID).appendingPathComponent(Self.originsFolder, isDirectory: true)
        var foundFiles = false
        if FileManager.default.fileExists(atPath: origins.appendingPathComponent("salt").path) {
            foundFiles = true
            try FileTree.copy(origins, to: folder.appendingPathComponent(Self.filesFolder).appendingPathComponent(Self.originsFolder), skipping: Self.isLeftOut)
        }
        let store = DataStoreManager().dataStore(for: Profile(id: profileID, name: "", mode: .persistent))
        let cookies = await store.httpCookieStore.allCookies().compactMap(StoredCookie.init)
        try PrivateFile.create(folder.appendingPathComponent(Self.cookiesFile), contents: JSONEncoder().encode(cookies))
        if usesLocalStorageInterface, let blob = try await Self.fetchLocalStorage(from: store) {
            try PrivateFile.create(folder.appendingPathComponent(Self.localStorageFile), contents: blob)
            foundFiles = true
        }
        return foundFiles
    }

    /// Caches are large and sites fill them again. The index of a write-ahead log belongs to the process that made it, and
    /// SQLite makes a new one.
    nonisolated static func isLeftOut(_ name: String) -> Bool {
        ["CacheStorage", "ServiceWorkers", ".DS_Store"].contains(name) || name.hasSuffix("-shm")
    }

    // MARK: - Import

    public func importWebsiteData(from folder: URL, for profileID: UUID) async throws {
        let blob = folder.appendingPathComponent(Self.localStorageFile)
        let usesBlob = usesLocalStorageInterface && Self.canRestoreLocalStorage && FileManager.default.fileExists(atPath: blob.path)
        // Before WebKit opens the data store for the first time.
        let origins = folder.appendingPathComponent(Self.filesFolder).appendingPathComponent(Self.originsFolder)
        if FileManager.default.fileExists(atPath: origins.path) {
            let destination = Self.dataStoreFolder(for: profileID).appendingPathComponent(Self.originsFolder, isDirectory: true)
            try FileTree.copy(origins, to: destination) { Self.isLeftOut($0) || (usesBlob && $0 == "LocalStorage") }
        }
        let store = DataStoreManager().dataStore(for: Profile(id: profileID, name: "", mode: .persistent))
        let cookiesFile = folder.appendingPathComponent(Self.cookiesFile)
        if FileManager.default.fileExists(atPath: cookiesFile.path) {
            let cookies = try JSONDecoder().decode([StoredCookie].self, from: Data(contentsOf: cookiesFile))
            for cookie in cookies.compactMap(\.cookie) { await store.httpCookieStore.setCookie(cookie) }
        }
        if usesBlob { try await Self.restoreLocalStorage(Data(contentsOf: blob), to: store) }
    }

    public func removeData(for profileID: UUID) async throws {
        guard await hasData(for: profileID) else { return }
        // WebKit refuses while a store that was used a moment ago is still being closed.
        for attempt in 1... {
            do {
                return try await DataStoreManager().removePersistentData(for: profileID)
            } catch {
                guard attempt < 20 else { throw error }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    // MARK: - Extensions

    nonisolated private static func extensionFolder(_ extensionID: UUID, _ profileID: UUID) -> URL {
        DataStoreManager.extensionStorageDirectory(for: profileID)
            .appendingPathComponent(WebExtensionSupport.contextIdentifier(recordID: extensionID, profileID: profileID), isDirectory: true)
    }

    nonisolated public func exportExtensionData(_ extensionID: UUID, for profileID: UUID, to folder: URL) throws -> Bool {
        let source = Self.extensionFolder(extensionID, profileID)
        guard FileManager.default.fileExists(atPath: source.path) else { return false }
        try FileTree.copy(source, to: folder, skipping: Self.isLeftOut)
        return true
    }

    nonisolated public func importExtensionData(from folder: URL, _ extensionID: UUID, for profileID: UUID) throws {
        try FileTree.copy(folder, to: Self.extensionFolder(extensionID, profileID), skipping: Self.isLeftOut)
    }

    // MARK: - Local storage on macOS 26

    static var canRestoreLocalStorage: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return true }
        #endif
        return false
    }

    private static func fetchLocalStorage(from store: WKWebsiteDataStore) async throws -> Data? {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *) else { return nil }
        return try await withCheckedThrowingContinuation { continuation in
            store.fetchData(of: [WKWebsiteDataTypeLocalStorage]) { data, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data) }
            }
        }
        #else
        return nil
        #endif
    }

    private static func restoreLocalStorage(_ data: Data, to store: WKWebsiteDataStore) async throws {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *) else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.restoreData(data) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        #endif
    }
}

/// A cookie as text. Cookies without an expiry date end with the process that has them, so they cannot be moved.
struct StoredCookie: Codable, Equatable {
    private static let httpOnlyKey = HTTPCookiePropertyKey("HttpOnly")
    /// The site a partitioned cookie belongs to. Without it the cookie would be sent everywhere.
    private static let partitionKey = HTTPCookiePropertyKey("StoragePartition")

    var name: String
    var value: String
    var domain: String
    var path: String
    var expires: Date
    var isSecure: Bool
    var isHTTPOnly: Bool
    var sameSite: String?
    var partition: String?

    init?(_ cookie: HTTPCookie) {
        guard let expires = cookie.expiresDate else { return nil }
        name = cookie.name
        value = cookie.value
        domain = cookie.domain
        path = cookie.path
        self.expires = expires
        isSecure = cookie.isSecure
        isHTTPOnly = cookie.isHTTPOnly
        sameSite = cookie.sameSitePolicy?.rawValue
        partition = cookie.properties?[Self.partitionKey] as? String
    }

    var cookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path, .expires: expires]
        if isSecure { properties[.secure] = "TRUE" }
        if isHTTPOnly { properties[Self.httpOnlyKey] = "TRUE" }
        if let sameSite { properties[.sameSitePolicy] = sameSite }
        if let partition { properties[Self.partitionKey] = partition }
        return HTTPCookie(properties: properties)
    }
}

/// Copies folders as plain files: links become what they lead to, and nothing keeps its permissions or attributes.
enum FileTree {
    static let maximumDepth = 64

    /// The regular files below `folder`, with their relative names.
    static func files(in folder: URL, skipping isSkipped: (String) -> Bool = { _ in false }) throws -> [(name: String, url: URL)] {
        var result: [(name: String, url: URL)] = []
        func visit(_ url: URL, _ prefix: String, _ depth: Int) throws {
            guard depth <= maximumDepth, result.count <= BackupManifest.maximumEntries else { throw BackupError.tooLarge }
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() where !isSkipped(name) {
                try Task.checkCancellation()
                let child = url.appendingPathComponent(name)
                var info = stat()
                guard stat(child.path, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR: try visit(child, prefix + name + "/", depth + 1)
                case S_IFREG: result.append((prefix + name, child))
                default: throw BackupError.unsupportedFileName(name)
                }
            }
        }
        try visit(folder, "", 0)
        return result
    }

    /// `folder` must be a place where links cannot lead outside; see `BoundedFile.checkTree`.
    static func copy(_ folder: URL, to destination: URL, skipping isSkipped: (String) -> Bool) throws {
        try BoundedFile.checkTree(folder, megabytes: 64 << 10, maximumItems: BackupManifest.maximumEntries)
        for file in try files(in: folder, skipping: isSkipped) {
            let target = destination.appendingPathComponent(file.name)
            try PrivateFile.createDirectory(at: target.deletingLastPathComponent(), closing: false)
            // A clone on APFS, so a large database takes no time and no space.
            try FileManager.default.copyItem(at: file.url.resolvingSymlinksInPath(), to: target)
            chmod(target.path, 0o600)
        }
    }
}

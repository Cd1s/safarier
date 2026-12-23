import AppKit
import Foundation
import SafarierCore

/// Downloads, checks and installs one release. Every step that can refuse runs before the installed app is touched,
/// and the old app stays on disk until `relaunch` has seen the new one start.
@MainActor
struct UpdateInstaller {
    enum InstallError: LocalizedError, Equatable {
        case checksumMissing
        case checksumMismatch
        case checksumDownloadFailed
        case downloadFailed(Int)
        case commandFailed(String, String)
        case appMissing
        case unexpectedContent(String)
        case wrongApp
        case versionMismatch(found: String, expected: String)
        case notNewer(found: String, installed: String)
        case systemTooOld(String)
        case translocated
        case locationNotWritable(String)
        case environmentsRunning(Int)
        case previousVersionMoved(String)

        var errorDescription: String? {
            switch self {
            case .checksumMissing: return L10n.text("这个版本没有发布 SHA-256 校验文件，无法确认下载内容，已放弃安装")
            case .checksumMismatch: return L10n.text("下载内容的 SHA-256 与发布的校验值不一致，已放弃安装")
            case .checksumDownloadFailed: return L10n.text("无法获取 SHA-256 校验文件，已放弃安装")
            case .downloadFailed(let code): return L10n.text("下载失败（HTTP %lld）", code)
            case .commandFailed(let tool, let detail): return L10n.text("%@ 执行失败：%@", tool, detail)
            case .appMissing: return L10n.text("更新包里没有 Safarier.app")
            case .unexpectedContent(let path): return L10n.text("更新包里有不该出现的内容（%@），已放弃安装", path)
            case .wrongApp: return L10n.text("更新包里的 App 不是 Safarier，已放弃安装")
            case .versionMismatch(let found, let expected): return L10n.text("更新包里的版本是 %@，不是发布的 %@，已放弃安装", found, expected)
            case .notNewer(let found, let installed): return L10n.text("更新包的版本 %@ 不高于已安装的 %@，已放弃安装", found, installed)
            case .systemTooOld(let version): return L10n.text("新版本需要 macOS %@ 或更高版本，已保留当前版本", version)
            case .translocated: return L10n.text("Safarier 正在从系统的临时位置运行，无法更新。请退出后把 Safarier.app 移到「应用程序」文件夹再打开")
            case .locationNotWritable(let path): return L10n.text("没有权限写入 %@，无法更新。请把 Safarier.app 移到「应用程序」文件夹，或手动下载安装", path)
            case .previousVersionMoved(let path): return L10n.text("更新没有完成，原来的版本也没能放回原处。它现在在 %@，请把它改名为 Safarier.app", path)
            case .environmentsRunning(let count): return L10n.text("还有 %lld 个环境正在运行。请先关闭它们的浏览器窗口再更新", count)
            }
        }
    }

    static let appName = "Safarier.app"
    static let stagedPrefix = ".Safarier-update-"

    /// The installed app that is replaced.
    var target: URL
    var runningVersion: String
    var bundleIdentifier = DownloadQuarantine.defaultBundleIdentifier
    var systemVersion = ProcessInfo.processInfo.operatingSystemVersion
    var download: (URL) async throws -> Data
    /// Number of browser processes that run from `target`. macOS checks a running app against its files on disk,
    /// so replacing them would cost those processes Keychain and camera access.
    var runningEnvironments: () -> Int
    var swap: (URL, URL) throws -> Void = UpdateInstaller.swapDirectories

    func install(
        _ release: ReleaseInfo,
        zip: ReleaseAsset,
        onProgress: ((String) -> Void)? = nil,
        relaunch: (URL) async throws -> Void
    ) async throws {
        try checkTarget()
        guard let checksum = release.sha256Asset(for: zip) else { throw InstallError.checksumMissing }

        onProgress?(L10n.text("正在下载 %@…", zip.name))
        let zipData = try await download(zip.downloadURL)
        onProgress?(L10n.text("正在校验 SHA-256…"))
        guard let checksumData = try? await download(checksum.downloadURL),
              let checksumText = String(data: checksumData, encoding: .utf8) else { throw InstallError.checksumDownloadFailed }
        guard UpdateChecker.verifySHA256(data: zipData, expectedFileText: checksumText) else { throw InstallError.checksumMismatch }

        let workDir = URL(fileURLWithPath: "/private/tmp/safarier-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workDir) }

        onProgress?(L10n.text("正在解压并验证签名…"))
        let newApp = try await unpack(zipData, in: workDir)
        try checkPackage(newApp, release: release)
        // Archives may preserve read-only resource files, which prevents xattr removal.
        try await Self.run("/bin/chmod", ["-R", "u+w", newApp.path])
        try await Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])
        try await Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])

        onProgress?(L10n.text("正在替换并重启…"))
        // The download takes a while: an environment may have been started since the first check.
        try checkTarget()
        try await replaceTarget(with: newApp, relaunch: relaunch)
    }

    // MARK: - Checks

    func checkTarget() throws {
        // Gatekeeper runs a quarantined app from a read-only random mount; the real app is somewhere else.
        guard !target.path.contains("/AppTranslocation/") else { throw InstallError.translocated }
        let folder = target.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: folder.path) else { throw InstallError.locationNotWritable(folder.path) }
        let running = runningEnvironments()
        guard running == 0 else { throw InstallError.environmentsRunning(running) }
    }

    private func unpack(_ zipData: Data, in workDir: URL) async throws -> URL {
        let zipURL = workDir.appendingPathComponent("update.zip")
        try zipData.write(to: zipURL, options: .atomic)
        let extracted = workDir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        try await Self.run("/usr/bin/ditto", ["-x", "-k", zipURL.path, extracted.path])
        return try Self.packagedApp(in: extracted)
    }

    /// The archive must hold `Safarier.app` and nothing next to it, and no link may lead out of the app.
    static func packagedApp(in extracted: URL) throws -> URL {
        let files = FileManager.default
        let entries = try files.contentsOfDirectory(atPath: extracted.path)
        guard entries.contains(appName) else { throw InstallError.appMissing }
        if let extra = entries.sorted().first(where: { $0 != appName }) { throw InstallError.unexpectedContent(extra) }
        let app = extracted.appendingPathComponent(appName, isDirectory: true)
        guard try fileType(app.path) == .typeDirectory, let root = canonicalPath(app.path) else {
            throw InstallError.unexpectedContent(appName)
        }
        guard let enumerator = files.enumerator(atPath: app.path) else { throw InstallError.appMissing }
        for case let path as String in enumerator {
            let full = app.path + "/" + path
            switch try fileType(full) {
            case .typeDirectory, .typeRegular:
                continue
            case .typeSymbolicLink:
                let destination = try files.destinationOfSymbolicLink(atPath: full)
                guard !destination.hasPrefix("/"), let resolved = canonicalPath(full), resolved.hasPrefix(root + "/") else {
                    throw InstallError.unexpectedContent(path)
                }
            default:
                throw InstallError.unexpectedContent(path)
            }
        }
        return app
    }

    /// The checksum only proves that the download is complete. Identity and version come from the app itself, whose
    /// Info.plist is covered by its code signature.
    func checkPackage(_ app: URL, release: ReleaseInfo) throws {
        guard let info = Self.infoDictionary(of: app),
              info["CFBundleIdentifier"] as? String == bundleIdentifier else { throw InstallError.wrongApp }
        let found = info["CFBundleShortVersionString"] as? String ?? ""
        guard let version = SemanticVersion(found), version == SemanticVersion(release.tagName) else {
            throw InstallError.versionMismatch(found: found, expected: release.tagName)
        }
        // The files on disk can be newer than this process, for example after `brew upgrade`.
        let onDisk = Self.infoDictionary(of: target)?["CFBundleShortVersionString"] as? String
        for installed in [runningVersion, onDisk].compactMap({ $0 }) {
            if let current = SemanticVersion(installed), version <= current {
                throw InstallError.notNewer(found: found, installed: installed)
            }
        }
        if let minimum = info["LSMinimumSystemVersion"] as? String, let required = SemanticVersion(minimum) {
            let system = SemanticVersion(major: systemVersion.majorVersion, minor: systemVersion.minorVersion, patch: systemVersion.patchVersion)
            guard system >= required else { throw InstallError.systemTooOld(minimum) }
        }
    }

    // MARK: - Replacing

    private func replaceTarget(with newApp: URL, relaunch: (URL) async throws -> Void) async throws {
        let files = FileManager.default
        let folder = target.deletingLastPathComponent()
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let item = folder.appendingPathComponent(name)
            if Self.isStagedName(name), (try? Self.fileType(item.path)) == .typeDirectory { try? files.removeItem(at: item) }
        }
        let staged = folder.appendingPathComponent("\(Self.stagedPrefix)\(UUID().uuidString).app", isDirectory: true)
        do {
            try files.copyItem(at: newApp, to: staged)
            try swap(staged, target)
        } catch {
            try? files.removeItem(at: staged)
            throw error
        }
        // `staged` holds the old version from here on.
        do {
            try await relaunch(target)
        } catch {
            do {
                try swap(staged, target)
            } catch let failure as InstallError {
                throw failure
            } catch {
                throw InstallError.previousVersionMoved(keepPrevious(staged).path)
            }
            // Only now is the new version at `staged`.
            try? files.removeItem(at: staged)
            throw error
        }
        try? files.removeItem(at: staged)
    }

    /// Gives an old version that could not be put back a name that the clean-up of a later update does not match.
    private func keepPrevious(_ staged: URL) -> URL {
        let kept = Self.previousURL(in: staged.deletingLastPathComponent())
        do { try FileManager.default.moveItem(at: staged, to: kept) } catch { return staged }
        return kept
    }

    /// Exactly the names this installer creates.
    static func isStagedName(_ name: String) -> Bool {
        guard name.hasPrefix(stagedPrefix), name.hasSuffix(".app") else { return false }
        let id = String(name.dropFirst(stagedPrefix.count).dropLast(4))
        return UUID(uuidString: id)?.uuidString == id
    }

    private nonisolated static func previousURL(in folder: URL) -> URL {
        folder.appendingPathComponent(".Safarier-previous-\(UUID().uuidString).app", isDirectory: true)
    }

    /// Swaps two directories. On failure both are where they were, or the error says where the second one is.
    nonisolated static func swapDirectories(_ first: URL, _ second: URL) throws {
        if renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 { return }
        let code = errno
        // Only APFS and HFS+ can swap in one step.
        guard code == ENOTSUP || code == EINVAL else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        try swapByMoving(first, second)
    }

    nonisolated static func swapByMoving(
        _ first: URL, _ second: URL, move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }
    ) throws {
        let parked = previousURL(in: second.deletingLastPathComponent())
        try move(second, parked)
        do {
            try move(first, second)
            do {
                try move(parked, first)
            } catch {
                try move(second, first)
                throw error
            }
        } catch {
            do { try move(parked, second) } catch { throw InstallError.previousVersionMoved(parked.path) }
            throw error
        }
    }

    // MARK: - Helpers

    static func infoDictionary(of app: URL) -> [String: Any]? {
        // Not `Bundle`: it caches by path, and the path stays the same across an update.
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    private static func fileType(_ path: String) throws -> FileAttributeType {
        try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType ?? .typeUnknown
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 在后台线程跑系统工具，非 0 退出就把 stderr 带进错误里。
    private static func run(_ tool: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                let process = Process()
                let stderr = Pipe()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = stderr
                do {
                    try process.run()
                    let output = stderr.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if process.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        let detail = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        continuation.resume(throwing: InstallError.commandFailed((tool as NSString).lastPathComponent, detail.isEmpty ? L10n.text("退出码 %lld", Int(process.terminationStatus)) : detail))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

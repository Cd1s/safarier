import Darwin
import Foundation
import SafarierCore

/// 本地导入文件体积与类型上限校验错误。
enum ImportFileSizeError: Error, LocalizedError, Equatable, Sendable {
    case notRegularFile
    case fileTooLarge(maxMegabytes: Int)
    case undecodable

    var errorDescription: String? {
        switch self {
        case .notRegularFile:
            return L10n.text("所选路径不是可读取的文件。")
        case .fileTooLarge(let maxMegabytes):
            return L10n.text("文件大小超过 %lld MB 上限，无法导入。", maxMegabytes)
        case .undecodable:
            return L10n.text("无法将所选文件解析为文本，请使用 UTF-8 编码的文本文件。")
        }
    }
}

extension ManagerModel {
    /// 本地导入文件的最大字节上限（4 MiB）。
    nonisolated static let maxImportFileBytes: Int = 4 * 1024 * 1024

    struct BatchProxyImportResult: Equatable {
        let imported: [ProxySettings]
        /// Positions of `imported` in the submitted items, in the same order.
        let importedIndices: [Int]
        let skipped: [Skipped]
        let transactionError: String?
        /// Set when the import succeeded but new keychain items of skipped proxies could not be removed.
        var cleanupError: String?

        struct Skipped: Equatable {
            let index: Int
            let name: String
            let reason: String
        }
    }

    /// What makes two proxies the same connection. Host names are not case-sensitive.
    struct ProxyIdentity: Hashable {
        let kind: ProxyKind
        let host: String
        let port: Int
        let username: String?
        let upstream: ProxyUpstream?

        init(_ proxy: ProxySettings) {
            kind = proxy.kind
            host = proxy.host.withoutIPv6Brackets.lowercased()
            port = proxy.port
            username = proxy.username
            upstream = proxy.upstream
        }
    }

    private struct PreparedBatchProxy {
        let index: Int
        let proxy: ProxySettings
        let displayName: String
        let password: String?
    }

    /// 读取前校验本地文件类型与体积上限，拒绝目录、特殊设备文件与超过 `maxImportFileBytes` 的文件。
    nonisolated static func validateImportFileSize(at url: URL) throws {
        _ = try openImportFile(at: url)
    }

    /// Reads a list of proxies. Blocks, so call it off the main thread.
    nonisolated static func readImportText(at url: URL) throws -> String {
        // The size is checked again while reading, because the file can grow after `fstat`.
        // In pieces, so that a cancelled task stops.
        let handle = try openImportFile(at: url)
        var data = Data()
        while true {
            try Task.checkCancellation()
            guard let piece = try handle.read(upToCount: 64 * 1024), !piece.isEmpty else { break }
            data.append(piece)
            guard data.count <= maxImportFileBytes else { throw fileTooLarge }
        }
        // Almost any bytes decode as UTF-16, for example a GBK file, so it needs its byte order mark.
        let encoding: String.Encoding = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) ? .utf16 : .utf8
        guard let text = String(data: data, encoding: encoding) else { throw ImportFileSizeError.undecodable }
        return text
    }

    nonisolated static var fileTooLarge: ImportFileSizeError { .fileTooLarge(maxMegabytes: maxImportFileBytes / (1024 * 1024)) }

    /// Checks the opened file, not the path: the path could point elsewhere by the time it is read.
    /// `O_NONBLOCK` keeps a named pipe from blocking forever.
    nonisolated private static func openImportFile(at url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw ImportFileSizeError.notRegularFile }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ImportFileSizeError.notRegularFile }
        guard info.st_size <= off_t(maxImportFileBytes) else { throw fileTooLarge }
        return handle
    }

    /// 批量导入代理的统一重名解析器（大小写不敏感判重，重名依次追加 ` (2)`、` (3)`…），确保预览与落盘 100% 一致。
    nonisolated static func resolveBatchProxyNames(
        draftNames: [String],
        existingNames: [String]
    ) -> [String] {
        // Full-width `ＵＳ－１` looks the same as `US-1` in a list.
        func normalize(_ name: String) -> String {
            name.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        }
        var used = Set(existingNames.map(normalize))
        // Lists without names give every line of one host the same name: continue counting instead of starting at 2 each time.
        var nextSuffix: [String: Int] = [:]
        return draftNames.map { raw in
            let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { return "" }
            let key = normalize(base)
            if used.insert(key).inserted { return base }
            var suffix = nextSuffix[key] ?? 2
            while !used.insert(normalize("\(base) (\(suffix))")).inserted { suffix += 1 }
            nextSuffix[key] = suffix + 1
            return "\(base) (\(suffix))"
        }
    }

    /// 批量导入独立代理：无认证代理全程不触碰钥匙串，单把排他锁原子落盘并与预览重名规则 100% 一致；
    /// 单条格式不合法会跳过并汇总，若底层钥匙串或落盘事务失败则完整回滚，零部分残留。
    /// Repeated items and connections that are already saved are skipped, so importing a list twice adds nothing.
    func importProxiesBatch(
        _ items: [(proxy: ProxySettings, password: String?)],
        selectFirstImported: Bool = true
    ) -> BatchProxyImportResult {
        let prepared = prepareBatchProxyCandidates(items)
        do {
            return try commitPreparedBatchProxies(
                prepared.validated,
                skipped: prepared.skipped,
                selectFirstImported: selectFirstImported
            )
        } catch {
            let reason = DisplayText.describe(error)
            var allSkipped = prepared.skipped
            for candidate in prepared.validated {
                allSkipped.append(.init(index: candidate.index, name: candidate.displayName, reason: reason))
            }
            return BatchProxyImportResult(imported: [], importedIndices: [], skipped: allSkipped, transactionError: reason)
        }
    }

    private func prepareBatchProxyCandidates(
        _ items: [(proxy: ProxySettings, password: String?)]
    ) -> (validated: [PreparedBatchProxy], skipped: [BatchProxyImportResult.Skipped]) {
        struct Connection: Hashable {
            let identity: ProxyIdentity
            let password: String?
        }
        var validated: [PreparedBatchProxy] = []
        var skipped: [BatchProxyImportResult.Skipped] = []
        var seen: Set<Connection> = []

        for (index, item) in items.enumerated() {
            let baseName = item.proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let host = item.proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let username = item.proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = baseName.isEmpty ? "\(DisplayText.proxyKind(item.proxy.kind)) · \(host)" : baseName
            do {
                guard !host.isEmpty else { throw ProxyManagementError.emptyHost }
                guard (1...65535).contains(item.proxy.port) else { throw ProxyManagementError.invalidPort }
                if username?.isEmpty == true { throw ProxyManagementError.emptyUsername }
                if username != nil, item.password?.isEmpty != false {
                    throw ProxyManagementError.missingPassword
                }
                // 为每条新代理预分配独立 UUID，确保与存量代理完全隔离，回滚清理绝不误删存量密钥。
                let candidate = ProxySettings(
                    id: UUID(),
                    name: displayName,
                    kind: item.proxy.kind,
                    host: host,
                    port: item.proxy.port,
                    username: username,
                    upstream: item.proxy.upstream
                )
                try candidate.validate()
                guard seen.insert(Connection(identity: ProxyIdentity(candidate), password: username == nil ? nil : item.password)).inserted else {
                    skipped.append(.init(index: index, name: displayName, reason: L10n.text("与前面的一条重复。")))
                    continue
                }
                validated.append(PreparedBatchProxy(
                    index: index,
                    proxy: candidate,
                    displayName: displayName,
                    password: username != nil ? item.password : nil
                ))
            } catch {
                skipped.append(.init(index: index, name: displayName, reason: DisplayText.describe(error)))
            }
        }
        return (validated, skipped)
    }

    private func commitPreparedBatchProxies(
        _ prepared: [PreparedBatchProxy],
        skipped alreadySkipped: [BatchProxyImportResult.Skipped],
        selectFirstImported: Bool
    ) throws -> BatchProxyImportResult {
        var skipped = alreadySkipped
        func skipSaved(_ candidate: PreparedBatchProxy, as saved: ProxySettings) {
            skipped.append(.init(index: candidate.index, name: candidate.displayName, reason: L10n.text("已保存为「%@」。", saved.name)))
        }

        var knownPasswords: [UUID: String] = [:]
        let validated = try skippingSavedLogins(prepared, in: workspace.proxies.all(), knownPasswords: &knownPasswords, onSkip: skipSaved)
        guard !validated.isEmpty else {
            return BatchProxyImportResult(imported: [], importedIndices: [], skipped: skipped, transactionError: nil)
        }

        var writtenCredentialKeys: [String] = []
        do {
            for candidate in validated {
                if let password = candidate.password {
                    // Noted before the write: a write that fails half way may have left something behind.
                    writtenCredentialKeys.append(candidate.proxy.credentialKey)
                    try credentials.setPassword(password, forKey: candidate.proxy.credentialKey)
                }
            }

            var importedIndices: [Int] = []
            var unusedKeys: [String] = []
            let inserted: [ProxySettings] = try workspace.proxies.mutateAll { records in
                // Another process may have saved the same proxy since the list was read. `knownPasswords` limits keychain reads,
                // which can wait for the user, to logins that appeared in between.
                let unsaved = skippingSavedLogins(validated, in: records, knownPasswords: &knownPasswords) { candidate, saved in
                    unusedKeys.append(candidate.proxy.credentialKey)
                    skipSaved(candidate, as: saved)
                }
                var fresh: [PreparedBatchProxy] = []
                for candidate in unsaved {
                    if candidate.proxy.username == nil,
                       let saved = records.first(where: { ProxyIdentity($0) == ProxyIdentity(candidate.proxy) }) {
                        skipSaved(candidate, as: saved)
                    } else {
                        fresh.append(candidate)
                    }
                }
                let resolvedNames = Self.resolveBatchProxyNames(
                    draftNames: fresh.map(\.displayName),
                    existingNames: records.map(\.name)
                )
                var workingRecords = records
                var ready: [ProxySettings] = []
                for (candidate, resolvedName) in zip(fresh, resolvedNames) {
                    var proxy = candidate.proxy
                    proxy.name = resolvedName
                    _ = try workspace.validateProxyChain(proxy, among: workingRecords)
                    workingRecords.append(proxy)
                    ready.append(proxy)
                    importedIndices.append(candidate.index)
                }
                records = workingRecords
                return ready
            }

            let remaining = keysLeft(afterRemoving: unusedKeys)
            if !inserted.isEmpty {
                reload()
                if selectFirstImported, let first = inserted.first {
                    selection = .proxy(first.id)
                }
            }
            return BatchProxyImportResult(imported: inserted, importedIndices: importedIndices, skipped: skipped, transactionError: nil,
                                          cleanupError: remaining.isEmpty ? nil : ProxyManagementError.remainingCredentials(remaining))
        } catch {
            // 事务失败回滚：仅删除本次新分配 UUID 写入的密钥，绝不触碰任何存量代理密钥。
            let remaining = keysLeft(afterRemoving: writtenCredentialKeys)
            if !remaining.isEmpty {
                throw ProxyManagementError.credentialCleanupFailed(keys: remaining, reason: DisplayText.describe(error))
            }
            throw error
        }
    }

    private func keysLeft(afterRemoving keys: [String]) -> [String] {
        keys.filter { key in
            do { try credentials.removePassword(forKey: key); return false } catch { return true }
        }
    }

    /// Drops logins that are already saved with the same password. A saved password is read only when everything else matches,
    /// because each read can bring up a Keychain prompt. If it cannot be read, the proxy is imported.
    private func skippingSavedLogins(
        _ prepared: [PreparedBatchProxy],
        in records: [ProxySettings],
        knownPasswords passwords: inout [UUID: String],
        onSkip: (PreparedBatchProxy, ProxySettings) -> Void
    ) -> [PreparedBatchProxy] {
        guard prepared.contains(where: { $0.password != nil }) else { return prepared }
        let saved = Dictionary(grouping: records.filter { $0.username != nil }, by: ProxyIdentity.init)
        return prepared.filter { candidate in
            guard let password = candidate.password else { return true }
            for record in saved[ProxyIdentity(candidate.proxy)] ?? [] {
                if passwords[record.id] == nil {
                    passwords[record.id] = (try? credentials.password(forKey: record.credentialKey)) ?? ""
                }
                if passwords[record.id] == password {
                    onSkip(candidate, record)
                    return false
                }
            }
            return true
        }
    }
}

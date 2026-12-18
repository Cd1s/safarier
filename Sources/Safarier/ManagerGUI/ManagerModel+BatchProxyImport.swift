import Darwin
import Foundation
import SafarierCore

/// 本地导入文件体积与类型上限校验错误。
enum ImportFileSizeError: Error, LocalizedError, Equatable, Sendable {
    case notRegularFile
    case fileTooLarge(maxMegabytes: Int)

    var errorDescription: String? {
        switch self {
        case .notRegularFile:
            return L10n.text("所选路径不是可读取的文件。")
        case .fileTooLarge(let maxMegabytes):
            return L10n.text("文件大小超过 %lld MB 上限，无法导入。", maxMegabytes)
        }
    }
}

extension ManagerModel {
    /// 本地导入文件的最大字节上限（4 MiB）。
    nonisolated static let maxImportFileBytes: Int = 4 * 1024 * 1024

    struct BatchProxyImportResult: Equatable {
        let imported: [ProxySettings]
        let skipped: [(name: String, reason: String)]
        let transactionError: String?

        init(
            imported: [ProxySettings],
            skipped: [(name: String, reason: String)],
            transactionError: String? = nil
        ) {
            self.imported = imported
            self.skipped = skipped
            self.transactionError = transactionError
        }

        static func == (lhs: BatchProxyImportResult, rhs: BatchProxyImportResult) -> Bool {
            lhs.imported == rhs.imported
                && lhs.transactionError == rhs.transactionError
                && lhs.skipped.count == rhs.skipped.count
                && zip(lhs.skipped, rhs.skipped).allSatisfy { $0.name == $1.name && $0.reason == $1.reason }
        }
    }

    private struct PreparedBatchProxy {
        let proxy: ProxySettings
        let displayName: String
        let password: String?
    }

    /// 读取前校验本地文件类型与体积上限，拒绝目录、特殊设备文件与超过 `maxImportFileBytes` 的文件。
    nonisolated static func validateImportFileSize(at url: URL) throws {
        guard url.isFileURL else {
            throw ImportFileSizeError.notRegularFile
        }
        let resolvedPath = resolveRealLocalPath(for: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: resolvedPath)
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw ImportFileSizeError.notRegularFile
        }
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        if fileSize > Int64(maxImportFileBytes) {
            throw ImportFileSizeError.fileTooLarge(maxMegabytes: maxImportFileBytes / (1024 * 1024))
        }
    }

    /// 批量导入代理的统一重名解析器（大小写不敏感判重，重名依次追加 ` (2)`、` (3)`…），确保预览与落盘 100% 一致。
    nonisolated static func resolveBatchProxyNames(
        draftNames: [String],
        existingNames: [String]
    ) -> [String] {
        var usedNormalized = Set(
            existingNames
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        var resolved: [String] = []
        resolved.reserveCapacity(draftNames.count)

        for raw in draftNames {
            let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty {
                resolved.append("")
                continue
            }
            let lowerBase = base.lowercased()
            if usedNormalized.insert(lowerBase).inserted {
                resolved.append(base)
                continue
            }
            var suffix = 2
            while true {
                let candidate = "\(base) (\(suffix))"
                if usedNormalized.insert(candidate.lowercased()).inserted {
                    resolved.append(candidate)
                    break
                }
                suffix += 1
            }
        }
        return resolved
    }

    /// 批量导入独立代理（事务级失败向上抛错）：
    /// - 内存预校验全部候选并预分配独立 UUID；
    /// - 无认证代理全程不触碰钥匙串；有认证代理先写密码并追踪已写 ID；
    /// - 在单把排他文件锁（`mutateAll`）内基于最新磁盘记录解析重名、复核链路并一次性原子落盘；
    /// - 任一密码写入或落盘失败时立即清理本次写入的全部密钥，零部分残留，重试绝不产生重复代理。
    func importProxiesBatchAtomically(
        _ items: [(proxy: ProxySettings, password: String?)],
        selectFirstImported: Bool = true
    ) throws -> BatchProxyImportResult {
        let prepared = prepareBatchProxyCandidates(items)
        return try commitPreparedBatchProxies(
            prepared.validated,
            skipped: prepared.skipped,
            selectFirstImported: selectFirstImported
        )
    }

    /// 批量导入独立代理：无认证代理全程不触碰钥匙串，单把排他锁原子落盘并与预览重名规则 100% 一致；
    /// 单条格式不合法会跳过并汇总，若底层钥匙串或落盘事务失败则完整回滚，零部分残留。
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
                allSkipped.append((name: candidate.displayName, reason: reason))
            }
            return BatchProxyImportResult(imported: [], skipped: allSkipped, transactionError: reason)
        }
    }

    private func prepareBatchProxyCandidates(
        _ items: [(proxy: ProxySettings, password: String?)]
    ) -> (validated: [PreparedBatchProxy], skipped: [(name: String, reason: String)]) {
        var validated: [PreparedBatchProxy] = []
        var skipped: [(name: String, reason: String)] = []

        for item in items {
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
                validated.append(PreparedBatchProxy(
                    proxy: candidate,
                    displayName: displayName,
                    password: username != nil ? item.password : nil
                ))
            } catch {
                skipped.append((name: displayName, reason: DisplayText.describe(error)))
            }
        }
        return (validated, skipped)
    }

    private func commitPreparedBatchProxies(
        _ validated: [PreparedBatchProxy],
        skipped: [(name: String, reason: String)],
        selectFirstImported: Bool
    ) throws -> BatchProxyImportResult {
        guard !validated.isEmpty else {
            return BatchProxyImportResult(imported: [], skipped: skipped)
        }

        var writtenCredentialIDs: [UUID] = []
        do {
            for candidate in validated {
                if candidate.proxy.username != nil, let password = candidate.password, !password.isEmpty {
                    try credentials.setPassword(password, forKey: candidate.proxy.credentialKey)
                    writtenCredentialIDs.append(candidate.proxy.id)
                }
            }

            let inserted: [ProxySettings] = try workspace.proxies.mutateAll { records in
                let resolvedNames = Self.resolveBatchProxyNames(
                    draftNames: validated.map(\.displayName),
                    existingNames: records.map(\.name)
                )
                var workingRecords = records
                var ready: [ProxySettings] = []
                ready.reserveCapacity(validated.count)

                for (candidate, resolvedName) in zip(validated, resolvedNames) {
                    var proxy = candidate.proxy
                    proxy.name = resolvedName
                    _ = try workspace.validateProxyChain(proxy, among: workingRecords)
                    workingRecords.append(proxy)
                    ready.append(proxy)
                }
                records = workingRecords
                return ready
            }

            if !inserted.isEmpty {
                reload()
                if selectFirstImported, let first = inserted.first {
                    selection = .proxy(first.id)
                }
            }
            return BatchProxyImportResult(imported: inserted, skipped: skipped)
        } catch {
            // 事务失败回滚：仅删除本次新分配 UUID 写入的密钥，绝不触碰任何存量代理密钥。
            for id in writtenCredentialIDs {
                try? credentials.removePassword(forKey: "proxy." + id.uuidString)
            }
            throw error
        }
    }

    nonisolated private static func resolveRealLocalPath(for fileURL: URL) -> String {
        if let resolved = Darwin.realpath(fileURL.path, nil) {
            defer { Darwin.free(resolved) }
            return String(cString: resolved)
        }
        return fileURL.path
    }
}

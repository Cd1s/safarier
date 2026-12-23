import Foundation

/// 油猴脚本（`.user.js`）的注入时机，对应 `@run-at`。
public enum UserScriptRunAt: String, Codable, Equatable, Sendable, CaseIterable {
    case documentStart = "document-start"
    case documentBody = "document-body"
    case documentEnd = "document-end"
    case documentIdle = "document-idle"

    public static func parse(_ raw: String?) -> UserScriptRunAt {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return .documentEnd
        }
        return UserScriptRunAt(rawValue: normalized) ?? .documentEnd
    }
}

/// 从 `// ==UserScript==` ... `// ==/UserScript==` 解析出的元数据。
public struct UserScriptMetadata: Codable, Equatable, Sendable {
    public var name: String
    public var namespace: String?
    public var version: String
    public var description: String?
    public var matches: [String]
    public var includes: [String]
    public var excludes: [String]
    public var excludeMatches: [String]
    public var runAt: UserScriptRunAt
    public var grants: [String]
    public var noFrames: Bool
    public var requires: [String]
    public var connects: [String]
    public var resources: [UserScriptResource]
    public var updateURL: String?
    public var downloadURL: String?

    public init(
        name: String,
        namespace: String? = nil,
        version: String = "0.0.0",
        description: String? = nil,
        matches: [String] = [],
        includes: [String] = [],
        excludes: [String] = [],
        excludeMatches: [String] = [],
        runAt: UserScriptRunAt = .documentEnd,
        grants: [String] = [],
        noFrames: Bool = false,
        requires: [String] = [],
        connects: [String] = [],
        resources: [UserScriptResource] = [],
        updateURL: String? = nil,
        downloadURL: String? = nil
    ) {
        self.name = name
        self.namespace = namespace
        self.version = version
        self.description = description
        self.matches = matches
        self.includes = includes
        self.excludes = excludes
        self.excludeMatches = excludeMatches
        self.runAt = runAt
        self.grants = grants
        self.noFrames = noFrames
        self.requires = requires
        self.connects = connects
        self.resources = resources
        self.updateURL = updateURL
        self.downloadURL = downloadURL
    }
}

public extension UserScriptMetadata {
    func resolvedAddress(_ address: String, sourceURL: String?) -> String {
        guard let base = (sourceURL ?? downloadURL).flatMap({ URL(string: $0) }), base.scheme != nil,
              let url = URL(string: address, relativeTo: base) else { return address }
        return url.absoluteString
    }

    /// The complete addresses of all `@require` and `@resource` files.
    func files(sourceURL: String?) -> [String] {
        (requires + resources.map(\.url)).map { resolvedAddress($0, sourceURL: sourceURL) }
    }

    /// Where those files come from. An address without a host is shown as it is written.
    func fileHosts(sourceURL: String?) -> [String] {
        var hosts: [String] = []
        for file in files(sourceURL: sourceURL) {
            let host = URL(string: file).flatMap { url in UserScriptHost.canonical(of: url).map { host in url.port.map { "\(host):\($0)" } ?? host } } ?? file
            if !hosts.contains(host) { hosts.append(host) }
        }
        return hosts
    }
}

public enum UserScriptError: Error, Equatable, LocalizedError {
    case sourceNotFound(String)
    case invalidMetadataHeader
    case missingName
    case scriptNotFound(String)
    case unreadableSource(String)

    public var errorDescription: String? {
        switch self {
        case .sourceNotFound(let path): return "UserScript source not found: \(path)"
        case .invalidMetadataHeader: return "Missing // ==UserScript== metadata block"
        case .missingName: return "UserScript metadata is missing @name"
        case .scriptNotFound(let query): return "UserScript not found: \(query)"
        case .unreadableSource(let path): return "Unable to read UserScript source: \(path)"
        }
    }
}

/// 解析 Tampermonkey / Violentmonkey / Greasemonkey 风格的 `==UserScript==` 头部元数据。
public enum UserScriptParser {
    public static func parse(_ source: String, fallbackName: String? = nil) throws -> UserScriptMetadata {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var inBlock = false
        var foundBlock = false
        var name: String?
        var namespace: String?
        var version: String?
        var description: String?
        var matches: [String] = []
        var includes: [String] = []
        var excludes: [String] = []
        var excludeMatches: [String] = []
        var runAtRaw: String?
        var grants: [String] = []
        var noFrames = false
        var requires: [String] = []
        var connects: [String] = []
        var resources: [UserScriptResource] = []
        var updateURL: String?
        var downloadURL: String?

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if !inBlock {
                if trimmed == "// ==UserScript==" || trimmed.hasPrefix("// ==UserScript==") {
                    inBlock = true
                    foundBlock = true
                }
                continue
            }
            if trimmed == "// ==/UserScript==" || trimmed.hasPrefix("// ==/UserScript==") {
                break
            }
            guard trimmed.hasPrefix("//") else { continue }
            let body = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("@") else { continue }

            let keyEnd = body.firstIndex(where: { $0.isWhitespace }) ?? body.endIndex
            let key = String(body[body.index(after: body.startIndex)..<keyEnd]).lowercased()
            let value = keyEnd < body.endIndex
                ? body[keyEnd...].trimmingCharacters(in: .whitespaces)
                : ""

            switch key {
            case "name":
                if name == nil, !value.isEmpty { name = value }
            case "namespace":
                if namespace == nil, !value.isEmpty { namespace = value }
            case "version":
                if version == nil, !value.isEmpty { version = value }
            case "description":
                if description == nil, !value.isEmpty { description = value }
            case "match":
                if !value.isEmpty { matches.append(value) }
            case "include":
                if !value.isEmpty { includes.append(value) }
            case "exclude":
                if !value.isEmpty { excludes.append(value) }
            case "exclude-match":
                if !value.isEmpty { excludeMatches.append(value) }
            case "run-at":
                if !value.isEmpty { runAtRaw = value }
            case "grant":
                if !value.isEmpty { grants.append(value) }
            case "noframes":
                noFrames = true
            case "require":
                if !value.isEmpty { requires.append(value) }
            case "connect", "domain":
                // `@domain` is Scriptish's older name for the same thing.
                if !value.isEmpty { connects.append(value) }
            case "resource":
                let words = value.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                if words.count == 2 {
                    resources.append(UserScriptResource(name: String(words[0]), url: words[1].trimmingCharacters(in: .whitespaces)))
                }
            case "updateurl":
                if updateURL == nil, !value.isEmpty { updateURL = value }
            case "downloadurl":
                if downloadURL == nil, !value.isEmpty { downloadURL = value }
            default:
                break
            }
        }

        guard foundBlock else {
            throw UserScriptError.invalidMetadataHeader
        }
        let resolvedName = (name ?? fallbackName)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !resolvedName.isEmpty else {
            throw UserScriptError.missingName
        }

        // 未声明任何 @match / @include 时默认匹配所有 http/https 页面，与主流油猴管理器行为一致。
        if matches.isEmpty && includes.isEmpty {
            matches = ["*://*/*"]
        }

        return UserScriptMetadata(
            name: resolvedName,
            namespace: namespace,
            version: version ?? "0.0.0",
            description: description,
            matches: matches,
            includes: includes,
            excludes: excludes,
            excludeMatches: excludeMatches,
            runAt: UserScriptRunAt.parse(runAtRaw),
            grants: grants,
            noFrames: noFrames,
            requires: requires,
            connects: connects,
            resources: resources,
            updateURL: updateURL,
            downloadURL: downloadURL
        )
    }
}

/// 持久化在 `userscripts.json` 中的单条油猴脚本记录。
public struct SafarierUserScriptRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var namespace: String?
    public var version: String
    public var description: String?
    public var matches: [String]
    public var includes: [String]
    public var excludes: [String]
    public var excludeMatches: [String]
    public var runAt: UserScriptRunAt
    public var grants: [String]
    public var noFrames: Bool
    public var requires: [String]
    public var connects: [String]
    public var resources: [UserScriptResource]
    public var updateURL: String?
    public var downloadURL: String?
    /// The address the script was installed from; `nil` for a local file.
    public var sourceURL: String?
    /// Which header fields this record holds. Older records are completed from the stored source when they are read.
    var metadataRevision: Int
    static let currentMetadataRevision = 1
    public var enabledProfileIDs: Set<UUID>
    public var disabledProfileIDs: Set<UUID>
    public var enabledForAllProfiles: Bool

    public init(
        id: UUID = UUID(),
        metadata: UserScriptMetadata,
        enabledProfileIDs: Set<UUID> = [],
        disabledProfileIDs: Set<UUID> = [],
        enabledForAllProfiles: Bool = false,
        sourceURL: String? = nil
    ) {
        self.id = id
        self.name = metadata.name
        self.namespace = metadata.namespace
        self.version = metadata.version
        self.description = metadata.description
        self.matches = metadata.matches
        self.includes = metadata.includes
        self.excludes = metadata.excludes
        self.excludeMatches = metadata.excludeMatches
        self.runAt = metadata.runAt
        self.grants = metadata.grants
        self.noFrames = metadata.noFrames
        self.requires = metadata.requires
        self.connects = metadata.connects
        self.resources = metadata.resources
        self.updateURL = metadata.updateURL
        self.downloadURL = metadata.downloadURL
        self.sourceURL = sourceURL
        self.metadataRevision = Self.currentMetadataRevision
        self.enabledProfileIDs = enabledProfileIDs
        self.disabledProfileIDs = disabledProfileIDs
        self.enabledForAllProfiles = enabledForAllProfiles
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, namespace, version, description, matches, includes, excludes, excludeMatches
        case runAt, grants, noFrames, requires, connects, resources, updateURL, downloadURL, sourceURL, metadataRevision, enabledProfileIDs, disabledProfileIDs, enabledForAllProfiles
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        namespace = try c.decodeIfPresent(String.self, forKey: .namespace)
        version = try c.decode(String.self, forKey: .version)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        matches = try c.decodeIfPresent([String].self, forKey: .matches) ?? []
        includes = try c.decodeIfPresent([String].self, forKey: .includes) ?? []
        excludes = try c.decodeIfPresent([String].self, forKey: .excludes) ?? []
        excludeMatches = try c.decodeIfPresent([String].self, forKey: .excludeMatches) ?? []
        runAt = try c.decodeIfPresent(UserScriptRunAt.self, forKey: .runAt) ?? .documentEnd
        grants = try c.decodeIfPresent([String].self, forKey: .grants) ?? []
        noFrames = try c.decodeIfPresent(Bool.self, forKey: .noFrames) ?? false
        requires = try c.decodeIfPresent([String].self, forKey: .requires) ?? []
        connects = try c.decodeIfPresent([String].self, forKey: .connects) ?? []
        resources = try c.decodeIfPresent([UserScriptResource].self, forKey: .resources) ?? []
        updateURL = try c.decodeIfPresent(String.self, forKey: .updateURL)
        downloadURL = try c.decodeIfPresent(String.self, forKey: .downloadURL)
        sourceURL = try c.decodeIfPresent(String.self, forKey: .sourceURL)
        metadataRevision = try c.decodeIfPresent(Int.self, forKey: .metadataRevision) ?? 0
        enabledProfileIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .enabledProfileIDs) ?? []
        disabledProfileIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .disabledProfileIDs) ?? []
        enabledForAllProfiles = try c.decodeIfPresent(Bool.self, forKey: .enabledForAllProfiles) ?? false
    }

    public var metadata: UserScriptMetadata {
        UserScriptMetadata(
            name: name,
            namespace: namespace,
            version: version,
            description: description,
            matches: matches,
            includes: includes,
            excludes: excludes,
            excludeMatches: excludeMatches,
            runAt: runAt,
            grants: grants,
            noFrames: noFrames,
            requires: requires,
            connects: connects,
            resources: resources,
            updateURL: updateURL,
            downloadURL: downloadURL
        )
    }

    /// `@require` and `@resource` lines may be relative to the script's own address.
    public func resolvedAddress(_ address: String) -> String {
        metadata.resolvedAddress(address, sourceURL: sourceURL)
    }

    /// Every file the script needs before it can run.
    public var dependencies: [String] { metadata.files(sourceURL: sourceURL) }

    /// Where a new version is looked for. `nil`: the author turned updates off, or nobody said where to look.
    public var updateCheckURL: URL? {
        if downloadURL?.lowercased() == "none" { return nil }
        return (updateURL ?? downloadURL ?? sourceURL).flatMap { URL(string: $0) }
    }

    /// Where the complete script is downloaded from. `@updateURL` may name a file with only the header.
    public var updateDownloadURL: URL? {
        if downloadURL?.lowercased() == "none" { return nil }
        return (downloadURL ?? sourceURL ?? updateURL).flatMap { URL(string: $0) }
    }

    func isSameScript(as metadata: UserScriptMetadata) -> Bool {
        name.caseInsensitiveCompare(metadata.name) == .orderedSame && namespace == metadata.namespace
    }

    /// Takes over a script's header and keeps the identity and the environments it is enabled in.
    mutating func apply(_ metadata: UserScriptMetadata, sourceURL newSourceURL: String?) {
        self = SafarierUserScriptRecord(
            id: id,
            metadata: metadata,
            enabledProfileIDs: enabledProfileIDs,
            disabledProfileIDs: disabledProfileIDs,
            enabledForAllProfiles: enabledForAllProfiles,
            sourceURL: newSourceURL
        )
    }

    public func isEnabled(for profileID: UUID) -> Bool {
        if disabledProfileIDs.contains(profileID) { return false }
        return enabledForAllProfiles || enabledProfileIDs.contains(profileID)
    }

    /// 是否显式声明 `@grant none`（无其他特权 grant）。
    /// `@grant none` 脚本在 `.page` 世界运行以便直接读写宿主页面对象，但不注入也不暴露任何原生特权桥接。
    public var isGrantNone: Bool {
        let normalized = Set(grants.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let nonNone = normalized.filter { $0.lowercased() != "none" }
        return normalized.contains(where: { $0.lowercased() == "none" }) && nonNone.isEmpty
    }

    /// 非 `@grant none` 的特权脚本运行在隔离 `WKContentWorld` 中并绑定原生 `GM_*` 桥接。
    public var requiresIsolatedWorld: Bool {
        !isGrantNone
    }

    /// 校验脚本元数据中的 `@grant` 是否允许指定的原生桥接动作。
    /// - `lifecycle` / `log` 始终放行（供运行日志和诊断使用）。
    /// - 若显式声明 `@grant none`（且无其他 grant），拒绝所有特权原生桥接动作。
    /// - 若未声明任何 `@grant`，保持传统兼容默认放行基础读写 API，但拒绝 `xmlhttpRequest` / `setClipboard` / `openInTab`。
    /// - 若声明了具体 `@grant`，仅放行对应 `GM_*` 或 `GM.*` 权限。
    public func allowsGrant(_ action: String) -> Bool {
        if isGrantNone { return false }
        if ["lifecycle", "log", "pageHidden", "pageShown"].contains(action) { return true }
        let normalized = Set(grants.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let nonNone = normalized.filter { $0.lowercased() != "none" }
        if nonNone.isEmpty {
            // 未写 @grant 时仅允许非敏感本地存储（兼容旧脚本），高风险动作必须显式声明 @grant
            return ["getValue", "setValue", "deleteValue", "listValues"].contains(action)
        }
        let required: Set<String>
        switch action {
        case "getValue":
            required = ["GM_getValue", "GM.getValue", "GM_getValues", "GM.getValues"]
        case "setValue":
            required = ["GM_setValue", "GM.setValue", "GM_setValues", "GM.setValues"]
        case "deleteValue":
            required = ["GM_deleteValue", "GM.deleteValue", "GM_deleteValues", "GM.deleteValues"]
        case "listValues":
            required = ["GM_listValues", "GM.listValues"]
        case "setClipboard":
            required = ["GM_setClipboard", "GM.setClipboard"]
        case "openInTab":
            required = ["GM_openInTab", "GM.openInTab"]
        case "getResource":
            required = ["GM_getResourceText", "GM.getResourceText", "GM_getResourceURL", "GM.getResourceURL", "GM.getResourceUrl"]
        case "abortRequest":
            required = ["GM_xmlhttpRequest", "GM.xmlHttpRequest"]
        case "closeTab":
            required = ["GM_openInTab", "GM.openInTab"]
        case "menuRegister", "menuUnregister":
            required = ["GM_registerMenuCommand", "GM.registerMenuCommand", "GM_unregisterMenuCommand", "GM.unregisterMenuCommand"]
        case "download", "abortDownload":
            required = ["GM_download", "GM.download"]
        case "notification":
            required = ["GM_notification", "GM.notification"]
        case "xmlhttpRequest":
            required = ["GM_xmlhttpRequest", "GM.xmlHttpRequest"]
        default:
            return false
        }
        return !nonNone.isDisjoint(with: required)
    }
}

/// 每个 Profile、每个油猴脚本独立的持久化 KV 存储，供 `GM_getValue` / `GM_setValue` / `GM_deleteValue` / `GM_listValues` 使用。
public final class UserScriptValueStore: @unchecked Sendable {
    /// `nil` keeps the values in memory: they end with the session of a temporary environment.
    private let baseDirectory: URL?
    private var memory: [URL: [String: Any]] = [:]
    private let lock = NSLock()

    public init(baseDirectory: URL?) {
        self.baseDirectory = baseDirectory
    }

    private func fileURL(profileID: UUID, scriptID: UUID) -> URL {
        (baseDirectory ?? URL(fileURLWithPath: "/", isDirectory: true))
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent("\(scriptID.uuidString).json")
    }

    public func allValues(profileID: UUID, scriptID: UUID) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return readLocked(profileID: profileID, scriptID: scriptID)
    }

    public func getValue(profileID: UUID, scriptID: UUID, key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return readLocked(profileID: profileID, scriptID: scriptID)[key]
    }

    public func setValue(_ value: Any, profileID: UUID, scriptID: UUID, key: String) {
        lock.lock()
        defer { lock.unlock() }
        var dict = readLocked(profileID: profileID, scriptID: scriptID)
        dict[key] = value
        writeLocked(dict, profileID: profileID, scriptID: scriptID)
    }

    public func deleteValue(profileID: UUID, scriptID: UUID, key: String) {
        lock.lock()
        defer { lock.unlock() }
        var dict = readLocked(profileID: profileID, scriptID: scriptID)
        dict.removeValue(forKey: key)
        writeLocked(dict, profileID: profileID, scriptID: scriptID)
    }

    public func listKeys(profileID: UUID, scriptID: UUID) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(readLocked(profileID: profileID, scriptID: scriptID).keys).sorted()
    }

    private func readLocked(profileID: UUID, scriptID: UUID) -> [String: Any] {
        let url = fileURL(profileID: profileID, scriptID: scriptID)
        guard baseDirectory != nil else { return memory[url] ?? [:] }
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    private func writeLocked(_ dict: [String: Any], profileID: UUID, scriptID: UUID) {
        let url = fileURL(profileID: profileID, scriptID: scriptID)
        guard baseDirectory != nil else { memory[url] = dict; return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }
}

/// 油猴脚本导入或原地更新的结构化结果，记录是否发生原地更新及所有受影响的已启用环境 ID。
public struct UserScriptImportResult: Equatable, Sendable {
    public let record: SafarierUserScriptRecord
    public let replacedExisting: Bool
    public let previousVersion: String?
    /// 此次导入/更新影响的所有已启用该脚本的环境 ID（含显式启用及全局启用模式下未排除的环境）。
    public let affectedProfileIDs: Set<UUID>

    public init(
        record: SafarierUserScriptRecord,
        replacedExisting: Bool,
        previousVersion: String? = nil,
        affectedProfileIDs: Set<UUID> = []
    ) {
        self.record = record
        self.replacedExisting = replacedExisting
        self.previousVersion = previousVersion
        self.affectedProfileIDs = affectedProfileIDs
    }
}

public extension SafarierWorkspace {
    /// 已导入的油猴脚本源码目录（`<id>.user.js`）。
    var userScriptsDirectory: URL { root.appendingPathComponent("userscripts", isDirectory: true) }
    var userScriptsStoreURL: URL { root.appendingPathComponent("userscripts.json") }
    /// 油猴脚本 `GM_*` 持久化 KV 存储目录（按 Profile / Script 隔离）。
    var userScriptStorageDirectory: URL { root.appendingPathComponent("userscript-storage", isDirectory: true) }

    /// Downloaded `@require` and `@resource` files.
    var userScriptResources: UserScriptResourceCache {
        UserScriptResourceCache(directory: root.appendingPathComponent("userscript-resources", isDirectory: true))
    }

    func userScriptFileURL(for id: UUID) -> URL {
        userScriptsDirectory.appendingPathComponent("\(id.uuidString).user.js")
    }

    func userScriptRecords() throws -> [SafarierUserScriptRecord] {
        try JSONDocumentStore<SafarierUserScriptRecord>(fileURL: userScriptsStoreURL).load().map(completeOldRecord)
    }

    /// Scripts installed by an older version have no `@connect` in their record, but their source still does. Without
    /// this, every request of such a script would ask the user, although its header lists the hosts.
    private func completeOldRecord(_ record: SafarierUserScriptRecord) -> SafarierUserScriptRecord {
        guard record.metadataRevision < SafarierUserScriptRecord.currentMetadataRevision,
              let source = try? userScriptSource(for: record.id),
              let metadata = try? UserScriptParser.parse(source, fallbackName: record.name) else { return record }
        var completed = record
        completed.connects = metadata.connects
        completed.resources = metadata.resources
        completed.updateURL = metadata.updateURL
        completed.downloadURL = metadata.downloadURL
        completed.metadataRevision = SafarierUserScriptRecord.currentMetadataRevision
        return completed
    }

    /// 返回指定油猴脚本当前实际启用的所有环境 ID 集合：
    /// - 包含 `enabledProfileIDs` 中显式启用且未被 `disabledProfileIDs` 排除的环境；
    /// - 若 `enabledForAllProfiles` 为 true，还包含工作区中所有未被 `disabledProfileIDs` 排除的环境。
    func affectedProfileIDs(for record: SafarierUserScriptRecord) -> Set<UUID> {
        var ids = record.enabledProfileIDs.subtracting(record.disabledProfileIDs)
        if record.enabledForAllProfiles, let allProfiles = try? profiles.all() {
            for profile in allProfiles where !record.disabledProfileIDs.contains(profile.id) {
                ids.insert(profile.id)
            }
        }
        return ids
    }

    /// 导入 `.user.js` 文件并解析 `==UserScript==` 元数据，返回包含更新状态与受影响环境集合的详细结果。
    /// 若同名同 namespace 的脚本已存在且 `replaceExisting` 为 true，则原子切换代码与元数据，保留 ID 和启用状态。
    @discardableResult
    func importUserScriptWithReport(from source: URL, replaceExisting: Bool = true) throws -> UserScriptImportResult {
        let standardized = source.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path) else {
            throw UserScriptError.sourceNotFound(standardized.path)
        }
        guard let code = try? BoundedFile.readText(standardized, megabytes: 32) else {
            throw UserScriptError.unreadableSource(standardized.path)
        }
        let fallbackName = standardized.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: ".user", with: "")
        return try importUserScript(code: code, fallbackName: fallbackName, replaceExisting: replaceExisting)
    }

    /// The installed script that `metadata` would replace: same name and namespace.
    func installedUserScript(matching metadata: UserScriptMetadata) throws -> SafarierUserScriptRecord? {
        try userScriptRecords().first { $0.isSameScript(as: metadata) }
    }

    /// Installs source text. `sourceURL` is where it was downloaded from; relative addresses in the header and later
    /// updates start there. `replacing` updates exactly that script, also when the new version changed its name.
    @discardableResult
    func importUserScript(
        code: String,
        fallbackName: String? = nil,
        sourceURL: URL? = nil,
        replacing: UUID? = nil,
        replaceExisting: Bool = true
    ) throws -> UserScriptImportResult {
        let metadata = try UserScriptParser.parse(code, fallbackName: fallbackName)
        var records = try userScriptRecords()
        try FileManager.default.createDirectory(at: userScriptsDirectory, withIntermediateDirectories: true)

        var index: Int?
        if let replacing {
            index = records.firstIndex { $0.id == replacing }
            if index == nil { throw UserScriptError.scriptNotFound(replacing.uuidString) }
        } else if replaceExisting {
            index = records.firstIndex { $0.isSameScript(as: metadata) }
        }
        if let existingIndex = index {
            var updated = records[existingIndex]
            let previousVersion = updated.version
            updated.apply(metadata, sourceURL: sourceURL?.absoluteString)

            let fileManager = FileManager.default
            let destination = userScriptFileURL(for: updated.id)
            let tempToken = UUID().uuidString
            let stagedURL = userScriptsDirectory.appendingPathComponent(".\(updated.id.uuidString).\(tempToken).staging.user.js")
            let backupURL = userScriptsDirectory.appendingPathComponent(".\(updated.id.uuidString).\(tempToken).backup.user.js")
            var hadOriginalFile = false
            defer {
                if fileManager.fileExists(atPath: stagedURL.path) {
                    try? fileManager.removeItem(at: stagedURL)
                }
                if fileManager.fileExists(atPath: backupURL.path) {
                    try? fileManager.removeItem(at: backupURL)
                }
            }

            try Data(code.utf8).write(to: stagedURL, options: .atomic)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.copyItem(at: destination, to: backupURL)
                hadOriginalFile = true
                _ = try fileManager.replaceItemAt(destination, withItemAt: stagedURL)
            } else {
                try fileManager.moveItem(at: stagedURL, to: destination)
            }

            records[existingIndex] = updated
            do {
                try JSONDocumentStore<SafarierUserScriptRecord>(fileURL: userScriptsStoreURL).save(records)
            } catch {
                if hadOriginalFile, fileManager.fileExists(atPath: backupURL.path) {
                    _ = try? fileManager.replaceItemAt(destination, withItemAt: backupURL)
                } else {
                    try? fileManager.removeItem(at: destination)
                }
                throw error
            }
            let affected = affectedProfileIDs(for: updated)
            return UserScriptImportResult(
                record: updated,
                replacedExisting: true,
                previousVersion: previousVersion,
                affectedProfileIDs: affected
            )
        }

        let record = SafarierUserScriptRecord(metadata: metadata, sourceURL: sourceURL?.absoluteString)
        let destination = userScriptFileURL(for: record.id)
        try Data(code.utf8).write(to: destination, options: .atomic)
        records.append(record)
        do {
            try JSONDocumentStore<SafarierUserScriptRecord>(fileURL: userScriptsStoreURL).save(records)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return UserScriptImportResult(
            record: record,
            replacedExisting: false,
            previousVersion: nil,
            affectedProfileIDs: []
        )
    }

    /// 导入 `.user.js` 文件并解析 `==UserScript==` 元数据。
    /// 若同名同 namespace 的脚本已存在且 `replaceExisting` 为 true，则原地更新代码与元数据，保留 ID 和启用状态。
    @discardableResult
    func importUserScript(from source: URL, replaceExisting: Bool = true) throws -> SafarierUserScriptRecord {
        try importUserScriptWithReport(from: source, replaceExisting: replaceExisting).record
    }

    func resolveUserScript(_ identifierOrName: String) throws -> SafarierUserScriptRecord {
        let records = try userScriptRecords()
        if let id = UUID(uuidString: identifierOrName), let match = records.first(where: { $0.id == id }) {
            return match
        }
        if let exact = records.first(where: { $0.name == identifierOrName }) {
            return exact
        }
        if let insensitive = records.first(where: { $0.name.caseInsensitiveCompare(identifierOrName) == .orderedSame }) {
            return insensitive
        }
        throw UserScriptError.scriptNotFound(identifierOrName)
    }

    func enableUserScript(_ id: UUID, for profileID: UUID) throws {
        var records = try userScriptRecords()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw UserScriptError.scriptNotFound(id.uuidString)
        }
        records[index].disabledProfileIDs.remove(profileID)
        if !records[index].enabledForAllProfiles {
            records[index].enabledProfileIDs.insert(profileID)
        }
        try JSONDocumentStore<SafarierUserScriptRecord>(fileURL: userScriptsStoreURL).save(records)
    }

    func disableUserScript(_ id: UUID, for profileID: UUID) throws {
        var records = try userScriptRecords()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw UserScriptError.scriptNotFound(id.uuidString)
        }
        records[index].enabledProfileIDs.remove(profileID)
        if records[index].enabledForAllProfiles {
            records[index].disabledProfileIDs.insert(profileID)
        }
        try JSONDocumentStore<SafarierUserScriptRecord>(fileURL: userScriptsStoreURL).save(records)
    }

    func setUserScriptGlobal(_ id: UUID, enabled: Bool) throws {
        var records = try userScriptRecords()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw UserScriptError.scriptNotFound(id.uuidString)
        }
        let wasEnabled = records[index].enabledForAllProfiles
        records[index].enabledForAllProfiles = enabled
        if !enabled || !wasEnabled {
            records[index].disabledProfileIDs.removeAll()
        }
        try JSONDocumentStore<SafarierUserScriptRecord>(fileURL: userScriptsStoreURL).save(records)
    }

    func enabledUserScripts(for profileID: UUID) throws -> [SafarierUserScriptRecord] {
        try userScriptRecords().filter { $0.isEnabled(for: profileID) }
    }

    func userScriptSource(for id: UUID) throws -> String {
        let url = userScriptFileURL(for: id)
        guard let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw UserScriptError.unreadableSource(url.path)
        }
        return source
    }

    @discardableResult
    func removeUserScript(_ identifierOrName: String) throws -> SafarierUserScriptRecord {
        let target = try resolveUserScript(identifierOrName)
        var records = try userScriptRecords()
        guard let index = records.firstIndex(where: { $0.id == target.id }) else {
            throw UserScriptError.scriptNotFound(identifierOrName)
        }
        let removed = records.remove(at: index)
        try JSONDocumentStore<SafarierUserScriptRecord>(fileURL: userScriptsStoreURL).save(records)
        try? FileManager.default.removeItem(at: userScriptFileURL(for: removed.id))
        // Values and decisions belong to this installation: another one gets a new ID and could never read them.
        for directory in (try? FileManager.default.contentsOfDirectory(at: userScriptStorageDirectory, includingPropertiesForKeys: nil)) ?? [] {
            for name in ["\(removed.id.uuidString).json", "\(removed.id.uuidString).connect.json"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        if let remaining = try? userScriptRecords() { userScriptResources.keepOnly(Set(remaining.flatMap(\.dependencies))) }
        return removed
    }

    func resolveExtension(_ identifierOrName: String) throws -> SafarierExtensionRecord {
        let records = try extensionRecords()
        if let id = UUID(uuidString: identifierOrName), let match = records.first(where: { $0.id == id }) {
            return match
        }
        if let exact = records.first(where: { $0.name == identifierOrName }) {
            return exact
        }
        if let insensitive = records.first(where: { $0.name.caseInsensitiveCompare(identifierOrName) == .orderedSame }) {
            return insensitive
        }
        throw WorkspaceError.extensionNameNotFound(identifierOrName)
    }
}

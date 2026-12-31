import Foundation

/// WebExtension 静态兼容性等级（依据 `manifest.json` 权限与扩展入口静态体检判定）。
public enum WebExtensionCompatibilityLevel: String, Codable, Equatable, Sendable {
    /// 纯标准 WebExtension 能力，当前内核完整支持。
    case full
    /// 包含部分当前内核暂不支持的可选或辅助 Chrome 专属能力，核心功能仍可能降级运行。
    case partial
    /// 核心能力强依赖当前内核未实现的专属 API 或缺失原生宿主，无法正常完整运行。
    case unsupported
}

/// WebExtension 静态兼容性体检报告。
public struct WebExtensionCompatibilityReport: Codable, Equatable, Sendable {
    public let level: WebExtensionCompatibilityLevel
    public let warnings: [String]
    public let unsupportedFeatures: [String]
    public let requiresNativeHost: Bool

    public init(
        level: WebExtensionCompatibilityLevel,
        warnings: [String] = [],
        unsupportedFeatures: [String] = [],
        requiresNativeHost: Bool = false
    ) {
        self.level = level
        self.warnings = warnings
        self.unsupportedFeatures = unsupportedFeatures
        self.requiresNativeHost = requiresNativeHost
    }
}

/// 强类型的浏览器 WebExtension `manifest.json` 解析模型。
/// 统一负责 UTF-8 BOM 剥离、`manifest_version` 非布尔数字校验、`_locales` 安全边界检查与 `__MSG_*__` 本地化、
/// 权限与能力静态兼容性体检、`nativeMessaging` 权限检测以及安全最佳图标选取。
public struct WebExtensionManifest: Equatable, Sendable {
    public let name: String
    /// manifest 里写的原始名称（可能是 `__MSG_x__` 占位）；早期版本把占位记成名称，查重时要认得出来。
    public let rawName: String
    public let version: String
    public let manifestVersion: Double
    public let description: String
    public let requiresNativeHost: Bool
    public let iconURL: URL?
    public let permissions: [String]
    public let optionalPermissions: [String]
    public let hostPermissions: [String]
    /// 是否声明了 `chrome_url_overrides.newtab`（已由浏览器原生支持，仅作事实记录，不再视为不兼容项）。
    public let hasOverrideNewTab: Bool
    public let compatibility: WebExtensionCompatibilityReport

    public init(
        name: String,
        rawName: String = "",
        version: String,
        manifestVersion: Double,
        description: String = "",
        requiresNativeHost: Bool = false,
        iconURL: URL? = nil,
        permissions: [String] = [],
        optionalPermissions: [String] = [],
        hostPermissions: [String] = [],
        hasOverrideNewTab: Bool = false,
        compatibility: WebExtensionCompatibilityReport? = nil
    ) {
        self.name = name
        self.rawName = rawName
        self.version = version
        self.manifestVersion = manifestVersion
        self.description = description
        self.requiresNativeHost = requiresNativeHost
        self.iconURL = iconURL
        self.permissions = permissions
        self.optionalPermissions = optionalPermissions
        self.hostPermissions = hostPermissions
        self.hasOverrideNewTab = hasOverrideNewTab
        self.compatibility = compatibility ?? WebExtensionCompatibilityReport(
            level: requiresNativeHost ? .partial : .full,
            warnings: [],
            unsupportedFeatures: requiresNativeHost ? ["nativeMessaging"] : [],
            requiresNativeHost: requiresNativeHost
        )
    }

    /// 从扩展资源根目录加载并校验 `manifest.json`。
    /// - Parameters:
    ///   - resourceRoot: 包含 `manifest.json` 的扩展根目录。
    ///   - rejectBuiltInChromiumApps: 为 `true` 时过滤旧式 Chrome Packaged App、主题、Kiosk 组件及未解析的 `__MSG_*__` 占位名称。
    public static func load(
        from resourceRoot: URL,
        rejectBuiltInChromiumApps: Bool = false
    ) throws -> WebExtensionManifest {
        let fm = FileManager.default
        let manifestURL = resourceRoot.appendingPathComponent("manifest.json")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestURL.path, isDirectory: &isDir),
              !isDir.boolValue,
              FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: resourceRoot) else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: manifestURL)
        } catch {
            throw WorkspaceError.invalidExtensionManifest
        }

        let cleanedData = strippingUTF8BOM(rawData)
        guard let manifest = (try? JSONSerialization.jsonObject(with: cleanedData)) as? [String: Any] else {
            throw WorkspaceError.invalidExtensionManifest
        }

        if rejectBuiltInChromiumApps {
            if manifest["theme"] != nil || manifest["app"] != nil {
                throw WorkspaceError.invalidExtensionManifest
            }
            if let kioskOnly = manifest["kiosk_only"] as? Bool, kioskOnly {
                throw WorkspaceError.invalidExtensionManifest
            }
        }

        // 严禁 JSON 布尔值（true/false 在 ObjC 下会桥接为 NSNumber）冒充 manifest_version。
        guard let manifestVersionNumber = manifest["manifest_version"] as? NSNumber,
              CFGetTypeID(manifestVersionNumber) != CFBooleanGetTypeID() else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let manifestVersion = manifestVersionNumber.doubleValue
        guard manifestVersion == 2 || manifestVersion == 3 else {
            throw WorkspaceError.unsupportedExtensionManifestVersion(manifestVersion)
        }

        guard let rawName = manifest["name"] as? String else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let trimmedRawName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRawName.isEmpty else {
            throw WorkspaceError.invalidExtensionManifest
        }

        guard let rawVersion = manifest["version"] as? String else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let version = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else {
            throw WorkspaceError.invalidExtensionManifest
        }

        let defaultLocale = manifest["default_locale"] as? String
        let resolvedName = resolveLocalizedMessage(
            trimmedRawName,
            defaultLocale: defaultLocale,
            resourceRoot: resourceRoot
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedName.isEmpty else {
            throw WorkspaceError.invalidExtensionManifest
        }

        if rejectBuiltInChromiumApps && isUnresolvedMessagePlaceholder(resolvedName) {
            throw WorkspaceError.invalidExtensionManifest
        }

        let resolvedDescription: String
        if let rawDescription = manifest["description"] as? String {
            let trimmedDesc = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedDesc.isEmpty {
                resolvedDescription = ""
            } else {
                let localized = resolveLocalizedMessage(
                    trimmedDesc,
                    defaultLocale: defaultLocale,
                    resourceRoot: resourceRoot
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                resolvedDescription = isUnresolvedMessagePlaceholder(localized) ? "" : localized
            }
        } else {
            resolvedDescription = ""
        }

        let permissions = extractStringArray(forKey: "permissions", in: manifest)
        let optionalPermissions = extractStringArray(forKey: "optional_permissions", in: manifest)
        let hostPermissions = extractStringArray(forKey: "host_permissions", in: manifest)
        let requiresNativeHost = declaresNativeMessaging(in: manifest)
        let hasOverrideNewTab = declaresOverrideNewTab(in: manifest)
        let compatibility = analyzeCompatibility(
            in: manifest,
            resourceRoot: resourceRoot,
            resolvedName: resolvedName,
            permissions: permissions,
            optionalPermissions: optionalPermissions,
            requiresNativeHost: requiresNativeHost,
            hasOverrideNewTab: hasOverrideNewTab
        )

        return WebExtensionManifest(
            name: resolvedName,
            rawName: trimmedRawName,
            version: version,
            manifestVersion: manifestVersion,
            description: resolvedDescription,
            requiresNativeHost: requiresNativeHost,
            iconURL: resolveBestIconURL(in: manifest, resourceRoot: resourceRoot),
            permissions: permissions,
            optionalPermissions: optionalPermissions,
            hostPermissions: hostPermissions,
            hasOverrideNewTab: hasOverrideNewTab,
            compatibility: compatibility
        )
    }

    /// 快速判定目录中是否存在合法的 WebExtension `manifest.json`（MV2 / MV3，非布尔版本且名称与版本有效）。
    public static func isValidManifest(in resourceRoot: URL) -> Bool {
        (try? load(from: resourceRoot, rejectBuiltInChromiumApps: false)) != nil
    }

    /// 读取指定扩展资源目录的 `manifest.json`，安全解析最合适的本地图标文件 URL。
    public static func resolveBestIconURL(in resourceRoot: URL) -> URL? {
        let manifestURL = resourceRoot.appendingPathComponent("manifest.json")
        guard FileSystemSecurity.isWithinCanonicalRoot(manifestURL, root: resourceRoot),
              let rawData = try? Data(contentsOf: manifestURL) else {
            return nil
        }
        let cleaned = strippingUTF8BOM(rawData)
        guard let manifest = (try? JSONSerialization.jsonObject(with: cleaned)) as? [String: Any] else {
            return nil
        }
        return resolveBestIconURL(in: manifest, resourceRoot: resourceRoot)
    }

    /// 去除可选的 UTF-8 BOM，兼容常见的 Windows / Chrome 扩展 JSON 文件。
    public static func strippingUTF8BOM(_ data: Data) -> Data {
        if data.count >= 3,
           data[data.startIndex] == 0xEF,
           data[data.startIndex + 1] == 0xBB,
           data[data.startIndex + 2] == 0xBF {
            return Data(data.dropFirst(3))
        }
        return data
    }

    // MARK: - 内部解析辅助

    /// 从已解析的 manifest 字典中挑选最合适的本地图标，并严格校验文件位于 `resourceRoot` 规范化目录内。
    static func resolveBestIconURL(in manifest: [String: Any], resourceRoot: URL) -> URL? {
        var candidateRelativePaths: [String] = []

        if let icons = manifest["icons"] as? [String: Any] {
            candidateRelativePaths.append(contentsOf: orderedIconPaths(from: icons))
        }

        for actionKey in ["action", "browser_action", "page_action"] {
            guard let action = manifest[actionKey] as? [String: Any],
                  let defaultIcon = action["default_icon"] else {
                continue
            }
            if let path = defaultIcon as? String {
                candidateRelativePaths.append(path)
            } else if let iconDict = defaultIcon as? [String: Any] {
                candidateRelativePaths.append(contentsOf: orderedIconPaths(from: iconDict))
            }
        }

        for rawPath in candidateRelativePaths {
            if let safeURL = validatedIconURL(rawPath, inside: resourceRoot) {
                return safeURL
            }
        }
        return nil
    }

    /// 解析完整或内嵌形如 `__MSG_xxx__` 的国际化占位符（例如 `"__MSG_extName__ Beta"`）；
    /// 对 `_locales`、子目录和 `messages.json` 全程执行符号链接边界校验。
    static func resolveLocalizedMessage(
        _ rawValue: String,
        defaultLocale: String?,
        resourceRoot: URL
    ) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = messagePlaceholderRegex else {
            return trimmed
        }

        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        let matches = regex.matches(in: trimmed, options: [], range: fullRange)
        guard !matches.isEmpty else {
            return trimmed
        }

        let fm = FileManager.default
        let localesRoot = resourceRoot.appendingPathComponent("_locales", isDirectory: true)
        var localesIsDir: ObjCBool = false
        guard fm.fileExists(atPath: localesRoot.path, isDirectory: &localesIsDir),
              localesIsDir.boolValue,
              FileSystemSecurity.isWithinCanonicalRoot(localesRoot, root: resourceRoot) else {
            return trimmed
        }

        let candidates = localeCandidates(defaultLocale: defaultLocale)
        let availableDirectories = (try? fm.contentsOfDirectory(
            at: localesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )) ?? []

        // 预解析当前候选顺序下合法的 messages.json 字典，避免多占位符重复读盘。
        var loadedMessageMaps: [[String: Any]] = []
        var visitedDirPaths: Set<String> = []
        for locale in candidates {
            // 严禁拼接未经校验的 default_locale 路径，仅允许匹配 _locales 下的合法直接子目录名。
            guard !locale.isEmpty,
                  locale != ".",
                  locale != "..",
                  !locale.contains("/"),
                  !locale.contains("\\"),
                  let localeDir = availableDirectories.first(where: {
                      $0.lastPathComponent.caseInsensitiveCompare(locale) == .orderedSame
                  }),
                  visitedDirPaths.insert(localeDir.path).inserted,
                  FileSystemSecurity.isWithinCanonicalRoot(localeDir, root: resourceRoot) else {
                continue
            }

            let messagesURL = localeDir.appendingPathComponent("messages.json")
            var messagesIsDir: ObjCBool = false
            guard fm.fileExists(atPath: messagesURL.path, isDirectory: &messagesIsDir),
                  !messagesIsDir.boolValue,
                  FileSystemSecurity.isWithinCanonicalRoot(messagesURL, root: resourceRoot),
                  let map = loadMessagesDictionary(at: messagesURL) else {
                continue
            }
            loadedMessageMaps.append(map)
        }

        guard !loadedMessageMaps.isEmpty else {
            return trimmed
        }

        var result = trimmed
        for match in matches.reversed() {
            guard let wholeRange = Range(match.range(at: 0), in: result),
                  let keyRange = Range(match.range(at: 1), in: result) else {
                continue
            }
            let messageKey = String(result[keyRange])
            guard !messageKey.isEmpty else { continue }

            for map in loadedMessageMaps {
                if let resolved = lookupMessage(forKey: messageKey, in: map)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !resolved.isEmpty {
                    result.replaceSubrange(wholeRange, with: resolved)
                    break
                }
            }
        }
        return result
    }

    /// 检查 manifest 的 `permissions` / `optional_permissions` 是否声明了 `"nativeMessaging"`。
    static func declaresNativeMessaging(in manifest: [String: Any]) -> Bool {
        for key in ["permissions", "optional_permissions"] {
            if let permissions = manifest[key] as? [Any] {
                for entry in permissions {
                    if let name = entry as? String, name == "nativeMessaging" {
                        return true
                    }
                }
            }
        }
        return false
    }

    // MARK: - 静态兼容性体检

    private static func declaresOverrideNewTab(in manifest: [String: Any]) -> Bool {
        guard let overrides = manifest["chrome_url_overrides"] as? [String: Any],
              let newtab = overrides["newtab"] as? String else {
            return false
        }
        return !newtab.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func extractStringArray(forKey key: String, in manifest: [String: Any]) -> [String] {
        guard let raw = manifest[key] as? [Any] else { return [] }
        return raw.compactMap { entry -> String? in
            guard let text = entry as? String else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private static func analyzeCompatibility(
        in manifest: [String: Any],
        resourceRoot: URL,
        resolvedName: String,
        permissions: [String],
        optionalPermissions: [String],
        requiresNativeHost: Bool,
        hasOverrideNewTab: Bool
    ) -> WebExtensionCompatibilityReport {
        var unsupportedFeatures: [String] = []
        var warnings: [String] = []
        var hasBlockingUnsupportedRequirement = false

        func recordFeature(_ feature: String, warning: String) {
            if !unsupportedFeatures.contains(feature) {
                unsupportedFeatures.append(feature)
            }
            if !warnings.contains(warning) {
                warnings.append(warning)
            }
        }

        let requiredSet = Set(permissions)
        let optionalSet = Set(optionalPermissions)

        // 1. 静态检查 manifest 顶层声明的 Chrome 专属入口（chrome_url_overrides.newtab 已由浏览器原生支持，不记作不兼容）。
        if manifest["side_panel"] != nil {
            recordFeature("sidePanel", warning: "声明了 Chrome 侧边栏（side_panel），当前内核暂不支持侧边栏视图")
        }
        if manifest["offscreen"] != nil {
            recordFeature("offscreen", warning: "声明了离屏文档（offscreen），当前内核暂不支持离屏文档")
        }
        if manifest["devtools_page"] != nil {
            recordFeature("devtools", warning: "声明了开发者工具面板（devtools_page），当前内核暂不支持开发者工具扩展")
        }

        // 2. 复用单一权威清单静态检查 permissions / optional_permissions 中的非支持权限。
        for spec in WebExtensionUnsupportedAPI.descriptors {
            if requiredSet.contains(spec.name) {
                recordFeature(spec.name, warning: spec.warning)
                if spec.blockingWhenRequired {
                    hasBlockingUnsupportedRequirement = true
                }
            } else if optionalSet.contains(spec.name) {
                recordFeature(spec.name, warning: spec.warning)
            }
        }

        // 3. 检查 nativeMessaging（内置支持 Userscripts 原生宿主时不记作缺失能力）。
        let hasBuiltInNativeHost = requiresNativeHost && UserscriptsNativeHost.isUserscriptsExtensionName(resolvedName)
        if requiresNativeHost && !hasBuiltInNativeHost {
            recordFeature("nativeMessaging", warning: "声明了本机原生消息通信（nativeMessaging），缺少外部原生宿主时功能可能受限")
        }

        // 4. 对声明了 declarativeNetRequest 的扩展轻量扫描静态规则与后台脚本，提前识别 WebKit 不支持的 Chrome 专属 Client Hints 请求头。
        let declaresDNR = requiredSet.contains("declarativeNetRequest")
            || requiredSet.contains("declarativeNetRequestWithHostAccess")
            || optionalSet.contains("declarativeNetRequest")
            || optionalSet.contains("declarativeNetRequestWithHostAccess")
            || manifest["declarative_net_request"] != nil
        if declaresDNR && detectsUnsupportedSecChUaHeaderRules(in: manifest, resourceRoot: resourceRoot) {
            recordFeature(
                "declarativeNetRequest.secChUaHeaders",
                warning: "网络规则引用了 Chrome 专属请求头（Sec-CH-UA*），WebKit 内核不识别此类请求头，可能导致后台规则加载失败"
            )
        }

        // 5. 综合判定兼容等级：区分纯 Web 兼容、部分兼容降级与核心入口/能力不受支持。
        let hasContentScripts = (manifest["content_scripts"] as? [Any])?.isEmpty == false
        let hasDeclarativeNetRequest = manifest["declarative_net_request"] != nil
        let hasActionUI = manifest["action"] != nil || manifest["browser_action"] != nil || manifest["page_action"] != nil
        let hasOptionsUI = manifest["options_ui"] != nil || manifest["options_page"] != nil
        let hasStandardCore = hasContentScripts || hasDeclarativeNetRequest || hasActionUI || hasOptionsUI || hasOverrideNewTab

        if !hasStandardCore && (manifest["devtools_page"] != nil || manifest["side_panel"] != nil) {
            hasBlockingUnsupportedRequirement = true
        }
        if requiredSet.contains("nativeMessaging") && !hasBuiltInNativeHost && !hasContentScripts && !hasDeclarativeNetRequest {
            hasBlockingUnsupportedRequirement = true
        }

        let level: WebExtensionCompatibilityLevel
        if hasBlockingUnsupportedRequirement {
            level = .unsupported
        } else if !unsupportedFeatures.isEmpty || !warnings.isEmpty {
            level = .partial
        } else {
            level = .full
        }

        return WebExtensionCompatibilityReport(
            level: level,
            warnings: warnings,
            unsupportedFeatures: unsupportedFeatures,
            requiresNativeHost: requiresNativeHost
        )
    }

    private static let messagePlaceholderRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "__MSG_([A-Za-z0-9_@]+)__",
        options: []
    )

    private static let maxCompatibilityScanFileBytes = 256 * 1024

    /// 轻量扫描声明的静态规则文件与后台脚本中是否包含 `Sec-CH-UA*` 请求头修改规则（单文件上限 256 KB，严格限制在扩展根目录内）。
    private static func detectsUnsupportedSecChUaHeaderRules(
        in manifest: [String: Any],
        resourceRoot: URL
    ) -> Bool {
        var candidateRelativePaths: [String] = []

        if let dnr = manifest["declarative_net_request"] as? [String: Any],
           let ruleResources = dnr["rule_resources"] as? [[String: Any]] {
            for resource in ruleResources.prefix(8) {
                if let path = resource["path"] as? String {
                    candidateRelativePaths.append(path)
                }
            }
        }
        if let background = manifest["background"] as? [String: Any] {
            if let worker = background["service_worker"] as? String {
                candidateRelativePaths.append(worker)
            }
            if let scripts = background["scripts"] as? [String] {
                candidateRelativePaths.append(contentsOf: scripts.prefix(4))
            }
        }

        var visited = Set<String>()
        for rawPath in candidateRelativePaths {
            guard let fileURL = validatedIconURL(rawPath, inside: resourceRoot) else {
                continue
            }
            let resolvedURL = fileURL.resolvingSymlinksInPath()
            guard FileSystemSecurity.isWithinCanonicalRoot(resolvedURL, root: resourceRoot),
                  visited.insert(resolvedURL.path).inserted else {
                continue
            }
            guard let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let fileSize = values.fileSize,
                  fileSize > 0,
                  fileSize <= maxCompatibilityScanFileBytes,
                  let data = try? Data(contentsOf: resolvedURL),
                  let content = String(data: strippingUTF8BOM(data), encoding: .utf8) else {
                continue
            }
            let lowered = content.lowercased()
            let hasHeaderRuleContext = lowered.contains("modifyheaders")
                || lowered.contains("requestheaders")
                || lowered.contains("updatedynamicrules")
                || lowered.contains("updatesessionrules")
            if hasHeaderRuleContext && lowered.contains("sec-ch-ua") {
                return true
            }
        }
        return false
    }

    private static func isUnresolvedMessagePlaceholder(_ value: String) -> Bool {
        guard let regex = messagePlaceholderRegex else {
            return value.hasPrefix("__MSG_") && value.hasSuffix("__") && value.count > 8
        }
        let range = NSRange(value.startIndex..., in: value)
        return regex.firstMatch(in: value, options: [], range: range) != nil
    }

    private static func localeCandidates(defaultLocale: String?) -> [String] {
        var result: [String] = []
        func appendUnique(_ locale: String) {
            let trimmed = locale.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if !result.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                result.append(trimmed)
            }
        }

        if let defaultLocale {
            appendUnique(defaultLocale)
            let normalized = defaultLocale.replacingOccurrences(of: "-", with: "_")
            appendUnique(normalized)
            if let base = normalized.split(separator: "_").first {
                let baseStr = String(base)
                if base.count < normalized.count {
                    appendUnique(baseStr)
                }
                if baseStr.caseInsensitiveCompare("zh") == .orderedSame {
                    appendUnique("zh_CN")
                    appendUnique("zh_Hans")
                    appendUnique("zh_TW")
                }
            }
        }
        appendUnique("en")
        appendUnique("en_US")
        appendUnique("en_GB")
        appendUnique("zh_CN")
        appendUnique("zh_Hans")
        appendUnique("zh_TW")
        appendUnique("zh")
        return result
    }

    private static func loadMessagesDictionary(at messagesURL: URL) -> [String: Any]? {
        guard let rawData = try? Data(contentsOf: messagesURL) else { return nil }
        let cleanedData = strippingUTF8BOM(rawData)
        return try? JSONSerialization.jsonObject(with: cleanedData) as? [String: Any]
    }

    private static func lookupMessage(forKey key: String, in json: [String: Any]) -> String? {
        if let exact = json[key] as? [String: Any], let message = exact["message"] as? String {
            return message
        }
        for (entryKey, value) in json where entryKey.caseInsensitiveCompare(key) == .orderedSame {
            if let entry = value as? [String: Any], let message = entry["message"] as? String {
                return message
            }
        }
        return nil
    }

    private static func orderedIconPaths(from iconMap: [String: Any]) -> [String] {
        let entries: [(size: Int?, key: String, path: String)] = iconMap.compactMap { key, value in
            guard let path = value as? String else { return nil }
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            return (size: Int(trimmedKey), key: trimmedKey, path: path)
        }

        return entries.sorted { lhs, rhs in
            let leftRank = iconSizeRank(lhs.size)
            let rightRank = iconSizeRank(rhs.size)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.key < rhs.key
        }.map(\.path)
    }

    /// 图标尺寸优先级：最接近 32–64px 槽位（优先 64 / 48 / 32 / 128），其次其余中等尺寸、大图、小图。
    private static func iconSizeRank(_ size: Int?) -> (Int, Int) {
        guard let size, size > 0 else {
            return (5, 0)
        }
        switch size {
        case 64: return (0, 0)
        case 48: return (0, 1)
        case 32: return (0, 2)
        case 128: return (0, 3)
        case 33...63:
            return (1, abs(64 - size))
        case 65...:
            return (2, size)
        default:
            return (3, -size)
        }
    }

    private static func validatedIconURL(_ rawPath: String, inside resourceRoot: URL) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.contains("\\") else {
            return nil
        }

        // WebExtension manifest 允许单前导 `/` 表示相对扩展根目录，仍严格限制不得逃逸出根目录。
        let relativePath = trimmed.hasPrefix("/")
            ? String(trimmed.drop(while: { $0 == "/" }))
            : trimmed
        guard !relativePath.isEmpty else { return nil }

        let segments = relativePath.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" })
        for segment in segments where segment == ".." {
            return nil
        }

        var candidate = resourceRoot.standardizedFileURL
        for segment in segments where !segment.isEmpty && segment != "." {
            candidate.appendPathComponent(String(segment))
        }
        let standardizedCandidate = candidate.standardizedFileURL

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardizedCandidate.path, isDirectory: &isDir),
              !isDir.boolValue,
              FileSystemSecurity.isWithinCanonicalRoot(standardizedCandidate, root: resourceRoot) else {
            return nil
        }
        return standardizedCandidate
    }
}

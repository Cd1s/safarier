import Foundation

/// manifest 里的名称和版本。名称写成 `__MSG_key__` 时，按 `default_locale` 的 `messages.json` 换成实际文字，
/// 和语言设置无关，同一个扩展在命令行和管理器里始终是同一个名字。
struct ExtensionManifestInfo {
    let name: String
    /// manifest 里写的原始名称；早期版本把它原样记成扩展名称，查重时要认得出来。
    let rawName: String
    let version: String
    let manifestVersion: Double

    init(resourceRoot: URL) throws {
        let data = try Data(contentsOf: resourceRoot.appendingPathComponent("manifest.json"))
        guard let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawName = manifest["name"] as? String,
              let rawVersion = manifest["version"] as? String, !rawVersion.isEmpty,
              let manifestVersion = manifest["manifest_version"] as? NSNumber else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let name = Self.localized(rawName, manifest: manifest, resourceRoot: resourceRoot).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw WorkspaceError.invalidExtensionManifest }
        guard manifestVersion.doubleValue == 2 || manifestVersion.doubleValue == 3 else {
            throw WorkspaceError.unsupportedExtensionManifestVersion(manifestVersion.doubleValue)
        }
        self.name = name
        self.rawName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.version = rawVersion
        self.manifestVersion = manifestVersion.doubleValue
    }

    /// 找不到对应文字时原样返回。消息名不区分大小写，和浏览器的规则一致。
    private static func localized(_ value: String, manifest: [String: Any], resourceRoot: URL) -> String {
        guard value.hasPrefix("__MSG_"), value.hasSuffix("__"), value.count > 8,
              let locale = manifest["default_locale"] as? String,
              locale.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
              let data = try? Data(contentsOf: resourceRoot.appendingPathComponent("_locales/\(locale)/messages.json")),
              let messages = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return value
        }
        let key = value.dropFirst(6).dropLast(2).lowercased()
        guard let entry = messages.first(where: { $0.key.lowercased() == key })?.value as? [String: Any],
              let message = entry["message"] as? String,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return value
        }
        return message
    }
}

/// 本机某个 App 自带的 Safari 网页扩展（通常从 Mac App Store 安装）。
public struct InstalledSafariExtension: Equatable, Identifiable, Sendable {
    /// `.appex` 包，可以直接交给 `SafarierWorkspace.importExtension(from:)`。
    public let bundleURL: URL
    public let appName: String
    public let name: String
    let rawName: String
    public let version: String

    public var id: String { bundleURL.path }

    /// 菜单里的名称：扩展名里没有 App 名时补上 App 名，方便认出来源。
    public var title: String {
        name.localizedCaseInsensitiveContains(appName) ? name : L10n.text("%@（%@）", name, appName)
    }
}

/// 查找本机 App 里的 Safari 网页扩展。Safari 自己从系统登记的扩展里读取；App Store 总是把 App 装在
/// `/Applications`，所以这里只看应用程序文件夹和它的下一层（例如 `/Applications/Utilities`），不调用系统命令。
public enum SafariExtensionCatalog {
    /// Safari 网页扩展的扩展点。旧式 Safari App 扩展（`com.apple.Safari.extension`）和内容拦截器不是网页扩展。
    static let extensionPoint = "com.apple.Safari.web-extension"

    public static var defaultSearchRoots: [URL] {
        [URL(fileURLWithPath: "/Applications", isDirectory: true),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
    }

    /// 按名称排序；manifest 无效或版本不受支持的扩展不列出。
    public static func installed(in roots: [URL] = defaultSearchRoots) -> [InstalledSafariExtension] {
        var seen = Set<String>()
        var found: [InstalledSafariExtension] = []
        for app in roots.flatMap(applications(in:)) {
            for appex in children(of: app.appendingPathComponent("Contents/PlugIns", isDirectory: true)) where appex.pathExtension == "appex" {
                guard seen.insert(appex.resolvingSymlinksInPath().path).inserted, let item = inspect(appex, in: app) else { continue }
                found.append(item)
            }
        }
        return found.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.bundleURL.path < $1.bundleURL.path : order == .orderedAscending
        }
    }

    private static func applications(in root: URL) -> [URL] {
        children(of: root).flatMap { item -> [URL] in
            if item.pathExtension == "app" { return [item] }
            guard isPlainDirectory(item) else { return [] }
            return children(of: item).filter { $0.pathExtension == "app" }
        }
    }

    private static func inspect(_ appex: URL, in app: URL) -> InstalledSafariExtension? {
        guard let info = propertyList(appex.appendingPathComponent("Contents/Info.plist")),
              (info["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String == extensionPoint,
              let manifest = try? ExtensionManifestInfo(resourceRoot: appex.appendingPathComponent("Contents/Resources", isDirectory: true)) else {
            return nil
        }
        let appInfo = propertyList(app.appendingPathComponent("Contents/Info.plist"))
        let appName = [appInfo?["CFBundleDisplayName"], appInfo?["CFBundleName"]]
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? app.deletingPathExtension().lastPathComponent
        return InstalledSafariExtension(bundleURL: appex, appName: appName, name: manifest.name, rawName: manifest.rawName, version: manifest.version)
    }

    private static func children(of directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles])) ?? []
    }

    private static func isPlainDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return false }
        return values.isDirectory == true && values.isPackage != true
    }

    private static func propertyList(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
}

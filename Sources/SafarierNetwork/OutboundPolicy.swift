import Foundation

/// What an outbound that did not come from Safarier itself may contain. sing-box would also run programs, open local
/// files and use other outbounds for it. Names checked against the options of sing-box 1.14.6.
enum OutboundPolicy {
    /// Protocols that connect to one server. Not `tor` (runs a program), `wireguard` (adds an interface), groups or `direct`.
    static let proxyTypes: Set<String> = [
        "socks", "http", "shadowsocks", "snell", "vmess", "vless", "trojan", "anytls", "naive",
        "hysteria", "hysteria2", "tuic", "shadowtls", "ssh",
    ]

    private static let forbiddenKeys: Set<String> = [
        "inbounds", "outbounds", "route", "dns", "endpoints", "services", "detour",
        "executable_path", "extra_args", "torrc", "netns", "certificate_provider",
    ]
    private static let fileSuffixes = ["_path", "_directory", "_file"]
    /// HTTP header names are the user's own; they are not options.
    private static let headerMaps: Set<String> = ["headers", "extra_headers"]

    /// The first key that is not allowed at any depth, or nil.
    static func forbiddenKey(in object: [String: SingboxJSONValue]) -> String? {
        for (key, value) in object.sorted(by: { $0.key < $1.key }) {
            // sing-box matches option names without regard to case: `Detour` works like `detour`.
            guard key.allSatisfy(\.isASCII), key == key.lowercased(), !forbiddenKeys.contains(key),
                  !fileSuffixes.contains(where: key.hasSuffix) else { return key }
            if key == "plugin_opts", case .string(let text) = value, pluginOptions(text).contains(where: { $0.name == "cert" }) { return "cert" }
            if !headerMaps.contains(key), let nested = forbiddenKey(in: value) { return nested }
        }
        return nil
    }

    private static func forbiddenKey(in value: SingboxJSONValue) -> String? {
        switch value {
        case .object(let object): return forbiddenKey(in: object)
        case .array(let items): return items.lazy.compactMap { forbiddenKey(in: $0) }.first
        default: return nil
        }
    }

    // MARK: - Shadowsocks plugins

    private static let pluginOptionNames: Set<String> = ["obfs", "obfs-host", "mode", "host", "path", "tls", "mux", "certRaw"]

    /// The options of a subscription's plugin that sing-box knows, without `cert`, which names a local file.
    static func safePluginOptions(_ text: String) -> String {
        pluginOptions(text).filter { pluginOptionNames.contains($0.name) }.map(\.text).joined(separator: ";")
    }

    /// Splits `name=value;flag` like sing-box does: a backslash keeps the next character from ending a name or value.
    private static func pluginOptions(_ text: String) -> [(name: String, text: String)] {
        var result: [(name: String, text: String)] = []
        var name = "", part = "", inName = true, escaped = false
        // By scalar: a combining mark after `;` would hide it from a comparison of whole characters, but not from sing-box.
        for scalar in (text + ";").unicodeScalars {
            if escaped {
                escaped = false
            } else if scalar == "\\" {
                escaped = true
                part.unicodeScalars.append(scalar)
                continue
            } else if scalar == ";" {
                if !part.isEmpty { result.append((name, part)) }
                (name, part, inName) = ("", "", true)
                continue
            } else if scalar == "=" {
                inName = false
            }
            part.unicodeScalars.append(scalar)
            if inName { name.unicodeScalars.append(scalar) }
        }
        return result
    }
}

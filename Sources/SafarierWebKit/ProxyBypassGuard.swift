import AppKit
import SafarierCore
import WebKit

/// Turns off the WebKit features that reach the network outside `WKWebsiteDataStore.proxyConfigurations`.
///
/// Page loads, media, workers and sockets go through the environment's proxy (ProxyLeakMatrixTests measures it, see
/// docs/proxy-leaks.md). These features open their own connections or lookups, so the proxy never sees them. They are
/// off in every proxied environment, whatever privacy features the profile has enabled:
/// - WebTransport connects over QUIC by itself, even while the proxy is down.
/// - `<link rel="dns-prefetch">` resolves the name on this Mac.
/// - Private Click Measurement contacts the site as soon as a link with measurement attributes is clicked.
@MainActor
public struct ProxyBypassGuard {
    public struct Symbols: Sendable {
        public var featuresGetter = SPIPrivacyAdapter.Symbols.webKit.featuresGetter
        public var featureKeyGetter = SPIPrivacyAdapter.Symbols.webKit.featureKeyGetter
        public var featureSetter = SPIPrivacyAdapter.Symbols.webKit.featureSetter
        public var featureGetter = SPIPrivacyAdapter.Symbols.webKit.featureGetter
        /// Engine features by key, with the name used in the report. An engine that lacks one has nothing to turn off:
        /// macOS 14 and 15 never prefetch names by default, and engines that dropped the key respect the proxy.
        public var features: [(key: String, label: String)] = [
            (SFRSymbolDecoder.decode([0x0D, 0x3F, 0x38, 0x0E, 0x28, 0x3B, 0x34, 0x29, 0x2A, 0x35, 0x28, 0x2E, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E]), "WebTransport"),
            (SFRSymbolDecoder.decode([0x16, 0x33, 0x34, 0x31, 0x1E, 0x14, 0x09, 0x0A, 0x28, 0x3F, 0x3C, 0x3F, 0x2E, 0x39, 0x32, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E]), "DNS prefetch"),
        ]
        /// Click measurement has its own accessors since macOS 12 and is on by default.
        public var clickMeasurementGetter = SFRSymbolDecoder.decode([0x05, 0x2A, 0x28, 0x33, 0x2C, 0x3B, 0x2E, 0x3F, 0x19, 0x36, 0x33, 0x39, 0x31, 0x17, 0x3F, 0x3B, 0x29, 0x2F, 0x28, 0x3F, 0x37, 0x3F, 0x34, 0x2E, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E])
        public var clickMeasurementSetter = SFRSymbolDecoder.decode([0x05, 0x29, 0x3F, 0x2E, 0x0A, 0x28, 0x33, 0x2C, 0x3B, 0x2E, 0x3F, 0x19, 0x36, 0x33, 0x39, 0x31, 0x17, 0x3F, 0x3B, 0x29, 0x2F, 0x28, 0x3F, 0x37, 0x3F, 0x34, 0x2E, 0x1F, 0x34, 0x3B, 0x38, 0x36, 0x3F, 0x3E, 0x60])

        public init() {}

        public static let webKit = Symbols()
    }

    private enum Outcome {
        /// Turned off and read back.
        case closed
        case absent
        case open(String)
    }

    let symbols: Symbols
    private let preferences: @MainActor (WKWebViewConfiguration) -> NSObject

    public init(symbols: Symbols = .webKit) {
        self.init(symbols: symbols, preferences: { $0.preferences })
    }

    /// For tests: replaces the preferences object.
    init(symbols: Symbols, preferences: @escaping @MainActor (WKWebViewConfiguration) -> NSObject) {
        self.symbols = symbols
        self.preferences = preferences
    }

    /// For an environment's configuration and for every pop-up configuration WebKit hands over.
    @discardableResult
    public func apply(to configuration: WKWebViewConfiguration) -> CapabilityState {
        let target = preferences(configuration)
        var outcomes: [(label: String, outcome: Outcome)] = [("Private Click Measurement", turnOffClickMeasurement(target))]
        let all = featuresByKey(of: target)
        for feature in symbols.features {
            // Without the list there is no telling whether the feature is on, so it counts as open.
            outcomes.append((feature.label, all.map { turnOff($0[feature.key], on: target) } ?? .open("feature list unavailable")))
        }

        var closed: [String] = [], absent: [String] = [], open: [String] = []
        for item in outcomes {
            switch item.outcome {
            case .closed: closed.append(item.label)
            case .absent: absent.append(item.label)
            case .open(let reason): open.append("\(item.label) (\(reason))")
            }
        }
        let separator = L10n.text("、")
        guard open.isEmpty else { return .degraded(L10n.text("这些功能会绕过代理，但没能关掉：%@", open.joined(separator: separator))) }
        var notes: [String] = []
        if !closed.isEmpty { notes.append(L10n.text("已关闭会绕过代理的功能：%@", closed.joined(separator: separator))) }
        if !absent.isEmpty { notes.append(L10n.text("本机引擎没有：%@", absent.joined(separator: separator))) }
        return .active(notes.joined(separator: L10n.text("；")))
    }

    /// nil unless every entry tells its key: an entry without one could be the feature that has to be turned off.
    private func featuresByKey(of target: NSObject) -> [String: NSObject]? {
        guard let cls = (type(of: target) as AnyObject) as? NSObject,
              case .success(let value?) = SPIRuntimeBridge.getObject(symbols.featuresGetter, on: cls),
              let list = value as? [NSObject], !list.isEmpty else { return nil }
        var features: [String: NSObject] = [:]
        for item in list {
            guard case .success(let value?) = SPIRuntimeBridge.getObject(symbols.featureKeyGetter, on: item),
                  let key = value as? String else { return nil }
            features[key] = item
        }
        return features
    }

    private func turnOff(_ feature: NSObject?, on target: NSObject) -> Outcome {
        guard let feature else { return .absent }
        if case .failure(let failure) = SPIRuntimeBridge.setBool(false, symbols.featureSetter, with: feature, on: target) {
            return .open(String(describing: failure))
        }
        return Self.outcome(ofReading: SPIRuntimeBridge.getBool(symbols.featureGetter, with: feature, on: target))
    }

    private func turnOffClickMeasurement(_ target: NSObject) -> Outcome {
        if case .failure(let failure) = SPIRuntimeBridge.setBool(false, symbols.clickMeasurementSetter, on: target) {
            return .open(String(describing: failure))
        }
        return Self.outcome(ofReading: SPIRuntimeBridge.getBool(symbols.clickMeasurementGetter, on: target))
    }

    private static func outcome(ofReading result: Result<Bool, SPICallFailure>) -> Outcome {
        switch result {
        case .success(false): return .closed
        case .success(true): return .open("still on after writing")
        case .failure(let failure): return .open(String(describing: failure))
        }
    }

    /// Whether this web view belongs to an environment with a proxy.
    public static func isProxied(_ webView: WKWebView) -> Bool {
        !webView.configuration.websiteDataStore.proxyConfigurations.isEmpty
    }

    /// What the share menu gets for a page. For a bare URL macOS loads the page itself to build a preview, outside the
    /// environment's proxy; an item that brings its own title is shown as it is.
    public static func shareItem(for url: URL, title: String?, in webView: WKWebView) -> Any {
        guard isProxied(webView) else { return url }
        let title = title.flatMap { $0.isEmpty ? nil : $0 } ?? url.host ?? url.absoluteString
        return NSPreviewRepresentingActivityItem(item: url, title: title, image: nil, icon: nil)
    }

    /// Why a proxied environment must not open pages: something that bypasses the proxy could not be turned off.
    /// WebRTC counts only when the environment asked to have it off; leaving it on is the user's choice.
    public static func reasonNotToStart(_ report: PrivacyCapabilityReport) -> String? {
        guard report[.proxy].name == "active" else { return nil }
        for feature in [PrivacyFeature.proxyBypassGuard, .webRTCDisabled] {
            switch report[feature] {
            case .active, .notRequested: continue
            case .degraded, .unverified, .unavailable: return "\(feature.rawValue): \(report[feature].summary)"
            }
        }
        return nil
    }
}

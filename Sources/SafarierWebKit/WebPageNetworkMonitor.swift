import WebKit

/// Counts the requests of a page that are on their way, for "wait until the network is quiet". Public WebKit only reports the
/// load of the page itself, not what its scripts fetch later. The engine reports every request to this object in the app's
/// own process (signatures checked on macOS 15.7, WebKit 20621); pages cannot notice it. Only the address is kept, and only
/// until the request ends.
@MainActor
public final class WebPageNetworkMonitor: NSObject {
    /// The object that a web view reports its requests to.
    static let delegateGetter = SFRSymbolDecoder.decode([0x05, 0x28, 0x3F, 0x29, 0x35, 0x2F, 0x28, 0x39, 0x3F, 0x16, 0x35, 0x3B, 0x3E, 0x1E, 0x3F, 0x36, 0x3F, 0x3D, 0x3B, 0x2E, 0x3F])
    static let delegateSetter = SFRSymbolDecoder.decode([0x05, 0x29, 0x3F, 0x2E, 0x08, 0x3F, 0x29, 0x35, 0x2F, 0x28, 0x39, 0x3F, 0x16, 0x35, 0x3B, 0x3E, 0x1E, 0x3F, 0x36, 0x3F, 0x3D, 0x3B, 0x2E, 0x3F, 0x60])
    /// The number that identifies a request in every report about it.
    static let numberGetter = SFRSymbolDecoder.decode([0x28, 0x3F, 0x29, 0x35, 0x2F, 0x28, 0x39, 0x3F, 0x16, 0x35, 0x3B, 0x3E, 0x13, 0x1E])
    /// The engine's own flag for a web view with requests on their way.
    static let activityGetter = SFRSymbolDecoder.decode([0x05, 0x34, 0x3F, 0x2E, 0x2D, 0x35, 0x28, 0x31, 0x08, 0x3F, 0x2B, 0x2F, 0x3F, 0x29, 0x2E, 0x29, 0x13, 0x34, 0x0A, 0x28, 0x35, 0x3D, 0x28, 0x3F, 0x29, 0x29])

    private weak var webView: WKWebView?
    private var pending: [UInt: (address: String, since: Date)] = [:]
    /// A request that takes longer is a stream or a long poll, or it was given up: WebKit does not report the end of those.
    static let longRunning: TimeInterval = 5
    /// When a request last began or ended.
    public private(set) var lastActivity = Date()
    /// False when this WebKit does not report requests; `isActive` then only knows about loads the engine itself flags.
    public private(set) var isAvailable = false

    public init(webView: WKWebView) {
        self.webView = webView
        super.init()
        // WebKit holds its delegate weakly, and there is only one: never replace somebody else's.
        guard case .success(.none) = SPIRuntimeBridge.getObject(Self.delegateGetter, on: webView) else { return }
        if case .success = SPIRuntimeBridge.setObject(self, Self.delegateSetter, on: webView) { isAvailable = true }
    }

    public var isActive: Bool {
        guard let webView else { return false }
        // The flag also covers requests from before this object existed.
        return !pendingAddresses.isEmpty || (try? SPIRuntimeBridge.getBool(Self.activityGetter, on: webView).get()) == true
    }

    public var pendingAddresses: [String] {
        let now = Date()
        return pending.values.filter { now.timeIntervalSince($0.since) < Self.longRunning }.map { $0.address }
    }

    @objc(webView:resourceLoad:didSendRequest:)
    func webView(_ webView: WKWebView, resourceLoad: NSObject, didSend request: URLRequest) {
        guard let number = try? SPIRuntimeBridge.getUInt(Self.numberGetter, on: resourceLoad).get() else { return }
        lastActivity = Date()
        pending = pending.filter { lastActivity.timeIntervalSince($0.value.since) < Self.longRunning }
        pending[number] = (request.url?.absoluteString ?? "", lastActivity)
    }

    @objc(webView:resourceLoad:didCompleteWithError:response:)
    func webView(_ webView: WKWebView, resourceLoad: NSObject, didCompleteWith error: NSError?, response: URLResponse?) {
        guard let number = try? SPIRuntimeBridge.getUInt(Self.numberGetter, on: resourceLoad).get() else { return }
        pending.removeValue(forKey: number)
        lastActivity = Date()
    }
}

import AppKit
import WebKit

// WebKit has no public way to build the objects it hands to delegates, so tests that need exact control over them use
// subclasses. A plain `init()` leaves the C++ object embedded in each of these classes unconstructed, but their
// `dealloc` destroys it all the same, and WebKit on macOS 26 traps there (signal 5, which ends the whole test process).
// So a stub is never freed: every initializer below keeps one reference to the stub for the life of the test process.
// Use these classes instead of subclassing or creating WebKit's own classes in a test.

private func keepForever(_ stub: NSObject) {
    _ = Unmanaged.passRetained(stub)
}

/// A main frame showing `url`.
final class StubFrame: WKFrameInfo {
    private let url: URL
    private weak var view: WKWebView?

    init(url: URL, webView: WKWebView) {
        self.url = url
        view = webView
        super.init()
        keepForever(self)
    }

    override var isMainFrame: Bool { true }
    override var request: URLRequest { URLRequest(url: url) }
    override var webView: WKWebView? { view }
}

/// `WKSecurityOrigin` has no initializer at all, so the object is made by the Objective-C runtime and its host is attached.
final class StubSecurityOrigin: WKSecurityOrigin {
    private static var hostKey = 0

    static func make(host: String) -> StubSecurityOrigin {
        let stub = class_createInstance(StubSecurityOrigin.self, 0) as! StubSecurityOrigin
        objc_setAssociatedObject(stub, &hostKey, host, .OBJC_ASSOCIATION_RETAIN)
        keepForever(stub)
        return stub
    }

    override var `protocol`: String { "https" }
    override var host: String { objc_getAssociatedObject(self, &Self.hostKey) as? String ?? "" }
    override var port: Int { 0 }
}

/// A frame of `host`, on its own or embedded in another page.
final class StubOriginFrame: WKFrameInfo {
    private let origin: StubSecurityOrigin
    private let main: Bool

    init(host: String, isMainFrame: Bool) {
        origin = .make(host: host)
        main = isMainFrame
        super.init()
        keepForever(self)
    }

    override var isMainFrame: Bool { main }
    override var request: URLRequest { URLRequest(url: URL(string: "https://\(origin.host)/")!) }
    override var securityOrigin: WKSecurityOrigin { origin }
}

/// A click on a link in `frame`. `opensNewView` is a `target=_blank` link, which has no target frame yet.
final class StubLinkClick: WKNavigationAction {
    private let stubRequest: URLRequest
    private let frame: WKFrameInfo
    private let flags: NSEvent.ModifierFlags
    private let opensNewView: Bool

    convenience init(url: URL, frame: WKFrameInfo, flags: NSEvent.ModifierFlags = [], opensNewView: Bool = false) {
        self.init(request: URLRequest(url: url), frame: frame, flags: flags, opensNewView: opensNewView)
    }

    init(request: URLRequest, frame: WKFrameInfo, flags: NSEvent.ModifierFlags = [], opensNewView: Bool = false) {
        stubRequest = request
        self.frame = frame
        self.flags = flags
        self.opensNewView = opensNewView
        super.init()
        keepForever(self)
    }

    override var request: URLRequest { stubRequest }
    override var navigationType: WKNavigationType { .linkActivated }
    override var sourceFrame: WKFrameInfo { frame }
    override var targetFrame: WKFrameInfo? { opensNewView ? nil : frame }
    override var modifierFlags: NSEvent.ModifierFlags { flags }
    override var buttonNumber: Int { 0 }
    override var shouldPerformDownload: Bool { false }
}

/// `window.open` features; without a size the new view opens as a tab.
final class StubWindowFeatures: WKWindowFeatures {
    private let size: NSSize?

    init(size: NSSize? = nil) {
        self.size = size
        super.init()
        keepForever(self)
    }

    override var width: NSNumber? { size.map { NSNumber(value: Double($0.width)) } }
    override var height: NSNumber? { size.map { NSNumber(value: Double($0.height)) } }
}

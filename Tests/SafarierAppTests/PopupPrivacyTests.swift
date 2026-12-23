import XCTest
import AppKit
import WebKit
import SafarierCore
@testable import SafarierWebKit
@testable import Safarier

/// 网页打开的弹窗（window.open / target=_blank）：WebKit 交来的配置原样用，window.opener 还在；
/// 建 WebView 前在它上面对齐页面级隐私设置（高级隐私保护 0x1c1 等），和打开它的网页共用同一个进程池和网站数据存储。
@MainActor
final class PopupPrivacyTests: XCTestCase {
    private var session: BrowserSession?

    override func tearDown() async throws {
        for controller in session?.openControllers ?? [] { controller.window.close() }
        session = nil
    }

    @discardableResult
    private func spin(_ timeout: TimeInterval = 10, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return condition()
    }

    private func evaluate(_ script: String, in webView: WKWebView) -> Any? {
        var result: Any?
        var done = false
        webView.evaluateJavaScript(script) { value, _ in result = value; done = true }
        spin { done }
        return result
    }

    private let processPoolGetter = SFRSymbolDecoder.decode([0x2A, 0x28, 0x35, 0x39, 0x3F, 0x29, 0x29, 0x0A, 0x35, 0x35, 0x36])

    func testWindowOpenKeepsOpenerAndAlignsAdvancedPrivacy() throws {
        _ = NSApplication.shared
        let profile = Profile(name: "popup", mode: .ephemeral, timeZoneIdentifier: "Asia/Tokyo")
        // 时区让会话用上自己的进程池：弹窗必须还在这个进程池里。字体白名单要遍历字体，这里不需要。
        let features: SPIFeatures = [.fingerprintingProtections, .engineTimeZone, .safariAPIs, .disableWebRTC]
        let privacy = CompositePrivacyAdapter([PublicAPIPrivacyAdapter(), SPIPrivacyAdapter(features: features)])
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), privacy: privacy)
            .make(profile: profile, proxy: nil, processLanguages: [])
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics())
        self.session = session
        XCTAssertNil(session.lastPopupReport)

        let opener = session.openWindow(url: nil)
        opener.webView.loadHTMLString("<!doctype html><title>opener</title>", baseURL: URL(string: "https://opener.example.invalid/"))
        XCTAssertTrue(spin { opener.webView.url != nil && !opener.webView.isLoading })
        let opened = evaluate("(() => { const w = window.open('', '_blank'); return w !== null && w.opener === window; })()", in: opener.webView) as? Bool
        XCTAssertEqual(opened, true, "弹窗用 WebKit 交来的配置建，window.opener 指回打开它的网页")
        XCTAssertTrue(spin { session.openControllers.count == 2 })
        let popup = try XCTUnwrap(session.openControllers.first { $0 !== opener })
        XCTAssertTrue(popup.isPopup)

        let popupReport = try XCTUnwrap(session.lastPopupReport, "建弹窗 WebView 之前对齐过页面级设置")
        XCTAssertEqual(popupReport[.advancedPrivacyProtections].name, "active", popupReport[.advancedPrivacyProtections].summary)
        XCTAssertEqual(popupReport[.safariAPIs].name, session.report[.safariAPIs].name)
        XCTAssertEqual(popupReport[.webRTCDisabled].name, session.report[.webRTCDisabled].name)
        XCTAssertEqual(popupReport[.timeZone], .unavailable("未评估"), "时区在进程池上，弹窗不重设")

        let configuration = popup.webView.configuration
        let sessionPool = try SPIRuntimeBridge.getObject(processPoolGetter, on: session.configuration).get()
        XCTAssertTrue(try SPIRuntimeBridge.getObject(processPoolGetter, on: configuration).get() === sessionPool, "和打开它的网页同一个进程池")
        XCTAssertTrue(configuration.websiteDataStore === session.configuration.websiteDataStore, "同一个网站数据存储")

        let symbols = SPIPrivacyAdapter.Symbols.webKit
        if WKWebpagePreferences.instancesRespond(to: NSSelectorFromString(symbols.networkPolicySetter)) {
            let policy = try SPIRuntimeBridge.getUInt(symbols.networkPolicyGetter, on: configuration.defaultWebpagePreferences).get()
            XCTAssertEqual(policy & 0x1C1, 0x1C1)
            if WKWebpagePreferences.instancesRespond(to: NSSelectorFromString(symbols.networkPolicyEnabledGetter)) {
                XCTAssertTrue(try SPIRuntimeBridge.getBool(symbols.networkPolicyEnabledGetter, on: configuration.defaultWebpagePreferences).get())
            }
        }

        XCTAssertEqual(evaluate("window.opener !== null", in: popup.webView) as? Bool, true, "弹窗里也能拿到 window.opener")
        let probe = "[typeof ApplePaySession, typeof RTCPeerConnection, Intl.DateTimeFormat().resolvedOptions().timeZone].join('|')"
        let openerSees = try XCTUnwrap(evaluate(probe, in: opener.webView) as? String)
        XCTAssertEqual(evaluate(probe, in: popup.webView) as? String, openerSees, "弹窗和打开它的网页看到的 Safari 接口、WebRTC、时区一致")
        XCTAssertTrue(openerSees.hasSuffix("|Asia/Tokyo"), openerSees)
    }

    /// Force-click previews and the share menu's own preview load pages outside the environment's proxy.
    func testProxiedWindowsDoNotLetTheSystemLoadPages() throws {
        _ = NSApplication.shared
        let proxy = ProxySettings(name: "x", kind: .socks5, host: "127.0.0.1", port: 20001)
        let page = try XCTUnwrap(URL(string: "https://shared.example.invalid/"))
        for proxied in [true, false] {
            let profile = Profile(name: "share", mode: .ephemeral, proxyID: proxied ? proxy.id : nil)
            let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore())
                .make(profile: profile, proxy: proxied ? proxy : nil, processLanguages: [])
            let session = BrowserSession(profile: profile, output: output, outboundDescription: "x", diagnostics: SPIDiagnostics())
            self.session = session
            let controller = session.openWindow(url: nil)
            XCTAssertEqual(controller.webView.allowsLinkPreview, !proxied)

            controller.webView.loadHTMLString("<!doctype html><title>Shared</title>", baseURL: page)
            XCTAssertTrue(spin { controller.displayURL == page && controller.webView.title == "Shared" })
            let items = controller.items(for: NSSharingServicePickerToolbarItem(itemIdentifier: .init("share")))
            XCTAssertEqual(items.count, 1)
            if proxied {
                let item = try XCTUnwrap(items.first as? NSPreviewRepresentingActivityItem, "a bare link makes macOS load the page")
                XCTAssertEqual(item.item as? URL, page)
                XCTAssertEqual(item.title, "Shared")
            } else {
                XCTAssertEqual(items.first as? URL, page)
            }
            controller.window.close()
        }
    }

    private func proxiedOutput(features: SPIFeatures) throws -> (profile: Profile, output: WebViewConfigurationFactory.Output) {
        let proxy = ProxySettings(name: "x", kind: .socks5, host: "127.0.0.1", port: 20001)
        let profile = Profile(name: "p", mode: .ephemeral, proxyID: proxy.id, spi: features)
        let privacy = RunnerMain.privacyAdapter(features: features, diagnostics: SPIDiagnostics())
        return (profile, try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), privacy: privacy)
            .make(profile: profile, proxy: proxy, processLanguages: []))
    }

    /// A proxied environment does not open a pop-up in which something could still go around the proxy.
    func testPopupWithAnOpenBypassIsRefused() throws {
        _ = NSApplication.shared
        let (profile, output) = try proxiedOutput(features: [.disableWebRTC])
        for open in [nil, PrivacyFeature.proxyBypassGuard, .webRTCDisabled] {
            let session = BrowserSession(profile: profile, output: .init(
                configuration: output.configuration, extensionRuntime: nil, userScriptRuntime: nil, report: output.report,
                preparePopup: { popup in
                    var report = output.preparePopup(popup)
                    if let open { report.set(.degraded("still on"), for: open) }
                    return report
                },
                prepareNavigationPreferences: output.prepareNavigationPreferences
            ), outboundDescription: "x", diagnostics: SPIDiagnostics())
            self.session = session
            let opener = session.openWindow(url: nil)
            opener.webView.loadHTMLString("<!doctype html><title>opener</title>", baseURL: URL(string: "https://opener.example.invalid/"))
            XCTAssertTrue(spin { opener.webView.url != nil && !opener.webView.isLoading })
            let opened = evaluate("window.open('', '_blank') !== null", in: opener.webView) as? Bool
            XCTAssertEqual(opened, open == nil, "\(open?.rawValue ?? "closed")")
            XCTAssertEqual(session.openControllers.count, open == nil ? 2 : 1, "\(open?.rawValue ?? "closed")")
            for controller in session.openControllers { controller.window.close() }
        }
    }

    /// Turning privacy features off, or leaving WebRTC on, is the user's choice and must not keep a proxied environment
    /// from starting. Uses the adapters the Runner uses.
    func testProxiedEnvironmentStartsWithPrivacyFeaturesOff() throws {
        let choices: [SPIFeatures] = [[], .defaultFeatures, .defaultProxiedFeatures, .all.subtracting(.disableWebRTC)]
        for features in choices {
            let features = features.subtracting(.fontAllowlist)
            let (_, output) = try proxiedOutput(features: features)
            XCTAssertNil(ProxyBypassGuard.reasonNotToStart(output.report), features.description)
            XCTAssertEqual(output.report[.webRTCDisabled].name, features.contains(.disableWebRTC) ? "active" : "notRequested", features.description)
            var popup = output.preparePopup(WKWebViewConfiguration())
            popup.set(output.report[.proxy], for: .proxy)
            XCTAssertNil(ProxyBypassGuard.reasonNotToStart(popup), "pop-up, \(features.description)")
        }
    }
}

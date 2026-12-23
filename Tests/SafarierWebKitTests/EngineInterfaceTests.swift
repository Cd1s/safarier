import WebKit
import XCTest
@testable import SafarierWebKit

/// Every private WebKit method that Safarier calls, with the type encoding it expects. The suite runs on macOS 15, 26 and
/// 27, so a method that a new system drops or changes shows up here first; docs/compatibility.md explains each entry.
/// The app itself checks the same things before every call and falls back.
@MainActor
final class EngineInterfaceTests: XCTestCase {
    private enum Shape {
        static let getBool = "B16@0:8", setBool = "v20@0:8B16"
        static let getUInt = "Q16@0:8", setUInt = "v24@0:8Q16"
        static let getDouble = "d16@0:8", setDouble = "v24@0:8d16"
        static let getObject = "@16@0:8", setObject = "v24@0:8@16"
        static let call = "v16@0:8", callWithBlock = "v24@0:8@?16", initWithObject = "@24@0:8@16"
    }

    private func check(_ cls: AnyClass?, _ methods: [(String, String)], line: UInt = #line) {
        guard let cls else { return XCTFail("the class is missing", line: line) }
        for (number, (selector, shape)) in methods.enumerated() {
            let found = class_getInstanceMethod(cls, NSSelectorFromString(selector)).flatMap { method_getTypeEncoding($0) }
            XCTAssertEqual(found.map { String(cString: $0) }, shape, "\(cls), method \(number + 1) of this list", line: line)
        }
    }

    private let adapter = SPIPrivacyAdapter.Symbols.webKit

    func testPreferences() {
        let guarded = ProxyBypassGuard.Symbols.webKit
        check(WKPreferences.self, [
            (adapter.peerConnectionGetter, Shape.getBool), (adapter.peerConnectionSetter, Shape.setBool),
            (guarded.clickMeasurementGetter, Shape.getBool), (guarded.clickMeasurementSetter, Shape.setBool),
            (adapter.applePayDisclosureGetter, Shape.getBool), (adapter.applePayDisclosureSetter, Shape.setBool),
            (adapter.userInstalledFontsGetter, Shape.getBool), (adapter.userInstalledFontsSetter, Shape.setBool),
            (WebViewSPI.developerExtrasGetter, Shape.getBool), (WebViewSPI.developerExtrasSetter, Shape.setBool),
            (adapter.featureGetter, "B24@0:8@16"), (adapter.featureSetter, "v28@0:8B16@20"),
        ])
        check(WKPreferences.self, adapter.safariAPISwitches.flatMap { [($0.getter, Shape.getBool), ($0.setter, Shape.setBool)] })
        check(WKPreferences.self, adapter.safariBehaviorSwitches.flatMap { [($0.getter, Shape.getBool), ($0.setter, Shape.setBool)] })
        check(object_getClass(WKPreferences.self), [(adapter.featuresGetter, Shape.getObject)])
        check(WKWebpagePreferences.self, [
            (adapter.networkPolicyGetter, Shape.getUInt), (adapter.networkPolicySetter, Shape.setUInt),
            (adapter.networkPolicyEnabledGetter, Shape.getBool),
        ])
    }

    /// Which engine features exist depends on the version. Those that would bypass a proxy must be found by their key
    /// wherever the engine has them, because a key that is not in the list counts as "nothing to turn off".
    func testEngineFeatures() throws {
        let list = try XCTUnwrap(try SPIRuntimeBridge.getObject(adapter.featuresGetter, on: XCTUnwrap(WKPreferences.self as AnyObject as? NSObject)).get() as? [NSObject])
        XCTAssertFalse(list.isEmpty)
        let keys = Set(try list.map { try XCTUnwrap(try SPIRuntimeBridge.getObject(adapter.featureKeyGetter, on: $0).get() as? String) })
        func expect(_ key: String, _ label: String, line: UInt = #line) {
            XCTAssertTrue(keys.contains(key), "\(label) is not in the engine's feature list", line: line)
        }
        expect(adapter.webGPUFeatureKeys[0], "WebGPU")
        expect(adapter.authenticationFeatureKeys[0], "WebAuthn")
        if #available(macOS 15.4, *) {
            expect(adapter.webGPUFeatureKeys[1], "WebGPU HDR")
            expect(adapter.legacyEventFeatureKeys[0], "legacy DOM events")
            expect(adapter.authenticationFeatureKeys[1], "WebAuthn through system services")
        }
        let bypassing = ProxyBypassGuard.Symbols.webKit.features
        if #available(macOS 26.4, *) { expect(bypassing[0].key, bypassing[0].label) }
        // macOS 27 has no switch for this any more: the engine does not prefetch names when a proxy is set.
        if #available(macOS 27.0, *) {} else if #available(macOS 26.0, *) { expect(bypassing[1].key, bypassing[1].label) }
    }

    func testProcessPoolAndDataStore() {
        check(NSClassFromString(adapter.processPoolConfigurationClass), [
            (adapter.timeZoneGetter, Shape.getObject), (adapter.timeZoneSetter, Shape.setObject),
        ])
        check(NSClassFromString(adapter.processPoolClass), [
            (adapter.processPoolInitializer, Shape.initWithObject), (adapter.processPoolConfigurationGetter, Shape.getObject),
        ])
        check(WKWebViewConfiguration.self, [(adapter.processPoolGetter, Shape.getObject), (adapter.processPoolSetter, Shape.setObject)])
        let store = DataStoreManager.Symbols.webKit
        check(NSClassFromString(store.configurationClass), [(store.nonPersistentInitializer, Shape.getObject)])
        check(NSClassFromString(store.configurationClass), store.configurationSwitches.flatMap { [($0.getter, Shape.getBool), ($0.setter, Shape.setBool)] })
        check(WKWebsiteDataStore.self, [
            (store.storeInitializer, Shape.initWithObject), (store.statisticsGetter, Shape.getBool), (store.statisticsSetter, Shape.setBool),
        ])
    }

    func testWebView() throws {
        check(WKWebView.self, [
            (DeviceSimulation.getter, Shape.getDouble), (DeviceSimulation.setter, Shape.setDouble),
            (WebViewSPI.textZoomGetter, Shape.getDouble), (WebViewSPI.textZoomSetter, Shape.setDouble),
            (WebViewSPI.inspectorGetter, Shape.getObject), (WebViewSPI.mainResourceData, Shape.callWithBlock),
        ])
        let inspector = try XCTUnwrap(try SPIRuntimeBridge.getObject(WebViewSPI.inspectorGetter, on: WKWebView()).get())
        check(object_getClass(inspector), [
            (WebViewSPI.InspectorAction.show.rawValue, Shape.call), (WebViewSPI.InspectorAction.showConsole.rawValue, Shape.call),
            (WebViewSPI.InspectorAction.close.rawValue, Shape.call), ("isVisible", Shape.getBool),
        ])
    }

    /// The frame list and the request monitor of the agent commands.
    func testAgentInterfaces() {
        check(WKWebView.self, [
            // The frame list, the request delegate and the "is loading" flag.
            (SFRSymbolDecoder.decode([0x05, 0x3C, 0x28, 0x3B, 0x37, 0x3F, 0x29, 0x60]), Shape.callWithBlock),
            (SFRSymbolDecoder.decode([0x05, 0x28, 0x3F, 0x29, 0x35, 0x2F, 0x28, 0x39, 0x3F, 0x16, 0x35, 0x3B, 0x3E, 0x1E, 0x3F, 0x36, 0x3F, 0x3D, 0x3B, 0x2E, 0x3F]), Shape.getObject),
            (SFRSymbolDecoder.decode([0x05, 0x29, 0x3F, 0x2E, 0x08, 0x3F, 0x29, 0x35, 0x2F, 0x28, 0x39, 0x3F, 0x16, 0x35, 0x3B, 0x3E, 0x1E, 0x3F, 0x36, 0x3F, 0x3D, 0x3B, 0x2E, 0x3F, 0x60]), Shape.setObject),
            (SFRSymbolDecoder.decode([0x05, 0x34, 0x3F, 0x2E, 0x2D, 0x35, 0x28, 0x31, 0x08, 0x3F, 0x2B, 0x2F, 0x3F, 0x29, 0x2E, 0x29, 0x13, 0x34, 0x0A, 0x28, 0x35, 0x3D, 0x28, 0x3F, 0x29, 0x29]), Shape.getBool),
        ])
        check(WKFrameInfo.self, [(SFRSymbolDecoder.decode([0x05, 0x32, 0x3B, 0x34, 0x3E, 0x36, 0x3F]), Shape.getObject)])
        check(NSClassFromString(SFRSymbolDecoder.decode([0x05, 0x0D, 0x11, 0x1C, 0x28, 0x3B, 0x37, 0x3F, 0x0E, 0x28, 0x3F, 0x3F, 0x14, 0x35, 0x3E, 0x3F])), [("info", Shape.getObject), ("childFrames", Shape.getObject)])
        check(NSClassFromString(SFRSymbolDecoder.decode([0x05, 0x0D, 0x11, 0x08, 0x3F, 0x29, 0x35, 0x2F, 0x28, 0x39, 0x3F, 0x16, 0x35, 0x3B, 0x3E, 0x13, 0x34, 0x3C, 0x35])), [
            (SFRSymbolDecoder.decode([0x28, 0x3F, 0x29, 0x35, 0x2F, 0x28, 0x39, 0x3F, 0x16, 0x35, 0x3B, 0x3E, 0x13, 0x1E]), Shape.getUInt),
        ])
    }

    // MARK: - Without the interfaces

    /// A web view of an engine that lacks some of the methods. The bridge remembers per class which methods it has checked,
    /// so every test uses a class of its own.
    private class BareWebView: WKWebView {
        nonisolated(unsafe) static var hidden: Set<String> = []
        override func responds(to selector: Selector!) -> Bool {
            !Self.hidden.contains(NSStringFromSelector(selector)) && super.responds(to: selector)
        }
    }

    private final class WebViewWithoutMenuInterfaces: BareWebView {}
    private final class WebViewWithoutRatioSetter: BareWebView {}
    private final class WebViewWithoutRatioGetter: BareWebView {}

    private final class BarePreferences: WKPreferences {
        nonisolated(unsafe) static var hidden: Set<String> = []
        override func responds(to selector: Selector!) -> Bool {
            !Self.hidden.contains(NSStringFromSelector(selector)) && super.responds(to: selector)
        }
    }

    override func tearDown() {
        BareWebView.hidden = []
        BarePreferences.hidden = []
        super.tearDown()
    }

    func testWindowMenuInterfacesAreOptional() {
        BareWebView.hidden = [WebViewSPI.textZoomGetter, WebViewSPI.textZoomSetter, WebViewSPI.inspectorGetter, WebViewSPI.mainResourceData]
        let webView = WebViewWithoutMenuInterfaces()
        XCTAssertNil(WebViewSPI.textZoomFactor(of: webView))
        XCTAssertFalse(WebViewSPI.setTextZoomFactor(2, on: webView))
        XCTAssertFalse(WebViewSPI.hasInspector(webView))
        XCTAssertFalse(WebViewSPI.isInspectorVisible(webView))
        guard case .failure(.missingSelector) = WebViewSPI.inspector(.show, on: webView) else { return XCTFail("the inspector cannot open") }
        // The caller shows the DOM instead when this fails, so the completion must not run as well.
        let started = WebViewSPI.mainResourceData(of: webView) { _ in XCTFail("no data can arrive") }
        guard case .failure(.missingSelector) = started else { return XCTFail("the page source cannot be read") }

        BarePreferences.hidden = [WebViewSPI.developerExtrasGetter, WebViewSPI.developerExtrasSetter]
        let preferences = BarePreferences()
        XCTAssertFalse(WebViewSPI.setDeveloperExtrasEnabled(true, on: preferences))
        XCTAssertFalse(WebViewSPI.isDeveloperExtrasEnabled(on: preferences))
    }

    func testPixelRatioInterfaceIsOptional() {
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        BareWebView.hidden = [DeviceSimulation.setter]
        let state = simulation.apply(to: WebViewWithoutRatioSetter())
        XCTAssertEqual(state.name, "unavailable", state.summary)
    }

    /// Written but not readable: the page may well see the new ratio, but nothing confirms it.
    func testPixelRatioThatCannotBeReadBackIsNotCalledActive() {
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        BareWebView.hidden = [DeviceSimulation.getter]
        let state = simulation.apply(to: WebViewWithoutRatioGetter())
        XCTAssertEqual(state.name, "unverified", state.summary)
    }
}

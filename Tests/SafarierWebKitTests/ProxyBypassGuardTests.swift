import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit

@MainActor
final class ProxyBypassGuardTests: XCTestCase {
    /// Stands in for one entry of the engine's feature list.
    private final class Feature: NSObject {
        @objc(safarierMockFeatureKey) let key: String
        init(_ key: String) { self.key = key }
    }

    private final class Preferences: NSObject {
        nonisolated(unsafe) static let list = [Feature("unrelated"), Feature("transport"), Feature("prefetch")]
        var on: Set<String> = ["unrelated", "transport", "prefetch", "measurement"]
        var ignored: Set<String> = []

        private func set(_ key: String, _ enabled: Bool) {
            guard !ignored.contains(key) else { return }
            if enabled { on.insert(key) } else { on.remove(key) }
        }

        @objc(safarierMockFeatureList) static func features() -> NSArray { list as NSArray }
        @objc(safarierMockFeatureEnabled:) func isEnabled(_ feature: NSObject) -> Bool { on.contains((feature as? Feature)?.key ?? "") }
        @objc(setSafarierMockEnabled:feature:) func setEnabled(_ enabled: Bool, feature: NSObject) { set((feature as? Feature)?.key ?? "", enabled) }
        @objc(safarierMockMeasurement) func isMeasuring() -> Bool { on.contains("measurement") }
        @objc(setSafarierMockMeasurement:) func setMeasuring(_ enabled: Bool) { set("measurement", enabled) }
    }

    private var symbols: ProxyBypassGuard.Symbols {
        var symbols = ProxyBypassGuard.Symbols.webKit
        symbols.featuresGetter = "safarierMockFeatureList"
        symbols.featureKeyGetter = "safarierMockFeatureKey"
        symbols.featureGetter = "safarierMockFeatureEnabled:"
        symbols.featureSetter = "setSafarierMockEnabled:feature:"
        symbols.features = [("transport", "WebTransport"), ("prefetch", "DNS prefetch")]
        symbols.clickMeasurementGetter = "safarierMockMeasurement"
        symbols.clickMeasurementSetter = "setSafarierMockMeasurement:"
        return symbols
    }

    private func apply(_ preferences: NSObject, symbols: ProxyBypassGuard.Symbols? = nil) -> CapabilityState {
        ProxyBypassGuard(symbols: symbols ?? self.symbols, preferences: { _ in preferences }).apply(to: WKWebViewConfiguration())
    }

    func testTurnsOffOnlyTheBypassingFeatures() {
        let preferences = Preferences()
        let state = apply(preferences)
        guard case .active = state else { return XCTFail(state.summary) }
        XCTAssertEqual(preferences.on, ["unrelated"])
    }

    func testIgnoredWriteIsReportedAsOpen() {
        for (key, label) in [("transport", "WebTransport"), ("prefetch", "DNS prefetch"), ("measurement", "Private Click Measurement")] {
            let preferences = Preferences()
            preferences.ignored = [key]
            guard case .degraded(let text) = apply(preferences) else { XCTFail("\(label): an ignored write must not pass"); continue }
            XCTAssertTrue(text.contains(label), text)
        }
    }

    /// An engine without a feature has nothing to turn off. An engine whose feature list cannot be read is not trusted.
    func testMissingFeatureIsFineButMissingListIsNot() {
        var absent = symbols
        absent.features = [("not-in-the-list", "WebTransport")]
        guard case .active(let text) = apply(Preferences(), symbols: absent) else { return XCTFail() }
        XCTAssertTrue(text.contains("WebTransport"), text)

        var unreadable = symbols
        unreadable.featuresGetter = "safarierNoSuchFeatureList"
        guard case .degraded = apply(Preferences(), symbols: unreadable) else { return XCTFail() }

        var nameless = symbols
        nameless.featureKeyGetter = "safarierNoSuchFeatureKey"
        guard case .degraded = apply(Preferences(), symbols: nameless) else { return XCTFail("features without a key are not absent") }

        var unmeasured = symbols
        unmeasured.clickMeasurementSetter = "safarierNoSuchSetter:"
        guard case .degraded = apply(Preferences(), symbols: unmeasured) else { return XCTFail() }
    }

    func testRealEngineIsClosedInProxiedEnvironmentsOnly() throws {
        let proxy = ProxySettings(name: "x", kind: .socks5, host: "127.0.0.1", port: 20001)
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil)
        let measurement = ProxyBypassGuard.Symbols.webKit.clickMeasurementGetter

        let proxied = try factory.make(profile: Profile(name: "p", mode: .ephemeral, proxyID: proxy.id), proxy: proxy, processLanguages: [])
        guard case .active = proxied.report[.proxyBypassGuard] else { return XCTFail(proxied.report[.proxyBypassGuard].summary) }
        XCTAssertFalse(try SPIRuntimeBridge.getBool(measurement, on: proxied.configuration.preferences).get())
        let popup = WKWebViewConfiguration()
        guard case .active = proxied.preparePopup(popup)[.proxyBypassGuard] else { return XCTFail("pop-ups must be closed too") }
        XCTAssertFalse(try SPIRuntimeBridge.getBool(measurement, on: popup.preferences).get())

        let direct = try factory.make(profile: Profile(name: "d", mode: .ephemeral), proxy: nil, processLanguages: [])
        XCTAssertEqual(direct.report[.proxyBypassGuard], .notRequested)
        XCTAssertTrue(try SPIRuntimeBridge.getBool(measurement, on: direct.configuration.preferences).get())
    }

    // MARK: - Fail closed

    func testProxiedEnvironmentDoesNotStartWithAnOpenBypass() {
        var report = PrivacyCapabilityReport()
        report.set(.active("socks5 127.0.0.1:1"), for: .proxy)
        report.set(.active("closed"), for: .proxyBypassGuard)
        report.set(.active("off"), for: .webRTCDisabled)
        XCTAssertNil(ProxyBypassGuard.reasonNotToStart(report))

        for state in [CapabilityState.degraded("x"), .unavailable("x"), .unverified("x")] {
            for feature in [PrivacyFeature.proxyBypassGuard, .webRTCDisabled] {
                var open = report
                open.set(state, for: feature)
                XCTAssertNotNil(ProxyBypassGuard.reasonNotToStart(open), "\(feature) \(state)")
            }
        }

        var chosen = report
        chosen.set(.notRequested, for: .webRTCDisabled)
        XCTAssertNil(ProxyBypassGuard.reasonNotToStart(chosen), "the user left WebRTC on")

        var direct = PrivacyCapabilityReport()
        direct.set(.notRequested, for: .proxy)
        direct.set(.unavailable("x"), for: .webRTCDisabled)
        XCTAssertNil(ProxyBypassGuard.reasonNotToStart(direct), "nothing to bypass without a proxy")
    }
}

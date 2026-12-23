import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit

/// Can the system WebKit send WebRTC through the environment's proxy? Evidence for docs/webrtc.md.
/// Only packets count: a datagram or connection at the lab's STUN and TURN ports either comes from the proxy or not.
@MainActor
final class WebRTCRoutingTests: XCTestCase {
    /// Engine settings that could influence ICE sockets, by feature key.
    private static let keys = [
        "WebRTCSocketsProxyingEnabled", "ICECandidateFilteringEnabled", "EnumeratingAllNetworkInterfacesEnabled",
        "EnumeratingVisibleNetworkInterfacesEnabled", "WebRTCInterfaceMonitoringViaNWEnabled", "WebRTCPlatformTCPSocketsEnabled",
        "WebRTCPlatformUDPSocketsEnabled", "WebRTCSocketsServiceClassEnabled", "WebRTCRelayBypassDisabled",
        "WebRTCDNSResolutionBySocketEnabled",
    ]

    private func features() throws -> [String: NSObject] {
        let symbols = SPIPrivacyAdapter.Symbols.webKit
        let list = try SPIRuntimeBridge.getObject(symbols.featuresGetter, on: (WKPreferences.self as AnyObject) as! NSObject).get() as? [NSObject] ?? []
        var result: [String: NSObject] = [:]
        for item in list {
            if let key = try SPIRuntimeBridge.getObject(symbols.featureKeyGetter, on: item).get() as? String { result[key] = item }
        }
        return result
    }

    private struct Variant {
        var name: String
        /// Feature key → value to write.
        var settings: [String: Bool] = [:]
        /// Set the proxy a second time through the old per-session proxy dictionary, which other engine code still reads.
        var legacyProxy = false
    }

    /// Set `SAFARIER_RTC_ALL_SETTINGS=1` to also try every setting on its own in both positions (about 80 seconds).
    private func variants(_ present: [String]) -> [Variant] {
        var result = [
            Variant(name: "defaults"),
            Variant(name: "all on", settings: Dictionary(uniqueKeysWithValues: present.map { ($0, true) })),
            Variant(name: "all off", settings: Dictionary(uniqueKeysWithValues: present.map { ($0, false) })),
            Variant(name: "legacy proxy dictionary", legacyProxy: true),
        ]
        if ProcessInfo.processInfo.environment["SAFARIER_RTC_ALL_SETTINGS"] == "1" {
            for key in present { result += [true, false].map { Variant(name: "\(key)=\($0)", settings: [key: $0]) } }
        }
        return result
    }

    /// If this fails, the system WebKit has learned to proxy WebRTC and docs/webrtc.md needs an update.
    func testNoEngineSettingRoutesICEThroughTheProxy() async throws {
        let features = try features()
        let present = Self.keys.filter { features[$0] != nil }
        print("RTC| WebKit \(SafarierWebKitInfo.systemWebKitVersion ?? "?") settings present: \(present)")
        let all = LeakLab.Proxy.allCases.flatMap { kind in variants(present).map { (kind: kind, variant: $0) } }
        // Labs mostly wait for ICE, so several run at once.
        for start in stride(from: 0, to: all.count, by: 8) {
            var labs: [(name: String, lab: LeakLab)] = []
            var failure: Error?
            do {
                for (kind, variant) in all[start..<min(start + 8, all.count)] {
                    let lab = try await LeakLab(proxy: kind, features: [.safariAPIs]) { self.configure($0, variant, features) }
                    labs.append(("\(kind.rawValue) | \(variant.name)", lab))
                    try XCTSkipIf(lab.names == nil, "needs a name server for test domains, which only the CI runner can install")
                    try await lab.loadPage("https")
                    try await lab.startChannels(["webrtc"])
                }
                for (name, lab) in labs {
                    await lab.settle(until: ["webrtc-stun", "webrtc-turn"])
                    let candidates = try await lab.browser.run("JSON.stringify(candidates.map(c => c.split(' ').slice(2, 8).join(' ')))")
                    let stun = lab.observe("webrtc-stun"), turn = lab.observe("webrtc-turn")
                    print("RTC| \(name) | stun \(stun.summary) (\(lab.stun.datagrams.count)) | turn-tcp \(turn.summary) | direct TCP \(lab.directConnections) | UDP associations \(lab.proxy?.udpAssociations ?? -1) | \(candidates)")
                    XCTAssertTrue(stun.direct, "\(name): STUN")
                    XCTAssertFalse(stun.proxied || turn.proxied, "\(name): ICE reached the proxy")
                    XCTAssertTrue(turn.direct, "\(name): TURN over TCP")
                    // The TURN port sees the start of a STUN-format Allocate request, not just any connection.
                    let opening = [UInt8](lab.origin.opening("webrtc-turn") ?? Data())
                    XCTAssertTrue(opening.starts(with: [0, 3]) && opening.dropFirst(4).starts(with: [0x21, 0x12, 0xA4, 0x42]), "\(name): \(opening.prefix(8))")
                }
            } catch {
                failure = error
            }
            for (_, lab) in labs { await lab.tearDown() }
            if let failure { throw failure }
        }
    }

    private func configure(_ configuration: WKWebViewConfiguration, _ variant: Variant, _ features: [String: NSObject]) {
        for (key, value) in variant.settings {
            guard let feature = features[key] else { continue }
            _ = SPIRuntimeBridge.setBool(value, SPIPrivacyAdapter.Symbols.webKit.featureSetter, with: feature, on: configuration.preferences)
        }
        guard variant.legacyProxy, let proxy = configuration.websiteDataStore.proxyConfigurations.first else { return }
        let symbols = DataStoreManager.Symbols.webKit
        guard case .success(let session) = SPIRuntimeBridge.allocInit(className: symbols.configurationClass, initializer: symbols.nonPersistentInitializer) else {
            return XCTFail("no data store configuration")
        }
        // Dead ports: the page loads through the regular setting, so a socket that reads the dictionary fails to connect.
        let dictionary: NSDictionary = [
            "SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 9, "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 9,
        ]
        guard case .success = SPIRuntimeBridge.setObject(dictionary, "setProxyConfiguration:", on: session),
              case .success(let object) = SPIRuntimeBridge.allocInit(className: "WKWebsiteDataStore", initializer: symbols.storeInitializer, argument: session),
              let store = object as? WKWebsiteDataStore else { return XCTFail("no legacy proxy setting") }
        store.proxyConfigurations = [proxy]
        configuration.websiteDataStore = store
    }
}

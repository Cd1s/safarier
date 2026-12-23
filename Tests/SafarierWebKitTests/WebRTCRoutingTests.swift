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

    /// Every setting on its own in both positions, for each proxy type.
    func testNoEngineSettingRoutesICEThroughTheProxy() async throws {
        let symbols = SPIPrivacyAdapter.Symbols.webKit
        let features = try features()
        let present = Self.keys.filter { features[$0] != nil }
        print("RTC| WebKit \(SafarierWebKitInfo.systemWebKitVersion ?? "?") settings present: \(present)")
        var variants: [(name: String, key: String?, value: Bool)] = [("defaults", nil, false)]
        for key in present { variants += [("\(key)=on", key, true), ("\(key)=off", key, false)] }
        for kind in LeakLab.Proxy.allCases {
            // One setting per lab; several labs run at the same time because each is mostly waiting for ICE.
            for start in stride(from: 0, to: variants.count, by: 4) {
                var labs: [(name: String, lab: LeakLab)] = []
                for variant in variants[start..<min(start + 4, variants.count)] {
                    let lab = try await LeakLab(proxy: kind, features: [.safariAPIs]) { configuration in
                        guard let key = variant.key, let feature = features[key] else { return }
                        _ = SPIRuntimeBridge.setBool(variant.value, symbols.featureSetter, with: feature, on: configuration.preferences)
                    }
                    try await lab.loadPage("https")
                    try await lab.browser.run("startChannels(['webrtc']); 'ok'")
                    labs.append((variant.name, lab))
                }
                try await Task.sleep(nanoseconds: 6_000_000_000)
                for (name, lab) in labs {
                    let candidates = try await lab.browser.run("JSON.stringify(window.candidates.map(c => c.split(' ').slice(2, 8).join(' ')))")
                    let stun = lab.observe("webrtc-stun"), turn = lab.observe("webrtc-turn")
                    print("RTC| \(kind.rawValue) | \(name) | stun \(stun.summary) (\(lab.stun.datagrams.count)) | turn-tcp \(turn.summary) | direct TCP \(lab.directConnections) | UDP associations \(lab.proxy?.udpAssociations ?? -1) | \(candidates)")
                    XCTAssertFalse(stun.proxied, "\(kind.rawValue) \(name): ICE over UDP reached the proxy; docs/webrtc.md needs an update")
                    await lab.tearDown()
                }
            }
        }
    }
}

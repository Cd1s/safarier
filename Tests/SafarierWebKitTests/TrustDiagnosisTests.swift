import Security
import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit

/// Temporary: who downloads what for a certificate that names its issuer, and when.
@MainActor
final class TrustDiagnosisTests: XCTestCase {
    private func seen(_ lab: LeakLab) -> String {
        let hits = lab.origin.hits.filter { ["aia", "ocsp"].contains($0.tag) }.map { "\($0.tag) proxied=\($0.proxied) agent=\($0.agent)" }
        return "lookups \(lab.localLookups.map { $0.prefix(while: { $0 != "." }) }) hits \(hits)"
    }

    private static func evaluate(_ trust: SecTrust, fetch: Bool?, anchor: Data? = nil) async -> String {
        if let fetch { SecTrustSetNetworkFetchAllowed(trust, fetch) }
        if let anchor, let root = SecCertificateCreateWithData(nil, anchor as CFData) {
            SecTrustSetAnchorCertificates(trust, [root] as CFArray)
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var error: CFError?
                let ok = SecTrustEvaluateWithError(trust, &error)
                continuation.resume(returning: ok ? "ok" : "refused \(error.map { CFErrorGetCode($0) } ?? 0)")
            }
        }
    }

    func testPlainEvaluation() async throws {
        for (fetch, anchored) in [(nil, false), (true, false), (false, false), (nil, true), (false, true)] as [(Bool?, Bool)] {
            let lab = try await LeakLab(proxy: nil)
            var leaf: SecCertificate?
            SecIdentityCopyCertificate(lab.origin.certificate.identity, &leaf)
            var trust: SecTrust?
            SecTrustCreateWithCertificates(try XCTUnwrap(leaf), SecPolicyCreateSSL(true, lab.host("page") as CFString), &trust)
            let value = try XCTUnwrap(trust)
            var allowed: DarwinBoolean = false
            SecTrustGetNetworkFetchAllowed(value, &allowed)
            let result = await Self.evaluate(value, fetch: fetch, anchor: anchored ? lab.origin.certificate.issuer : nil)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            print("TRUST| plain | default allowed \(allowed.boolValue) fetch \(fetch.map(String.init) ?? "default") anchored \(anchored) | \(result) | \(seen(lab))")
            await lab.tearDown()
        }
    }

    func testWebKitAnswers() async throws {
        for (store, features) in [("safari store", SPIFeatures([.disableWebRTC, .safariAPIs])), ("public store", SPIFeatures([.disableWebRTC]))] {
            for mode in ["trust at once", "default", "reject", "cancel", "offline"] {
                let lab = try await LeakLab(proxy: .socks5, features: features)
                var asked: [String] = []
                let anchor = lab.origin.certificate.issuer
                lab.browser.answerTrust = { [weak lab] trust, challenge, answer in
                    guard let lab else { return answer(.cancelAuthenticationChallenge, nil) }
                    let host = challenge.protectionSpace.host.prefix { $0 != "." }
                    Task { @MainActor in
                        // Anything seen before the answer happened without us.
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        asked.append("\(host): before answer \(self.seen(lab))")
                        switch mode {
                        case "trust at once": answer(.useCredential, URLCredential(trust: trust))
                        case "default": answer(.performDefaultHandling, nil)
                        case "reject": answer(.rejectProtectionSpace, nil)
                        case "cancel": answer(.cancelAuthenticationChallenge, nil)
                        default:
                            let result = await Self.evaluate(trust, fetch: false, anchor: anchor)
                            asked.append("offline \(result)")
                            answer(.useCredential, URLCredential(trust: trust))
                        }
                    }
                }
                let failure = await lab.browser.load(lab.url("https", "page", "/page.html"))
                try await Task.sleep(nanoseconds: 2_000_000_000)
                let error = failure.map { String($0.prefix(110)) } ?? "loaded"
                print("TRUST| webkit | \(store) | \(mode) | \(error) | \(asked) | after: \(seen(lab))")
                await lab.tearDown()
            }
        }
    }

    func testChannelsAsk() async throws {
        // Which channels put the question to the delegate at all, with the network process not evaluating by itself?
        for features in [SPIFeatures([.disableWebRTC, .safariAPIs]), SPIFeatures([.disableWebRTC])] {
            let lab = try await LeakLab(proxy: .socks5, features: features)
            var asked: Set<String> = []
            let anchor = lab.origin.certificate.issuer
            lab.browser.answerTrust = { trust, challenge, answer in
                asked.insert(String(challenge.protectionSpace.host.prefix { $0 != "." }))
                Task { @MainActor in
                    _ = await Self.evaluate(trust, fetch: false, anchor: anchor)
                    answer(.useCredential, URLCredential(trust: trust))
                }
            }
            try await lab.loadPage("https")
            print("TRUST| channels | \(features) | page loaded | \(seen(lab))")
            for group in [["fetch"], ["image", "css", "font", "script"], ["preconnect"], ["websocket"], ["eventsource"], ["beacon"], ["ping"], ["worker-fetch"], ["sharedworker-fetch"], ["serviceworker-fetch"], ["video", "audio"], ["hls"], ["manifest"], ["download"]] {
                let before = lab.origin.hits.filter { ["aia", "ocsp"].contains($0.tag) }.count, lookups = lab.localLookups.count
                try await lab.startChannels(group)
                await lab.settle(seconds: 1.5)
                let after = lab.origin.hits.filter { ["aia", "ocsp"].contains($0.tag) }.count
                print("TRUST| channels | \(features) | \(group) | asked \(group.filter(asked.contains)) arrived \(group.filter { lab.arrived($0) }) | new requests \(after - before) new lookups \(lab.localLookups.count - lookups)")
            }
            await lab.settle(seconds: 2)
            print("TRUST| channels | \(features) | all asked \(asked.sorted()) | \(seen(lab))")
            await lab.tearDown()
        }
    }

    func testNativeSession() async throws {
        final class Delegate: NSObject, URLSessionTaskDelegate, URLSessionDelegate, @unchecked Sendable {
            let anchor: Data?
            init(anchor: Data?) { self.anchor = anchor }
            func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
                guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
                let result = await TrustDiagnosisTests.evaluate(trust, fetch: false, anchor: anchor)
                return result == "ok" ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
            }
        }
        for mode in ["no delegate", "offline, refused", "offline, accepted"] {
            let lab = try await LeakLab(proxy: .socks5)
            let configuration = URLSessionConfiguration.ephemeral
            try ProxyConfigurationBuilder.apply(lab.settings, password: nil, to: configuration)
            let delegate = mode == "no delegate" ? nil : Delegate(anchor: mode.hasSuffix("accepted") ? lab.origin.certificate.issuer : nil)
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            var outcome = "loaded"
            do { _ = try await session.data(from: lab.url("https", "native", "/r/native")) } catch { outcome = "failed \((error as NSError).code)" }
            try await Task.sleep(nanoseconds: 2_000_000_000)
            print("TRUST| native | \(mode) | \(outcome) | \(seen(lab))")
            session.invalidateAndCancel()
            await lab.tearDown()
        }
    }
}

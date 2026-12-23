import Security
import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit

/// Temporary: who downloads what for a certificate that names its issuer, and when.
@MainActor
final class TrustDiagnosisTests: XCTestCase {
    /// WebKit raises an exception when an answer block is released without a call.
    private static var held: [Any] = []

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

    /// How can a delegate refuse a certificate without WebKit's network process evaluating it afterwards?
    func testRefusals() async throws {
        for mode in ["cancel untouched", "offline then cancel", "hold then stop", "hold then close", "hold 80 s", "trust untouched, chain complete"] {
            let lab = try await LeakLab(proxy: .socks5, features: [.disableWebRTC])
            var log: [String] = []
            let start = Date()
            func note(_ text: String) { log.append(String(format: "%.1f ", Date().timeIntervalSince(start)) + text + " " + seen(lab)) }
            lab.browser.answerTrust = { trust, challenge, answer in
                note("asked \(challenge.protectionSpace.host.prefix { $0 != "." }):\(challenge.protectionSpace.port) failures \(challenge.previousFailureCount)")
                switch mode {
                case "cancel untouched": answer(.cancelAuthenticationChallenge, nil)
                case "offline then cancel":
                    Task { @MainActor in
                        note("offline " + (await Self.evaluate(trust, fetch: false)))
                        answer(.cancelAuthenticationChallenge, nil)
                    }
                default: Self.held.append(answer)
                }
            }
            let wait: TimeInterval = mode == "hold 80 s" ? 80 : 4
            let failure = await lab.browser.load(lab.url("https", "page", "/page.html"), timeout: wait)
            note("load: \(failure.map { String($0.prefix(60)) } ?? "loaded") connections \(lab.proxy?.targets.count ?? 0)")
            if mode == "hold then stop" { lab.browser.webView.stopLoading() }
            if mode == "hold then close" { lab.browser.close() }
            try await Task.sleep(nanoseconds: 5_000_000_000)
            note("end")
            print("TRUST2| \(mode) | " + log.joined(separator: " || "))
            await lab.tearDown()
        }
    }

    func testNativeRefusals() async throws {
        final class Delegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
            let mode: String
            init(_ mode: String) { self.mode = mode }
            func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
                guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
                switch mode {
                case "cancel untouched": return (.cancelAuthenticationChallenge, nil)
                case "trust untouched": return (.useCredential, URLCredential(trust: trust))
                case "flag, default handling":
                    SecTrustSetNetworkFetchAllowed(trust, false)
                    return (.performDefaultHandling, nil)
                case "offline, default handling":
                    _ = await TrustDiagnosisTests.evaluate(trust, fetch: false)
                    return (.performDefaultHandling, nil)
                default: return (.rejectProtectionSpace, nil)
                }
            }
        }
        for mode in ["cancel untouched", "trust untouched", "flag, default handling", "offline, default handling", "reject"] {
            let lab = try await LeakLab(proxy: .socks5)
            let configuration = URLSessionConfiguration.ephemeral
            try ProxyConfigurationBuilder.apply(lab.settings, password: nil, to: configuration)
            let session = URLSession(configuration: configuration, delegate: Delegate(mode), delegateQueue: nil)
            var outcome = "loaded"
            do { _ = try await session.data(from: lab.url("https", "native", "/r/native")) } catch { outcome = "failed \((error as NSError).code)" }
            try await Task.sleep(nanoseconds: 2_000_000_000)
            print("TRUST2| native | \(mode) | \(outcome) | \(seen(lab))")
            session.invalidateAndCancel()
            await lab.tearDown()
        }
    }

    /// Channels that never ask: a page over HTTP opens one HTTPS channel at a time, each lab with a fresh certificate.
    func testChannelsThatNeverAsk() async throws {
        for tag in ["preconnect", "beacon", "ping", "fetch"] {
            let lab = try await LeakLab(proxy: .socks5, features: [.disableWebRTC])
            var asked = 0
            lab.browser.answerTrust = { _, _, answer in asked += 1; Self.held.append(answer) }
            try await lab.loadPage("http")
            let target = lab.url("https", tag, "/r/\(tag)").absoluteString
            let script: String
            switch tag {
            case "preconnect": script = "link({ rel: 'preconnect', href: '\(target)' }); 'ok'"
            case "beacon": script = "navigator.sendBeacon('\(target)', 'x'); 'ok'"
            case "ping": script = "(() => { const a = add('a', { href: '#x', ping: '\(target)' }); a.click(); return 'ok'; })()"
            default: script = "fetch('\(target)').catch(() => {}); 'ok'"
            }
            try await lab.browser.run(script)
            try await Task.sleep(nanoseconds: 4_000_000_000)
            print("TRUST2| never answered | \(tag) | asked \(asked) | \(seen(lab))")
            await lab.tearDown()
        }
    }
}

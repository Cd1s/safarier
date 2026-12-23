import AppKit
import WebKit
import XCTest
import SafarierCore
@testable import SafarierWebKit

/// Does every channel a page can open reach the network only through the environment's proxy?
/// docs/proxy-leaks.md lists the results. Every run prints them again as `LEAK|` lines.
@MainActor
final class ProxyLeakMatrixTests: XCTestCase {
    private struct Variant {
        var proxy: LeakLab.Proxy?
        var scheme = "https"
        var name: String { "\(proxy?.rawValue ?? "no proxy") \(scheme)" }

        static let proxied = LeakLab.Proxy.allCases.flatMap { [Variant(proxy: $0, scheme: "http"), Variant(proxy: $0, scheme: "https")] }
    }

    /// Channels this WebKit never opens, with or without a proxy: the feature is off or needs a delegate.
    private static let unused: Set<String> = ["prefetch", "speculation", "icon"]
    /// Channels turned off in proxied environments, because WebKit would open them outside the proxy.
    private static let closed: Set<String> = ["dns-prefetch", "webtransport", "webrtc-stun", "webrtc-turn"]

    /// Channels that must arrive through the proxy.
    private static func routed(_ scheme: String) -> [String] {
        LeakLab.channels.filter { !unused.contains($0) && !closed.contains($0) && (scheme == "https" || $0 != "serviceworker-fetch") }
    }

    /// Labs are independent of each other and spend their time waiting, so one test runs several at once.
    private func withLabs(
        _ variants: [Variant], mode: ProfileMode = .ephemeral, catchesClickMeasurement: Bool = false, _ body: ([(variant: Variant, lab: LeakLab)]) async throws -> Void
    ) async throws {
        var labs: [(variant: Variant, lab: LeakLab)] = []
        var failure: Error?
        do {
            for variant in variants { labs.append((variant, try await LeakLab(proxy: variant.proxy, mode: mode, catchesClickMeasurement: catchesClickMeasurement))) }
            try XCTSkipIf(labs[0].lab.names == nil, "needs a name server for test domains, which only the CI runner can install")
            for (variant, lab) in labs { try await lab.loadPage(variant.scheme) }
            try await body(labs)
        } catch {
            failure = error
        }
        for (_, lab) in labs { await lab.tearDown() }
        if let failure { throw failure }
    }

    private func printMatrix(_ lab: LeakLab, _ label: String) {
        for tag in ["redirect", "page"] + LeakLab.channels { print("LEAK| \(label) | \(tag) | \(lab.observe(tag).summary)") }
    }

    private func assertNothingDirect(_ lab: LeakLab, _ label: String, line: UInt = #line) {
        for tag in ["redirect", "page"] + LeakLab.channels {
            XCTAssertFalse(lab.observe(tag).leaks, "\(label) \(tag): \(lab.observe(tag).summary)", line: line)
        }
        XCTAssertEqual(lab.directConnections, 0, label, line: line)
        XCTAssertEqual(lab.localLookups, [], label, line: line)
        for recorder in [lab.stun, lab.http3, lab.transport] { XCTAssertEqual(recorder.datagrams.count, 0, label, line: line) }
    }

    func testDiagTiming() async throws {
        let few = ["font", "pdf", "track", "hls", "sharedworker-fetch"]
        for (scheme, only) in [("http", few), ("https", few), ("http", nil), ("https", nil)] as [(String, [String]?)] {
            try await withLabs([Variant(scheme: scheme)]) { labs in
                let lab = labs[0].lab
                let label = "\(scheme) \(only == nil ? "all" : "few")"
                let speed = try await lab.browser.run("(() => { const t = performance.now(); let x = 0; for (let i = 0; i < 2e7; i++) x = (x + i * 7) % 1000003; return String(Math.round(performance.now() - t)) + ' ms isSecureContext ' + isSecureContext + ' wasm ' + (typeof WebAssembly); })()")
                print("DIAG| \(label) | loop \(speed)")
                let start = Date()
                try await lab.startChannels(only)
                var seen: Set<String> = []
                let wanted = only.map { $0 + ["hls-variant", "hls-key", "hls-segment"] } ?? Self.routed(scheme).filter { $0 != "download" }
                while Date().timeIntervalSince(start) < 60, !seen.isSuperset(of: wanted) {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    for tag in LeakLab.channels where !seen.contains(tag) && lab.arrived(tag) {
                        seen.insert(tag)
                        print("DIAG| \(label) | \(tag) | \(String(format: "%.1f", Date().timeIntervalSince(start)))")
                    }
                }
                print("DIAG| \(label) | missing \(wanted.filter { !seen.contains($0) }) errors \((try? await lab.browser.run("JSON.stringify(window.errors)")) ?? "-")")
            }
        }
    }

    /// Control: without a proxy every channel must reach the origin directly. Otherwise the other tests would prove
    /// nothing. DNS prefetch has nothing to reach, there the lookup counts.
    func testWithoutProxyEveryChannelIsSeenGoingDirect() async throws {
        try await withLabs([Variant(scheme: "http"), Variant(scheme: "https")]) { labs in
            for (_, lab) in labs { try await lab.startChannels() }
            for (variant, lab) in labs {
                // The closed channels must show up here, but nowhere else. macOS 15 has neither of the two newer ones.
                var expected = ["redirect", "page"] + Self.routed(variant.scheme) + ["webrtc-stun", "webrtc-turn"]
                if #available(macOS 26.0, *) { expected.append("dns-prefetch") }
                if #available(macOS 26.4, *), variant.scheme == "https" { expected.append("webtransport") }
                await lab.settle(until: expected.filter { $0 != "download" })
                try await lab.startChannels(["download"])
                await lab.settle(seconds: 1, until: ["download"])
                printMatrix(lab, variant.name)
                for tag in expected { 
                    let seen = lab.observe(tag)
                    XCTAssertTrue(tag == "dns-prefetch" ? seen.lookedUp : seen.direct, "\(variant.name) \(tag) was not seen going direct: \(seen.summary)")
                }
                for tag in Self.unused { XCTAssertEqual(lab.observe(tag), LeakObservation(), "\(variant.name) \(tag) is in use now: move it") }
            }
        }
    }

    func testEveryChannelStaysInsideTheProxy() async throws {
        try await withLabs(Variant.proxied) { labs in
            for (_, lab) in labs { try await lab.startChannels() }
            for (variant, lab) in labs {
                await lab.settle(until: Self.routed(variant.scheme).filter { $0 != "download" })
                try await lab.startChannels(["download"])
                await lab.settle(seconds: 1, until: ["download"])
            }
            await LeakLab.waitForQuiet(labs.map { $0.lab })
            for (variant, lab) in labs {
                printMatrix(lab, variant.name)
                for tag in ["redirect", "page"] + Self.routed(variant.scheme) {
                    XCTAssertTrue(lab.observe(tag).proxied, "\(variant.name) \(tag) did not reach the origin through the proxy: \(lab.observe(tag).summary)")
                }
                assertNothingDirect(lab, variant.name)
            }
        }
    }

    func testNothingFallsBackToDirectWhenTheProxyIsDown() async throws {
        try await withLabs(Variant.proxied) { labs in
            for (_, lab) in labs {
                lab.proxy?.stop()
                try await lab.startChannels()
            }
            for (variant, lab) in labs {
                await lab.settle()
                try await lab.startChannels(["download"])
                await lab.settle(seconds: 1)
                let failure = await lab.browser.load(lab.url(variant.scheme, "next-page", "/r/next-page.html"))
                XCTAssertNotNil(failure, "\(variant.name): a page loaded without the proxy")
            }
            await LeakLab.waitForQuiet(labs.map { $0.lab })
            for (variant, lab) in labs {
                printMatrix(lab, "\(variant.name), proxy down")
                XCTAssertEqual(lab.observe("next-page"), LeakObservation(), variant.name)
                for tag in LeakLab.channels { XCTAssertEqual(lab.observe(tag), LeakObservation(), "\(variant.name) \(tag)") }
                assertNothingDirect(lab, variant.name)
            }
        }
    }

    /// Private Click Measurement asks the site for a key as soon as a link with a nonce is clicked, on a connection of
    /// its own. It only runs in persistent environments. The request goes to the bare domain on port 443.
    func testClickMeasurementDoesNotContactTheSite() async throws {
        // Labs share that domain and port, so they run one after another.
        for proxy in [nil, LeakLab.Proxy.socks5, .httpConnect] { try await clickMeasuredLink([Variant(proxy: proxy)]) }
    }

    private func clickMeasuredLink(_ variants: [Variant]) async throws {
        try await withLabs(variants, mode: .persistent, catchesClickMeasurement: true) { labs in
            for (_, lab) in labs {
                try await lab.browser.run("""
                (() => {
                  const a = document.createElement('a');
                  a.href = 'https://\(LeakLab.otherDomain):\(lab.origin.tlsPort)/r/landing.html';
                  a.setAttribute('attributionsourceid', '3');
                  a.setAttribute('attributiondestination', 'https://\(LeakLab.otherDomain)');
                  a.setAttribute('attributionsourcenonce', 'ABCDEFabcdef0123456789');
                  a.textContent = 'x';
                  document.body.append(a);
                  a.click();
                  return 'clicked';
                })()
                """)
            }
            for (variant, lab) in labs {
                await lab.settle()
                await LeakLab.waitForQuiet([lab])
                print("LEAK| \(variant.name) | click-measurement | \(lab.observe("click-measurement").summary) lookups \(lab.localLookups)")
                XCTAssertTrue(lab.origin.hits.contains { $0.tag == "landing" }, "\(variant.name): the link did not open")
                if variant.proxy == nil {
                    XCTAssertTrue(lab.observe("click-measurement").direct, "the control no longer sees the key request")
                } else {
                    XCTAssertEqual(lab.observe("click-measurement"), LeakObservation(), variant.name)
                    assertNothingDirect(lab, variant.name)
                }
            }
        }
    }

    /// A passkey request for another site makes the system fetch that site's list of related origins, and a certificate
    /// with a missing issuer can make the system fetch the issuer. Neither may happen outside the proxy.
    func testRelatedOriginAndCertificateChecksStayInsideTheProxy() async throws {
        try await withLabs([Variant(proxy: .socks5), Variant(proxy: .httpConnect)]) { labs in
            for (_, lab) in labs {
                try await lab.browser.run("""
                window.credential = 'pending';
                navigator.credentials.get({ mediation: 'conditional', publicKey: { challenge: new Uint8Array(32), rpId: '\(LeakLab.otherDomain)', timeout: 5000 } })
                  .then(() => { window.credential = 'ok'; }, error => { window.credential = String(error); });
                'started'
                """)
            }
            for (variant, lab) in labs {
                await lab.settle()
                let credential = try await lab.browser.run("window.credential")
                print("LEAK| \(variant.name) | related-origin | \(credential) lookups \(lab.localLookups)")
                lab.browser.trustsServer = false
                let failure = await lab.browser.load(lab.url("https", "issuer", "/page.html"))
                XCTAssertNotNil(failure, "the certificate must not be trusted")
                await LeakLab.waitForQuiet([lab])
                assertNothingDirect(lab, variant.name)
            }
        }
    }

    /// GM_xmlhttpRequest runs in the Runner process, on a URLSession set up by ProxyConfigurationBuilder.
    func testNativeSessionStaysInsideProxy() async throws {
        for kind in LeakLab.Proxy.allCases {
            try await withLabs([Variant(proxy: kind)]) { labs in
                let lab = labs[0].lab
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 5
                try ProxyConfigurationBuilder.apply(lab.settings, password: nil, to: configuration)
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }
                _ = try await session.data(from: lab.url("http", "native", "/r/native"))
                XCTAssertEqual(lab.observe("native"), LeakObservation(proxied: true, asked: true), kind.rawValue)

                lab.proxy?.stop()
                do {
                    _ = try await session.data(from: lab.url("http", "native-down", "/r/native-down"))
                    XCTFail("\(kind.rawValue): a request succeeded without the proxy")
                } catch is URLError {}
                await LeakLab.waitForQuiet([lab])
                XCTAssertEqual(lab.observe("native-down"), LeakObservation(), kind.rawValue)
                XCTAssertEqual(lab.directConnections, 0, kind.rawValue)
            }
        }
    }

    /// macOS loads a shared page itself to show a preview. The control shares the bare URL, the environment does not.
    func testShareMenuDoesNotLoadThePage() async throws {
        try await withLabs([Variant(proxy: .socks5)]) { labs in
            let lab = labs[0].lab
            NSApplication.shared.setActivationPolicy(.regular)
            let window = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            let view = try XCTUnwrap(window.contentView)
            let page = lab.url("https", "share", "/r/share.html")
            try await share(ProxyBypassGuard.shareItem(for: page, title: "Shared page", in: lab.browser.webView), from: view)
            print("LEAK| socks5 | share-menu | \(lab.observe("share").summary)")
            await LeakLab.waitForQuiet([lab])
            assertNothingDirect(lab, "share menu")
            XCTAssertEqual(lab.observe("share"), LeakObservation())

            let bare = lab.url("https", "share-bare", "/r/share-bare.html")
            try await share(bare, from: view)
            print("LEAK| socks5 | share-menu, bare URL | \(lab.observe("share-bare").summary)")
            XCTAssertTrue(lab.observe("share-bare").leaks, "the control no longer sees the system loading the page")
        }
    }

    private func share(_ item: Any, from view: NSView) async throws {
        let picker = NSSharingServicePicker(items: [item])
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        try await Task.sleep(nanoseconds: 5_000_000_000)
        picker.close()
    }
}

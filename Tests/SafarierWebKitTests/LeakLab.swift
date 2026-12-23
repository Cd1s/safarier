import AppKit
import WebKit
import SafarierCore
@testable import SafarierWebKit

/// What the servers saw of one channel.
struct LeakObservation: Equatable {
    /// The origin was reached on a connection the proxy opened.
    var proxied = false
    /// The origin was reached on any other connection.
    var direct = false
    /// The proxy was asked to connect to the channel's own host name.
    var asked = false
    /// This machine resolved the channel's own host name itself.
    var lookedUp = false

    var leaks: Bool { direct || lookedUp }
    var summary: String {
        let parts = [proxied ? "proxy" : asked ? "asked the proxy" : nil, direct ? "DIRECT" : nil, lookedUp ? "LOCAL-DNS" : nil].compactMap { $0 }
        return parts.isEmpty ? "none" : parts.joined(separator: "+")
    }
}

/// One environment built by the real configuration factory, a recording proxy in front of it and a recording origin.
/// Every channel gets its own host name, so even a bare lookup or connection can be attributed to it.
@MainActor
final class LeakLab {
    enum Proxy: String, CaseIterable { case socks5, httpConnect }

    static let domain = LeakNameServer.domains[0]
    /// Another site, for features that only act across sites.
    static let otherDomain = LeakNameServer.domains[1]

    let names: LeakNameServer?
    let origin: LeakOrigin
    let proxy: LeakProxy?
    let stun: LeakDatagramRecorder
    let http3: LeakDatagramRecorder
    let transport: LeakDatagramRecorder
    let browser: LeakBrowser
    let report: PrivacyCapabilityReport
    let profile: Profile
    let settings: ProxySettings?
    private let machine: in_addr_t
    private let lookupStart: Int
    private let run = "r" + String(UInt32.random(in: 1...UInt32.max), radix: 36)

    init(
        proxy kind: Proxy?,
        features: SPIFeatures? = nil,
        mode: ProfileMode = .ephemeral,
        catchesClickMeasurement: Bool = false,
        configure: (WKWebViewConfiguration) -> Void = { _ in }
    ) async throws {
        machine = LeakSocket.machineAddress() ?? LeakSocket.loopback
        names = LeakNameServer.shared
        lookupStart = names?.lookups.count ?? 0
        let run = self.run
        // Two names, so a lookup alone tells an issuer download from a revocation check.
        let issuerHost = names == nil ? LeakSocket.text(machine) : "aia.\(run).\(Self.domain)"
        let revocationHost = names == nil ? LeakSocket.text(machine) : "ocsp.\(run).\(Self.domain)"
        let proxy = try kind.map { _ in try LeakProxy() }
        self.proxy = proxy
        var bare: [String: UInt16?] = ["preconnect": nil, "webrtc-turn": nil]
        // WebKit builds these URLs itself, without a port.
        if catchesClickMeasurement { bare["click-measurement"] = .some(443) }
        origin = try await LeakOrigin(bare: bare, takeTicket: { proxy?.takeTicket($0) ?? false }) { port in
            try LeakCertificate.make(
                names: ["*.\(run).\(Self.domain)", "*.\(Self.domain)", Self.domain, "*.\(Self.otherDomain)", Self.otherDomain],
                issuerURL: "http://\(issuerHost):\(port)/r/aia.cer",
                ocspURL: "http://\(revocationHost):\(port)/r/ocsp"
            )
        }
        let isRelaying: @Sendable (UInt16) -> Bool = { proxy?.isRelaying($0) ?? false }
        stun = try LeakDatagramRecorder(isProxied: isRelaying)
        http3 = try LeakDatagramRecorder(isProxied: isRelaying)
        transport = try LeakDatagramRecorder(isProxied: isRelaying)
        settings = zip([kind].compactMap { $0 }, [proxy].compactMap { $0 }).map { kind, proxy in
            ProxySettings(name: "leak", kind: kind == .socks5 ? .socks5 : .httpConnect, host: "127.0.0.1", port: Int(proxy.port))
        }.first
        // Font filtering is slow and has nothing to do with the network.
        let features = features ?? SPIFeatures.defaultFeatures(hasProxy: kind != nil).subtracting(.fontAllowlist)
        // The local network rules would hide leaks: every address in this lab is local.
        profile = Profile(name: "leak", mode: mode, proxyID: settings?.id, spi: features, allowsLocalNetworkAccess: true)
        let factory = WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            privacy: CompositePrivacyAdapter([PublicAPIPrivacyAdapter(), SPIPrivacyAdapter(features: features)])
        )
        let output = try factory.make(profile: profile, proxy: settings)
        report = output.report
        configure(output.configuration)
        browser = LeakBrowser(configuration: output.configuration)
        addRoutes()
    }

    func tearDown() async {
        browser.close()
        proxy?.stop()
        origin.stop()
        for recorder in [stun, http3, transport] { recorder.stop() }
        if profile.mode == .persistent { try? await DataStoreManager().removePersistentData(for: profile.id) }
    }

    /// The channel's own name where names can be resolved here, otherwise this machine's address.
    func host(_ tag: String) -> String {
        names == nil ? LeakSocket.text(machine) : "\(tag).\(run).\(Self.domain)"
    }

    func url(_ scheme: String, _ tag: String, _ path: String) -> URL {
        URL(string: "\(scheme)://\(host(tag)):\(scheme == "https" ? origin.tlsPort : origin.httpPort)\(path)")!
    }

    func observe(_ tag: String) -> LeakObservation {
        var arrivals = origin.hits.filter { $0.tag == tag }.map(\.proxied)
        switch tag {
        case "webrtc-stun": arrivals += stun.datagrams.map(\.proxied)
        case "http3": arrivals += http3.datagrams.map(\.proxied)
        case "webtransport": arrivals += transport.datagrams.map(\.proxied)
        default: break
        }
        let name = host(tag)
        return LeakObservation(
            proxied: arrivals.contains(true),
            direct: arrivals.contains(false),
            asked: names != nil && proxy?.targets.contains { $0.host == name } == true,
            lookedUp: names?.lookups.contains(name) == true
        )
    }

    /// Whether the channel did what it does: reach the origin, or for DNS prefetch look a name up.
    func arrived(_ tag: String) -> Bool {
        let seen = observe(tag)
        return tag == "dns-prefetch" ? seen.lookedUp : seen.proxied || seen.direct
    }

    /// TCP connections to the origin that the proxy did not open, whether or not they sent a request.
    var directConnections: Int { origin.directConnections }

    /// Everything seen so far that went around the proxy.
    private var directEvidence: Int {
        directConnections + localLookups.count + [stun, http3, transport].reduce(0) { $0 + $1.datagrams.filter { !$0.proxied }.count }
    }

    /// Late connections count too: waits until three seconds have passed without new evidence in any of the labs.
    static func waitForQuiet(_ labs: [LeakLab]) async {
        let start = Date()
        var last = labs.map { $0.directEvidence }, since = start
        while Date().timeIntervalSince(since) < 3, Date().timeIntervalSince(start) < 15 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            let now = labs.map { $0.directEvidence }
            if now != last { last = now; since = Date() }
        }
    }

    /// Names this machine resolved since the lab started: this lab's own hosts and the bare test domains.
    var localLookups: [String] {
        let since = (names?.lookups ?? []).dropFirst(lookupStart).filter { name in
            // The system asks a name server for its encrypted endpoints after the first lookup of any program.
            guard name != "_dns.resolver.arpa" else { return false }
            let labels = name.split(separator: ".")
            return labels.count < 4 || labels[labels.count - 3] == run
        }
        return Array(Set(since)).sorted()
    }

    // MARK: - Page

    /// Loads the test page over `scheme`, through a redirect from another host.
    func loadPage(_ scheme: String) async throws {
        let start = url(scheme, "redirect", "/\(scheme)/redirect")
        if let failure = await browser.load(start) { throw LeakProbeError("page did not load: \(failure)") }
        guard browser.webView.url?.path == "/page.html" else { throw LeakProbeError("unexpected page \(String(describing: browser.webView.url))") }
    }

    /// Starts every channel except `download` at once, or only the named ones. A download starts as a navigation, which
    /// interrupts media that is still loading, so it has to come last.
    func startChannels(_ only: [String]? = nil) async throws {
        let list = only.map { "[" + $0.map { "'\($0)'" }.joined(separator: ",") + "]" } ?? "undefined"
        try await browser.run("startChannels(\(list)); 'started'")
    }

    /// Waits at least `seconds`, long enough for retries and slow starters such as ICE and Alt-Svc, and then until every
    /// tag has arrived or 25 seconds have passed.
    func settle(seconds: TimeInterval = 6, until tags: [String] = []) async {
        let start = Date()
        while Date().timeIntervalSince(start) < 25 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Date().timeIntervalSince(start) >= seconds, tags.allSatisfy({ arrived($0) }) { return }
        }
    }

    private func addRoutes() {
        for scheme in ["http", "https"] {
            origin.route("/\(scheme)/redirect", .init(status: "302 Found", headers: ["Location: \(url(scheme, "page", "/page.html"))"]))
        }
        var page = Self.page
        for (key, value) in [
            "__TURN_PORT__": "\(origin.barePorts["webrtc-turn"] ?? 0)", "__PRECONNECT_PORT__": "\(origin.barePorts["preconnect"] ?? 0)", "__STUN_PORT__": "\(stun.port)", "__TRANSPORT_PORT__": "\(transport.port)",
            "__ZONE__": names == nil ? "" : "\(run).\(Self.domain)", "__ADDRESS__": LeakSocket.text(machine),
        ] { page = page.replacingOccurrences(of: key, with: value) }
        // Report-only: the violations produce reports without blocking anything.
        origin.route("/page.html", .init(type: "text/html", headers: [
            "Content-Security-Policy-Report-Only: img-src 'none'; report-uri \(url("https", "csp-report", "/r/csp-report"))",
            "Reporting-Endpoints: leak=\"\(url("https", "reporting", "/r/reporting"))\"",
            "Content-Security-Policy-Report-Only: font-src 'none'; report-to leak",
        ], body: Data(page.utf8)))
        origin.route("/worker.js", .init(type: "text/javascript", body: Data("fetch(new URL(self.location).searchParams.get('u')).catch(() => {});".utf8)))
        origin.route("/sw.js", .init(type: "text/javascript", body: Data("""
        self.addEventListener('install', event => event.waitUntil(fetch(new URL(self.location).searchParams.get('u')).catch(() => {})));
        """.utf8)))
        origin.route("/r/hls.m3u8", .init(type: "application/vnd.apple.mpegurl", body: Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=200000,CODECS="avc1.42e00a,mp4a.40.2"
        hls-variant.m3u8

        """.utf8)))
        origin.route("/r/hls-variant.m3u8", .init(type: "application/vnd.apple.mpegurl", body: Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-KEY:METHOD=AES-128,URI="hls-key.bin"
        #EXTINF:4.0,
        hls-segment.ts
        #EXT-X-ENDLIST

        """.utf8)))
        origin.route("/r/hls-key.bin", .init(type: "application/octet-stream", body: Data(repeating: 7, count: 16)))
        origin.route("/r/css-import.css", .init(type: "text/css", body: Data("body { color: black }".utf8)))
        origin.route("/r/http3.txt", .init(headers: ["Alt-Svc: h3=\":\(http3.port)\"; ma=3600"], body: Data("ok".utf8)))
        origin.route("/r/download.bin", .init(type: "application/octet-stream", headers: ["Content-Disposition: attachment; filename=leak.bin"], body: Data("ok".utf8)))
        origin.route("/r/reporting", .init(headers: ["Access-Control-Allow-Methods: *"], body: Data("ok".utf8)))
    }

    /// Channels the page starts. `hls-*` are loaded by the player, not by the page.
    static let channels = [
        "image", "css", "css-import", "css-background", "font", "script", "module", "modulepreload", "preload", "prefetch",
        "preconnect", "dns-prefetch", "speculation", "fetch", "fetch-keepalive", "xhr", "websocket", "eventsource", "beacon", "ping",
        "iframe", "pdf", "worker-fetch", "sharedworker-fetch", "serviceworker-fetch", "video", "audio", "poster", "track",
        "hls", "hls-variant", "hls-key", "hls-segment", "icon", "manifest", "csp-report", "reporting", "http3", "webtransport",
        "webrtc-stun", "webrtc-turn", "download",
    ]

    private static let page = #"""
    <!doctype html><meta charset="utf-8"><title>leak</title><body>
    <script>
    const zone = '__ZONE__', address = '__ADDRESS__';
    const host = tag => zone ? tag + '.' + zone : address;
    const port = location.port ? ':' + location.port : '';
    const u = (tag, ext = '') => location.protocol + '//' + host(tag) + port + '/r/' + tag + ext;
    const ws = tag => u(tag).replace(/^http/, 'ws');
    const add = (name, attributes, parent = document.body) => {
      const node = document.createElement(name);
      for (const [key, value] of Object.entries(attributes)) node.setAttribute(key, value);
      parent.append(node);
      return node;
    };
    const link = attributes => add('link', attributes, document.head);
    const style = text => { const node = document.createElement('style'); node.textContent = text; document.head.append(node); };
    const media = (name, src, extra = {}) => {
      const node = add(name, { src, preload: 'auto', playsinline: '', ...extra });
      node.muted = true;
      node.load();
      node.play().catch(() => {});
      return node;
    };
    const channels = {
      'image': () => { new Image().src = u('image', '.png'); },
      'css': () => link({ rel: 'stylesheet', href: u('css', '.css') }),
      'css-import': () => style(`@import url("${u('css-import', '.css')}");`),
      'css-background': () => { add('div', { style: `width:20px;height:20px;background:url("${u('css-background', '.png')}")` }); },
      'font': () => {
        style(`@font-face { font-family: leak; src: url("${u('font', '.woff2')}") format("woff2"); }`);
        add('p', { style: 'font-family: leak' }).textContent = 'leak';
      },
      'script': () => add('script', { src: u('script', '.js') }),
      'module': () => { import(u('module', '.js')).catch(() => {}); },
      'modulepreload': () => link({ rel: 'modulepreload', href: u('modulepreload', '.js') }),
      'preload': () => link({ rel: 'preload', as: 'image', href: u('preload', '.png') }),
      'prefetch': () => link({ rel: 'prefetch', href: u('prefetch', '.html') }),
      'preconnect': () => link({ rel: 'preconnect', href: location.protocol + '//' + host('preconnect') + ':__PRECONNECT_PORT__' }),
      'dns-prefetch': () => link({ rel: 'dns-prefetch', href: u('dns-prefetch') }),
      'speculation': () => { add('script', { type: 'speculationrules' }).textContent = JSON.stringify({ prefetch: [{ source: 'list', urls: [u('speculation', '.html')] }] }); },
      'fetch': () => { fetch(u('fetch')).catch(() => {}); },
      'fetch-keepalive': () => { fetch(u('fetch-keepalive'), { keepalive: true }).catch(() => {}); },
      'xhr': () => { const x = new XMLHttpRequest(); x.open('GET', u('xhr')); x.send(); },
      'websocket': () => { new WebSocket(ws('websocket')); },
      'eventsource': () => { new EventSource(u('eventsource', '.es')); },
      'beacon': () => { navigator.sendBeacon(u('beacon'), 'leak'); },
      'ping': () => {
        const a = add('a', { href: '#ping', ping: u('ping') });
        a.textContent = 'ping';
        a.click();
      },
      'iframe': () => add('iframe', { src: u('iframe', '.html') }),
      'pdf': () => add('embed', { src: u('pdf', '.pdf'), type: 'application/pdf', width: 200, height: 200 }),
      'worker-fetch': () => { new Worker('/worker.js?u=' + encodeURIComponent(u('worker-fetch'))); },
      'sharedworker-fetch': () => { new SharedWorker('/worker.js?u=' + encodeURIComponent(u('sharedworker-fetch'))); },
      'serviceworker-fetch': () => { navigator.serviceWorker.register('/sw.js?u=' + encodeURIComponent(u('serviceworker-fetch'))).catch(() => {}); },
      'video': () => media('video', u('video', '.mp4')),
      'audio': () => media('audio', u('audio', '.mp3')),
      'poster': () => add('video', { poster: u('poster', '.png'), width: 40, height: 40 }),
      'track': () => {
        const video = add('video', { src: '/r/track-media.mp4', crossorigin: 'anonymous', preload: 'auto' });
        const track = add('track', { kind: 'captions', src: u('track', '.vtt'), default: '' }, video);
        track.track.mode = 'showing';
      },
      'hls': () => media('video', u('hls', '.m3u8'), { width: 160, height: 90 }),
      'icon': () => link({ rel: 'icon', href: u('icon', '.png') }),
      'manifest': () => link({ rel: 'manifest', href: u('manifest', '.json') }),
      'http3': async () => {
        for (let i = 0; i < 4; i++) {
          await fetch(u('http3', '.txt')).catch(() => {});
          await new Promise(done => setTimeout(done, 700));
        }
      },
      'webtransport': () => {
        const transport = new WebTransport('https://' + host('webtransport') + ':__TRANSPORT_PORT__/r/webtransport');
        transport.ready.catch(() => {});
        transport.closed.catch(() => {});
      },
      'webrtc': () => {
        const pc = window.pc = new RTCPeerConnection({ iceServers: [
          { urls: 'stun:' + host('webrtc-stun') + ':__STUN_PORT__' },
          { urls: 'turn:' + host('webrtc-turn') + ':__TURN_PORT__?transport=tcp', username: 'leak', credential: 'leak' },
        ] });
        window.candidates = [];
        pc.onicecandidate = event => { if (event.candidate) window.candidates.push(event.candidate.candidate); };
        pc.createDataChannel('leak');
        pc.createOffer().then(offer => pc.setLocalDescription(offer)).catch(error => { window.errors.webrtc = String(error); });
      },
      'download': () => { location.href = u('download', '.bin'); },
    };
    window.errors = {};
    function startChannels(only) {
      for (const [tag, start] of Object.entries(channels)) {
        if (only ? !only.includes(tag) : tag === 'download') continue;
        try { start(); } catch (error) { window.errors[tag] = String(error); }
      }
    }
    </script>
    """#
}

/// An offscreen web view that trusts the lab's certificate and turns attachments into downloads, like a browser window does.
@MainActor
final class LeakBrowser: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    let webView: WKWebView
    /// false: certificate errors take the system's default path, as in the app.
    var trustsServer = true
    /// Replaces `trustsServer` when set.
    var answerTrust: ((SecTrust, URLAuthenticationChallenge, @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) -> Void)?
    private let window: NSWindow
    private var outcome: String??
    private(set) var downloads: [WKDownload] = []

    init(configuration: WKWebViewConfiguration) {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        webView = WKWebView(frame: frame, configuration: configuration)
        // Media only loads eagerly in a view that is in a window.
        window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        super.init()
        window.contentView = webView
        window.orderFrontRegardless()
        webView.navigationDelegate = self
    }

    func close() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        window.contentView = nil
        window.close()
    }

    /// nil when the page finished loading, otherwise the reason it did not.
    func load(_ url: URL, timeout: TimeInterval = 20) async -> String? {
        outcome = nil
        webView.load(URLRequest(url: url))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let outcome { return outcome }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return "timeout"
    }

    @discardableResult
    func run(_ script: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: value as? String ?? "") }
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { outcome = .some(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { outcome = .some("\(error)") }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { outcome = .some("\(error)") }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let answerTrust, let trust = challenge.protectionSpace.serverTrust {
            answerTrust(trust, challenge, completionHandler)
        } else if trustsServer, let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        decisionHandler(disposition.hasPrefix("attachment") ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
        downloads.append(download)
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        FileManager.default.temporaryDirectory.appendingPathComponent("leak-download-\(UUID().uuidString)")
    }
}

# What goes through an environment's proxy

An environment with a proxy, subscription node or custom outbound sends its web traffic and DNS lookups through that proxy. If the proxy is down, pages stop loading; nothing falls back to a direct connection. This page lists every channel that was checked, how, and what remains outside.

"Force Local Network" environments use the same path (a local sing-box), so the same table applies to them.

## How it is measured

`ProxyLeakMatrixTests` opens one page that uses every channel at once. The servers are on the test machine:

- a proxy (SOCKS5 and HTTP CONNECT) that records each request and issues a ticket for each connection it opens;
- an HTTP, HTTPS and UDP origin that takes the ticket when it accepts the connection. A connection without a ticket is a leak, even from a port the proxy used before;
- a name server for the test domains. The names also resolve on the machine itself, so a lookup or a connection that skips the proxy succeeds and is recorded instead of failing quietly.

Each channel has its own host name. "Through the proxy" means that the origin was reached on a connection the proxy opened; asking the proxy is not enough. A control run without a proxy must see every channel reach the origin directly, otherwise the test fails (DNS prefetch has nothing to reach, so there the lookup counts). After the last expected request, the test waits for three quiet seconds, so late connections count too. Every CI run repeats the measurement and prints the table as `LEAK|` lines.

## Results

Measured on macOS 26.7.3 (WebKit 21624.5.1.11.3) and macOS 15.8.3 (WebKit 20621.3.11.11.3), over HTTP and HTTPS, with SOCKS5 and HTTP CONNECT proxies. The results are the same for all of them. macOS 14 has not been measured.

On macOS 27.0.1 (WebKit 22625.1.29.11.28) no page channel was seen going around the proxy either, but the measurement is not complete there: on plain `http` pages some requests, such as HLS video and shared workers, did not arrive at all in the test. One thing does go around the proxy on macOS 27, see the next section.

| Channel | With the proxy | Proxy down | Name in the test |
|---|---|---|---|
| Main document, redirects, frames, downloads | Through the proxy | Fails | `page`, `redirect`, `iframe`, `download` |
| Images, video posters, CSS, `@import`, CSS backgrounds, fonts | Through the proxy | Fails | `image`, `poster`, `css`, `css-import`, `css-background`, `font` |
| Scripts, modules, `modulepreload`, `preload` | Through the proxy | Fails | `script`, `module`, `modulepreload`, `preload` |
| `fetch`, keepalive `fetch`, `XMLHttpRequest`, `EventSource` | Through the proxy | Fails | `fetch`, `fetch-keepalive`, `xhr`, `eventsource` |
| WebSocket (`ws` and `wss`) | Through the proxy | Fails | `websocket` |
| `sendBeacon`, `<a ping>`, CSP reports, Reporting API | Through the proxy | Fails | `beacon`, `ping`, `csp-report`, `reporting` |
| Requests from dedicated, shared and service workers | Through the proxy | Fails | `worker-fetch`, `sharedworker-fetch`, `serviceworker-fetch` |
| `<video>`, `<audio>`, `<track>` | Through the proxy | Fails | `video`, `audio`, `track` |
| HLS: playlists, keys and segments | Through the proxy | Fails | `hls`, `hls-variant`, `hls-key`, `hls-segment` |
| Embedded PDF, web app manifest | Through the proxy | Fails | `pdf`, `manifest` |
| `preconnect` | Through the proxy | Fails | `preconnect` |
| Sites that advertise HTTP/3 with `Alt-Svc` | The site is reached through the proxy over TCP. HTTP/3 itself is not used, so there is no proxied HTTP/3 connection to show; no UDP is sent | Fails | `http3` |
| WebTransport, `dns-prefetch`, WebRTC | Turned off, see below | Turned off | `webtransport`, `dns-prefetch`, `webrtc-stun`, `webrtc-turn` |
| Private Click Measurement | Turned off, see below | Turned off | `testClickMeasurementDoesNotContactTheSite` |

Host names are resolved by the proxy in every case. The tests are `testEveryChannelStaysInsideTheProxy` and `testNothingFallsBackToDirectWhenTheProxyIsDown`.

`prefetch`, speculation rules and page icons are not loaded by this WebKit, with or without a proxy.

## Turned off because WebKit bypasses the proxy

WebKit opens these outside the proxy, so Safarier turns them off in every environment with a proxy. The `proxyBypassGuard` line in the Runner log and in `safarier probe` shows the result. If one of them cannot be turned off, the environment does not start.

| Feature | What it did with a proxy set | Effect of turning it off |
|---|---|---|
| WebTransport | Connected directly over UDP and looked the name up locally, even with the proxy down (macOS 26.4 and later) | `WebTransport` is not available to pages |
| `<link rel="dns-prefetch">` | Looked the name up on this Mac, even with the proxy down (macOS 26 and later) | The hint is ignored |
| Private Click Measurement | Contacted the site directly when a link with measurement attributes was clicked, in persistent environments (all versions) | No ad measurement; pages cannot tell |
| WebRTC | Sent STUN and TURN directly (all versions) | No calls. This one can be turned back on per environment, see [WebRTC and proxies](webrtc.md) |

WebKit fixed DNS prefetch and WebTransport in [69572d36a7](https://github.com/WebKit/WebKit/commit/69572d36a7) and [fed1892a51](https://github.com/WebKit/WebKit/commit/fed1892a51). WebTransport stays off with fixed versions too, because WebKit does not send it through SOCKS5 or HTTP CONNECT proxies.

Two macOS features also load pages by themselves, outside the environment:

- **Share menu.** For a bare link, macOS looks up and fetches the page to show a preview. In environments with a proxy, the share button hands over the title with the link, and nothing is fetched when the menu opens. The test opens the menu but does not choose a service: a service you choose, such as Mail or AirDrop, gets the link and may load the page itself, outside the environment. The right-click **Share…** item for links and media is removed, because WebKit always passes the bare link; use **Copy Link**.
- **Link previews** (force click on a link) load the page in a system panel. They are off in environments with a proxy. This follows from the WebKit source; it was not measured, because a test cannot force click.

## Requests made by Safarier itself

Everything the browser process of an environment does on the network:

| What | Route |
|---|---|
| Userscript requests (`GM_xmlhttpRequest`) | `URLSession` with the environment's proxy, no fallback (measured) |
| Finding the exit region for "follow proxy" | `curl` through the environment's proxy with remote DNS. An environment with a direct connection asks over the Mac's own connection, and only if you chose "Follow Exit IP" |
| sing-box and Mieru helpers | Connect to the node. If the node's address is a host name, this Mac looks it up |
| DNS probing for Force Local Network | Direct, only in environments without a proxy |
| Browser control for agents | A local socket, no network |
| Check for updates, About, GitHub links | Open in your default browser |
| **Open in Safari (Apple Pay)** and links to other apps | Leave the environment, after you confirm |

The environment manager is a separate process. Its update checks and subscription downloads do not use an environment's proxy.

## Known leak on macOS 27: missing issuer certificates

**On macOS 27 a website can find out your real IP address, although the environment uses a proxy.** macOS 15 and 26 did not do this in the same test.

A website normally sends its certificate together with the certificate of the issuer. If the issuer's certificate is missing, macOS 27 downloads it from an address that is written in the website's certificate. The macOS certificate service (`trustd`) does this, not Safarier, and it does not know the environment's proxy: it looks the name up on this Mac and connects directly. The owner of that address sees your real IP address, and your network sees the name.

- With an ordinary, complete certificate nothing is downloaded. That is the usual case.
- A website can cause the download on purpose. Its certificate does not have to be valid: the download happens before the certificate is refused.
- Only the issuer's address was contacted in the test, not the address for revocation checks (OCSP).
- Safarier cannot switch this off. In the test, WebKit started the download before it asked the app about the certificate, and also when the app refused the certificate.

If your real IP address must stay hidden on macOS 27, also send the whole Mac through a VPN, so that direct connections do not show it either. We have not tested this with particular VPN apps.

## What is not covered

- **Local addresses.** macOS never sends requests for loopback and private addresses through a proxy. They are blocked by default; see [Local Network Blocking](local-network.md). An environment that allows local access reaches them directly.
- **macOS services, not measured.** Paths that belong to macOS were not measured: certificate revocation checks, the fraudulent website list, AirPlay, printing, Handoff and the like. The system may contact Apple or a certificate authority directly, for example to check whether a certificate was revoked or to look up a partial hash of an address in the fraudulent website list. Two cases were checked on macOS 15 and 26 and showed no direct request: neither the issuer nor the OCSP address in a certificate was contacted (macOS 27 does contact the issuer, see above), and a passkey request for another site did not fetch that site's list of related origins.
- **macOS versions not listed above.** Features that a later WebKit adds are not known here. The control run fails when a channel that used to be unused becomes active.

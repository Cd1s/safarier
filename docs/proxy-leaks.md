# What goes through an environment's proxy

An environment with a proxy, subscription node or custom outbound sends its web traffic and DNS lookups through that proxy. If the proxy is down, pages stop loading; nothing falls back to a direct connection. This page lists every channel that was checked, how, and what remains outside.

"Force Local Network" environments use the same path (a local sing-box), so the same table applies to them.

## How it is measured

`ProxyLeakMatrixTests` opens one page that uses every channel at once. The servers are on the test machine:

- a proxy (SOCKS5 and HTTP CONNECT) that records each request and the source port of each connection it opens;
- an HTTP, HTTPS and UDP origin that records the source port of every connection. A port the proxy did not open is a leak;
- a name server for the test domains. The names also resolve on the machine itself, so a lookup or a connection that skips the proxy succeeds and is recorded instead of failing quietly.

Each channel has its own host name. A control run without a proxy must see every channel going direct, otherwise the test fails. Every CI run repeats the measurement and prints the table as `LEAK|` lines.

## Results

@@TABLE@@

`prefetch`, speculation rules and page icons are not loaded by this WebKit, with or without a proxy.

## Turned off because WebKit bypasses the proxy

WebKit opens these outside the proxy, so Safarier turns them off in every environment with a proxy. The `proxyBypassGuard` line in the Runner log and in `safarier probe` shows the result. If one of them cannot be turned off, the environment does not start.

| Feature | What it did with a proxy set | Effect of turning it off |
|---|---|---|
| WebTransport | Connected directly over UDP and looked the name up locally, even with the proxy down | `WebTransport` is not available to pages |
| `<link rel="dns-prefetch">` | Looked the name up on this Mac (macOS 26) | The hint is ignored |
| Private Click Measurement | Contacted the site directly when a link with measurement attributes was clicked, in persistent environments | No ad measurement; pages cannot tell |
| WebRTC | Sent STUN and TURN directly | No calls. This one can be turned back on per environment, see [WebRTC and proxies](webrtc.md) |

WebKit fixed DNS prefetch and WebTransport in [69572d36a7](https://github.com/WebKit/WebKit/commit/69572d36a7) and [fed1892a51](https://github.com/WebKit/WebKit/commit/fed1892a51). WebTransport stays off with fixed versions too: SOCKS5 and HTTP CONNECT proxies cannot carry it.

Two macOS features also load pages by themselves, outside the environment:

- **Share menu.** For a bare link, macOS fetches the page to show a preview. In environments with a proxy, the share button hands over the title with the link, and nothing is fetched. The right-click **Share…** item for links and media is removed, because WebKit always passes the bare link; use **Copy Link**.
- **Link previews** (force click on a link) load the page in a system panel. They are off in environments with a proxy. This follows from the WebKit source; it was not measured, because a test cannot force click.

## Requests made by Safarier itself

Everything the browser process of an environment does on the network:

| What | Route |
|---|---|
| Userscript requests (`GM_xmlhttpRequest`) | `URLSession` with the environment's proxy, no fallback (measured) |
| Finding the exit region for "follow proxy" | `curl` through the environment's proxy with remote DNS; skipped without a proxy |
| sing-box and Mieru helpers | Connect to the node. If the node's address is a host name, this Mac looks it up |
| DNS probing for Force Local Network | Direct, only in environments without a proxy |
| Browser control for agents | A local socket, no network |
| Check for updates, About, GitHub links | Open in your default browser |
| **Open in Safari (Apple Pay)** and links to other apps | Leave the environment, after you confirm |

The environment manager is a separate process. Its update checks and subscription downloads do not use an environment's proxy.

## What is not covered

- **Local addresses.** macOS never sends requests for loopback and private addresses through a proxy. They are blocked by default; see [Local Network Blocking](local-network.md). An environment that allows local access reaches them directly.
- **macOS services.** The system may contact Apple or a certificate authority directly, for example to check whether a certificate was revoked or to look up a partial hash of an address in the fraudulent website list. The tests did not see any request to the visited site: neither the issuer nor the OCSP address in a certificate was contacted, and a passkey request for another site did not fetch that site's list of related origins.
- **macOS versions not listed above.** Features that a later WebKit adds are not known here. The control run fails when a channel that used to be unused becomes active.

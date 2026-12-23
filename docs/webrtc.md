# WebRTC and proxies

WebRTC (calls, screen sharing and data channels between browsers) is off by default in environments with a proxy or node. The system WebKit cannot send it through a proxy, so leaving it on shows websites your real address. This page records how that was measured and what a real solution needs.

## What happens when it is on

Turn off **Disable WebRTC** in the environment editor, or pass `--spi` without `webrtc`, and a website can read your real public address with a few lines of script, whatever proxy the environment uses. The page needs no permission for that. Use this only in environments where the address does not matter.

If WebRTC should be off and Safarier cannot turn it off on some future version of WebKit, a proxied environment refuses to start instead of opening pages with the leak.

## Measurements

`WebRTCRoutingTests` loads a page through a recording proxy and lets it open an `RTCPeerConnection` with a local STUN server (UDP) and a local TURN server (`transport=tcp`). A packet counts as proxied only if it arrives on a connection the proxy opened. The TURN server is only a port that records who connects: the test sees a direct TCP connection that starts with a TURN Allocate request, and no session is set up. The proxy accepts SOCKS5 `UDP ASSOCIATE`, so UDP could have used it.

With SOCKS5 and with HTTP CONNECT, on macOS 26.7.3 (WebKit 21624.5.1.11.3):

| Engine setting | STUN over UDP | TURN over TCP | `UDP ASSOCIATE` requests |
|---|---|---|---|
| Defaults | direct | direct | 0 |
| WebRTC socket proxying, on and off | direct | direct | 0 |
| ICE candidate filtering, on and off | direct | direct | 0 |
| Enumerating all network interfaces, on and off | direct | direct | 0 |
| Enumerating visible network interfaces, on and off | direct | direct | 0 |
| Interface monitoring through Network.framework, on and off | direct | direct | 0 |
| Service class for WebRTC sockets, on and off | direct | direct | 0 |
| All of them on, all of them off | direct | direct | 0 |
| The older per-session proxy dictionary, set as well | direct | direct | 0 |

macOS 15.8.3 (WebKit 20621.3.11.11.3) gives the same result for the defaults, all settings on, all off, and the proxy dictionary. It lacks the last two settings.

The STUN and TURN host names were resolved on the Mac as well, not by the proxy. Turning candidate filtering off makes it worse: the page also sees the local network address.

There is no setting for "relay only" or "TCP only", and neither would help, because the TCP connection to the TURN server is direct too. "WebRTC socket proxying" refers to iCloud Private Relay, not to the proxy of a data store.

The WebKit source agrees. The network process opens ICE sockets with its own Network.framework parameters and never looks at the proxy configuration of the data store ([UDP](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/NetworkProcess/webrtc/NetworkRTCUDPSocketCocoa.mm), [TCP](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/NetworkProcess/webrtc/NetworkRTCTCPSocketCocoa.mm)).

## What would make calls work

One of these:

1. **A change in WebKit.** The sockets would have to use the data store's proxy, as WebTransport does since [fed1892a51](https://github.com/WebKit/WebKit/commit/fed1892a51). SOCKS5 and HTTP CONNECT configurations carry only TCP there, so even then only TURN over TCP would work. `WebRTCRoutingTests` fails as soon as an ICE packet reaches the proxy, so a new macOS version that changes this will be noticed.
2. **A Network Extension** (transparent proxy) that takes over the UDP and TCP flows of one Runner. [Pull request #32](https://github.com/Cd1s/safarier/pull/32) drafts it. It needs a paid Apple Developer account, a provisioning profile with the Network Extension entitlement and a notarized app. Safarier is ad-hoc signed and cannot load one. The draft also lists open questions: whether WebKit's sockets are attributed to the right Runner, and what happens while the extension restarts.

Routing the whole Mac through a VPN or a TUN client also covers WebRTC, but then every environment on the Mac shares that exit.

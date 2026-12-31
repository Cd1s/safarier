# Local Network Blocking

macOS never sends requests for loopback and private addresses through a proxy, so an environment's proxy does not cover them. Without blocking, a public website can open `https://` or `wss://` connections to this Mac and the local network. An open port fails more slowly than a closed one, so the site can tell which ports are open. That reveals local proxies, remote-desktop tools and LAN devices, and every environment on the same Mac shows the same result.

By default, each environment blocks requests from websites and extensions to:

- loopback and unspecified addresses: `127.0.0.0/8`, `0.0.0.0/8`, `[::1]`, `[::]`
- private and link-local addresses: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16`, `[fc00::/7]`, `[fe80::/10]`
- carrier-grade NAT addresses, also used by Tailscale: `100.64.0.0/10`
- IPv4-mapped IPv6 addresses: `[::ffff:…]`
- local names: `localhost`, `*.localhost`, `*.local`, `*.home.arpa`

The rules are a native WebKit content rule list, not an injected script. They cover every request type: fetch, WebSocket, images, frames, workers, pings, pop-up windows and extension background pages. A blocked request fails immediately, the same way for every port.

Opening a local address yourself still works. This covers addresses you open from the address bar, history, startup tabs or the agent, and redirects that stay on the same address (for example a router's `/` → `/login`, or `http://` → `https://` on the default ports). When you open an address yourself, or open a link in a new tab, a redirect to a different local address is blocked.

Once a local page is open, it can make its own requests and follow links to other local addresses. Back, forward and reload also work, and local files are allowed.

Websites and extensions cannot send a tab or pop-up window to a local address. A redirect from a page, `window.open`, a userscript's `GM_openInTab` on a public page, or a `tabs.create` / `tabs.update` call is refused. Without this rule, a site could detect open ports from whether such a navigation loads or fails.

## Userscripts

Safarier sends `GM_xmlhttpRequest` requests itself, outside WebKit, so the content rules do not see them. The same addresses are blocked there by a separate check, for the first address and for every redirect. Different spellings of an address (`127.1`, `0x7f000001`) count as the address.

A userscript that talks to a tool on this Mac or in the network, such as aria2, still works when both are true:

1. The script names the address in its header, for example `// @connect 127.0.0.1`. `@connect *` is not enough.
2. You allow that script to contact that address in this environment. The answer covers one scheme, host and port: allowing `http://127.0.0.1:6800` does not open any other port. Safarier asks the first time and remembers **Always Allow** and **Deny**. To take a decision back, click the network button next to the script in the **Userscripts & Extensions** panel.

An environment that allows local network access skips the second step. A script on a local page can always contact that page's own address with the same port.

In an environment that connects directly, Safarier also resolves the name first and treats a name that leads to a local address as local. If the name leads somewhere else by the time the connection is made, the request is sent, but the script does not get the answer. With a proxy, a node or a system proxy, Safarier does not resolve names, because that would reveal them to the local DNS server; the limits below apply.

## Turning it off

Turn on **Allow Websites to Access the Local Network** under **Privacy & Fingerprint Protection** in the environment editor. You can also run `safarier profile update PROFILE_ID --allow-local-network`. Use `--no-allow-local-network` to block again. Restart the environment to apply the change.

The start page's privacy report lists **Local network blocking** when the rules are on. The Runner log reports the `localNetworkGuard` capability. If the rules cannot be loaded, the environment does not start.

## Limits

- The rules match the host in the URL. A web page or extension can use a public domain that resolves to a local address, such as `127.0.0.1.nip.io`. It is not blocked by name:
  - In a direct environment, it connects locally.
  - With a remote proxy or a subscription node, the proxy resolves the name on its own side, so it cannot reach this Mac.
  - With a proxy running on this Mac, such as Clash, that proxy's own routing decides.
- A public address that redirects to a local one is blocked, even when you opened it yourself. Sign-ins that return to an app on this Mac (an OAuth callback to `http://127.0.0.1:…`) need local network access allowed for that environment.
- WebRTC is not covered. Environments with a proxy or node turn WebRTC off by default.

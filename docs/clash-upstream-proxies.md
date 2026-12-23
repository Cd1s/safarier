# Clash nodes and upstream latency

Clash YAML imports accept HTTP / HTTPS, SOCKS5, Shadowsocks / SS2022, VMess, Trojan, AnyTLS, VLESS (including Reality), Mieru, Hysteria, Hysteria2, TUIC v5, and SSH. Remote subscriptions, pasted YAML, Base64 YAML, and the **Choose Subscription File…** button use the same parser. Existing URI imports remain available; Mieru uses Clash YAML, not a new URI format.

Only the `proxies` list is read. Global DNS, routing, groups, listeners, and controllers are never applied. Unsupported protocols are counted and skipped. An invalid or inexpressible node is rejected by itself: the import lists its name and the reason, and the other nodes are imported. The import fails only when no node is usable. No YAML or credentials are echoed. Subscription caches and pasted source files are written with 0600 permissions.

| Protocol | Imported options | Runtime |
| --- | --- | --- |
| HTTP / HTTPS | Optional username / password, TLS, SNI, certificate verification, ALPN | sing-box |
| SOCKS5 | Optional username / password | sing-box |
| Shadowsocks / SS2022 | Cipher, password / keys, simple-obfs, v2ray-plugin, or shadow-tls (versions 1–3) options | sing-box |
| VMess | UUID, alterId, cipher, TLS, SNI, TCP / WebSocket / gRPC | sing-box |
| Trojan | Password, SNI, certificate verification, ALPN, Reality, TCP / WebSocket / gRPC | sing-box |
| AnyTLS | Password, SNI, certificate verification, ALPN | sing-box |
| VLESS | UUID, TLS, SNI, flow, client fingerprint, Reality public key / short ID, TCP / WebSocket / gRPC | sing-box with uTLS |
| Mieru | Username, password, TCP / UDP transport, multiplexing level | Official Mieru helper |
| Hysteria2 | Password, SNI, certificate verification, ALPN, port hopping, Salamander or Gecko | sing-box with QUIC |
| TUIC v5 | UUID, password, SNI, certificate verification, ALPN (`h3` by default), congestion control, UDP relay mode, heartbeat, 0-RTT | sing-box with QUIC |
| Hysteria v1 | Password, `up` / `down` with units (Mbps by default), obfuscation, SNI, certificate verification, ALPN, port hopping | sing-box with QUIC |
| SSH | Username, password or inline private key, host keys and their algorithms | sing-box |

These options are refused, because sing-box cannot express them or because ignoring them would weaken the node: TUIC v4 tokens, Hysteria `faketcp` and `wechat-video`, Reality over QUIC, pinned certificates, client certificates, ECH, `dialer-proxy` on the new protocols, and paths to private key files. Options that only tune performance, such as receive windows and `fast-open`, are ignored. 

On the other Clash protocols, `fingerprint` (a pinned certificate), `name-cert-verify`, `certificate`, `ech-opts`, `plugin-opts.fingerprint`, and `dialer-proxy` cannot be applied either. These nodes are imported, and the import result lists each ignored setting with the names of its nodes. Without the pin, only the normal certificate check protects the connection, or none at all with `skip-cert-verify`. Without `dialer-proxy`, this Mac connects to the node directly. The same notice covers `pinSHA256`, `pcs`, `pqv`, `vcn`, and `ech` in `vless://`, `trojan://`, `vmess://`, and `anytls://` links.

An SSH node without `host-key` accepts any server key, as in mihomo and sing-box.

## Other formats

The format is recognized by the content of the subscription, not by its file name.

- **sing-box JSON**: only the `outbounds` list is read. Groups, `direct`, routes, DNS, and inbounds are left out. A Shadowsocks outbound whose `detour` is a `shadowtls` outbound becomes one node; any other `detour` is refused. An option that a node cannot express rejects that node and is named in the reason, unless the node works without it: Hysteria2 `bbr_profile`, `hop_interval_max`, `disable_chrome_parrot`, and Gecko packet sizes, and SSH `cipher`, `mac`, and `kex_algorithm` are passed on, and values that sing-box refuses are listed as ignored. A Hysteria2 `realm` is refused, because it takes the place of the server.
- **SIP008**: every entry of `servers` becomes a Shadowsocks node.
- **Links**: `tuic://uuid:password@host:port`, `hysteria://host:port?auth=…&upmbps=…&downmbps=…`, `hysteria2://` and `hy2://` in the [official format](https://v2.hysteria.network/docs/developers/URI-Scheme/) (`pinSHA256` and `ech` are refused), `ssh://user:password@host:port`, and `ss://` with `plugin=shadow-tls;…` or Shadowrocket's `shadow-tls=` parameter.

A subscription can have up to 8 MB of text and 10,000 entries; a larger one is not imported, and the message says so. Names are cut after 128 characters, and control characters and text direction marks are removed.

Latency tests run up to 256 nodes at once, and then the next batch. Before a batch starts, `sing-box check` finds the outbounds it does not accept. Those nodes show the reason, and the others are tested.

`ip-version` is retained. sing-box nodes map it to a local resolver's address-family strategy for the proxy server only. Mieru uses its native system resolver; the official CLI does not expose Clash's address-family preference. Website destinations continue through the proxy. The browser feature covers TCP web traffic, as before.

## Refreshing and renamed nodes

Environments and proxy chains refer to a node by its name. When a refresh changes names, the reference follows the connection data: protocol, server, port or port set, and credentials. Transport, TLS settings, and the name do not count.

- One new name has the same connection data: the reference moves to it, together with saving the subscription.
- Several names have it: only a clearly closest name counts, after removing flags, traffic, dates, and multipliers. Different numbers or flags never match. Otherwise the old name stays, the environment does not start, and the message lists the candidates.
- Two nodes swapped their names, or a name now belongs to another server while the old server is still in the list: the reference follows the old server.
- The name is still there, but its server or account changed and the old one is gone: the name stays valid, because providers replace servers behind a name. The message says so.

The refresh message names every environment and upstream concerned. Running environments keep their connection until they are started again. Safarier never switches to a direct connection.

## Mieru lifecycle and packaging

Run `scripts/build-mieru.sh` before `scripts/build-app.sh`. The preparation script fetches pinned official Mieru 3.39.0 macOS arm64 / amd64 binaries, verifies each published SHA-256, and includes the GPL license and source location. Packaging requires both architectures, bundles the helper, and signs it with the application. For a development checkout, set `SAFARIER_MIERU` to the prepared executable.

A standalone Mieru node runs one foreground `mieru run` process with RPC and LAN access disabled. Configuration is passed through `MIERU_CONFIG_JSON_FILE`, with inherited `MIERU_CONFIG_FILE` removed. Raw helper output is suppressed because decoder errors may contain credentials.

For a Mieru upstream, traffic follows:

`WebKit → local sing-box SOCKS → local Mieru SOCKS → Mieru server → saved exit → website`

The two local helpers implement two remote hops. The sing-box exit detours through the loopback Mieru bridge; there is no direct or fallback outbound in the chain. Both helpers are stopped on cleanup. Each has its own identity-checked PID record and 0600 configuration; orphan recovery and workspace removal include the bridge's files.

## Latency semantics

Tests perform the existing certificate-verified HTTPS request to Cloudflare through a temporary local proxy. The displayed milliseconds are the HTTPS request's total duration, including proxy negotiation; helper startup time is excluded. They are not ICMP ping results or download-speed measurements.

Subscription tables and environment / upstream node pickers share results in memory. Users can test one node, all nodes, or the currently filtered picker list. A batch of up to 256 nodes uses one temporary sing-box core and one parallel curl process; authenticated local SOCKS users route each request to its own node. All requests start concurrently (curl's limit is 10,000), results appear as each finishes, and each request has an eight-second deadline. Mieru nodes retain their dedicated helper bridges. Cancelling stops the batch and removes its private files before a retry starts. Opening a picker never starts a test automatically. Cancelled, refreshed, deleted, or externally modified nodes cannot publish stale results. Failures retain a sanitized explanation in the tooltip. Results are not written into subscriptions. Refreshing a subscription also reports any unsupported nodes that were skipped.

Subscription tables and the shared environment / upstream node picker default to ascending latency and re-sort as results arrive. Click the **HTTPS Latency** heading to switch between ascending and descending durations. Successful nodes come first, untested / queued / running nodes follow, and failed nodes always stay last in either direction. Equal durations and unfinished or failed nodes retain their order from the subscription. Picker search filters this sorted list; **Test Listed Nodes** tests all matches, including rows outside the visible scroll area. An empty search tests the entire subscription.

The upstream editor measures only the chosen upstream. The saved exit's existing **Test Connection** action measures the complete chain and displays the final exit IP; its result also appears in the proxy sidebar.

## Validation

Regression tests cover mixed block / flow YAML, Reality and TLS options, invalid supported entries, unsupported entries, Base64 and local imports, private storage, node-test concurrency / cancellation / stale results, and actual Mieru startup and cleanup. Generated sing-box configurations are checked against the real engine. Native helper tests require `SAFARIER_MIERU`; they skip explicitly when the helper is unavailable. Set `SAFARIER_MITA` to a locally built official Mieru server to also run the loopback HTTPS test: standalone Mieru, an authenticated HTTP exit through Mieru, and fail-closed behavior after the Mieru server stops. This fixture binds only 127.0.0.1 and uses a temporary CA; it does not change the system trust store.

Real subscription files, node names, servers, passwords, UUIDs, and keys are never included in fixtures or PR content. Live service availability is separate from parsing and configuration validation.

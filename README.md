<div align="center">
  <img src="docs/assets/logo.svg" width="108" height="108" alt="Safarier Icon" />
  <h1>Safarier</h1>
  <p><strong>The Native Safari Multi-Environment Browser for macOS</strong></p>
  <p>Run dozens of isolated accounts side-by-side — powered by Apple's real Safari engine, Safari Private Browsing protection, 34 authentic Mac hardware presets, and built-in global proxy routing.</p>
  <p>
    <a href="https://github.com/panda-z519/safarier/releases/latest"><img src="https://img.shields.io/badge/Release-v1.5.28-0A84FF?style=flat-square" alt="Release v1.5.28" /></a>
    <a href="https://github.com/panda-z519/safarier/releases"><img src="https://img.shields.io/badge/Beta-v1.5.29--beta.1-FF9F0A?style=flat-square" alt="Beta v1.5.29-beta.1" /></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-1d1d1f?style=flat-square&logo=apple" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-34C759?style=flat-square" alt="Universal" />
    <img src="https://img.shields.io/badge/Engine-Native%20Safari-007AFF?style=flat-square&logo=safari" alt="Native Safari" />
    <a href="https://linux.do"><img src="https://img.shields.io/badge/Community-LINUX%20DO-F59E0B?style=flat-square" alt="LINUX DO" /></a>
  </p>
  <p>
    <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
  </p>
</div>

<div align="center">
  <img src="docs/assets/hero-en.png" width="100%" alt="Safarier Multi-Environment Manager and Browser" />
</div>

---

## Fork Changes Over Upstream & PR Status

This fork tracks upstream [Cd1s/safarier](https://github.com/Cd1s/safarier), synced with Russian & Turkish localizations, Local Network Guard port-probing defense, Cookie batch import, proxy string auto-fill, subscription renaming, Open in Safari for Apple Pay, SOCKS5-over-TLS validation, and `sing-box 1.14.6`. Below are **fork-only changes and open PRs** (4 merged upstream PRs are collapsed below):

| Change | Why & Summary | Upstream PR Status |
|---|---|---|
| **External App Custom URL Scheme Handoff** | Fixes unsupported-URL errors when pages hand off via custom schemes (`claude://`, `mailto:`, `zoommtg://`, etc.): intercepts main-frame, iframe, new-window, and extension-popup external URLs, shows a native confirmation sheet with an isolation warning, and opens the resolved macOS app only after confirmation. | Open PR: [Cd1s/safarier#64](https://github.com/Cd1s/safarier/pull/64) |
| **Dual Update Channels (Stable / Beta) & Auto-Promotion** | Adds in-app **Stable (Recommended)** and **Include Beta** channels in a single `Safarier.app` using strict SemVer 2.0.0 precedence: snapshots configs (`0700`/`0600`) automatically before first stepping from Stable into Beta, promotes seamlessly to Stable when released, and keeps Homebrew Cask Stable-only. | PR branch ready (`feat/update-channel-prerelease`) |
| **External Extension Marketplace (Beta Channel)** | Ships the experimental external extension marketplace & online sources in the `v1.5.29-beta.1` Pre-release channel while keeping Stable focused on pure native Safari extensions until stabilized. | Beta channel (Pre-release) |
| **Pinned Physical Interface, DNS Probing & Exit IP** | Built to isolate a mobile hotspot from the Mac's primary network for strict sign-ups like Oracle Cloud: pins profiles to a secondary NIC, probes DNS pre-launch, allowlists `localhost`, shows exit IPs, warns on Clash TUN WebRTC, and adds `--local-interface` (fail-closed). | Open PR: [Cd1s/safarier#58](https://github.com/Cd1s/safarier/pull/58) |
| **Pure Safari WebExtensions & 3-Layer Userscripts Sync** | Keeps extensions purely native to Safari without cross-browser compatibility issues: `WKWebExtension` offline import/upgrade, local Safari discovery, Extensions Hub, `safarier ext` CLI, and 3-layer Userscripts syncing (native Safari / global / per-profile). | Fork feature (not yet submitted) |
| **Sidebar Profile Reordering & Grouping** | Keeps large profile lists organized: drag/context-menu reordering, collapsible color-tagged groups (ungrouping retains profiles), live group switching without draft loss, and CLI group display. | Fork feature (not yet submitted) |
| **Window Undo (`⌘Z`) & Navigation Performance** | Prevents losing closed multi-tab windows and removes navigation stalls: restores full windows via `⌘Z` / `⇧⌘T` (keeping text undo priority), plus async history writes, lazy start page, differential address bar updates, and cached signature checks. | Open PR: [Cd1s/safarier#55](https://github.com/Cd1s/safarier/pull/55) |
| **Consolidated Proxy Keychain & Proxy/Subscription Management Overhaul** | Cuts repeated Keychain prompts across upgrades/proxies and hardens proxy/subscription workflows: consolidates standalone proxy credentials, adds multi-line batch proxy import with preview-consistent atomic saving, safe deletion with default profile migration, searchable keyboard-navigable proxy/node pickers, credential redaction, and concurrency mutex/rollback protection. | Fork fix & enhancement |
| **Native Manager Polish & Fork Update Channel** | Reduces tab-hopping and custom-skin overhead: restores single-page grouped forms and classic 3-way appearance (System / Light / Dark) with 4 sidebar styles, live search, dedicated workbenches, full-row startup-tab drag, and fork updates/Cask. | Fork enhancement |
| **Reliable In-App Update & Language Relaunch** | Prevents duplicate processes when sheets block exit: dismisses modals before quitting, waits for old PID exit before relaunching, forwards `SAFARIER_HOME` & language, and fixes startup lock races. | Fork fix |
| **GitHub Actions Tag-Based Releases** | Automatically builds and publishes Apple Silicon, Intel, and Universal zips with SHA-256 checksums on `vX.Y.Z` Stable or `vX.Y.Z-(beta|rc).N` Pre-release tags (or manual dispatch), marking previews as Pre-release and skipping Homebrew Cask updates. | Fork release automation |

<details>
<summary><strong>Merged Upstream Branches / PR History (4 items: #44 / #45 / #46 / #48 — click to expand)</strong></summary>

| Change | Summary | Upstream PR |
|---|---|---|
| **Multi-Tab Startup Lists & Per-Item Pause** | Multiple startup URLs per profile with drag reordering and per-item pause (see [Startup Tabs](docs/startup-tabs.md)); fork retains follow-up UI and bounds fixes. | Core merged: [Cd1s/safarier#44](https://github.com/Cd1s/safarier/pull/44) |
| **Manager Window Keep-Alive & Multi-Path Reopen** | Keeps manager alive in background on window close (`⌘Q` quits); reopen via Dock, `⌘\``, or `⌥⌘0` with single-instance lock protection. | Merged: [Cd1s/safarier#45](https://github.com/Cd1s/safarier/pull/45) |
| **Browser `⌘D` Add to Startup Tabs** | Native Safari-style sheet on `⌘D` to trim URLs, set as Home, detect duplicates/paused entries, sync live to Manager, and undo via toast. | Merged: [Cd1s/safarier#46](https://github.com/Cd1s/safarier/pull/46) |
| **Force Local Network in Direct Mode (Initial)** | Binds active physical interface to bypass system proxies and Clash/VPN TUN with fail-closed blocking (pinned NIC enhancements in `#58`). | Merged: [Cd1s/safarier#48](https://github.com/Cd1s/safarier/pull/48) |

</details>

---

## Why Safarier?

Most multi-account or "fingerprint" browsers on the market are built on modified versions of Chrome that try to fake hardware parameters using injected scripts. Modern websites can easily detect those fake scripts.

**Safarier takes a fundamentally different approach:**

- **100% Real macOS Safari Engine**: Every Safarier window runs on Apple's native system `WebKit` engine. To any website, your connection signature, rendering engine, and system behavior are genuinely macOS Safari.
- **Safari Private Browsing Grade Protection**: Uses Apple's native anti-fingerprinting shield to protect Canvas, WebGL, and Audio signatures naturally — zero fake scripts, zero browser extensions required.
- **Complete Account Isolation**: Each environment runs in its own separate process and storage space. Cookies, login sessions, local storage, cache, and proxy routes never cross over between environments.

<div align="center">
  <img src="docs/assets/check-en.png" width="460" alt="Safarier Fingerprint Detection Result (Low Risk)" />
</div>

---

## Download & Install

### Install with Homebrew

This repository doubles as a Homebrew tap — tap it by URL and install:

```sh
brew tap panda-z519/safarier https://github.com/panda-z519/safarier
brew install --cask panda-z519/safarier/safarier
```

The cask picks the Apple Silicon or Intel build automatically and can be upgraded with `brew upgrade --cask safarier`. Later releases are also picked up by the app's own **About → Check for Updates…**.

### Download the zip

Choose the package for your Mac from [GitHub Releases](https://github.com/panda-z519/safarier/releases/latest) (supports **macOS 14 Sonoma**, **macOS 15 Sequoia**, and later):

| Edition | Recommended For | Download Package |
|---|---|---|
| **Apple Silicon** | Mac with **Apple Silicon** chip | [**`Safarier-v1.5.28-macOS-arm64.zip`**](https://github.com/panda-z519/safarier/releases/latest) |
| **Intel** | Intel-based Mac | [**`Safarier-v1.5.28-macOS-x86_64.zip`**](https://github.com/panda-z519/safarier/releases/latest) |
| **Universal** | Works on both Apple Silicon & Intel Macs | [**`Safarier-v1.5.28-macOS-universal.zip`**](https://github.com/panda-z519/safarier/releases/latest) |

1. Unzip the downloaded file and drag **`Safarier.app`** into your **`Applications`** folder.
2. If macOS prompts that the app cannot be verified on first launch, run this single command in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Safarier.app
   ```

The app is ad-hoc signed rather than signed with an Apple Developer ID and notarized, so it is distributed through this repository as a Homebrew tap (via `brew tap` with an explicit URL) instead of the official `homebrew-cask` repository.

### Update Channels & Beta Preview (Pre-release)

Starting with `v1.5.21`, a single `Safarier.app` supports switching update channels in-app without maintaining two separate apps:

- **Where to switch**: Menu bar **Safarier → Update Channel** or the manager toolbar menu → **Update Channel**, choosing between **Stable (Recommended)** and **Include Beta**.
- **Beta preview features**: The [**`v1.5.29-beta.1`**](https://github.com/panda-z519/safarier/releases/tag/v1.5.29-beta.1) Pre-release adds the experimental **External Extension Marketplace** while Stable stays focused on pure native Safari extensions.
- **Auto-backup & seamless promotion**: Before first upgrading from Stable to a Beta build, Safarier automatically snapshots your workspace configs (`0700`/`0600`). Switching back to Stable never forces a downgrade — once the matching Stable release (e.g. `v1.5.29`) ships, Beta installs promote seamlessly in place. Homebrew Cask tracks Stable releases only.

---

## What Environments Can Safarier Simulate?

| Capability | What It Does for You |
|---|---|
| **Independent Account Spaces** | Create unlimited **Persistent** spaces (stay logged in forever) or **Temporary Private** spaces (auto-wiped when closed). Press **`⌘D`** to clone any environment in one click. |
| **Find Any Account Instantly** | Press **`⌘F`** in the manager, or **`⌥⌘K`** from any browser window, and type part of a name, group, note, proxy, node, subscription, physical interface, or URL. Results are ranked, `3` finds *Account 3* before *Account 13*, and Chinese names are found by pinyin or initials (`zfb` finds 支付宝). Press `↩` to open the environment or bring it to the front. |
| **Profile Reordering & Grouping** | Drag and drop or use context menus in the sidebar to reorder profiles and groups; organize profiles into collapsible color-tagged groups (ungrouping safely keeps all profiles in **Ungrouped**), switch groups live in the detail view without disturbing unsaved drafts, and view groups in CLI `profile list`. |
| **Startup Tab Lists** | Configure multiple URLs per environment, reorder them, and pause individual tabs without deleting them. Enabled tabs open in order in one window with the first tab selected as Home. See [Startup Tabs](docs/startup-tabs.md). |
| **Pure Safari WebExtensions & Userscripts Sync** | Powered by Apple's public `WKWebExtension` API (macOS 15.4+): securely import and upgrade Safari extensions (unpacked folders, `.app`, `.appex`, and `.zip`), discover local Safari extensions with global or per-profile toggling, use 3-layer Userscripts syncing (follow native Safari baseline / global default / per-profile override & allowlist with live folder linking), and manage via `safarier ext` CLI. |
| **34 Real Mac Models** | Simulate **MacBook Pro 16" & 14"** (Apple Silicon XDR), **MacBook Air 15" & 13"**, **iMac 24" 4.5K**, **Mac Studio (5K Studio Display)**, **Mac mini (4K Retina)**, and **Mac Pro (6K XDR)** — complete with matching Retina ratio, P3 wide color, and HDR display traits. |
| **Auto Follow-Proxy Region** | Safarier detects the proxy exit region and time zone at launch. Automatic languages follow the effective time zone (for example, en-US for US time zones), including manually configured time zones. Custom languages take priority. Environments with a direct connection can use **Follow Exit IP** instead, which does the same for this Mac's network, such as a system-wide VPN or the system proxy. |
| **Real Mac Font Isolation** | Enabled by default: blocks third-party fonts and filters built-in and downloaded CJK-specific fonts by the effective language. English profiles hide Songti, Hiragino Sans GB, PingFang and their localized aliases, while keeping common fonts and general character fallback. Restart the profile after language, time zone or font changes. |
| **Built-in All-Protocol Proxy** | No external proxy client needed. Paste a subscription URL or paste node links (`VLESS` / `Reality`, `VMess`, `Trojan`, `Shadowsocks` / `SS2022`, `AnyTLS`, `SOCKS5`, `HTTP`) directly. |
| **Two-Hop Proxy Chains** | Add a saved proxy, subscription node, or custom sing-box outbound as the upstream for a SOCKS5 / HTTP exit proxy. Environments and connection tests use the entire chain, with no fallback to a single hop or direct access. |
| **Zero-Leak Protection** | Every environment routes traffic and DNS strictly through its assigned node, disables engine features that could bypass the proxy (fail-closed), and keeps WebRTC off by default on proxied environments. If a proxy disconnects, page loading stops immediately and **never** falls back to your real local IP. See [Proxy Leak Matrix](docs/proxy-leaks.md) and [WebRTC & Proxies](docs/webrtc.md). |
| **Local Network Bypass (Skip System Proxy & TUN)** | Under Direct outbound, enable **Force Local Network** to bind either the primary physical interface automatically or a pinned secondary interface (such as a Wi-Fi mobile hotspot—ideal for isolating a mobile hotspot from your Mac's main network during Oracle Cloud sign-ups) with pre-launch UDP DNS probing, `localhost` loopback allowlisting, on-demand public exit IP display, and Clash TUN WebRTC leak warnings—completely bypassing macOS system proxies and Clash/VPN TUN without affecting other apps or profiles. Fails closed if the target interface is offline or missing. CLI supports `--bypass-system-proxy`, `--no-bypass-system-proxy`, and `--local-interface`. |

[Clash YAML subscriptions and local files](docs/clash-upstream-proxies.md) support **HTTP / HTTPS, SOCKS5, Shadowsocks / SS2022, VMess, Trojan, AnyTLS, VLESS / Reality, Mieru, and Hysteria2** (including port hopping). All can be bound to environments or selected as upstreams. Only nodes are imported; Clash DNS, rules, and listeners are not applied.

Adding or refreshing a subscription uses the system network settings and automatically retries once without the system proxy after an HTTP 403 response. This retry applies only to subscription downloads.

If a remote subscription contains Hysteria2 links that would be skipped, Safarier automatically requests Clash format from the same URL. It uses the more complete response when it also preserves the existing usable nodes and their names.

Subscription tables and node pickers offer individual and batch **HTTPS latency** tests, with concurrent requests, an eight-second per-node deadline, and cancellation support. Both default to ascending latency; click the **HTTPS Latency** heading to reverse the order. Failed nodes always stay at the bottom, and unfinished tests follow successful nodes. In a picker, **Test Listed Nodes** tests every search match, or the entire subscription when the search is empty. The upstream editor measures the selected upstream; **Test Connection** on the saved exit measures the complete chain and reports the final exit IP.

---

## Configuring a Proxy Chain

Add or edit the final exit under **Proxies**, then select an upstream: **Saved Proxy**, **Subscription Node**, or **Custom**. You can add a new upstream proxy from the editor. Custom JSON accepts one sing-box outbound object; full configurations and user-specified `detour` fields are rejected.

Traffic follows **this Mac → upstream → exit proxy → website**. Select the saved exit proxy in an environment to use the chain. All environments using that proxy share its upstream settings; restart them after changes. Connection tests and automatic language/time zone detection use the final exit. This version covers TCP browsing and supports exactly two hops: a proxy cannot reference itself or use another chained proxy as its upstream. Referenced proxies and subscriptions cannot be deleted; a missing upstream node prevents connection.

CLI equivalents (replace the IDs with actual values):

```sh
safarier proxy update EXIT_PROXY_ID --upstream-proxy ENTRY_PROXY_ID
safarier proxy update EXIT_PROXY_ID --upstream-sub SUBSCRIPTION_ID --upstream-node "Node name"
safarier proxy update EXIT_PROXY_ID --upstream-json-file /path/to/outbound.json
safarier proxy update EXIT_PROXY_ID --upstream-proxy none
```

Saved proxy passwords remain in Keychain. Custom JSON may contain credentials and is stored in the proxy metadata file with `0600` permissions; remove credentials before sharing it.

Saving any upstream uses proxy document version 2. Older Safarier versions reject that file instead of silently using a single hop. Before downgrading, remove all upstreams and save them in the newer version. Chains saved by earlier development builds must be saved again to gain this protection.

---

## Authentic Safari Browsing Experience

<div align="center">
  <img src="docs/assets/browser-en.png" width="100%" alt="Safarier Native Safari Browsing Experience" />
</div>

Safarier is designed to feel right at home for every Mac and Safari user:

- **Unified Safari Toolbar & Smart Address Bar**: Displays the current environment badge, security lock, loading progress, and supports right-click **Paste and Go / Paste and Search**.
- **Complete Safari Right-Click Menu**: Open links, images, videos, or frames in a new tab, background tab, or new window; save pages; inspect elements; or highlight text and **Search with Google directly inside the current environment's proxy** (never jumping out to your system default browser).
- **Seamless Multi-Window & Multi-Tab Workflow**: Native macOS tabs, tab overview grid, and instant **`⌘\`` / `⌘·`** switching across multiple windows and environments.

### Essential Shortcuts

| Action | Shortcut | Action | Shortcut |
|---|---|---|---|
| **New Tab / New Window** | `⌘T` / `⌘N` | **Switch Windows (EN & CN IME)** | `⌘\`` / `⌘·` |
| **Reopen Last Closed Tab** | `⇧⌘T` | **Switch to Tab 1–8 / Last Tab** | `⌘1`–`⌘8` / `⌘9` |
| **Close Tab / Close Other Tabs** | `⌘W` / `⌥⌘W` | **Next / Previous Tab** | `⇧⌘]` / `⇧⌘[` |
| **Focus Address Bar / Add to Startup Tabs** | `⌘L` / `⌘D` | **Show All Tabs Overview** | `⇧⌘\` |
| **Reload / Force Reload** | `⌘R` / `⌥⌘R` | **Zoom Page / Zoom Text Only** | `⌘+` `⌘-` / `⌥⌘+` `⌥⌘-` |
| **Find on Page / Use Selection** | `⌘F` / `⌘E` | **Web Inspector / Page Source** | `⌥⌘I` / `⌥⌘U` |
| **Save Page / Export PDF** | `⌘S` / `⌘P` | **Show Downloads / Open Manager** | `⌥⌘L` / `⌥⌘0` |
| **Switch Environment** (browser and manager) | `⌥⌘K` | **Find Environment** (manager) | `⌘F`, then `↑` `↓` `↩`, `Esc` clears |

---

## Built for AI Agents

Control each profile through a local, owner-only CLI bridge: semantic snapshots with element references and viewport coordinates, framework-friendly form filling, character-by-character OTP input, visible-element waits, native coordinate clicks, screenshots, and tab management. Page interactions run in an isolated client world and preserve the page's JavaScript globals.

Opening the manager synchronizes the **safarier-browser** Skill to `~/.claude/skills`, `~/.claude-ifrr/skills`, and `~/.agents/skills`. Reload Skill discovery in Claude Code or Codex, or use **AI Agent → AI Agent 接入…** to copy the guide for another client. Cursor and OpenCode may need manual import according to their Skill support.

```sh
SF=/Applications/Safarier.app/Contents/MacOS/Safarier
"$SF" agent spaces
"$SF" agent open "Test Space" https://example.com --background
"$SF" agent snapshot "Test Space"
"$SF" agent fill "Test Space" e1 user@example.com
"$SF" agent click "Test Space" e2
"$SF" agent wait "Test Space" 'input[autocomplete="one-time-code"]'
"$SF" agent type "Test Space" 'input[autocomplete="one-time-code"]' 123456
"$SF" agent screenshot "Test Space" /tmp/page.png
"$SF" agent focus "Test Space"
```

Use `agent eval` to batch asynchronous steps with `safarier.fill`, `safarier.type`, `safarier.waitFor`, and `safarier.snapshot`; use `agent skill` for the full guide. Different profiles can run concurrently. The `123456` code above is test data: supply only a code you are authorized to use.

This supports authorized form testing and assisted registration. CAPTCHA challenges, passkey confirmation, and other human verification remain a human handoff through `agent focus`; no CAPTCHA solver is included. DOM helpers generate synthetic events; native coordinate clicks dispatch through AppKit, which does not guarantee acceptance by a website. A successful command should be followed by a snapshot to verify the result.

---

## Contributing

Bug reports, feature requests and pull requests are welcome — please use the issue forms and the PR checklist. Before changing code, read the [Contributing Guide](CONTRIBUTING.md): the core rules (zero JS injection, runtime-verified Native Engine Bridge capabilities with safe fallback, fail-closed proxies), the project layout, and how to verify changes with `swift test` and `safarier probe`.

---

## License & Acknowledgments

Safarier is built natively with Swift and Apple WebKit for macOS. `Safarier.app` bundles an unmodified Universal helper build of [SagerNet/sing-box](https://github.com/SagerNet/sing-box) (GPL-3.0-or-later) for multi-protocol proxy routing; full license notices are included inside the application bundle under `Contents/Resources/ThirdParty/sing-box/`.

- Community & Links: [LINUX DO](https://linux.do)


Mieru uses an unmodified official helper for Apple Silicon and Intel Macs. Its GPL license and source location ship under `Contents/Resources/ThirdParty/mieru/`. Run `scripts/build-mieru.sh` before packaging to prepare and verify the helper.

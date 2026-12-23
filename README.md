<div align="center">
  <img src="docs/assets/logo.svg" width="108" height="108" alt="Safarier Icon" />
  <h1>Safarier</h1>
  <p><strong>The Native Safari Multi-Environment Browser for macOS</strong></p>
  <p>Run dozens of isolated accounts side-by-side — powered by Apple's real Safari engine, Safari Private Browsing protection, 34 authentic Mac hardware presets, and built-in global proxy routing.</p>
  <p>
    <a href="https://github.com/Cd1s/safarier/releases/latest"><img src="https://img.shields.io/badge/Release-v1.7.2-0A84FF?style=flat-square" alt="Release v1.7.2" /></a>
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
brew tap cd1s/safarier https://github.com/Cd1s/safarier
brew install --cask cd1s/safarier/safarier
```

The cask picks the Apple Silicon or Intel build automatically and can be upgraded with `brew upgrade --cask safarier`. Later releases are also picked up by the app's own **About → Check for Updates…**.

### Download the zip

Choose the package for your Mac from [GitHub Releases](https://github.com/Cd1s/safarier/releases/latest) (supports **macOS 14 Sonoma**, **macOS 15 Sequoia**, and later):

| Edition | Recommended For | Download Package |
|---|---|---|
| **Apple Silicon** | Mac with **Apple Silicon** chip | [**`Safarier-v1.7.2-macOS-arm64.zip`**](https://github.com/Cd1s/safarier/releases/latest) |
| **Intel** | Intel-based Mac | [**`Safarier-v1.7.2-macOS-x86_64.zip`**](https://github.com/Cd1s/safarier/releases/latest) |
| **Universal** | Works on both Apple Silicon & Intel Macs | [**`Safarier-v1.7.2-macOS-universal.zip`**](https://github.com/Cd1s/safarier/releases/latest) |

1. Unzip the downloaded file and drag **`Safarier.app`** into your **`Applications`** folder.
2. If macOS prompts that the app cannot be verified on first launch, run this single command in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Safarier.app
   ```

The app is ad-hoc signed rather than signed with an Apple Developer ID and notarized, so it is distributed through this repository as a Homebrew tap (via `brew tap` with an explicit URL) instead of the official `homebrew-cask` repository.

---

## What Environments Can Safarier Simulate?

| Capability | What It Does for You |
|---|---|
| **Independent Account Spaces** | Create unlimited **Persistent** spaces (stay logged in forever) or **Temporary Private** spaces (auto-wiped when closed). Press **`⌘D`** to clone any environment in one click. |
| **Find Any Account Instantly** | Press **`⌘F`** in the manager, or **`⌥⌘K`** from any browser window, and type part of a name, group, note, proxy, node, subscription or URL. Results are ranked, `3` finds *Account 3* before *Account 13*, and Chinese names are found by pinyin or initials (`zfb` finds 支付宝). Press `↩` to open the environment or bring it to the front. |
| **Groups, Pins & Bulk Actions** | Sort environments into named, colored groups that collapse, pin the important ones to the top, and drag to reorder. Select several to launch, stop, move, pin, duplicate or delete them, or to give them another proxy or node: a preview lists what will change and what is skipped, and many launches are spaced out by free memory and process count. See [Organizing Environments](#organizing-environments). |
| **Startup Tab Lists** | Configure multiple URLs per environment, reorder them, and pause individual tabs without deleting them. Enabled tabs open in order in one window with the first tab selected as Home. See [Startup Tabs](docs/startup-tabs.md). |
| **Bookmarks** | Folders of bookmarks for one environment, plus a set shared by all of them. Import from Safari, Chrome or any browser's HTML export and see a summary before anything is saved. The address bar suggests bookmarks and history while you type, also by pinyin. See [Bookmarks](docs/bookmarks.md). |
| **Per-Environment Extensions** | Install Safari-compatible Web Extensions once and enable them per environment (macOS 15.4+). Each environment gets its own extension storage and identity, and extension background requests use that environment's proxy, cookies and fingerprint settings. See [Web Extensions](docs/web-extensions.md). |
| **34 Real Mac Models** | Simulate **MacBook Pro 16" & 14"** (Apple Silicon XDR), **MacBook Air 15" & 13"**, **iMac 24" 4.5K**, **Mac Studio (5K Studio Display)**, **Mac mini (4K Retina)**, and **Mac Pro (6K XDR)** — complete with matching Retina ratio, P3 wide color, and HDR display traits. |
| **Auto Follow-Proxy Region** | Safarier detects the proxy exit region and time zone at launch. Automatic languages follow the effective time zone (for example, en-US for US time zones), including manually configured time zones. Custom languages take priority. |
| **Real Mac Font Isolation** | Enabled by default: blocks third-party fonts and filters built-in and downloaded CJK-specific fonts by the effective language. English profiles hide Songti, Hiragino Sans GB, PingFang and their localized aliases, while keeping common fonts and general character fallback. Restart the profile after language, time zone or font changes. |
| **Built-in All-Protocol Proxy** | No external proxy client needed. Paste a subscription URL or paste node links (`VLESS` / `Reality`, `VMess`, `Trojan`, `Shadowsocks` / `SS2022`, `AnyTLS`, `SOCKS5`, `HTTP`) directly. |
| **Two-Hop Proxy Chains** | Add a saved proxy, subscription node, or custom sing-box outbound as the upstream for a SOCKS5 / HTTP exit proxy. Environments and connection tests use the entire chain, with no fallback to a single hop or direct access. |
| **Local Network Blocking** | Websites and extensions cannot reach this Mac or your local network, so they cannot scan ports or probe LAN devices. Opening a local address directly still works, and each environment can allow local access. See [Local Network Blocking](docs/local-network.md). |
| **Zero-Leak Protection** | An environment with a proxy sends its web traffic and DNS through it. If the proxy disconnects, page loading stops immediately and **never** falls back to your real local IP. WebKit features that ignore the proxy (WebRTC, WebTransport, DNS prefetch, click measurement) are turned off. Every channel is measured in CI: see [What goes through an environment's proxy](docs/proxy-leaks.md) and [WebRTC and proxies](docs/webrtc.md). |
| **Local Network Bypass & Interface Pinning** | Under Direct outbound, enable **Force Local Network** to automatically follow the primary physical interface or pin a secondary physical interface (such as a Wi-Fi hotspot) with pre-launch UDP DNS probing, `localhost` loopback allowlisting, on-demand public exit IP display, and Clash TUN WebRTC warnings—completely bypassing macOS system proxies and Clash/VPN TUN without affecting other apps or profiles. Fails closed if the target interface is offline or missing. CLI supports `--bypass-system-proxy`, `--no-bypass-system-proxy`, and `--local-interface`. |

[Clash YAML subscriptions and local files](docs/clash-upstream-proxies.md) support **HTTP / HTTPS, SOCKS5, Shadowsocks / SS2022 / ShadowTLS, VMess, Trojan, AnyTLS, VLESS / Reality, Mieru, Hysteria, Hysteria2, TUIC v5, and SSH** (including port hopping). **sing-box JSON** and **SIP008** files, and `tuic://`, `hysteria://`, `hysteria2://`, and `ssh://` links work too. A node that cannot be used is listed with the reason and never blocks the others. All can be bound to environments or selected as upstreams. Only nodes are imported; Clash DNS, rules, and listeners are not applied.

Adding or refreshing a subscription uses the system network settings and automatically retries once without the system proxy after an HTTP 403 response. This retry applies only to subscription downloads. When a provider renames a node, environments and proxy chains [follow it by its connection data](docs/clash-upstream-proxies.md#refreshing-and-renamed-nodes), and the refresh message says so.

If a remote subscription contains Hysteria2 links that cannot be used directly, for example because of a pinned certificate, Safarier automatically requests Clash format from the same URL. It uses the more complete response when it also preserves the existing usable nodes and their names.

Subscription tables and node pickers offer individual and batch **HTTPS latency** tests, with concurrent requests, an eight-second per-node deadline, and cancellation support. Both default to ascending latency; click the **HTTPS Latency** heading to reverse the order. Failed nodes always stay at the bottom, and unfinished tests follow successful nodes. In a picker, **Test Listed Nodes** tests every search match, or the entire subscription when the search is empty. The upstream editor measures the selected upstream; **Test Connection** on the saved exit measures the complete chain and reports the final exit IP.

---

## Organizing Environments

An environment can be in one group and can be pinned. The manager lists pinned environments first, then each group, then the rest; collapsed groups stay collapsed. Search ranks results across all groups, finds environments by the name of their group as well, and shows the group with each result. Renaming, recoloring, merging or deleting a group never touches the data of its environments.

- **Mouse**: drag environments within a section or onto another one. Dragging one of several selected environments moves all of them. Drag a group's header onto another one to reorder groups. Click a header to see the group and its commands, which are in its context menu too, including a new environment in that group; the **New Profile** button also starts with the selected group, or the group of the selected environments. Commands only ever act on environments that are visible in the list.
- **Keyboard and VoiceOver**: select with `↑` `↓`, `⇧` and `⌘A`. The **Profiles** menu has every command: `⇧⌘P` pins, `⌥⌘↑` / `⌥⌘↓` move, `⌥⌘G` creates a group from the selection.
- **Several at once**: every action first lists what it will change and what it skips, for example running environments or ones with unsaved changes. Launches wait until enough memory and processes are free; the rest can be cancelled at any time. `⌘Z` undoes changes to groups, pins, order, proxies and nodes, but not the deletion of environments.

```sh
safarier group create --name "Shops" --color green
safarier profile update PROFILE_ID --group "Shops" --pin
safarier profile list --group "Shops" --json
safarier group delete "Shops" --merge-into "Archive"
```

Groups are stored in `groups.json`. Version 1.7.0 and earlier open the same environments without groups. Even if such a version saves them, for example a browser window that stayed open during an update, groups and pins are back as soon as this version reads the file.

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
| **Focus Address Bar** | `⌘L` | **Show All Tabs Overview** | `⇧⌘\` |
| **Reload / Force Reload** | `⌘R` / `⌥⌘R` | **Zoom Page / Zoom Text Only** | `⌘+` `⌘-` / `⌥⌘+` `⌥⌘-` |
| **Find on Page / Use Selection** | `⌘F` / `⌘E` | **Web Inspector / Page Source** | `⌥⌘I` / `⌥⌘U` |
| **Save Page / Export PDF** | `⌘S` / `⌘P` | **Show Downloads / Open Manager** | `⌥⌘L` / `⌥⌘0` |
| **Switch Environment** (browser and manager) | `⌥⌘K` | **Find Environment** (manager) | `⌘F`, then `↑` `↓` `↩`, `Esc` clears |
| **Pin / Move Up / Move Down** (manager) | `⇧⌘P` / `⌥⌘↑` / `⌥⌘↓` | **New Group** (manager) | `⌥⌘G` |
| **Add or Edit Bookmark** | `⇧⌘D` | **Show All Bookmarks** (browser and manager) | `⌥⌘B` |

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

Use `agent eval` to batch asynchronous steps with `safarier.fill`, `safarier.type`, `safarier.waitFor`, and `safarier.snapshot`; use `agent skill` for the full guide. Snapshots and commands also reach embedded frames, cross-origin ones included (references such as `f1e2`, or `--frame f1`). `agent wait` also waits for a page load, an address, a quiet network, or something to disappear or become usable. Page dialogs show up in `agent status` and are answered with `agent dialog`; `agent upload` answers a file chooser with the files you name, and `agent downloads --wait` returns the path of a finished download. Different profiles can run concurrently. The `123456` code above is test data: supply only a code you are authorized to use.

This supports authorized form testing and assisted registration. CAPTCHA challenges, passkey confirmation, and other human verification remain a human handoff through `agent focus`; no CAPTCHA solver is included. DOM helpers generate synthetic events; native coordinate clicks dispatch through AppKit, which does not guarantee acceptance by a website. A successful command should be followed by a snapshot to verify the result.

---

## Contributing

Bug reports, feature requests and pull requests are welcome — please use the issue forms and the PR checklist. Before changing code, read the [Contributing Guide](CONTRIBUTING.md): the core rules (zero JS injection, runtime-verified Native Engine Bridge capabilities with safe fallback, fail-closed proxies), the project layout, and how to verify changes with `swift test` and `safarier probe`.

---

## License & Acknowledgments

Safarier is built natively with Swift and Apple WebKit for macOS. `Safarier.app` bundles an unmodified Universal helper build of [SagerNet/sing-box](https://github.com/SagerNet/sing-box) (GPL-3.0-or-later) for multi-protocol proxy routing; full license notices are included inside the application bundle under `Contents/Resources/ThirdParty/sing-box/`.

- Community & Links: [LINUX DO](https://linux.do)


Mieru uses an unmodified official helper for Apple Silicon and Intel Macs. Its GPL license and source location ship under `Contents/Resources/ThirdParty/mieru/`. Run `scripts/build-mieru.sh` before packaging to prepare and verify the helper.

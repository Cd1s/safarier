# Userscripts (`.user.js`), WebExtensions & Background Automation

Safarier supports **Tampermonkey/Violentmonkey-style userscripts (`.user.js`)** and **native WebKit WebExtensions (MV2/MV3)** per profile, while preserving zero-injection defaults when no scripts or extensions are enabled.

## 1. Userscripts (`.user.js` + `GM_*` Bridge)

### Supported Metadata Headers
Parsed from `// ==UserScript==` ... `// ==/UserScript==`:
- `@name`, `@namespace`, `@version`, `@description`
- `@match`, `@include`, `@exclude`, `@exclude-match`
- `@run-at` (`document-start`, `document-body`, `document-end`, `document-idle`)
- `@grant`, `@noframes`, `@connect`

### Supported `GM_*` & `GM.*` APIs
- **Persistent KV Storage** (isolated per profile and per script under `userscript-storage/<profileID>/<scriptID>.json`):
  - `GM_getValue`, `GM_setValue`, `GM_deleteValue`, `GM_listValues`
  - `GM_getValues`, `GM_setValues`, `GM_deleteValues`
  - `GM_addValueChangeListener`, `GM_removeValueChangeListener`
  - Promise equivalents: `GM.getValue`, `GM.setValue`, `GM.deleteValue`, `GM.listValues`, `GM.getValues`, `GM.setValues`, `GM.deleteValues`
- **Cross-origin HTTP**: `GM_xmlhttpRequest` / `GM.xmlHttpRequest` (native `URLSession` bridge routed through the profile's fail-closed `ProxyConfiguration` with `allowFailover = false`, supporting `method`, `headers`, `data`, `timeout`, `anonymous`, `responseType`: `text` / `json` / `arraybuffer` / `blob`, `onload` / `onerror` / `ontimeout` / `onloadstart` / `onreadystatechange` / `onloadend`)
- **DOM / Browser Helpers**: `GM_addStyle`, `GM_openInTab`, `GM_setClipboard`, `GM_registerMenuCommand`, `GM_unregisterMenuCommand`, `GM_notification`, `GM_download`, `GM_log`, `GM_info`, `unsafeWindow`
- **World Isolation & `@grant` Enforcement**:
  - `@grant none` scripts execute in `.page` so they can directly interact with host page state, without registering or exposing the native `safarierGM` bridge.
  - Privileged userscripts execute in an isolated `WKContentWorld` (`com.safarier.userscript`) where page scripts cannot reach `window.webkit.messageHandlers.safarierGM`. Native handlers verify content world, script enablement, `@noframes` main-frame requirement, frame request origin against `@match`/`@include`, and explicit `@grant` declarations.

### Which Hosts a Script May Contact (`@connect`)
`GM_xmlhttpRequest` follows Tampermonkey's rules:
- The host of the page the script runs in is always allowed.
- `@connect example.com` allows that domain and its subdomains. An IP address, `localhost` and `self` (the page's own host) are accepted too. A top-level domain such as `com` allows nothing else.
- For any other host Safarier asks once: **Allow Once**, **Always Allow** or **Deny**. With `@connect *` it also offers **Always Allow All Websites**.
- Decisions belong to one script in one environment. The network button next to the script in the **Userscripts & Extensions** panel lists them; choose one to forget it.
- The first address and every redirect are checked.
- Scripts installed with an earlier version use the `@connect` lines of their stored source, so only hosts they never declared are asked about.

Only `http` and `https` addresses are allowed, for `GM_xmlhttpRequest` and for `GM_openInTab`. Addresses on this Mac and the local network need `@connect` and your approval, see [Local Network Blocking](local-network.md#userscripts). An answer may be up to 64 MB. Requests stop when their page is closed or left, or when the script calls `abort()`.

Log lines never contain the query, fragment or credentials of an address.

### CLI Commands & Structured Logging
```bash
# Install and enable a userscript for one profile (or --all for every profile)
safarier script add /path/to/my-script.user.js --profile "Work"
safarier script add /path/to/my-script.user.js --all

# List, toggle, remove
safarier script list
safarier script enable "My Script" --profile "Work"
safarier script disable "My Script" --profile "Work"
safarier script remove "My Script"

# Hot-reload userscripts into a running profile without restarting the browser
safarier agent reload-scripts "Work"

# Read a userscript's page-world state through the running browser
safarier agent eval "Work" 'return window.__myUserScript?.version ?? null;' --page-world

# Inspect structured [userscript] logs (load, match, GM_log, XHR status/latency, runtime errors)
safarier script logs "Work" --lines 100
```

All runtime events are written with ISO-8601 timestamps to the profile's Runner log (`logs/<PROFILE_ID>.log`) using `[userscript]` and `[ext]` prefixes.

## 2. WebExtensions (`safarier ext`)

When an extension is enabled for a profile (macOS 15.4+):
- `WKWebExtensionContext` is configured with `isInspectable = false` and `hasAccessToPrivateData = false`, and is explicitly granted only required permissions and required match patterns declared in `manifest.json` (`setPermissionStatus(.grantedExplicitly, for:)`). Optional permissions and dynamic permission prompts are denied by default.
- `WebExtensionSessionBridge` implements `WKWebExtensionControllerDelegate`, `WKWebExtensionWindow`, and `WKWebExtensionTab`, synchronizing window/tab lifecycle and tab URL/title/loading updates so `content_scripts` inject reliably.

```bash
safarier ext add /path/to/unpacked-ext --profile "Work"
safarier ext enable "My Extension" --profile "Work"
safarier ext disable "My Extension" --profile "Work"
safarier ext list
safarier ext logs "Work" --lines 100
```

## 3. Recommended macOS Background Workflow with Agent Screen

For unattended or background browser operations on macOS (e.g., 24×7 userscripts, auto-confirm monitors, or multi-account GUI verification) without stealing mouse/keyboard focus, pair **Safarier** with **[Agent Screen](https://github.com/Fanzzzd/agent-screen)** (macOS 15+ native app + MCP + Skill):

### Setup (Once per Mac)
```bash
brew tap fanzzzd/agent-screen
brew trust fanzzzd/agent-screen
brew install --cask agent-screen
# Registers the stdio MCP server and installs the official agent-screen skill to ~/.agents/skills/agent-screen & ~/.claude/skills/agent-screen
"/Applications/Agent Screen.app/Contents/MacOS/AgentScreen" mcp install
```

### Standard Operating Sequence (per [Agent Screen AGENTS.md](https://github.com/Fanzzzd/agent-screen/blob/main/docs/agents/AGENTS.md))
1. **Create an isolated virtual display first**: Call `create_display` with a short task title (`1280×800`, scale 1 by default).
2. **Place Safarier onto the virtual display (never `open -a`)**:
   - Launch via `launch_app`, OR if the Safarier profile Runner was started via CLI (`safarier agent open <profile> <url> --background`), move its window onto the virtual display using `place_window` (passing `user_instruction` when authorized) and verify with `list_windows`.
   - Because every Safarier profile runs in its own OS process with an isolated `WKWebsiteDataStore`, it never shares focus or keyboard queues with your main browser.
3. **Protocol-first control + visual/element fallback**:
   - Prefer `safarier agent snapshot / click / eval / reload-scripts` plus `safarier script logs` / `safarier ext logs` for fast, low-token automation and diagnostics.
   - Use Agent Screen's `get_window_state` (with `max_depth`) + `act_on_element` (`result: "changes"`) or `computer` (`screenshot` / `click` / `type` / `key`) when touching native macOS dialogs, file pickers, or visual states; hand off CAPTCHA/2FA to the user via Agent Screen's menu bar Peek / Takeover (`preview_url`).
4. **Teardown**: Call `end_display` when finished.

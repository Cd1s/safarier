# Userscripts (`.user.js`), WebExtensions & Background Automation

Safarier supports **Tampermonkey/Violentmonkey-style userscripts (`.user.js`)** and **native WebKit WebExtensions (MV2/MV3)** per profile, while preserving zero-injection defaults when no scripts or extensions are enabled.

## 1. Userscripts (`.user.js` + `GM_*` Bridge)

### Supported Metadata Headers
Parsed from `// ==UserScript==` ... `// ==/UserScript==`:
- `@name`, `@namespace`, `@version`, `@description`
- `@match`, `@include`, `@exclude`, `@exclude-match`
- `@run-at` (`document-start`, `document-body`, `document-end`, `document-idle`)
- `@grant`, `@noframes`, `@connect`
- `@require`, `@resource`, `@updateURL`, `@downloadURL`

### Where a Script Runs
- `@match` follows the [WebExtensions match patterns](https://developer.mozilla.org/docs/Mozilla/Add-ons/WebExtensions/Match_patterns). `*://*.example.com/*` also matches `example.com`. A pattern without a port matches every port. The path includes the query, never the `#` fragment.
- `@include` and `@exclude` follow [Tampermonkey](https://www.tampermonkey.net/documentation.php#meta:include): `*` in the scheme or host part stays inside that part, `/…/` is a regular expression, and `.tld` stands for a public suffix such as `.com` or `.co.uk`.
- Scripts run on `http` and `https` pages. Local files need a rule that names them (`file:///…`). Other addresses, such as `about:blank`, never match.

### Supported `GM_*` & `GM.*` APIs
- **Persistent KV Storage** (isolated per profile and per script under `userscript-storage/<profileID>/<scriptID>.json`):
  - `GM_getValue`, `GM_setValue`, `GM_deleteValue`, `GM_listValues`
  - `GM_getValues`, `GM_setValues`, `GM_deleteValues`
  - `GM_addValueChangeListener`, `GM_removeValueChangeListener`
  - Promise equivalents: `GM.getValue`, `GM.setValue`, `GM.deleteValue`, `GM.listValues`, `GM.getValues`, `GM.setValues`, `GM.deleteValues`
- **Cross-origin HTTP**: `GM_xmlhttpRequest` / `GM.xmlHttpRequest` (native `URLSession` bridge routed through the profile's fail-closed `ProxyConfiguration` with `allowFailover = false`, supporting `method`, `headers`, `data`, `timeout`, `anonymous`, `cookie`, `overrideMimeType`, `responseType`: `text` / `json` / `arraybuffer` / `blob`, `onload` / `onerror` / `ontimeout` / `onabort` / `onloadstart` / `onreadystatechange` / `onloadend`)
- **Files from the header**: `GM_getResourceText`, `GM_getResourceURL` (a `data:` address)
- **DOM / Browser Helpers**: `GM_addStyle`, `GM_setClipboard`, `GM_log`, `GM_info`, `unsafeWindow`
- **World Isolation & `@grant` Enforcement**:
  - `@grant none` scripts execute in `.page` so they can directly interact with host page state, without registering or exposing the native `safarierGM` bridge.
  - Privileged userscripts each execute in their own isolated `WKContentWorld` (`com.safarier.userscript.<script ID>`). `unsafeWindow` is that world's `window`, so it does not show the page's own variables; use `@grant none` for that. Page scripts cannot reach that world or `window.webkit.messageHandlers.safarierGM`. Native handlers verify content world, script enablement, `@noframes` main-frame requirement, frame request origin against `@match`/`@include`, and explicit `@grant` declarations.

### Menus, Notifications, Tabs and Downloads
- **`GM_registerMenuCommand`**: the commands for the current tab appear under the script in the **Userscripts & Extensions** panel and run in the frame that registered them. The same name in several frames is one entry and runs in all of them. `id`, `title`, `accessKey` (while the panel is open) and `autoClose` work. A page can have 40 commands per script; names are cut at 80 characters.
- **`GM_notification`**: a macOS notification that names the script and the environment. macOS asks for the permission when a script first uses it; if it is refused, the callbacks still run and the panel says so. `onclick`, `ondone`, `timeout`, `silent`, `tag` and `url` work; `image` and `highlight` do not. A script can post 10 notifications per minute. Without `tag` and `url`, a notification ends with its page. All of them are removed when the environment closes.
- **`GM_openInTab`**: opens in the background unless `active` is `true`, as Tampermonkey documents it. `insert` takes `true` (next to the script's tab) or a position, `setParent` returns to the script's tab when the new one closes. The result has `close()`, `closed` and `onclose`. `incognito` is refused; use a temporary environment.
- **`GM_download`**: saves through the environment's own downloads, with its proxy, cookies and local network rules. `headers`, `saveAs` (or `conflictAction: "prompt"`), `onload`, `onerror`, `onprogress`, `ontimeout` and `abort()` work. An existing file is only replaced when you choose so in the save panel; the old one goes to the Trash.
- **`GM_addValueChangeListener`** also hears changes from other tabs of the same environment, with `remote` set to `true`.

### Temporary Environments
Values from `GM_setValue` and website permissions of a temporary environment are kept in memory and end with the session. Lines about scripts in its log name no websites and contain no text from scripts. Other lines can name one, for example when a connection through a node fails, so the log is deleted when the environment ends. After a crash, and for files that version 1.7.0 stored, this happens at the next start.

Two things stay on purpose: files you downloaded, and the cached `@require` and `@resource` files, which show the installed scripts but not the websites you visited.

### Which Hosts a Script May Contact (`@connect`)
`GM_xmlhttpRequest` follows Tampermonkey's rules:
- The host of the page the script runs in is always allowed. On a local address this means the same scheme and port too.
- `@connect example.com` allows that domain and its subdomains. An IP address, `localhost` and `self` (the page's own host) are accepted too. A top-level domain such as `com` allows nothing else.
- For any other host Safarier asks once: **Allow Once**, **Always Allow** or **Deny**. With `@connect *` it also offers **Always Allow All Websites**.
- Decisions belong to one script in one environment. For a local address they cover only one scheme and port. The network button next to the script in the **Userscripts & Extensions** panel lists them; choose one to forget it.
- The first address and every redirect are checked.
- Scripts installed with an earlier version use the `@connect` lines of their stored source, so only hosts they never declared are asked about.

Only `http` and `https` addresses are allowed, for `GM_xmlhttpRequest` and for `GM_openInTab`. Addresses on this Mac and the local network need `@connect` and your approval, see [Local Network Blocking](local-network.md#userscripts). An answer may be up to 64 MB. Requests stop when their page is closed or left, or when the script calls `abort()`. A script can run 16 requests at a time; more wait, and beyond 200 they fail.

Requests carry the environment's Safari user agent and languages. They send the cookies its pages have for that address, and cookies in the answer are stored for the pages. With `anonymous: true` no cookies are sent or stored, not even one given as `cookie`. Scripts do not see `Set-Cookie` headers.

Log lines never contain the query, fragment or credentials of an address.

### Installing, Libraries and Updates
- **From a link**: opening an address that ends in `.user.js` in a tab shows the script's name, version, pages, permissions and source, and offers to install it for this environment or for all of them. **Show Source** opens the file instead. Frames and background requests never trigger this.
- A script with the same name and `@namespace` replaces the installed one and takes over its stored data and website permissions. The question says so.
- **Libraries**: `@require` and `@resource` files are downloaded through the connection of the first environment that needs them, then shared by all environments. The script starts to run once they are there; the panel shows a failed download. A checksum in the address (`#sha256=…`, `#md5=…`) has to match. They need no `@connect`; the question before an installation or update lists the websites they come from. In an environment with a proxy or node they go through it and fail when it is down, never directly. Files from the local network are refused unless the script itself was installed from the same address and port.
- **Updates**: the download button in the **Userscripts & Extensions** panel checks the scripts enabled in this environment (`@updateURL`, then `@downloadURL`, then the address the script was installed from). For each newer version you see which pages, permissions, websites and libraries change before you apply it. `@downloadURL none` turns this off. Nothing is checked or updated by itself.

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
- Its permissions are listed first, and `WKWebExtensionContext` is granted exactly the API permissions and websites that were confirmed (`setPermissionStatus(.grantedExplicitly, for:)`). Permissions it requests later are asked for separately. See [Web Extensions](web-extensions.md) for the consent and isolation rules.
- `WebExtensionBridge` implements `WKWebExtensionControllerDelegate`, `WKWebExtensionWindow`, and `WKWebExtensionTab`, synchronizing window/tab lifecycle and tab URL/title/loading updates so `content_scripts` inject reliably.

```bash
safarier ext add /path/to/unpacked-ext --profile "Work" --yes
safarier ext enable "My Extension" --profile "Work" --yes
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

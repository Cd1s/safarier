# Web Extensions

Safarier loads Safari-compatible Web Extensions (Manifest V2 / V3) through the system WebKit engine. It requires macOS 15.4 or later. An extension is installed once and enabled per environment; each environment that enables it gets its own, isolated copy of the extension.

## Enable an extension

- **Environment Manager**: open an environment, find the **Extensions & Userscripts** section, click **Install Extension…** to choose an unpacked extension folder (with `manifest.json`) or a `.appex` bundle, then turn on its switch for this environment and confirm its permissions. When apps on this Mac include Safari extensions that are not installed yet, the button becomes an **Install Extension** menu that lists them; choose one to install it, then confirm its permissions to enable it for this environment.
- **Browser window**: **Develop → Load Extension…** installs an extension and asks to enable it for the current environment, and **Develop → Install Safari Extension from This Mac** does the same for a Safari extension included with an app; **Develop → Manage Installed Extensions…** (or the **Userscripts & Extensions** toolbar button) turns extensions on or off for the current environment.
- **CLI**:

  ```sh
  safarier ext safari                                   # Safari extensions included with apps on this Mac
  safarier ext add ./my-extension                       # install only; also takes a PATH from `ext safari`
  safarier ext enable "My Extension" --profile PROFILE_ID --yes
  safarier ext disable "My Extension" --profile PROFILE_ID
  safarier ext remove "My Extension"                    # uninstall from all environments
  ```

Before an extension is enabled, Safarier lists the API permissions and websites its manifest requests. Enabling it grants exactly those for that environment and records what you confirmed; if a later copy of the extension asks for different permissions, it stays off there until you confirm again. Sites the extension only accepts messages from (`externally_connectable`) get no access. Optional permissions the extension requests later are asked for separately, apply to that environment only, and must be allowed again after it restarts.

Extensions enabled with version 1.7.0 or earlier, which never showed these permissions, appear switched off. Turn them on again to review and confirm their permissions.

To uninstall an extension from all environments, click the trash button next to its switch in the **Extensions & Userscripts** section, or use `safarier ext remove`. Each environment deletes the data the extension saved there (for example `storage.local`) the next time it launches. Turning an extension off keeps its data.

Changes apply to running environments right away, wherever you make them; refresh open pages to run or remove an extension's content scripts. An extension you turn off, uninstall or that needs a new confirmation stops immediately. Startup tabs open once the enabled extensions have loaded, or after five seconds.

Environments with at least one extension show an **Extensions** toolbar button; choose an extension there to open its popup.

An extension's own pages, such as its options, a pop-out popup, an unlock prompt or a password manager's passkey prompt, open in ordinary tabs and windows, whether the extension opens them or you do: by typing the address, duplicating the tab, reloading, or reopening a closed tab. Good to know:

- Going from an extension's page to a website, or from a website to an extension's page, keeps the tab but starts a new Back/Forward list. WebKit needs a separate web view for extension pages. If the new page cannot be loaded, **Back** on the error page returns to the page before it.
- Going from one to the other does not ask about unsaved input in the page you leave. Between two websites it does.
- A form that an extension's page posts to a website is refused, and `window.open` of a website returns no window object to the page.
- A website cannot open an extension's page.
- When you turn an extension off or uninstall it, its open pages stop and show an error. They come back when you turn it on again.
- Extension pages are not part of the browsing history or of **Reopen All Tabs from Last Session**: their addresses change every time the environment launches.

Passkeys stored in a password manager extension such as Bitwarden work: the extension answers the site itself. Passkeys from iCloud Keychain, Touch ID, security keys or a phone, including the extension's **Use your device or hardware key** option, do not: WebKit only lets an app use them for any website after Apple grants it the `com.apple.developer.web-browser.public-key-credential` entitlement, which Safarier does not have.

## Safari extensions from the Mac App Store

Safari extensions are distributed inside apps, mostly through the Mac App Store. Safarier finds the ones included with apps in `/Applications`, `~/Applications` and their direct subfolders, so install the app first, then pick its extension in Safarier. Safarier copies the extension's files when you install it, which means:

- Updating the app does not update the copy. Install the extension again to use the new version, then remove the old one. (`safarier ext add PATH --replace` swaps in new files for the same version and keeps the extension enabled where its permissions did not change.)
- Features that talk to the containing app (native messaging) do not work, for example unlocking a password manager with the desktop app.

Safari, and therefore Safarier, cannot install extensions from the Chrome Web Store or Firefox Add-ons directly. Many of those extensions use the same Web Extension APIs, so an unpacked copy may work, except for features that rely on browser-specific APIs.

## Isolation

Each environment is a separate extension identity:

| What | Where it lives |
|---|---|
| `storage.local`, extension state, `declarativeNetRequest` rules | `~/Library/WebKit/<app>/WebExtensions/<PROFILE_ID>/`, one folder per environment. Temporary Private environments keep storage and state in memory only. |
| Background page / service worker, popup and options pages | The environment's own website data store (cookies, cache), proxy or node, process time zone and languages, font allowlist, privacy settings and Safari user agent (service workers: with the rare exception under the limits below) |
| `browser.runtime.id` | Stable for a persistent environment and different in every environment. Temporary Private environments get a new one on every launch. |
| `webkit-extension://` base URL | Random on every launch, like Safari, so pages cannot detect an extension by a fixed URL |
| `tabs` / `windows` | Only the tabs and windows of the same environment. A request for a private window is refused in persistent environments instead of opening a window that shares their cookies. |

Extensions never write to a shared, app-wide data store. Their network requests follow the same rules as the environment's pages: internet requests go through its proxy or node, with no fallback to a direct connection when the proxy is unreachable. Requests to this Mac and the local network (for example `127.0.0.1` or `192.168.x.x`) are blocked, as they are for pages, unless the environment allows local network access. See [Local Network Blocking](local-network.md).

Limits:

- Temporary Private environments do not enable network filtering rules (`declarativeNetRequest`): WebKit would compile them into a file in the system temporary directory that outlives the environment.
- A manifest's `devtools_page` is removed on install. Web Inspector loads such pages with its own data store and process, outside the environment.
- Popups use the simulated device's pixel ratio. Background pages have no window, so they report the display's own pixel ratio.
- WebKit can start an extension's service worker before the environment's Safari user agent reaches it. In rare cases that worker therefore sends its requests with WebKit's default user agent, which lacks the `Version/… Safari/…` part, until it is started again. Pages, popups and background pages are not affected, and the worker still uses the environment's proxy and cookies.

Cloning an environment copies which extensions are enabled, not their data. Deleting an environment removes it from every extension; **Delete and Clear Website Data** and **Clear Sandbox Data** also delete its extension data.

An extension is still code you run inside the environment: what its content scripts change on a page, and what it sends to its own servers, is visible to those websites. Enable only the extensions an environment needs.

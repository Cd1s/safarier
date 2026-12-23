# Contributing to Safarier

**English** · [简体中文](CONTRIBUTING.zh-CN.md)

Thanks for helping. Safarier is a multi-environment browser built on the real macOS Safari engine, so every change has to keep it indistinguishable from Safari. Please read the three principles below before writing code.

## 1. Core Principles

### Native Safari consistency — zero JS injection

Every environment trait comes from system WebKit and process-level settings, never from scripts that fake values:

| Trait | How Safarier does it |
|---|---|
| User agent, Safari-only APIs | `applicationNameForUserAgent`, WebKit preferences |
| Language | process-level `-AppleLanguages` (the Runner relaunches itself when following the proxy) |
| Time zone | Native Engine Bridge time-zone configuration + `TZ` |
| P3 / HDR screen, devicePixelRatio | Native Engine Bridge screen capability and pixel-ratio configuration |
| Font isolation | Native Engine Bridge font allowlist and Safari-compatible font policy |
| Canvas / WebGL / Audio noise | Safari Advanced Fingerprinting Protection |

- Never add a `WKUserScript` or anything else that changes the DOM, prototypes or `navigator` values.
- Read-only evaluation in an isolated content world (`WKContentWorld.defaultClient`) is allowed only for user-initiated actions (search the selection, Save As). Pages cannot see it.
- `safarier probe` runs a read-only measurement script in its own blank page. It is a diagnostic, not part of browsing.

### Native Engine Bridge: runtime signature & capability verification

Capabilities that require runtime lookup belong in the Native Engine Bridge (`SafarierObjCSupport`) and must:

1. **Verify runtime signatures and capabilities first.** Check method availability, type encodings and the ABI on each supported macOS / WebKit version. Use runtime signature checks and record capability results in the PR.
2. **Be called through `SafarierObjCSupport` only.** It checks `respondsToSelector:` and the type encoding, calls inside `@try`, and returns a status instead of crashing. Read the value back after writing it.
3. **Degrade safely.** Unknown macOS / WebKit versions must report `unavailable` or `degraded` and keep public behavior. Version-gated features such as `fontlist` keep an explicit allowlist of verified WebKit versions.

### Proxy fail-closed and credential safety

- Each environment routes through its own `sing-box` process (subscription nodes) or `WKWebsiteDataStore.proxyConfigurations` (standalone SOCKS5 / HTTP CONNECT). If the proxy is down, the page fails to load. **Never fall back to a direct connection.**
- Saved proxies with an upstream also use the environment's own `sing-box`: the exit's `detour` references the upstream and the default route uses only the exit, with no direct or fallback outbound. Only two hops are supported. Validate references on save, test and launch; never apply an unresolved chained `ProxySettings` directly to WebKit.
- Passwords live in the Keychain. Helper processes get credentials through stdin (curl's `-K -`, with `F_SETNOSIGPIPE` on the pipe) or a `0600` config file. They never go into command-line arguments, logs or error messages.
- Tests and docs use `example.com` / `.invalid` hosts and RFC 5737 / 3849 addresses, never real nodes.

## 2. Project Structure

| Module | Responsibility |
|---|---|
| `SafarierCore` | Models and storage: `Profile`, `ProxySettings`, `Subscription`, `MacDeviceModel` presets, SPI feature flags, Runner launch spec, profile locks, Keychain. Foundation only. |
| `SafarierNetwork` | Subscription parsing (SS / SS2022, VLESS / Reality, VMess, Trojan, AnyTLS, SOCKS), `sing-box` config and process lifecycle, follow-proxy GeoIP (`ProxyGeoResolver`). |
| `SafarierWebKit` | `WKWebViewConfiguration` assembly: data stores, proxy, public privacy settings, `SPIPrivacyAdapter`, device and display simulation, font allowlist planner. |
| `SafarierObjCSupport` | Native Engine Bridge: the boundary for selector and type checks, `@try`, swizzles, C-API bridges. |
| `SafarierBackup` | Encrypted export and import of environments: file format, credential filter for unencrypted backups, website data transfer, import with undo. See [docs/backup.md](docs/backup.md). |
| `Safarier` | The app binary. `ManagerGUI` (SwiftUI manager), `ManagerCLI` (`safarier profile/proxy/sub/...`), `Browser` (Safari-style windows, tabs, menus, context menus), `RunnerMain` (one Runner process per environment), `ProbeController`. |

The same binary is the manager (no arguments), the CLI (subcommands) and the Runner (`run --profile <ID>`). Each environment runs in its own process.

Runtime data lives in `~/Library/Application Support/Safarier/`. Set `SAFARIER_HOME` to use a scratch directory while testing:

| Path | Contents |
|---|---|
| `profiles.json`, `proxies.json`, `subscriptions.json` | Metadata. Standalone proxy passwords are in Keychain; custom outbounds and subscription nodes may contain credentials. `profiles.json` and `proxies.json` use `0600` permissions. |
| `groups.json`, `organization.json` | Groups of environments (name and color), and a copy of which environment is in which group. The assignment itself is `groupID` in `profiles.json`; the copy restores it after an older version, which does not know the field, has saved that file. |
| `subscriptions-inline/<ID>.txt` | Node links pasted directly as a subscription (`0600`) |
| `bookmarks/shared.json`, `bookmarks/<PROFILE_ID>.json` | Bookmarks, shared and per environment (`0600`) |
| `logs/<PROFILE_ID>.log` | Runner log: `[capability]`, `[spi]`, `[geo]`, `[load-error]` lines |
| `locks/`, `sing-box/` | Per-environment lock files, and `sing-box` configs / pids while running |
| `import-journal.json`, `.backup-*` | Only during a backup or import. The journal names what an import adds, so the next start can undo one that was cut off. |

Common changes and where they go:

- **New device preset**: `MacDeviceModel.presets` plus `MacDeviceModelTests` (viewport in points, scale, P3 / HDR, EDR headroom).
- **New node protocol or link format**: `SubscriptionParser` plus `SingboxConfigBuilder`, with a parser test and a case in `testGeneratedConfigsPassSingboxCheck`.
- **New WebKit capability**: an `SPIFeatures` token, a branch in `SPIPrivacyAdapter` reporting a `CapabilityState`, and tests with injected bridges (see `FontAllowlistAdapterTests`).

### Localization

The UI ships in Simplified Chinese, English, Russian and Turkish. Chinese source literals are the keys; the translations live in `Resources/<language>.lproj/Localizable.strings`, so adding a translation never touches the views:

- SwiftUI initializers that take a `LocalizedStringKey` (`Text`, `Button`, `Label`, `Section`, `Toggle`, `Picker`, `.help`) localize a plain literal automatically. Leave those literals alone.
- Anything that becomes a `String` — return values, `NSMenuItem`/`NSButton`/`NSAlert` text, window titles, interpolated text — goes through `L10n.text("中文", args…)`. Interpolated keys use `%@` / `%lld` / `%lf` instead of `\(…)`.
- `Resources/zh-Hans.lproj` is generated at build time by `scripts/make-zh-strings.swift` from the English table (the development region is zh-Hans), so do not add it to the repository.
- Add an entry to **every** table (`en`, `ru`, `tr`) for every new user-facing string, next to related ones. A missing entry shows up in Chinese. `LocalizationCoverageTests` fails when a table lacks a key the English one has, has one it lacks, defines a key twice, leaves a value empty or changes a placeholder, and when the generated Chinese table drifts.
- The manager has an in-app language switch (app menu → **Language** → Follow System / English / 简体中文). The submenu is built from the installed `.lproj` tables, so adding a language adds an entry automatically. The choice persists in `UserDefaults` and relaunches with `-AppleLanguages`, because macOS resolves bundle localization only at process start. Browser windows keep following each profile's language.

## 3. How to Build & Verify

Requirements: macOS 14+ and a recent Xcode (Swift 5.10+). Go is only needed to rebuild the bundled `sing-box`.

### Launch the development UI

```sh
scripts/dev.sh
```

Quit the development process and rerun after source changes. This entry point explicitly passes the selected macOS SDK path and version, then verifies the executable before launching; the minimum OS stays macOS 14. Some SwiftBuild versions incorrectly record the deployment target as the SDK version, so plain `swift run Safarier` may show legacy system styling even with updated sources. Liquid Glass requires macOS 26+ and a build using an Xcode 26+ SDK. The script also accepts CLI subcommands and honors `SAFARIER_HOME` for isolated data.

### Unit tests

```sh
swift test
```

All tests must pass with no compiler warnings. Some tests use real WebKit, and some run `sing-box check` against generated configs (they are skipped when no `sing-box` is found).

### Headless probe

```sh
swift run Safarier profile list                 # or /Applications/Safarier.app/Contents/MacOS/Safarier
swift run Safarier probe <PROFILE_ID> [--url https://example.com] [--spi afp,tz,safari,fontlist]
```

The probe launches a real Runner for that environment, loads a page and prints one JSON document:

- `capabilities.<feature>.state`, for each of `advancedPrivacyProtections`, `proxy`, `timeZone`, `languages`, `fontAllowlist`, `displayCapabilities`, `deviceModel` and so on:
  - `active`: applied and verified (or read back);
  - `degraded`: the call failed or the read-back differs; public behavior is kept;
  - `unverified`: applied, but cannot be read back;
  - `unavailable`: this macOS / WebKit doesn't have it;
  - `notRequested`: turned off for this environment.
- `observed.main` / `observed.worker`: what the page actually sees on the main thread and in a Worker (languages, time zone, screen, `devicePixelRatio`, media queries, Canvas hash…). Process-level settings must match in both.
- `outbound`, `process`, `environment`, `spi.diagnostics`: the route used, the process language / time zone, macOS / WebKit versions, and every SPI step.
- Exit code: `0` OK, `2` timeout, `3` page failed to load (for example `--url` through a proxy that is down — fail-closed), `4` measurement script failed.

Attach the relevant part of the probe output to any PR that changes simulation, privacy or proxy behavior.

### Package the app

```sh
scripts/build-singbox.sh                        # cross-compiles darwin/arm64 + amd64 sing-box (needs Go)
scripts/build-mieru.sh                          # fetch and verify both official macOS Mieru architectures
SAFARIER_ARCH=universal scripts/build-app.sh    # universal | arm64 | x86_64 → dist/Safarier.app
```

`SAFARIER_VERSION` overrides the version and `SAFARIER_ICON_STYLE` picks the icon (`meridian`, `prism`, `titanium`, `shield`). The app is ad-hoc signed. Check it with `codesign --verify --deep --strict dist/Safarier.app` and `lipo -archs`.

CI (`.github/workflows/ci.yml`) runs the full `swift test` on a GitHub macOS runner against the bundled sing-box version for every push and pull request. To cut a release without a local Mac, bump the version in `scripts/build-app.sh` and the README badges, add `.github/release-notes/v<version>.md`, merge to main, then run the **Release** workflow (Actions → Release → Run workflow, version without `v`). It tests, builds the three ZIPs and their `.sha256` files, checks each extracted package with `codesign` and a headless `probe`, and creates a **draft** release. Drafts are invisible to the in-app updater and Homebrew; download and check them, then publish, and `update-cask.yml` updates the cask. If the web editor is not at hand (for example on a phone), run the **Publish Release** workflow with the same version instead: it publishes the draft as the latest release and updates the cask itself, because a release published by `GITHUB_TOKEN` does not trigger `update-cask.yml`.

### Update the Homebrew Cask

This repository doubles as a Homebrew tap: `Casks/safarier.rb` sits at the repo root, and users install via an explicit URL (`brew tap cd1s/safarier https://github.com/Cd1s/safarier` → `brew install --cask cd1s/safarier/safarier`).

After a release, the cask is updated automatically by GitHub Actions (`.github/workflows/update-cask.yml` listens for `release: published`, runs `scripts/update-cask.sh`, and pushes to main; on failure it retries once after 60 seconds, and if that still fails re-run the workflow in Actions or run the same script locally as a fallback, or hand-edit `version` and the two `sha256` lines — three lines in total):

```sh
scripts/update-cask.sh              # latest release
scripts/update-cask.sh v1.2.5       # a specific tag
```

The script reads checksums from the release's published `*.zip.sha256` assets; it fails instead of writing a half-updated file when a zip or its sha256 asset is missing. Commit the change together with the release — the upstream PR carries it. `brew tap` clones committed content, so the cask only takes effect for tap users once committed; verify after pushing with the two install commands above.

The app is not signed with an Apple Developer ID or notarized, which the official `homebrew-cask` repository rejects (signing audit plus repository age requirements), so it ships with this repository acting as the tap. Do **not** add a postflight that strips `com.apple.quarantine`: Homebrew treats a download without quarantine as trusted, which removes the user's first-launch confirmation. Users approve the app through System Settings → Privacy & Security like any other unsigned download.

Because the app downloads and replaces itself, the Cask sets `auto_updates true`; both `brew upgrade --cask` and the in-app **Check for Updates…** work.

If upstream later creates a dedicated tap repository (e.g. `Cd1s/homebrew-safarier`), move `Casks/safarier.rb` there as-is and the install shortens to a single `brew install --cask cd1s/safarier/safarier` (shorthand auto-tap).

## 4. Submitting Issues & PRs

**Issues**: use the Bug report or Feature request form. Include the macOS version, chip, outbound type, device model and language / time-zone settings. Redact everything sensitive: no subscription URLs, node links, passwords or real IPs.

**Pull requests**:

1. Keep each PR focused on one problem, and add or update tests for every behavior you change.
2. Fill in the PR checklist: no page scripts, runtime signatures and capabilities verified with safe fallback, proxy still fail-closed, no secrets in arguments or logs.
3. Paste the end of your `swift test` output. For simulation or proxy changes, also attach probe output or a manual check.
4. Follow the surrounding code style. Comments explain *why* in plain words. User-facing strings stay in Chinese in the source (they are the localization keys) and get an entry in each `Resources/<language>.lproj/Localizable.strings`; see [Localization](#localization).
5. Changes to the Native Engine Bridge need an issue with runtime signature and capability verification results first.

The bundled `sing-box` is unmodified upstream code under GPL-3.0-or-later. `scripts/build-singbox.sh` writes the exact source commit and build flags to `SOURCE`, which ships in `Contents/Resources/ThirdParty/sing-box/`. Keep that notice accurate if you change how it is built.

Mieru nodes use the official `mieru run` foreground helper with a private SOCKS5 listener and a 0600 configuration file. A Mieru upstream has its own helper; the exit still uses sing-box `detour`. Startup failure, shutdown, cancellation, and orphan recovery must clean up both processes. `SAFARIER_MIERU` can select a local helper; native lifecycle tests run when it is available. Subscription caches contain node credentials and must also be written with 0600 permissions.

# macOS versions and private WebKit interfaces

Safarier runs on macOS 14 and later. Private WebKit interfaces can change with every system, so the app checks each one before it uses it and falls back when it is missing. This page lists what is tested on which system, and what happens without each interface.

## What is tested where

| System | Engine | How |
|---|---|---|
| macOS 26 | 21624 | Full test suite on every push to `main` and every pull request. Releases are built here |
| macOS 15 | 20621 | Full test suite once a day and on request (image `macos-15`) |
| macOS 27 | 22625 | Full test suite once a day and on request (image `xcode-27`, which runs macOS 27 and builds with the macOS 27 SDK) |
| macOS 14 | 19616 to 19618 | Not tested: GitHub has no runner for it any more. The interfaces were compared in the WebKit source |

To run the suite on another system: `gh workflow run ci.yml --ref BRANCH -f os=macos-15` (or `xcode-27`).

The tests use a debug build made on the system they run on. Users run a release build made on macOS 26. So a second check builds the arm64 package the way `release.yml` does and starts it on macOS 15, 26 and 27 with `scripts/smoke-test-package.py`: default and full privacy features, a proxy, a proxy chain, a browser window, and a proxy that is down. It runs once a day and on request: `gh workflow run ci.yml --ref BRANCH -f package=true`.

Runners are Apple silicon virtual machines. Intel Macs, Touch ID, HDR displays and the canvas noise check on a real GPU are not covered.

## Private interfaces

Every call goes through `SafarierObjCSupport`, which compares the method's type encoding before it calls.

- `EngineInterfaceTests` checks every method below on macOS 15, 26 and 27.
- All methods, classes and C functions below are declared with the same types in the WebKit branches `safari-7616`, `7618` (macOS 14), `7619`, `7620`, `7621` (macOS 15), `7624.5.1.11` (macOS 26.7) and `7625.1.29.10`, `7625.2.8.10` (macOS 27). `WKWebViewConfiguration.processPool` is public but deprecated since macOS 12.

In the source the names are stored encoded; `testEncodedPrivateSymbolsNeverAppearInPlaintext` keeps them out of source files, logs and reports.

### Page settings

| Interface | Used for | Without it | Test of the fallback |
|---|---|---|---|
| `WKWebpagePreferences _networkConnectionIntegrityPolicy`, `_networkConnectionIntegrityEnabled` | Advanced privacy protections | `unavailable`, public behaviour | `SPIPrivacyAdapterTests.testMissingSymbolsAreUnavailable` |
| `WKPreferences _peerConnectionEnabled` | Turning WebRTC off | `unavailable`. An environment with a proxy that asked for it does not start | `testMissingSymbolsAreUnavailable`, `ProxyBypassGuardTests.testProxiedEnvironmentDoesNotStartWithAnOpenBypass` |
| `WKPreferences _privateClickMeasurementEnabled` | Closing a way around the proxy | An environment with a proxy does not start | `ProxyBypassGuardTests.testMissingFeatureIsFineButMissingListIsNot` |
| `WKPreferences +_features`, `_isEnabledForFeature:`, `_setEnabled:forFeature:`, `_WKFeature key` | Engine features, see below | With a proxy the environment does not start. Otherwise the group is `unavailable` and keeps its defaults | `testMissingFeatureIsFineButMissingListIsNot`, `SPIPrivacyAdapterTests.testWebGPUWithoutFeatureAPIIsUnavailable`, `testWrongParityFeatureKeySignatureLeavesDefaultsAndReportsUnsupported` |
| `WKPreferences _applePayEnabled`, `_pushAPIEnabled`, `_mediaDevicesEnabled`, `_shouldAllowUserInstalledFonts` | Interfaces and fonts as in Safari | `unavailable`, defaults | `testSafariAPIsMissingIsUnavailable` |
| `WKPreferences _applePayCapabilityDisclosureAllowed` | Hiding whether a card is set up | `unavailable` | `testSafariDisclosureMissingIsUnavailable` |
| `WKPreferences _backspaceKeyNavigationEnabled`, `_serviceControlsEnabled`, `_showsToolTipOverTruncatedText`, `_telephoneNumberDetectionIsEnabled`, `_aggressiveTileRetentionEnabled` | Safari's defaults | Skipped, WebKit's defaults | `testSafariAPIsEnabledAndReadBack` |

### Process pool, data store and fonts

| Interface | Used for | Without it | Test of the fallback |
|---|---|---|---|
| `_WKProcessPoolConfiguration timeZoneOverride`, `WKProcessPool _initWithConfiguration:`, `_configuration` | Time zone of the pages | `unavailable`, pages keep the system's time zone | `testTimeZoneMissingClassIsUnavailableAndPoolUntouched` |
| `_WKWebsiteDataStoreConfiguration initNonPersistentConfiguration`, `fastServerTrustEvaluationEnabled`, `networkCacheSpeculativeValidationEnabled`, `WKWebsiteDataStore _initWithConfiguration:` | Private environments built like Safari's private windows | `WKWebsiteDataStore.nonPersistent()` | `DataStoreManagerTests.testSafariEphemeralStoreFallsBackWhenNativePathIsUnavailable` |
| `WKWebsiteDataStore _resourceLoadStatisticsEnabled` | Tracking prevention | WebKit's default, which is on | same test |
| C functions `WKContextSetFontAllowList`, `WKContextGetTypeID`, `WKGetTypeID`, `WKArrayCreate`, `WKStringCreateWithUTF8CString`, `WKRelease`; `WKProcessPool _apiObject` | Font allowlist | `unavailable` or `degraded`, fonts are not filtered. Engine versions outside the verified list are never called | `FontAllowlistAdapterTests`, `SFRSetFontAllowListTests` |

### Web view and window

| Interface | Used for | Without it | Test of the fallback |
|---|---|---|---|
| `WKWebView _overrideDeviceScaleFactor` | `devicePixelRatio` of a device model | `unavailable`, the ratio of the real screen | `EngineInterfaceTests.testPixelRatioInterfaceIsOptional` |
| `AVPlayer +preferredVideoRangeForDisplays:` and public `NSScreen` methods | Screen of a device model | The model's screen is not installed, state `unavailable`, the real screen | No test: the replaced methods cannot be injected |
| `WKWebView _textZoomFactor` | Text zoom | Beep, page zoom still works | `EngineInterfaceTests.testWindowMenuInterfacesAreOptional` |
| `WKWebView _inspector`, `_WKInspector show`, `showConsole`, `close`, `isVisible`; `WKPreferences _developerExtrasEnabled` | Web Inspector from the menu | Menu items are disabled | same test |
| `WKWebView _getMainResourceDataWithCompletionHandler:` | Page source as sent by the server | The current DOM is shown | same test |
| `WKUIDelegate _webView:getWindowFrameWithCompletionHandler:` | `outerWidth` and `outerHeight` | WebKit does not ask, pages read 0 | WebKit calls this one, there is nothing to look up |

### Agent commands

| Interface | Used for | Without it | Test of the fallback |
|---|---|---|---|
| `WKWebView _frames:`, `_WKFrameTreeNode info`, `childFrames`, `WKFrameInfo _handle` | Reading and using frames | Only the main frame | `WebPageFramesTests.testUnknownInterfaceGivesNoList` |
| `WKWebView _resourceLoadDelegate`, `_WKResourceLoadInfo resourceLoadID`, `_networkRequestsInProgress` | Waiting until the network is quiet | Page loads only | None yet |
| `WKUIDelegate _webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:` | The question a page asks before it is left | WebKit does not ask, the page is left without a question | WebKit calls this one, there is nothing to look up |

### Engine features by version

These are looked up by key in `+_features`. "Yes" means that the key is declared in that version's `UnifiedWebPreferences.yaml`.

| Key | 14.0 | 14.4 and later | 15.0 to 15.3 | 15.4 and later | 26 | 27 | Missing key |
|---|---|---|---|---|---|---|---|
| `WebTransportEnabled` | No | Yes, off | Yes, off | Yes, off | Yes, on since 26.4 | Yes, on | Nothing to turn off |
| `LinkDNSPrefetchEnabled` | No | No | No | No | Yes, on | No | Nothing to turn off |
| `WebGPUEnabled` | Yes | Yes | Yes | Yes | Yes | Yes | `unavailable` |
| `WebGPUHDREnabled` | No | No | No | Yes | Yes | Yes | WebGPU without HDR |
| `MutationEventsEnabled` | No | No | No | Yes | Yes | Yes | `unavailable`, the events stay on |
| `WebAuthenticationEnabled` | Yes | Yes | Yes | Yes | Yes | Yes | `unavailable`, WebKit's default |
| `WebAuthenticationASEnabled` | No | Yes | Yes | Yes | Yes | Yes | `unavailable`, WebKit's default |

DNS prefetch has no switch on macOS 27 and does not need one: the engine skips it when the data store has a proxy (`NetworkSessionCocoa::canPrefetchDNS`).

## When a new macOS version appears

1. Run the suite and the package check on it. `EngineInterfaceTests` names what changed.
2. Compare `UnifiedWebPreferences.yaml` with the version before. A new feature that is on by default and uses the network can bypass the proxy; `ProxyLeakMatrixTests` measures the known channels only.
3. Add the engine version to `fontAllowlistVerifiedWebKitPrefixes` and the Safari version to `SafarierWebKitInfo.knownSafariVersions`.
4. Update this page.

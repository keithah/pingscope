# PingScope

PingScope is a native macOS menu bar latency monitor for people who want a quiet, always-available signal about their network. It shows an iStat-style menu bar readout, a focused live graph popover, and an optional floating overlay.

PingScope is primarily a Mac app, with an iOS companion app in progress:

- **Developer ID builds** support TCP, UDP, and ICMP probes where macOS permits them, plus Sparkle updates from a GitHub Pages appcast.
- **App Store builds** stay sandbox-compliant and hide ICMP.
- **iOS builds** monitor continuously while the app is open, offer explicit `30s` and `1m` sessions, publish Live Activity updates during finite background runtime, and keep local recent history. An advanced opt-in Background Keep Alive mode can use Always Location permission while monitoring is active; it is disabled by default.

## Screenshots

| Floating overlay | Hosts settings | iOS companion |
| --- | --- | --- |
| ![PingScope floating overlay showing a live latency graph](images/overlay.png) | ![PingScope Settings on the Hosts tab](images/settings-hosts.png) | ![PingScope iOS companion home screen](images/ios-home.png) |

The compact overlay shows the current latency and a live graph for the selected host; the settings window manages hosts, methods, thresholds, and notification policy; the iOS companion runs continuous or finite sessions with a local history graph.

## Features

- iStat-style menu bar status: colored dot with latency text underneath.
- Live popover with host selector, time range picker, graph, recent samples, packet loss, and min/avg/max stats.
- Floating overlay with resizable full mode, compact graph mode, right-click host selector, settings, popover, and close actions.
- Host management for TCP, UDP, HTTPS, and Developer ID ICMP.
- Default gateway detection.
- Per-host settings for method, port, interval, timeout, degraded threshold, down-after failures, enabled state, and notification policy.
- Notifications for host down, recovery, high latency, internet loss, and selected network status states. Network-change alerts are available but off by default to keep things quiet.
- Durable local history with export to CSV, JSON, or text.
- Widget data sharing as an opt-in setting, so shared-container permission is not requested on every launch.
- Start at login support.
- Non-App-Store Sparkle update integration.
- iOS companion shell with continuous foreground monitoring, 30-second and 1-minute finite sessions, Live Activity support, host editing, local recent history, and optional Background Keep Alive.

## Probe Methods

PingScope measures latency with fresh work for every sample.

- **TCP** opens a new TCP connection to the configured host and port. It works in sandboxed builds and reflects application-level reachability.
- **UDP** sends a fresh UDP datagram to the configured host and port. The current implementation validates the datagram send/readiness path; it does not require a remote UDP echo response.
- **ICMP** uses the system ping tool in Developer ID builds. ICMP is hidden in App Store builds.
- **HTTPS** is the default for new hosts on Mac. It measures the first response from the configured host and port (443 by default). Responses from 200 through 499 count as reachable. Server errors from 500 through 599 count as failures. PingScope does not follow redirects.

The method label tells you what the reading measures. HTTPS shows time to the first response, TCP shows connection time, UDP shows send readiness, and ICMP shows round-trip time. Starlink reports latency from the dish.

On iOS, PingScope uses the App Store-safe probe set and monitors continuously while the app is open. When monitoring moves to the background, PingScope asks iOS for finite background runtime and ends or marks the Live Activity stale if iOS expires that runtime. Live Activities show the latest known state instead of representing an always-on background monitor. Recent session samples are stored locally for quick review.

The iOS app also includes an advanced opt-in Background Keep Alive setting. When enabled, PingScope requests Always Location permission and starts background location updates only while monitoring is active. This may reduce battery life and remains subject to iOS background execution limits and App Store review.

While iCloud Sync is off, History (including any stored coordinates, Wi-Fi network name, and network labels) stays local and leaves your device only when you explicitly share an export. Cross-device iCloud Sync is off by default and requires an explicit in-app opt-in. When enabled, retained history and host settings sync automatically through your own private iCloud database; disabling it stops further sync activity.

CloudKit provisioning is a manual release step: create `iCloud.com.hadm.PingScope`, enable iCloud/CloudKit and Push for the macOS (including Developer ID) and iOS identifiers, and regenerate the matching provisioning profiles.

## Install

For a public Developer ID release:

1. Download the latest `PingScope-vX.Y.Z.dmg` from GitHub Releases.
2. Drag `PingScope.app` into Applications.
3. Launch PingScope. It appears in the macOS menu bar.
4. Configure hosts and notification permissions from Settings.

For App Store builds, install through the App Store once published.

## Usage

- Left-click the menu bar item to open the live popover.
- Right-click the menu bar item for overlay, update, settings, and quit actions. Quit is also in the popover's gear menu.
- Drag the overlay to move it. Click the graph to open the popover or click the host address to copy it.
- Right-click the overlay to copy or open the focused host address, switch hosts, toggle compact mode, open the popover or settings, or close the overlay.
- Use Settings to add/edit hosts, select the primary host, configure notifications, export history, and control display behavior.

Status colors:

- Gray: no data.
- Green: healthy.
- Yellow: degraded latency.
- Red: down after the configured consecutive failure threshold.

## Development

Runtime requirements:

- macOS 15 or later (Mac app).
- iOS 18 or later (iOS companion).

Build requirements:

- Xcode 26 or later with the Swift 6.2 toolchain.
- Optional: Developer ID Application certificate for signed local distribution builds.

Common commands:

```bash
swift build
swift test
scripts/validate-ios.sh
scripts/validate-ios-simulator-smoke.sh
scripts/validate-ios-device-smoke.sh
xcodebuild -project PingScope.xcodeproj -scheme PingScope-iOS -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
scripts/validate-probes.sh
PING_SCOPE_DMG_SHA256=<release-dmg-sha256> scripts/validate-sparkle-feed.sh
scripts/validate-network-transitions.sh
scripts/build-xcode-app-bundle.sh debug /Applications developer-id
scripts/validate-roadmap.sh
```

`scripts/validate-network-transitions.sh` avoids disruptive network changes by default. To include a Wi-Fi off/on cycle, run:

```bash
PING_SCOPE_WIFI_CYCLE=1 PING_SCOPE_WIFI_SERVICE="Wi-Fi" scripts/validate-network-transitions.sh
```

Build flavors:

```bash
# Developer ID-style app bundle with widget extension
CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
scripts/build-xcode-app-bundle.sh release /private/tmp/pingscope developer-id

# App Store-style sandbox bundle
scripts/build-xcode-app-bundle.sh release /private/tmp/pingscope-appstore app-store

# SwiftPM-only app bundle, useful for quick local debugging without widget extension
scripts/build-app-bundle.sh debug /private/tmp/pingscope-swiftpm developer-id
```

UI tests (XCUITest, `PingScopeUITests` target, `PingScope-UITests` scheme):

```bash
scripts/test-ui.sh            # local, team signing
scripts/test-ui.sh --adhoc    # no team certificate (this is what CI runs)
```

With XcodeBuildMCP, `test_macos` (CLI: `xcodebuildmcp macos test --profile ui-tests`) uses the `ui-tests` profile in `.xcodebuildmcp/config.yaml`. The `UI Tests` GitHub Actions workflow runs the same scheme on every pull request and uploads the `.xcresult` bundle.

For an isolated debug session, set `PINGSCOPE_DEBUG_LOG_URL` to a writable file path before launching a DEBUG build. The app reads it once. Release builds ignore this variable.

UI tests launch a DEBUG build with `PINGSCOPE_UI_TESTING=1`. That mode (`Sources/PingScopeApp/UITestingEnvironment.swift`) gives each launch a wiped defaults suite, a temporary history database, its own single-instance lock, and no iCloud sync or Sparkle updater, so a run never touches an installed PingScope's hosts, history, or iCloud data. The test host shares the installed app's bundle ID, so starting a run quits a running PingScope; reopen it afterwards. Release builds ignore the variable. Tests find controls by accessibility identifier (`popover.*`, `settings.*`, `history.*`); add one when you add a control a test needs. The first local run asks macOS to allow Xcode's test runner to control the computer (Accessibility).

Validation coverage:

- Domain tests for health, thresholds, stats, alerts, menu bar formatting, and graph scaling.
- Runtime tests for scheduling, host updates, history persistence, widgets, and export.
- iOS session tests for continuous and finite monitor sessions, history writes, user stop, stale state, and background expiration.
- Probe validation for TCP, UDP send/readiness, and ICMP on the current network.
- Xcode bundle validation for the Developer ID app and widget extension.
- App Store sandbox verification.

## Release

Developer ID releases are signed, notarized, packaged as a DMG, signed into a Sparkle appcast, attached to GitHub Releases, and published to GitHub Pages for Sparkle updates.

One-time local setup:

```bash
xcrun notarytool store-credentials "NotarytoolProfile" \
  --apple-id "you@example.com" \
  --team-id "YOUR_TEAM_ID" \
  --password "APP_SPECIFIC_PASSWORD"
```

Starting with 0.5.4 (build 99), Sparkle uses the Keychain account `pingscope-ed25519-v2`. The public key is in the app plist. Keep the private key in Keychain and maintain an encrypted backup. [Release instructions](deploy/README.md) cover the one-time manual update for older DMG installs.

Prepare a signed, notarized DMG and Sparkle feed locally. Replace the example profile paths with the Developer ID profiles for the app and widget. The dry run submits the build to Apple for notarization and skips publishing to GitHub Releases and Pages.

```bash
scripts/release-github.sh --version 0.5.4 --release-notes RELEASE_NOTES.md \
  --provisioning-profile /path/to/DeveloperID.provisionprofile \
  --widget-provisioning-profile /path/to/WidgetDeveloperID.provisionprofile \
  --dry-run
```

## Xcode Cloud

Use Xcode Cloud for `PingScope-AppStore` builds, TestFlight uploads, and App Store submissions. The repository already includes the App Store archive scheme plus Xcode Cloud hook scripts under `ci_scripts/`.

Cloud-managed signing is the intended path for distribution builds. You should not need local Mac App Distribution or Mac Installer Distribution certificates on your machine for Xcode Cloud releases.

Recommended workflow settings:

- Scheme: `PingScope-AppStore`
- Build for distribution: enabled
- Archive action: enabled
- Signing: automatic / cloud-managed
- Distribution lane: TestFlight first, then App Store submission once validated

Validate the published Sparkle feed and Developer ID DMG:

```bash
PING_SCOPE_DMG_SHA256=<release-dmg-sha256> scripts/validate-sparkle-feed.sh
```

When no version argument is passed, `validate-sparkle-feed.sh` derives the version and build number from `PingScope.xcodeproj/project.pbxproj`.

### Manual TestFlight uploads with GitHub Actions

The optional [TestFlight workflow](.github/workflows/testflight.yml) reads three GitHub Actions secrets. Set `ASC_KEY_ID` and `ASC_ISSUER_ID` to the App Store Connect key ID and issuer ID. Set `ASC_PRIVATE_KEY` to the base64 encoding of the entire downloaded `.p8` file, including its header and footer. The workflow decodes it once before signing.

From the target repository checkout, replace the example path and pipe the encoded file directly to GitHub CLI.

```bash
base64 < /path/to/AuthKey_KEYID.p8 | gh secret set ASC_PRIVATE_KEY
```

## Architecture

PingScope is split into small layers:

- **Domain core:** hosts, results, health, thresholds, stats, alerts, samples, history, and widget snapshots.
- **Probe layer** includes HTTPS, TCP, UDP, ICMP, and Starlink implementations behind the probe protocols.
- **Runtime layer:** scheduling, measurement, host storage, history, network status, notifications, and widget publishing.
- **App shell:** AppKit status item, popover, overlay window, settings window, lifecycle, single-instance behavior, and the iOS app entry point.
- **UI layer:** SwiftUI views and view models that consume runtime state.

The SwiftPM package remains buildable outside Xcode. The Xcode project adds the macOS app bundles, WidgetKit extensions, iOS app target, Live Activity extension, Sparkle, and distribution signing paths.

## Roadmap

- 0.1.x: patch releases and Sparkle update validation.
- 0.2.0: Mac polish, diagnostics, and widget/overlay refinements.
- 0.3.0: iOS companion app with host selection, continuous foreground monitoring, finite live sessions, local recent history, optional Background Keep Alive, Live Activity polish, and physical-device QA.
- Later: iOS TestFlight/App Store distribution, stale-aware iOS widgets, shared host configuration, deeper history views, pruning controls, and trend summaries if real usage justifies them.

## License

GNU Affero General Public License v3.0. See `LICENSE`.

## Privacy

PingScope stores settings, samples, history, exports, and optional widget snapshots locally on your device. If you enable iCloud Sync, retained history and host settings also sync through your private iCloud database. Reset Everything on Mac leaves synced history in iCloud. PingScope does not collect analytics, sell data, or require a PingScope account. See [the privacy policy](PRIVACY.md).

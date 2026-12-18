# Release Builds (Signed + Notarized)

This repo builds a menu-bar macOS app from SwiftPM and an Xcode app bundle with the WidgetKit extension. Public non-App-Store releases are Developer ID signed, notarized, stapled, published on GitHub, and advertised through a Sparkle appcast hosted on GitHub Pages.

## Prerequisites

- Xcode command line tools installed (`xcode-select -p`)
- Developer ID certificates installed in Keychain:
  - Developer ID Application
  - Developer ID Installer (optional, only needed for `.pkg`)
- Notarytool keychain profile stored (recommended):

```bash
xcrun notarytool store-credentials "NotarytoolProfile" \
  --apple-id "you@example.com" \
  --team-id "YOUR_TEAM_ID" \
  --password "APP_SPECIFIC_PASSWORD"
```
- Sparkle EdDSA key stored in Keychain. PingScope uses account `pingscope-ed25519`:

```bash
find "$HOME/Library/Developer/Xcode/DerivedData" \
  -path '*/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys' \
  -type f -perm -111 | sort | tail -n 1

<generate_keys_path> --account pingscope-ed25519
```

Only commit the printed `SUPublicEDKey`. Keep the private key in Keychain.

## Build a release app bundle

```bash
scripts/build-xcode-app-bundle.sh release /private/tmp/artifacts developer-id
```

This prints the path to the resulting `.app`.

## Sign + notarize

```bash
deploy/sign-notarize.sh \
  --version 0.1.0 \
  --app "/private/tmp/artifacts/PingScope.app" \
  --sign-app "Developer ID Application: <Your Name> (<TEAMID>)" \
  --provisioning-profile "/path/to/PingScope DeveloperID.provisionprofile" \
  --widget-provisioning-profile "/path/to/PingScope Widget DeveloperID.provisionprofile" \
  --notary-profile "NotarytoolProfile"
```

Artifacts land in `/private/tmp/artifacts/PingScope-v<version>/`:
- `PingScope.app` (signed)
- `PingScope-v<version>.dmg` (signed + notarized + stapled)
- `checksums-v<version>.txt`

## Generate Sparkle appcast

```bash
scripts/appcast.sh \
  --release-dir "/private/tmp/artifacts/PingScope-v0.1.0/updates" \
  --dmg "/private/tmp/artifacts/PingScope-v0.1.0/PingScope-v0.1.0.dmg" \
  --download-url-prefix "https://github.com/keithah/pingscope/releases/download/v0.1.0"
```

## Deploy the CloudKit schema before release

CloudKit creates new fields (for example `PingSample.failureReasonDetail`) on
save only in the development environment; production rejects records carrying
fields that have not been deployed to the production schema, so failed-sample
uploads would retry indefinitely. This procedure covers additive schema changes
(new fields/record types); destructive or renamed-field changes require a
coordinated migration. Before publishing a release that adds a CloudKit field:

1. Run a **Development** build (not TestFlight, which uses Production) against
   the development CloudKit environment. Enable iCloud Sync in the app first,
   then save a host plus at least one failed HTTPS sample with a non-empty HTTP
   error (for example HTTP 500), so the sync engine uploads and CloudKit records
   `PingSample.failureReasonDetail` (and any other new fields) in the
   development schema. Confirm the field exists in CloudKit Dashboard → Schema
   before promoting.
2. In CloudKit Dashboard, open the `iCloud.com.hadm.PingScope` container →
   Schema → **Deploy Schema Changes**, and promote the development schema to
   production.
3. In a TestFlight or other production-signed build, enable iCloud Sync and
   verify that a failed HTTPS sample (including an HTTP error with a detail
   string) uploads successfully against the production schema.

## Publish GitHub release

```bash
scripts/release-github.sh \
  --version 0.1.2 \
  --release-notes RELEASE_NOTES.md \
  --provisioning-profile "/path/to/PingScope DeveloperID.provisionprofile" \
  --widget-provisioning-profile "/path/to/PingScope Widget DeveloperID.provisionprofile"
```

You can instead export `PING_SCOPE_DEVELOPER_ID_PROFILE` and
`PING_SCOPE_WIDGET_DEVELOPER_ID_PROFILE` with those profile paths.

The release driver checks GitHub auth, the notary profile, the Developer ID Application certificate, and the Sparkle private key before publishing. It uploads the DMG and checksums to GitHub Releases, then publishes the Sparkle appcast, DMG, and release notes to GitHub Pages so non-App-Store updates stay reachable if the source repo is later made private.

## Notes

- This flow targets Developer ID distribution (outside the Mac App Store).
- App Store builds use App Store updates. The in-app Sparkle update UI is hidden when `APPSTORE` is defined.

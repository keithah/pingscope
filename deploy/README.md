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
- The Sparkle EdDSA key in Keychain under `pingscope-ed25519-v2`. Compare its public key with the one in the app before building.

```bash
bash -e <<'BASH'
source scripts/lib/sparkle-tools.sh
generate_keys_path=$(find_sparkle_tool generate_keys)
"$generate_keys_path" --account "$SPARKLE_KEY_ACCOUNT" -p
plutil -extract SUPublicEDKey raw Configuration/Info.plist
BASH
```

The `-p` flag only looks up an existing key. Omitting it can create a new one. Restore the matching key from a secure backup if it is missing. Keep private keys out of the repository. See [Sparkle's key rotation guidance](https://sparkle-project.org/documentation/#rotating-signing-keys) before changing a signing identity.

If several copies of Sparkle are installed, select the tools from the Developer ID build before running the checks or release script.

```bash
bin="$PWD/.build/xcode-developer-id-Release/SourcePackages/artifacts/sparkle/Sparkle/bin"
export SPARKLE_GENERATE_KEYS="$bin/generate_keys"
export SPARKLE_GENERATE_APPCAST="$bin/generate_appcast"
export SPARKLE_SIGN_UPDATE="$bin/sign_update"
```

## Privacy policy

After editing the canonical `PRIVACY.md`, run `python3 scripts/sync-privacy-policy.py` and commit the generated `deploy/site/privacy.html`. Run `python3 scripts/sync-privacy-policy.py --check` to verify it. The release driver checks the HTML before signing and publishes it alongside the plain-text policy.

## One-time manual update for older DMG installs

Build 99 (0.5.4) introduces a new Sparkle key after the Developer ID certificate changed. The original `pingscope-ed25519` key was unavailable. If recovered, keep it separate. Future releases must continue signing with the key embedded in build 99.

Keep the appcast's [informational update](https://sparkle-project.org/documentation/publishing/#downloading-from-a-web-site) cutoff at **build 99** on future releases. This lets users who skip 0.5.4 install a later DMG manually once. Earlier builds open the download page. Build 99 and later can install signed updates in the app. App Store and TestFlight distribution is unchanged.

Check that the release branch includes the last shipped tag, especially after rebasing or combining review branches. For 0.5.4, run `git merge-base --is-ancestor v0.5.3 HEAD` and check that the build number exceeds 98.

## Build a release app bundle

```bash
scripts/build-xcode-app-bundle.sh release /private/tmp/artifacts developer-id
```

This prints the path to the resulting `.app`.

## Sign + notarize

```bash
deploy/sign-notarize.sh \
  --version 0.5.4 \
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
  --release-dir "/private/tmp/artifacts/PingScope-v0.5.4/updates" \
  --dmg "/private/tmp/artifacts/PingScope-v0.5.4/PingScope-v0.5.4.dmg" \
  --download-url-prefix "https://keithah.github.io/pingscope"
scripts/validate-sparkle-feed.sh 0.5.4 --local-dir "/private/tmp/artifacts/PingScope-v0.5.4/updates"
```

## Check CloudKit before release

0.5.4 keeps failure details in the existing sample metadata. Verify a failed HTTPS sample syncs between devices and can be read after relaunch. Before a future release writes new CloudKit fields, seed the fields with a development build, deploy the schema changes to production in CloudKit Dashboard, then verify a production write. TestFlight uses the production schema.

## Publish GitHub release

```bash
scripts/release-github.sh \
  --version 0.5.4 \
  --release-notes RELEASE_NOTES.md \
  --provisioning-profile "/path/to/PingScope DeveloperID.provisionprofile" \
  --widget-provisioning-profile "/path/to/PingScope Widget DeveloperID.provisionprofile"
```

You can instead export `PING_SCOPE_DEVELOPER_ID_PROFILE` and
`PING_SCOPE_WIDGET_DEVELOPER_ID_PROFILE` with those profile paths.

The release driver checks GitHub auth, the notary profile, the Developer ID Application certificate, and the Sparkle private key before publishing. It verifies the local feed, manual update cutoff, DMG checksum and signature before creating a tag. A `--dry-run` skips GitHub authentication. It still builds the app, signs the DMG, submits it to Apple for notarization and verifies the result before stopping. It creates no tag or public release.

A normal release uploads the DMG and checksums to GitHub Releases, then publishes the Sparkle appcast, DMG, release notes, and a plain-text copy of the canonical `PRIVACY.md` to GitHub Pages so non-App-Store updates and the privacy policy stay reachable if the source repo is later made private.

## Notes

- This flow targets Developer ID distribution (outside the Mac App Store).
- App Store builds use App Store updates. The in-app Sparkle update UI is hidden when `APPSTORE` is defined.

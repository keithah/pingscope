# Configuration Directory

This directory holds Xcode-specific project configuration files for PingScope's dual-distribution strategy.

## Purpose

Separates Xcode infrastructure from Swift Package Manager source code, enabling both App Store and Developer ID distributions from a single codebase.

## Contents

### Entitlements Files

- **PingScope-AppStore.entitlements** (created in Plan 02)
  - Sandbox enabled (`com.apple.security.app-sandbox=true`)
  - Network client access, Wi-Fi information and location access
  - Read and write access to files the user selects
  - CloudKit, push notifications and the shared app group
  - Used by App Store build scheme

- **PingScope-DeveloperID.entitlements** (created in Plan 02)
  - Sandbox disabled (`com.apple.security.app-sandbox=false`)
  - Hardened runtime with application and team identifiers
  - Production CloudKit container and push notification environment
  - Shared app group and network client access
  - Runs the system ping tool for ICMP probes outside the app sandbox
  - Used by Developer ID build scheme

### Info.plist

- **Info.plist** (migrated from root in Plan 02)
  - Application metadata and capabilities
  - Version automation via Xcode build settings:
    - `CFBundleShortVersionString` → `$(MARKETING_VERSION)`
    - `CFBundleVersion` → `$(CURRENT_PROJECT_VERSION)`
  - Managed by Xcode project, not manually edited

### Other files in this directory

- **Info-AppStore.plist / Info-iOS.plist / Info-LiveActivity.plist** — per-target Info plists (App Store macOS, iOS app, Live Activity extension).
- **PingScope-iOS.entitlements / PingScope-LiveActivity.entitlements** — iOS app and Live Activity extension entitlements (widget uses its own target settings in the project).
- **PrivacyInfo.xcprivacy** — privacy manifest shipped in the app, widget, and Live Activity bundles (required-reason APIs + collected-data declarations). Keep it in sync with PRIVACY.md. The manifest conservatively declares precise location as linked for app functionality because optional map coordinates sync under the user’s iCloud account. This requires both map tagging and iCloud Sync. The developer has no access to the private database.
- **ExportOptions-AppStore.plist / ExportOptions-AppStoreUpload.plist** — archive export options for the App Store targets.

## Source of Truth

- **Code:** Package.swift and Sources/ remain the source of truth
- **Assets:** Assets.xcassets/ for icons and resources
- **Configuration:** This directory for Xcode-specific files only

Xcode project wrapper references Package.swift as local dependency, avoiding code duplication.

## Related Files

- `Package.swift` - Swift Package Manager source of truth
- `PingScope.xcodeproj/` - Xcode wrapper project (created in Plan 02)
- `Assets.xcassets/` - Asset catalog for icons
- `scripts/build-app-bundle.sh` - Developer ID build script (preserved)

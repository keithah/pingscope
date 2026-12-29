#!/usr/bin/env bash
set -uo pipefail
# verify-sandbox.sh - Validate App Store build compliance
#
# Usage: verify-sandbox.sh /path/to/PingScope.app [appstore]
# Pass "appstore" to require the sandbox entitlement to be enabled; without it a
# Developer ID (unsandboxed) build is also accepted.
# (No `set -e`: checks accumulate into EXIT_CODE for full diagnostics;
# PlistBuddy probes legitimately exit non-zero for missing keys.)

APP_PATH="${1:-}"
EXPECTED_FLAVOR="${2:-}"

if [ -z "$APP_PATH" ]; then
    echo "Usage: $0 /path/to/PingScope.app [appstore]"
    exit 1
fi

echo "=== PingScope Sandbox Verification ==="
echo "App: $APP_PATH"
echo

EXIT_CODE=0

# Modern codesign emits the entitlement plist on a single line, so grepping for
# "<true/>" near a key name matches ANY true entitlement on that line. Parse the
# plist for the specific key instead.
ENTITLEMENTS_PLIST=$(mktemp)
trap 'rm -f "$ENTITLEMENTS_PLIST"' EXIT
codesign -d --entitlements :- "$APP_PATH" > "$ENTITLEMENTS_PLIST" 2>/dev/null

entitlement_value() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$ENTITLEMENTS_PLIST" 2>/dev/null
}

# 1. Check sandbox entitlement
echo "1. Checking sandbox entitlement..."
SANDBOX_STATUS=$(entitlement_value "com.apple.security.app-sandbox")

if [ "$SANDBOX_STATUS" = "true" ]; then
    echo "✓ Sandbox: ENABLED (correct for App Store)"
elif [ "$SANDBOX_STATUS" = "false" ]; then
    # An App Store gate that accepts a disabled sandbox passes vacuously.
    if [ "$EXPECTED_FLAVOR" = "appstore" ]; then
        echo "✗ Sandbox: DISABLED (ERROR - App Store builds must be sandboxed)"
        EXIT_CODE=1
    else
        echo "✓ Sandbox: DISABLED (expected for Developer ID build)"
        echo "  Note: Developer ID builds use separate entitlements"
    fi
else
    echo "✗ Sandbox: NOT FOUND (ERROR - entitlement missing)"
    EXIT_CODE=1
fi

# 2. Check network client entitlement
echo
echo "2. Checking network client entitlement..."
NETWORK_STATUS=$(entitlement_value "com.apple.security.network.client")

if [ "$NETWORK_STATUS" = "true" ]; then
    echo "✓ Network Client: ENABLED (required for TCP/UDP)"
else
    echo "✗ Network Client: DISABLED (ERROR - app needs network access)"
    EXIT_CODE=1
fi

# 3. Check privacy manifest exists
echo
echo "3. Checking privacy manifest..."
PRIVACY_MANIFEST="$APP_PATH/Contents/Resources/PrivacyInfo.xcprivacy"

if [ -f "$PRIVACY_MANIFEST" ]; then
    echo "✓ Privacy Manifest: PRESENT"

    # 4. Check UserDefaults API declaration
    echo
    echo "4. Checking UserDefaults API declaration..."
    if grep -q "NSPrivacyAccessedAPICategoryUserDefaults" "$PRIVACY_MANIFEST"; then
        echo "✓ UserDefaults API: DECLARED"
    else
        echo "✗ UserDefaults API: NOT DECLARED (ERROR - required for App Store)"
        EXIT_CODE=1
    fi

    # 5. Check CA92.1 reason code
    echo
    echo "5. Checking CA92.1 reason code..."
    if grep -q "CA92.1" "$PRIVACY_MANIFEST"; then
        echo "✓ Reason Code CA92.1: PRESENT (app-only UserDefaults)"
    else
        echo "✗ Reason Code CA92.1: MISSING (ERROR - required for UserDefaults access)"
        EXIT_CODE=1
    fi

    # 5b. Check SystemBootTime declaration (systemUptime required-reason API).
    # Parse the manifest structurally so the reason must belong to the
    # SystemBootTime entry, not merely appear elsewhere in the file.
    echo
    echo "5b. Checking SystemBootTime API declaration..."
    if python3 - "$PRIVACY_MANIFEST" <<'PRIVACY_CHECK'
import plistlib
import sys

try:
    with open(sys.argv[1], "rb") as handle:
        manifest = plistlib.load(handle)
except Exception:
    raise SystemExit(1)

entries = manifest.get("NSPrivacyAccessedAPITypes", [])
ok = any(
    isinstance(entry, dict)
    and entry.get("NSPrivacyAccessedAPIType") == "NSPrivacyAccessedAPICategorySystemBootTime"
    and "35F9.1" in (entry.get("NSPrivacyAccessedAPITypeReasons") or [])
    for entry in entries
)
raise SystemExit(0 if ok else 1)
PRIVACY_CHECK
    then
        echo "✓ SystemBootTime API: DECLARED (35F9.1)"
    else
        echo "✗ SystemBootTime API: NOT DECLARED (ERROR - systemUptime requires 35F9.1)"
        EXIT_CODE=1
    fi

    # 5c. Check collected-data declarations
    echo
    echo "5c. Checking collected-data declarations..."
    if python3 - "$PRIVACY_MANIFEST" <<'LOCATION_CHECK'
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    manifest = plistlib.load(handle)
entries = manifest.get("NSPrivacyCollectedDataTypes", [])
locations = [
    entry for entry in entries
    if isinstance(entry, dict)
    and entry.get("NSPrivacyCollectedDataType") == "NSPrivacyCollectedDataTypePreciseLocation"
]
valid = len(locations) == 1 and (
    locations[0].get("NSPrivacyCollectedDataTypeLinked") is True
    and locations[0].get("NSPrivacyCollectedDataTypeTracking") is False
    and locations[0].get("NSPrivacyCollectedDataTypePurposes") == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
)
raise SystemExit(0 if valid else 1)
LOCATION_CHECK
    then
        echo "✓ PreciseLocation collected data: DECLARED"
    else
        echo "✗ PreciseLocation collected data declaration must be linked, for app functionality only, with tracking off"
        EXIT_CODE=1
    fi
else
    echo "✗ Privacy Manifest: MISSING (ERROR - required for App Store)"
    EXIT_CODE=1
fi

# 6. Check export compliance
echo
echo "6. Checking export compliance..."
INFO_PLIST="$APP_PATH/Contents/Info.plist"

if [ -f "$INFO_PLIST" ]; then
    EXPORT_STATUS=$(/usr/libexec/PlistBuddy -c "Print ITSAppUsesNonExemptEncryption" "$INFO_PLIST" 2>/dev/null)

    if [ "$EXPORT_STATUS" = "false" ]; then
        echo "✓ Export Compliance: DECLARED (ITSAppUsesNonExemptEncryption=false)"
        echo "  Enables streamlined App Store uploads"
    else
        echo "⚠ Export Compliance: NOT DECLARED (will require manual questionnaire)"
        echo "  Add ITSAppUsesNonExemptEncryption=false to Info.plist"
    fi
else
    echo "✗ Info.plist: NOT FOUND (ERROR - invalid app bundle)"
    EXIT_CODE=1
fi

echo
echo "=== Verification Complete ==="
if [ $EXIT_CODE -eq 0 ]; then
    echo "✓ All checks passed - app is ready for App Store submission"
else
    echo "✗ Some checks failed - please review errors above"
fi

exit $EXIT_CODE

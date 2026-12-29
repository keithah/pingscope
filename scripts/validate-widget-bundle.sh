#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="${1:-/Applications/PingScope.app}"
GROUP_ID="${PING_SCOPE_APP_GROUP:-6R7S5GA944.group.com.hadm.PingScope}"
WIDGET_PATH="${PING_SCOPE_WIDGET_PATH:-}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

require_file() {
  [[ -e "$1" ]] || fail "missing $1"
}

require_entitlement() {
  local path="$1"
  local pattern="$2"
  local label="$3"
  if ! codesign -d --entitlements :- "$path" 2>/dev/null | grep -q "$pattern"; then
    fail "${label} entitlement missing from ${path}"
  fi
}

require_file "${APP_PATH}/Contents/Info.plist"
if [[ -z "${WIDGET_PATH}" ]]; then
  WIDGET_PATH="$(find "${APP_PATH}/Contents/PlugIns" -maxdepth 1 -name '*.appex' -type d 2>/dev/null | sort | head -n 1)"
fi
[[ -n "${WIDGET_PATH}" ]] || fail "missing widget extension in ${APP_PATH}/Contents/PlugIns"
require_file "${WIDGET_PATH}/Contents/Info.plist"

point_id="$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPointIdentifier' "${WIDGET_PATH}/Contents/Info.plist")"
[[ "${point_id}" == "com.apple.widgetkit-extension" ]] || fail "unexpected widget extension point: ${point_id}"

require_entitlement "${APP_PATH}" "${GROUP_ID}" "app group"
require_entitlement "${WIDGET_PATH}" "${GROUP_ID}" "widget app group"
require_entitlement "${WIDGET_PATH}" "com.apple.security.app-sandbox" "widget sandbox"

# Interpret the widget's actual payload types and their Foundation-only
# dependencies. This avoids a package build and keeps tolerant decoding in
# one place. WidgetData's module import is unnecessary in this combined input.
{
cat "${ROOT_DIR}/Sources/PingScopeExtensionSupport/WidgetTimelineSupport.swift" \
    "${ROOT_DIR}/Sources/PingScopeExtensionSupport/WidgetMultiHostGraphPresentation.swift" \
    "${ROOT_DIR}/Sources/PingScopeExtensionSupport/LossyArray.swift" \
    "${ROOT_DIR}/Sources/PingScopeExtensionSupport/WidgetSnapshotData.swift" \
    "${ROOT_DIR}/Sources/PingScopeExtensionSupport/LegacyWidgetData.swift"
sed '/^import PingScopeExtensionSupport$/d' "${ROOT_DIR}/PingScopeWidget/WidgetData.swift"
cat <<'SWIFT'
let suite = ProcessInfo.processInfo.environment["PING_SCOPE_APP_GROUP"] ?? "6R7S5GA944.group.com.hadm.PingScope"
guard let defaults = UserDefaults(suiteName: suite) else {
  fatalError("missing suite \(suite)")
}
let fresh = defaults.data(forKey: "PingScopeWidgetSnapshot")
let legacy = defaults.data(forKey: "widgetData")
let decoder = JSONDecoder()
decoder.dateDecodingStrategy = .iso8601
let snapshot = fresh.flatMap { try? decoder.decode(WidgetSnapshotData.self, from: $0) }
let fallback = snapshot == nil ? legacy.flatMap { try? decoder.decode(WidgetData.self, from: $0) } : nil
guard snapshot != nil || fallback != nil else {
  FileHandle.standardError.write(Data("FAIL: neither PingScopeWidgetSnapshot nor legacy widgetData can be decoded; the widget would render no data\n".utf8))
  exit(1)
}
if snapshot == nil {
  print("WARN: PingScopeWidgetSnapshot missing or unreadable; widget falls back to legacy widgetData")
}
print("Widget defaults: PingScopeWidgetSnapshot=\(fresh?.count ?? 0) bytes widgetData=\(legacy?.count ?? 0) bytes")
SWIFT
} | swift -package-name PingScope -

echo "PASS: widget bundle validation passed (${WIDGET_PATH})"

#!/usr/bin/env bash
set -euo pipefail

APP_PATH="${PING_SCOPE_APP_PATH:-/Applications/PingScope.app}"
OUTPUT_DIR="${1:-images}"

mkdir -p "${OUTPUT_DIR}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

capture_window() {
  local path="$1"
  local window_id="$2"
  if ! screencapture -x -l "${window_id}" "${path}"; then
    fail "screencapture failed. Grant Screen Recording permission to the terminal app and rerun."
  fi
}

first_window_id() {
  swift -e 'import CoreGraphics; let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []; let windows = info.compactMap { window -> (Int, Int, Int)? in guard window[kCGWindowOwnerName as String] as? String == "PingScope", let id = window[kCGWindowNumber as String] as? Int, let bounds = window[kCGWindowBounds as String] as? [String: Any], let w = bounds["Width"] as? Int, let h = bounds["Height"] as? Int, w >= 120, h >= 48 else { return nil }; return (id, w, h) }.sorted { ($0.1 * $0.2) > ($1.1 * $1.2) }; guard let first = windows.first else { exit(1) }; print(first.0)'
}

smallest_window_id() {
  swift -e 'import CoreGraphics; let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []; let windows = info.compactMap { window -> (Int, Int, Int)? in guard window[kCGWindowOwnerName as String] as? String == "PingScope", let id = window[kCGWindowNumber as String] as? Int, let bounds = window[kCGWindowBounds as String] as? [String: Any], let w = bounds["Width"] as? Int, let h = bounds["Height"] as? Int, w >= 120, h >= 48 else { return nil }; return (id, w, h) }.sorted { ($0.1 * $0.2) < ($1.1 * $1.2) }; guard let first = windows.first else { exit(1) }; print(first.0)'
}

osascript -e 'tell application "System Events" to if not UI elements enabled then error "Accessibility is not enabled for this terminal"'

source "$(dirname "${BASH_SOURCE[0]}")/lib/defaults-snapshot.sh"
stop_pingscope_for_defaults_restore || fail "PingScope is still running. No settings were changed."
snapshot_pingscope_defaults
trap 'run_pingscope_exit_cleanup restore_pingscope_defaults' EXIT
defaults write com.hadm.PingScope overlayVisible -bool true
defaults write com.hadm.PingScope overlayCompactMode -bool false
defaults write com.hadm.PingScope overlayFrame -string "{{80, 760}, {260, 120}}"
defaults write com.hadm.PingScope widgetsEnabled -bool false
open "${APP_PATH}"
sleep 3

overlay_window_id="$(smallest_window_id)"
capture_window "${OUTPUT_DIR}/overlay.png" "${overlay_window_id}"

osascript \
  -e 'tell application "PingScope" to activate' \
  -e 'delay 0.2' \
  -e 'tell application "System Events" to keystroke "," using command down'
sleep 1
settings_window_id="$(first_window_id)"
capture_window "${OUTPUT_DIR}/settings-hosts.png" "${settings_window_id}"

osascript -e 'tell application "System Events" to tell process "PingScope" to keystroke "]" using {command down, shift down}' || true
sleep 0.5
settings_window_id="$(first_window_id)"
capture_window "${OUTPUT_DIR}/settings-notifications.png" "${settings_window_id}"

osascript -e 'tell application "System Events" to tell process "PingScope" to keystroke "]" using {command down, shift down}' || true
sleep 0.5
settings_window_id="$(first_window_id)"
capture_window "${OUTPUT_DIR}/settings-advanced.png" "${settings_window_id}"

echo "Screenshots written to ${OUTPUT_DIR}"

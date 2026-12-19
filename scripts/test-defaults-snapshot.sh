#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/defaults-snapshot.sh"
qa_domain="com.hadm.PingScope.RestoreTest.$(uuidgen)"
qa_import_failure=0
qa_delete_failure=0
qa_snapshot=""
defaults() {
  local action="$1" domain="$2"
  shift 2
  if [[ "$domain" == com.hadm.PingScope ]]; then domain="$qa_domain"; fi
  if [[ "$action" == import && "$qa_import_failure" == 1 ]]; then return 1; fi
  if [[ "$action" == delete && $# -gt 0 && "$qa_delete_failure" == 1 ]]; then return 1; fi
  command defaults "$action" "$domain" "$@"
}
stop_pingscope_for_defaults_restore() { return 0; }
cleanup() {
  command defaults delete "$qa_domain" >/dev/null 2>&1 || true
  [[ -z "$qa_snapshot" ]] || rm -f "$qa_snapshot"
  [[ -z "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE:-}" ]] || rm -f "$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE"
}
trap cleanup EXIT

defaults write com.hadm.PingScope original -string kept
snapshot_pingscope_defaults
qa_snapshot="$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE"
defaults write com.hadm.PingScope original -string changed
defaults write com.hadm.PingScope $'QA key with spaces\nand newline' -bool true
restore_pingscope_defaults
[[ "$(defaults read com.hadm.PingScope original)" == kept ]]
! defaults read com.hadm.PingScope $'QA key with spaces\nand newline' >/dev/null 2>&1
[[ ! -e "$qa_snapshot" ]]

snapshot_pingscope_defaults
qa_snapshot="$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE"
defaults write com.hadm.PingScope original -string changed
qa_import_failure=1
restore_pingscope_defaults
[[ -f "$qa_snapshot" ]]
[[ "$(defaults read com.hadm.PingScope original)" == changed ]]
qa_import_failure=0
defaults write com.hadm.PingScope qaOnly -bool true
qa_delete_failure=1
restore_pingscope_defaults
[[ -f "$qa_snapshot" ]]
qa_delete_failure=0
restore_pingscope_defaults
! defaults read com.hadm.PingScope qaOnly >/dev/null 2>&1
[[ "$(defaults read com.hadm.PingScope original)" == kept ]]
[[ ! -e "$qa_snapshot" ]]

command defaults delete "$qa_domain"
snapshot_pingscope_defaults
qa_snapshot="$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE"
defaults write com.hadm.PingScope qaOnly -bool true
restore_pingscope_defaults
! defaults read com.hadm.PingScope >/dev/null 2>&1
[[ ! -e "$qa_snapshot" ]]
printf '%s\n' 'PASS: restore removes new keys, preserves saved values, retains snapshots on failures, and handles absent domains.'

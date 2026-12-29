#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/defaults-snapshot.sh"
# Load only the cleanup function, never the app-launching smoke workflow.
eval "$(sed -n '/^restore_log_file() {$/,/^}$/p; /^restore_smoke_state() {$/,/^}$/p' "$(dirname "${BASH_SOURCE[0]}")/validate-app-smoke.sh")"
qa_domain="com.hadm.PingScope.RestoreTest.$(uuidgen)"
PINGSCOPE_DEFAULTS_DOMAIN="$qa_domain"
qa_import_failure=0
qa_delete_failure=0
qa_domain_delete_failure=0
qa_snapshot=""
qa_log=""
qa_restore_log=""
qa_stop_attempts=0
qa_stop_success_on_attempt=1
PINGSCOPE_SMOKE_LOG_BACKUP=""
defaults() {
  if [[ "$1" == domains ]]; then command defaults domains; return; fi
  local action="$1" domain="$2"
  shift 2
  if [[ "$domain" == com.hadm.PingScope ]]; then domain="$qa_domain"; fi
  if [[ "$action" == import && "$qa_import_failure" == 1 ]]; then return 1; fi
  if [[ "$action" == delete && $# -gt 0 && "$qa_delete_failure" == 1 ]]; then return 1; fi
  if [[ "$action" == delete && $# == 0 && "$qa_domain_delete_failure" == 1 ]]; then return 1; fi
  command defaults "$action" "$domain" "$@"
}
pkill() {
  [[ "$*" == "-x PingScope" ]] || return 1
  qa_stop_attempts=$((qa_stop_attempts + 1))
}
pgrep() {
  [[ "$*" == "-x PingScope" ]] && ((qa_stop_attempts < qa_stop_success_on_attempt))
}
sleep() { :; }
cleanup() {
  command defaults delete "$qa_domain" >/dev/null 2>&1 || true
  [[ -z "$qa_snapshot" ]] || rm -f "$qa_snapshot"
  [[ -z "$qa_log" ]] || rm -f "$qa_log"
  [[ -z "$qa_restore_log" ]] || rm -f "$qa_restore_log"
  [[ -z "$PINGSCOPE_SMOKE_LOG_BACKUP" ]] || rm -f "$PINGSCOPE_SMOKE_LOG_BACKUP"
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
if defaults read com.hadm.PingScope $'QA key with spaces\nand newline' >/dev/null 2>&1; then
  echo 'FAIL: restore did not remove the QA key with whitespace' >&2
  exit 1
fi
[[ ! -e "$qa_snapshot" ]]

snapshot_pingscope_defaults
qa_snapshot="$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE"
defaults write com.hadm.PingScope original -string changed
qa_import_failure=1
if restore_pingscope_defaults; then
  echo 'FAIL: failed defaults import reported success' >&2
  exit 1
fi
[[ -f "$qa_snapshot" ]]
[[ "$(defaults read com.hadm.PingScope original)" == changed ]]
qa_import_failure=0
defaults write com.hadm.PingScope qaOnly -bool true
qa_delete_failure=1
if restore_pingscope_defaults; then
  echo 'FAIL: failed extra-key deletion reported success' >&2
  exit 1
fi
[[ -f "$qa_snapshot" ]]
qa_delete_failure=0
restore_pingscope_defaults
if defaults read com.hadm.PingScope qaOnly >/dev/null 2>&1; then
  echo 'FAIL: restore retry did not remove the QA-only key' >&2
  exit 1
fi
[[ "$(defaults read com.hadm.PingScope original)" == kept ]]
[[ ! -e "$qa_snapshot" ]]

command defaults delete "$qa_domain"
qa_domain="com.hadm.PingScope.RestoreTest.$(uuidgen)"
PINGSCOPE_DEFAULTS_DOMAIN="$qa_domain"
snapshot_pingscope_defaults
qa_snapshot="$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE"
[[ "$PINGSCOPE_DEFAULTS_SNAPSHOT_OK" == 0 ]]
defaults write com.hadm.PingScope qaOnly -bool true
qa_restore_log="$(mktemp)"
qa_domain_delete_failure=1
if restore_pingscope_defaults 2> "$qa_restore_log"; then
  echo 'FAIL: failed domain deletion reported success' >&2
  exit 1
fi
[[ -f "$qa_snapshot" && "$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE" == "$qa_snapshot" ]] || {
  echo 'FAIL: failed domain deletion discarded the defaults retry state' >&2
  exit 1
}
[[ -s "$qa_restore_log" ]]
[[ "$(defaults read com.hadm.PingScope qaOnly)" == 1 ]]
qa_domain_delete_failure=0
restore_pingscope_defaults
if defaults read com.hadm.PingScope qaOnly >/dev/null 2>&1; then
  echo 'FAIL: retry did not remove the QA defaults' >&2
  exit 1
fi
[[ -z "$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE" ]]
[[ ! -e "$qa_snapshot" ]]

# Deleting an already absent domain is an idempotent success, without warnings.
qa_domain="com.hadm.PingScope.RestoreTest.$(uuidgen)"
PINGSCOPE_DEFAULTS_DOMAIN="$qa_domain"
snapshot_pingscope_defaults
qa_snapshot="$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE"
[[ "$PINGSCOPE_DEFAULTS_SNAPSHOT_OK" == 0 ]]
restore_pingscope_defaults 2> "$qa_restore_log"
[[ ! -s "$qa_restore_log" ]]
[[ -z "$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE" && ! -e "$qa_snapshot" ]]

defaults write com.hadm.PingScope original -string kept
snapshot_pingscope_defaults
qa_snapshot="$PINGSCOPE_DEFAULTS_SNAPSHOT_FILE"
defaults write com.hadm.PingScope original -string changed
qa_log="$(mktemp)"
LOG_PATH="$qa_log"
ROTATED_LOG_PATH="$qa_log.rotated"
PINGSCOPE_SMOKE_LOG_EXISTED=1
PINGSCOPE_SMOKE_ROTATED_LOG_EXISTED=0
PINGSCOPE_SMOKE_ROTATED_LOG_BACKUP=""
printf "rotated" > "$ROTATED_LOG_PATH"
PINGSCOPE_SMOKE_LOG_BACKUP="$(mktemp)"
printf '%s\n' 'smoke log' > "$LOG_PATH"
printf '%s\n' 'saved log' > "$PINGSCOPE_SMOKE_LOG_BACKUP"

# Neither restore may consume its backup while the app is still running.
qa_stop_attempts=0
qa_stop_success_on_attempt=3
if restore_smoke_state; then
  echo 'FAIL: skipped smoke cleanup reported success' >&2
  exit 1
fi
[[ "$(defaults read com.hadm.PingScope original)" == changed ]]
[[ "$(cat "$LOG_PATH")" == 'smoke log' ]]
[[ -f "$qa_snapshot" && -f "$PINGSCOPE_SMOKE_LOG_BACKUP" ]]

# The first shutdown times out, but the second succeeds: restore both states.
qa_stop_attempts=0
qa_stop_success_on_attempt=2
restore_smoke_state
[[ "$(defaults read com.hadm.PingScope original)" == kept ]] || {
  echo 'FAIL: smoke cleanup did not restore defaults after the second stop succeeded' >&2
  exit 1
}
[[ "$(cat "$LOG_PATH")" == 'saved log' ]]
[[ ! -e "$qa_snapshot" && ! -e "$PINGSCOPE_SMOKE_LOG_BACKUP" && ! -e "$ROTATED_LOG_PATH" ]]

# Exercise the actual EXIT trap from each caller without launching apps or
# changing their defaults. Cleanup failure must not hide the original error.
for qa_script in capture-readme-screenshots.sh validate-roadmap.sh validate-app-smoke.sh validate-mac-manual-qa.sh; do
  qa_exit_trap="$(sed -n '/^trap .* EXIT$/p' "$(dirname "${BASH_SOURCE[0]}")/$qa_script")"
  [[ -n "$qa_exit_trap" ]]
  for qa_case in '0 0 0' '0 1 1' '7 0 7' '7 1 7'; do
    read -r qa_original_status qa_cleanup_status qa_expected_status <<< "$qa_case"
    qa_observed_status=0
    (
      restore_pingscope_defaults() { return "$qa_cleanup_status"; }
      restore_smoke_state() { return "$qa_cleanup_status"; }
      cleanup_fullscreen_app() { return "$qa_cleanup_status"; }
      eval "$qa_exit_trap"
      exit "$qa_original_status"
    ) || qa_observed_status=$?
    if [[ "$qa_observed_status" != "$qa_expected_status" ]]; then
      echo "FAIL: $qa_script exited $qa_observed_status; expected $qa_expected_status for cleanup case $qa_case" >&2
      exit 1
    fi
  done
done
printf '%s\n' 'PASS: restore preserves values and failure backups, retries failed domain deletion and delayed shutdown, accepts absent domains, and propagates cleanup failures without hiding prior errors.'

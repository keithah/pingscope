#!/usr/bin/env bash
# Snapshot/restore for the real com.hadm.PingScope defaults domain.
# Manual QA scripts mutate the developer's installed app defaults to set up
# scenarios; without this they permanently reconfigure the real app.

PINGSCOPE_DEFAULTS_DOMAIN=com.hadm.PingScope

# True only when the defaults domain is confirmed absent: `defaults read`
# reports not-found, the domain is not listed, and no plist file exists.
# Any ambiguous read failure returns non-zero so callers can fail closed.
pingscope_domain_confirmed_absent() {
  local domain="$1"
  local read_error
  read_error="$(defaults read "$domain" 2>&1 >/dev/null || true)"
  case "$read_error" in
    *"not found"*|*"does not exist"*) ;;
    *) return 1 ;;
  esac
  local listed_domains
  if ! listed_domains="$(defaults domains 2>/dev/null)"; then
    return 1
  fi
  if printf '%s\n' "$listed_domains" | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -Fx "$domain" >/dev/null; then
    return 1
  fi
  if [[ -e "${HOME}/Library/Preferences/${domain}.plist" ]]; then
    return 1
  fi
  return 0
}

snapshot_pingscope_defaults() {
  local domain="$PINGSCOPE_DEFAULTS_DOMAIN"
  PINGSCOPE_DEFAULTS_SNAPSHOT_FILE="$(mktemp)"
  if defaults read "$domain" >/dev/null 2>&1; then
    # Domain exists: a backup MUST succeed, otherwise abort before any
    # mutation (restore would delete the domain with nothing to import).
    if ! defaults export "$domain" "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" 2>/dev/null; then
      echo "FAIL: could not snapshot ${domain} defaults; aborting before mutation" >&2
      exit 1
    fi
    PINGSCOPE_DEFAULTS_SNAPSHOT_OK=1
  else
    # Only a confirmed-absent domain may be recorded as absent (restore
    # deletes it). A generic read failure on an existing domain must abort
    # before any mutation so the saved settings cannot be destroyed.
    if ! pingscope_domain_confirmed_absent "$domain"; then
      local read_error=""
      read_error="$(defaults read "$domain" 2>&1 >/dev/null || true)"
      echo "FAIL: could not read ${domain} defaults: ${read_error:-unknown error}; aborting before mutation" >&2
      exit 1
    fi
    PINGSCOPE_DEFAULTS_SNAPSHOT_OK=0
  fi
}

stop_pingscope_for_defaults_restore() {
  pkill -x PingScope 2>/dev/null || true
  for _ in {1..30}; do
    if ! pgrep -x PingScope >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

restore_pingscope_defaults() {
  local domain="$PINGSCOPE_DEFAULTS_DOMAIN"
  [[ -n "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE:-}" ]] || return 0
  # Stop first so a pending app write cannot undo the restored defaults.
  if ! stop_pingscope_for_defaults_restore; then
    echo "WARN: PingScope still running; defaults restore skipped; snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
    return 1
  fi
  if [[ "${PINGSCOPE_DEFAULTS_SNAPSHOT_OK:-0}" != "1" ]]; then
    if ! defaults delete "$domain" 2>/dev/null; then
      if ! pingscope_domain_confirmed_absent "$domain"; then
        echo "WARN: could not delete ${domain} defaults created during the run; snapshot marker kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
        return 1
      fi
    fi
    rm -f "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}"
    PINGSCOPE_DEFAULTS_SNAPSHOT_FILE=""
    return 0
  fi
  # Import restores saved values but merges keys. Remove only keys absent
  # from the snapshot after import succeeds, and keep the backup on failure.
  local restored=0
  if defaults import "$domain" "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" 2>/dev/null; then
    local current_snapshot="" extra_keys="" key
    if current_snapshot="$(mktemp)" && extra_keys="$(mktemp)" &&
       defaults export "$domain" "${current_snapshot}" 2>/dev/null &&
       python3 - "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" "${current_snapshot}" > "${extra_keys}" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as stream:
    saved = plistlib.load(stream)
with open(sys.argv[2], "rb") as stream:
    current = plistlib.load(stream)
if not isinstance(saved, dict) or not isinstance(current, dict):
    raise ValueError("defaults snapshots must contain dictionaries")
for key in current.keys() - saved.keys():
    if "\0" in key:
        raise ValueError("defaults key contains a NUL byte")
    sys.stdout.buffer.write(key.encode("utf-8") + b"\0")
PY
    then
      restored=1
      while IFS= read -r -d '' key; do
        if ! defaults delete "$domain" "${key}" 2>/dev/null; then
          restored=0
          break
        fi
      done < "${extra_keys}"
    fi
    rm -f "${current_snapshot}" "${extra_keys}"
  fi
  if [[ "${restored}" == "1" ]]; then
    rm -f "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}"
    PINGSCOPE_DEFAULTS_SNAPSHOT_FILE=""
    return 0
  else
    echo "WARN: defaults restore failed; snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
    return 1
  fi
}

# An EXIT cleanup must fail an otherwise successful run without replacing
# the original error from a failed capture or validation command.
run_pingscope_exit_cleanup() {
  local exit_status=$?
  trap - EXIT
  if ! "$@" && [[ "$exit_status" == 0 ]]; then
    exit_status=1
  fi
  exit "$exit_status"
}

restore_log_file() {
  local target="$1"
  local existed="$2"
  local backup="$3"
  if [[ "${existed}" -eq 1 ]]; then
    if cp "${backup}" "${target}" 2>/dev/null; then
      rm -f "${backup}"
    else
      echo "WARN: debug-log restore failed; backup kept at ${backup}" >&2
      return 1
    fi
  else
    rm -f "${target}" || return 1
  fi
  return 0
}

restore_smoke_state() {
  local restore_failed=0
  # Stop the app before any restore: it can rewrite its preferences until
  # it exits, and its open debug-log handle would overwrite restored entries.
  # Give orderly shutdown a second window before leaving the backups intact.
  if ! stop_pingscope_for_defaults_restore && ! stop_pingscope_for_defaults_restore; then
    echo "WARN: PingScope still running; defaults and log backups kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}, ${PINGSCOPE_SMOKE_LOG_BACKUP}, ${PINGSCOPE_SMOKE_ROTATED_LOG_BACKUP}" >&2
    return 1
  fi
  restore_pingscope_defaults || restore_failed=1
  restore_log_file "$LOG_PATH" "$PINGSCOPE_SMOKE_LOG_EXISTED" "$PINGSCOPE_SMOKE_LOG_BACKUP" || restore_failed=1
  restore_log_file "$ROTATED_LOG_PATH" "$PINGSCOPE_SMOKE_ROTATED_LOG_EXISTED" "$PINGSCOPE_SMOKE_ROTATED_LOG_BACKUP" || restore_failed=1
  return "$restore_failed"
}

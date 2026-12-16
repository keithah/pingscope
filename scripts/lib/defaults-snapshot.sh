#!/usr/bin/env bash
# Snapshot/restore for the real com.hadm.PingScope defaults domain.
# Manual QA scripts mutate the developer's installed app defaults to set up
# scenarios; without this they permanently reconfigure the real app.

snapshot_pingscope_defaults() {
  PINGSCOPE_DEFAULTS_SNAPSHOT_FILE="$(mktemp)"
  if defaults read com.hadm.PingScope >/dev/null 2>&1; then
    # Domain exists: a backup MUST succeed, otherwise abort before any
    # mutation (restore would delete the domain with nothing to import).
    if ! defaults export com.hadm.PingScope "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" 2>/dev/null; then
      echo "FAIL: could not snapshot com.hadm.PingScope defaults; aborting before mutation" >&2
      exit 1
    fi
    PINGSCOPE_DEFAULTS_SNAPSHOT_OK=1
  else
    PINGSCOPE_DEFAULTS_SNAPSHOT_OK=0
  fi
}

restore_pingscope_defaults() {
  [[ -n "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE:-}" ]] || return 0
  if [[ "${PINGSCOPE_DEFAULTS_SNAPSHOT_OK:-0}" != "1" ]]; then
    defaults delete com.hadm.PingScope 2>/dev/null || true
    rm -f "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}"
    PINGSCOPE_DEFAULTS_SNAPSHOT_FILE=""
    return 0
  fi
  # Import first, delete after: only remove the live domain once the
  # snapshot is safely imported, and keep the backup file if import fails.
  local restored=0
  if defaults import com.hadm.PingScope "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" 2>/dev/null; then
    restored=1
  fi
  if [[ "${restored}" == "1" ]]; then
    rm -f "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}"
    PINGSCOPE_DEFAULTS_SNAPSHOT_FILE=""
  else
    echo "WARN: defaults restore failed; snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
  fi
}

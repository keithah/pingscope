#!/usr/bin/env bash
# Snapshot/restore for the real com.hadm.PingScope defaults domain.
# Manual QA scripts mutate the developer's installed app defaults to set up
# scenarios; without this they permanently reconfigure the real app.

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
  if printf '%s\n' "$listed_domains" | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -Fxq "$domain"; then
    return 1
  fi
  if [[ -e "${HOME}/Library/Preferences/${domain}.plist" ]]; then
    return 1
  fi
  return 0
}

snapshot_pingscope_defaults() {
  local domain="${PINGSCOPE_DEFAULTS_DOMAIN:-com.hadm.PingScope}"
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

restore_pingscope_defaults() {
  local domain="${PINGSCOPE_DEFAULTS_DOMAIN:-com.hadm.PingScope}"
  [[ -n "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE:-}" ]] || return 0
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

  local live_export=""
  local live_exists=0
  if defaults read "$domain" >/dev/null 2>&1; then
    live_export="$(mktemp)"
    if ! defaults export "$domain" "${live_export}" 2>/dev/null; then
      echo "WARN: could not read current ${domain} defaults; restore skipped, snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
      rm -f "${live_export}"
      return 1
    fi
    live_exists=1
  elif ! pingscope_domain_confirmed_absent "$domain"; then
    echo "WARN: could not confirm ${domain} defaults absence; restore skipped, snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
    return 1
  fi

  local extra_keys
  extra_keys="$(mktemp)"
  if ! python3 - "${live_export}" "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" "${live_exists}" >"${extra_keys}" <<'PY'
import plistlib
import sys

live_path, snap_path, live_exists = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
def top_level_keys(path, required=False):
    if not path:
        return set()
    try:
        with open(path, "rb") as handle:
            obj = plistlib.load(handle)
    except Exception as error:
        if required:
            print(f"snapshot plist parse failed: {error}", file=sys.stderr)
            sys.exit(1)
        return set()
    return set(obj.keys()) if isinstance(obj, dict) else set()

snapshot_keys = top_level_keys(snap_path, required=True)
live_keys = top_level_keys(live_path) if live_exists else set()
for key in sorted(live_keys - snapshot_keys):
    print(key)
PY
  then
    echo "WARN: could not compare ${domain} defaults with snapshot; restore skipped, snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
    rm -f "${extra_keys}" "${live_export}"
    return 1
  fi

  # Import first: the snapshot values are written into the existing domain so
  # a failed import leaves the live domain in place. Only after a successful
  # import are keys added since the snapshot removed, making the live domain
  # match the snapshot exactly.
  local restored=0
  if defaults import "$domain" "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" 2>/dev/null; then
    restored=1
  fi
  if [[ "${restored}" != "1" ]]; then
    echo "WARN: defaults restore failed; snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
    rm -f "${extra_keys}" "${live_export}"
    return 1
  fi

  local removed_all=1
  local key
  while IFS= read -r key; do
    [[ -n "${key}" ]] || continue
    # Import may already have removed a key absent from the snapshot; deleting
    # an already-absent key is successful cleanup, not a restore failure.
    if defaults read "$domain" "${key}" >/dev/null 2>&1; then
      if ! defaults delete "$domain" "${key}" 2>/dev/null; then
        removed_all=0
      fi
    fi
  done <"${extra_keys}"
  rm -f "${extra_keys}" "${live_export}"
  if [[ "${removed_all}" == "1" ]]; then
    rm -f "${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}"
    PINGSCOPE_DEFAULTS_SNAPSHOT_FILE=""
    return 0
  else
    echo "WARN: some extra defaults keys could not be removed; snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE}" >&2
    return 1
  fi
}


# Stop a running PingScope and wait for it to exit before restoring its
# defaults (a live process can rewrite restored preferences). Returns non-zero
# and warns if the app did not exit in time.
stop_pingscope_and_wait() {
  pkill -x PingScope 2>/dev/null || true
  local attempt
  for attempt in {1..30}; do
    if ! pgrep -x PingScope >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  echo "WARN: PingScope did not exit; defaults restore skipped, snapshot kept at ${PINGSCOPE_DEFAULTS_SNAPSHOT_FILE:-<none>}" >&2
  return 1
}

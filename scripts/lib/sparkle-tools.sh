#!/usr/bin/env bash

# Keep this cutoff on future releases too. Users may skip 0.5.4 entirely.
# Sparkle compares CFBundleVersion, not the marketing version.
SPARKLE_KEY_ACCOUNT="${SPARKLE_KEY_ACCOUNT:-pingscope-ed25519-v2}"
# shellcheck disable=SC2034 # Shared by appcast.sh and validate-sparkle-feed.sh.
SPARKLE_FIRST_BUILD_WITH_CURRENT_KEY=99
# shellcheck disable=SC2034 # Shared by appcast.sh and validate-sparkle-feed.sh.
SPARKLE_DOWNLOAD_PAGE="https://keithah.github.io/pingscope/#download"

find_sparkle_tool() {
  local tool_name="$1"
  local env_name="${2:-SPARKLE_$(printf '%s' "${tool_name}" | tr '[:lower:]' '[:upper:]')}"
  local env_value="${!env_name:-}"
  if [[ -n "${env_value}" ]]; then
    [[ -x "${env_value}" ]] && { printf '%s' "${env_value}"; return 0; }
    echo "${env_name} is set but not executable: ${env_value}" >&2
    return 1
  fi

  local tool
  for tool in \
    ".build/artifacts/sparkle/Sparkle/bin/${tool_name}" \
    ".build/checkouts/Sparkle/bin/${tool_name}" \
    "${PWD}/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/${tool_name}"
  do
    [[ -x "${tool}" ]] && { printf '%s' "${tool}"; return 0; }
  done

  # Fallback discovery must be unambiguous: picking the first hit in
  # filesystem order among several Sparkle copies would make the signing
  # tool nondeterministic on a well-used machine.
  local candidates
  candidates=$(find .build -path "*/SourcePackages/artifacts/sparkle/Sparkle/bin/${tool_name}" -type f -perm -111 -print 2>/dev/null | sort -u || true)
  if [[ -n "${candidates}" ]]; then
    local count
    count=$(printf '%s\n' "${candidates}" | wc -l | tr -d ' ')
    if [[ "${count}" -gt 1 ]]; then
      echo "Multiple ${tool_name} candidates found; set ${env_name} explicitly:" >&2
      printf '%s\n' "${candidates}" >&2
      return 1
    fi
    tool="${candidates}"
    [[ -x "${tool}" ]] && { printf '%s' "${tool}"; return 0; }
  fi

  return 1
}

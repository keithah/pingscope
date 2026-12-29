#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/sparkle-tools.sh
source "${SCRIPT_DIR}/lib/sparkle-tools.sh"

RELEASE_DIR=""
DMG_PATH=""
DOWNLOAD_URL_PREFIX=""
RELEASE_NOTES=""
GENERATE_APPCAST="${SPARKLE_GENERATE_APPCAST:-}"

usage() {
  cat <<'USAGE'
Usage:
  scripts/appcast.sh \
    --release-dir <ignored-dir> \
    --dmg <PingScope.dmg> \
    --download-url-prefix <https-url> \
    [--release-notes <file>] \
    [--key-account <account>] \
    [--generate-appcast <tool>]

Generates a Sparkle appcast for a signed and notarized PingScope DMG. The
Sparkle private EdDSA key must be stored in Keychain; do not pass private keys
on the command line.
USAGE
}

require_value() {
  local option="$1"
  local value="${2-}"
  if [[ -z "${value}" ]]; then
    echo "Invalid appcast option: ${option} requires a value." >&2
    exit 64
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release-dir)
      require_value "$1" "${2-}"; RELEASE_DIR="$2"; shift 2 ;;
    --dmg)
      require_value "$1" "${2-}"; DMG_PATH="$2"; shift 2 ;;
    --download-url-prefix)
      require_value "$1" "${2-}"; DOWNLOAD_URL_PREFIX="$2"; shift 2 ;;
    --release-notes)
      require_value "$1" "${2-}"; RELEASE_NOTES="$2"; shift 2 ;;
    --key-account)
      require_value "$1" "${2-}"; SPARKLE_KEY_ACCOUNT="$2"; shift 2 ;;
    --generate-appcast)
      require_value "$1" "${2-}"; GENERATE_APPCAST="$2"; shift 2 ;;
    --help|-h)
      usage; exit 0 ;;
    *)
      echo "Invalid appcast option: $1" >&2
      usage
      exit 64
      ;;
  esac
done

if [[ -z "${RELEASE_DIR}" || -z "${DMG_PATH}" || -z "${DOWNLOAD_URL_PREFIX}" ]]; then
  echo "Invalid appcast option: --release-dir, --dmg, and --download-url-prefix are required." >&2
  exit 64
fi
if [[ "${DOWNLOAD_URL_PREFIX}" != https://* ]]; then
  echo "Invalid appcast option: --download-url-prefix must use https." >&2
  exit 64
fi
if [[ "${DOWNLOAD_URL_PREFIX}" != */ ]]; then
  DOWNLOAD_URL_PREFIX="${DOWNLOAD_URL_PREFIX}/"
fi
if [[ ! -f "${DMG_PATH}" ]]; then
  echo "Invalid appcast option: DMG file does not exist: ${DMG_PATH}" >&2
  exit 66
fi
if [[ -n "${RELEASE_NOTES}" && ! -f "${RELEASE_NOTES}" ]]; then
  echo "Invalid appcast option: release notes file does not exist: ${RELEASE_NOTES}" >&2
  exit 66
fi

if [[ -n "${GENERATE_APPCAST}" ]]; then
  # Explicitly requested via --generate-appcast (or SPARKLE_GENERATE_APPCAST):
  # honor exactly that binary; bare names follow normal PATH resolution.
  if [[ "${GENERATE_APPCAST}" == */* ]]; then
    TOOL="${GENERATE_APPCAST}"
  else
    # `type -P` resolves only an executable file on PATH, not a shell function.
    TOOL=$(type -P "${GENERATE_APPCAST}" 2>/dev/null || true)
  fi
  if [[ -z "${TOOL}" || ! -x "${TOOL}" ]]; then
    echo "generate_appcast tool was not found or is not executable: ${GENERATE_APPCAST}" >&2
    exit 69
  fi
else
  TOOL=$(find_sparkle_tool generate_appcast SPARKLE_GENERATE_APPCAST) || {
    echo "Sparkle generate_appcast was not found. Resolve Xcode packages or pass --generate-appcast." >&2
    exit 69
  }
fi

mkdir -p "${RELEASE_DIR}"
DMG_NAME=$(basename "${DMG_PATH}")
ditto "${DMG_PATH}" "${RELEASE_DIR}/${DMG_NAME}"

if [[ -n "${RELEASE_NOTES}" ]]; then
  NOTES_EXT="${RELEASE_NOTES##*.}"
  ditto "${RELEASE_NOTES}" "${RELEASE_DIR}/${DMG_NAME%.*}.${NOTES_EXT}"
fi

"${TOOL}" \
  --account "${SPARKLE_KEY_ACCOUNT}" \
  --link "${SPARKLE_DOWNLOAD_PAGE}" \
  --informational-update-versions "<${SPARKLE_FIRST_BUILD_WITH_CURRENT_KEY}" \
  --download-url-prefix "${DOWNLOAD_URL_PREFIX}" \
  "${RELEASE_DIR}"

echo "Sparkle appcast generated: ${RELEASE_DIR}/appcast.xml"

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pingscope-widget-validation.XXXXXX")"
trap 'rm -rf "${TEST_DIR}"' EXIT
ulimit -c 0

PINGSCOPE_VALIDATOR_REAL_SWIFT="$(command -v swift)"
export PINGSCOPE_VALIDATOR_REAL_SWIFT
export PINGSCOPE_VALIDATOR_MODULE_CACHE="${TEST_DIR}/module-cache"
export PINGSCOPE_VALIDATOR_DEFAULTS_STUB="${TEST_DIR}/FixtureDefaults.swift"
export PING_SCOPE_APP_GROUP="test.pingscope.widget-validation"
APP_PATH="${TEST_DIR}/PingScope.app"
export PING_SCOPE_WIDGET_PATH="${APP_PATH}/Contents/PlugIns/Widget.appex"
mkdir -p "${TEST_DIR}/bin" "${TEST_DIR}/payloads" "${APP_PATH}/Contents/PlugIns/Widget.appex/Contents"
cat > "${APP_PATH}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict/></plist>
PLIST
cat > "${APP_PATH}/Contents/PlugIns/Widget.appex/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>NSExtension</key><dict>
<key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string>
</dict></dict></plist>
PLIST

# Exercise the actual script and decoder, replacing only bundle signing and
# defaults I/O. No process opens the user's real preferences domains.
cat > "${TEST_DIR}/bin/codesign" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${PING_SCOPE_APP_GROUP}" 'com.apple.security.app-sandbox'
SH
cat > "${PINGSCOPE_VALIDATOR_DEFAULTS_STUB}" <<'SWIFT'
import Foundation
struct UserDefaults {
    init?(suiteName: String) {
        guard suiteName == ProcessInfo.processInfo.environment["PING_SCOPE_APP_GROUP"] else { return nil }
    }
    func data(forKey key: String) -> Data? {
        let directory = ProcessInfo.processInfo.environment["PINGSCOPE_VALIDATOR_FIXTURE_DIR"]!
        return try? Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent(key))
    }
}
SWIFT
cat > "${TEST_DIR}/bin/swift" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ $# == 2 && "$1" == -e ]]; then
  {
    cat "${PINGSCOPE_VALIDATOR_DEFAULTS_STUB}"
    printf '\n%s\n' "$2"
  } | "${PINGSCOPE_VALIDATOR_REAL_SWIFT}" -module-cache-path "${PINGSCOPE_VALIDATOR_MODULE_CACHE}" -
elif [[ $# == 3 && "$1" == -package-name && "$2" == PingScope && "$3" == - ]]; then
  {
    cat "${PINGSCOPE_VALIDATOR_DEFAULTS_STUB}"
    cat
  } | "${PINGSCOPE_VALIDATOR_REAL_SWIFT}" -module-cache-path "${PINGSCOPE_VALIDATOR_MODULE_CACHE}" "$@"
else
  echo 'FAIL: unexpected Swift invocation in validator fixture' >&2
  exit 1
fi
SH
chmod +x "${TEST_DIR}/bin/codesign" "${TEST_DIR}/bin/swift"

printf '%s\n' 'not JSON' > "${TEST_DIR}/payloads/corrupt"
printf '%s\n' '{}' > "${TEST_DIR}/payloads/missing-hosts"
printf '%s\n' '{"hosts":[{"id":"invalid"}]}' > "${TEST_DIR}/payloads/invalid-hosts"
printf '%s\n' '{"hosts":[]}' > "${TEST_DIR}/payloads/empty-primary"
printf '%s\n' '{"hosts":[{"id":"72F67D2F-81E8-4C7D-93DB-8797AA3C9657","displayName":"Fixture"}],"generatedAt":"2026-12-19T12:00:00Z"}' > "${TEST_DIR}/payloads/primary"
printf '%s\n' '{"version":999,"hosts":[{"id":"invalid"},{"id":"72F67D2F-81E8-4C7D-93DB-8797AA3C9657","displayName":42}],"health":"invalid","networkStatus":"future-status"}' > "${TEST_DIR}/payloads/tolerant-primary"
printf '%s\n' '{"version":1,"results":[],"hosts":[],"lastUpdate":"2026-12-19T12:00:00Z"}' > "${TEST_DIR}/payloads/legacy"
printf '%s\n' '{"version":1,"results":[],"hosts":[],"lastUpdate":0}' > "${TEST_DIR}/payloads/invalid-legacy-date"

failures=0
run_case() {
  local name="$1" expected="$2" primary="$3" legacy="$4"
  local directory="${TEST_DIR}/${name}" observed
  mkdir -p "${directory}"
  if [[ "${primary}" != absent ]]; then cp "${TEST_DIR}/payloads/${primary}" "${directory}/PingScopeWidgetSnapshot"; fi
  if [[ "${legacy}" != absent ]]; then cp "${TEST_DIR}/payloads/${legacy}" "${directory}/widgetData"; fi
  if PATH="${TEST_DIR}/bin:${PATH}" PINGSCOPE_VALIDATOR_FIXTURE_DIR="${directory}" \
      bash "${ROOT_DIR}/scripts/validate-widget-bundle.sh" "${APP_PATH}" > "${directory}/output.log" 2>&1; then
    observed=pass
  else
    observed=fail
  fi
  if [[ "${observed}" != "${expected}" ]]; then
    echo "FAIL: ${name}: expected ${expected}, observed ${observed}" >&2
    cat "${directory}/output.log" >&2
    failures=$((failures + 1))
  elif [[ "${expected}" == fail ]] && ! grep -q '^FAIL: neither PingScopeWidgetSnapshot nor legacy widgetData can be decoded' "${directory}/output.log"; then
    echo "FAIL: ${name}: validator failed before checking the fixture payloads" >&2
    cat "${directory}/output.log" >&2
    failures=$((failures + 1))
  elif [[ "${expected}" == pass ]] && ! grep -q '^PASS: widget bundle validation passed' "${directory}/output.log"; then
    echo "FAIL: ${name}: successful validator omitted PASS" >&2
    failures=$((failures + 1))
  else
    echo "PASS: ${name} (${expected})"
  fi
}

run_case corrupt-primary-without-fallback fail corrupt absent
run_case corrupt-primary-and-fallback fail corrupt corrupt
run_case missing-primary-and-corrupt-fallback fail absent corrupt
run_case missing-host-list fail missing-hosts absent
run_case wholly-invalid-host-list fail invalid-hosts absent
run_case no-payloads fail absent absent
run_case valid-primary pass primary absent
run_case valid-empty-primary pass empty-primary absent
run_case tolerant-primary pass tolerant-primary absent
run_case valid-primary-corrupt-fallback pass primary corrupt
run_case missing-primary-valid-fallback pass absent legacy
run_case corrupt-primary-valid-fallback pass corrupt legacy
run_case invalid-hosts-valid-fallback pass invalid-hosts legacy
run_case invalid-fallback-date fail absent invalid-legacy-date

[[ "${failures}" == 0 ]] || exit 1
echo 'PASS: widget bundle payload validation tests passed (14 isolated cases)'

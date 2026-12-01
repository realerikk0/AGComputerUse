#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DAEMON_SRC_DIR="${REPO_ROOT}/daemon-swift"

RUNTIME_DIR="${AG_CU_RUNTIME_DIR:-$HOME/Library/Application Support/AGComputerUse}"
APP_BUNDLE="${RUNTIME_DIR}/AGComputerUseDaemon.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

INFO_PLIST_SRC="${DAEMON_SRC_DIR}/Resources/Info.plist"
ENTITLEMENTS_SRC="${DAEMON_SRC_DIR}/Resources/AGComputerUseDaemon.entitlements"

echo "==> [1/4] Building AGComputerUseDaemon (Swift 6 release, warnings-as-errors)..."
cd "${DAEMON_SRC_DIR}"
swift build -c release -Xswiftc -warnings-as-errors
BIN_PATH="$(swift build -c release --show-bin-path)/AGComputerUseDaemon"

if [[ ! -x "${BIN_PATH}" ]]; then
  echo "ERROR: Built binary not found at ${BIN_PATH}" >&2
  exit 1
fi

echo "==> [2/4] Staging AGComputerUseDaemon.app into ${APP_BUNDLE}..."
mkdir -p "${RUNTIME_DIR}"
chmod 700 "${RUNTIME_DIR}"

# Stop any running daemon cleanly before replacing the bundle binary so codesign/LaunchServices stay consistent
if pgrep -x "AGComputerUseDaemon" >/dev/null 2>&1; then
  echo "    Stopping existing AGComputerUseDaemon process before bundle update..."
  pkill -TERM -x "AGComputerUseDaemon" || true
  for _ in {1..20}; do
    pgrep -x "AGComputerUseDaemon" >/dev/null 2>&1 || break
    sleep 0.1
  done
fi

# Capture any previously used signing identity on the existing bundle BEFORE replacing it,
# so rebuilds on machines with multiple Keychain certificates keep macOS TCC grants intact.
PREVIOUS_IDENTITY=""
if [[ -z "${CODESIGN_IDENTITY:-}" && -d "${APP_BUNDLE}" ]]; then
  PREVIOUS_IDENTITY="$(codesign -dvv "${APP_BUNDLE}" 2>&1 | sed -n 's/^Authority=\(.*\)$/\1/p' | head -n 1 || true)"
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${INFO_PLIST_SRC}" "${CONTENTS_DIR}/Info.plist"
cp "${BIN_PATH}" "${MACOS_DIR}/AGComputerUseDaemon"
chmod 755 "${MACOS_DIR}/AGComputerUseDaemon"
printf "APPL????" > "${CONTENTS_DIR}/PkgInfo"

echo "==> [3/4] Resolving code-signing identity for stable macOS TCC permissions..."
resolve_signing_identity() {
  if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    echo "${CODESIGN_IDENTITY}"
    return 0
  fi

  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  # 0. Preserve existing bundle's signing identity if still valid in Keychain
  if [[ -n "${PREVIOUS_IDENTITY}" ]] && grep -Fq "\"${PREVIOUS_IDENTITY}\"" <<<"${identities}"; then
    echo "${PREVIOUS_IDENTITY}"
    return 0
  fi

  # 1. Any valid Developer ID Application identity
  local dev_id
  dev_id="$(sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' <<<"${identities}" | head -n 1)"
  if [[ -n "${dev_id}" ]]; then
    echo "${dev_id}"
    return 0
  fi

  # 2. Any valid Apple Development identity
  local apple_dev
  apple_dev="$(sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' <<<"${identities}" | head -n 1)"
  if [[ -n "${apple_dev}" ]]; then
    echo "${apple_dev}"
    return 0
  fi

  # 3. Local self-signed certificate if created by user
  if grep -Fq '"AGComputerUse Local Signing"' <<<"${identities}"; then
    echo "AGComputerUse Local Signing"
    return 0
  fi

  # 4. Ad-hoc fallback
  echo "-"
}

SELECTED_IDENTITY="$(resolve_signing_identity)"
if [[ "${SELECTED_IDENTITY}" == "-" ]]; then
  echo "WARNING: No Developer ID or Apple Development certificate found in Keychain."
  echo "         Falling back to ad-hoc signing ('-'). Note that ad-hoc rebuilds may require"
  echo "         re-toggling Accessibility / Screen Recording in macOS System Settings."
  echo "         Tip: Set CODESIGN_IDENTITY='Apple Development: ...' or create a self-signed cert in Keychain Access."
  codesign --force \
    --entitlements "${ENTITLEMENTS_SRC}" \
    -r='designated => identifier "com.agcomputeruse.daemon"' \
    --sign "-" \
    "${APP_BUNDLE}"
else
  echo "    Signing with identity: ${SELECTED_IDENTITY}"
  codesign --force \
    --options runtime \
    --timestamp=none \
    --entitlements "${ENTITLEMENTS_SRC}" \
    --sign "${SELECTED_IDENTITY}" \
    "${APP_BUNDLE}"
fi

echo "==> [4/4] Verifying signed .app bundle & Designated Requirement..."
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"
codesign -d -r- "${APP_BUNDLE}" 2>&1

# Register updated bundle metadata with LaunchServices without launching it
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "${LSREGISTER}" ]]; then
  "${LSREGISTER}" -f "${APP_BUNDLE}" >/dev/null 2>&1 || true
fi

echo "==> Successfully built and signed: ${APP_BUNDLE}"

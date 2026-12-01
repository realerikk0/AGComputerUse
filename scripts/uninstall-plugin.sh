#!/usr/bin/env bash
set -euo pipefail

PLUGINS_DEST="${HOME}/.gemini/config/plugins/ag-computer-use"
RUNTIME_DIR="${AG_CU_RUNTIME_DIR:-${HOME}/Library/Application Support/AGComputerUse}"
CACHE_DIR="${AG_CU_SCREENSHOT_DIR:-${HOME}/Library/Caches/AGComputerUse}"
POLICY_PATH="${AG_CU_POLICY_PATH:-${HOME}/.gemini/config/ag-computer-use-policy.json}"

PURGE_POLICY=0
PURGE_DAEMON=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --purge-policy)
      PURGE_POLICY=1
      shift
      ;;
    --purge-daemon)
      PURGE_DAEMON=1
      shift
      ;;
    --purge-all)
      PURGE_POLICY=1
      PURGE_DAEMON=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/uninstall-plugin.sh [--purge-daemon] [--purge-policy] [--purge-all]

Removes the installed Antigravity plugin and temporary runtime socket/cache files.
By default preserves AGComputerUseDaemon.app (for TCC persistence) and user policy JSON.
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

echo "==> Stopping AGComputerUseDaemon if running..."
if pgrep -x "AGComputerUseDaemon" >/dev/null 2>&1; then
  pkill -TERM -x "AGComputerUseDaemon" 2>/dev/null || true
  for _ in {1..20}; do
    pgrep -x "AGComputerUseDaemon" >/dev/null 2>&1 || break
    sleep 0.1
  done
  if pgrep -x "AGComputerUseDaemon" >/dev/null 2>&1; then
    pkill -KILL -x "AGComputerUseDaemon" 2>/dev/null || true
    sleep 0.1
  fi
fi

if [[ -L "${PLUGINS_DEST}" || -e "${PLUGINS_DEST}" ]]; then
  echo "==> Removing plugin at ${PLUGINS_DEST}..."
  rm -rf "${PLUGINS_DEST}"
fi

if [[ -d "${CACHE_DIR}" ]]; then
  echo "==> Cleaning screenshot cache ${CACHE_DIR}..."
  rm -rf "${CACHE_DIR}"
fi

rm -f "${RUNTIME_DIR}/daemon.sock" "${RUNTIME_DIR}/daemon.lock" "${RUNTIME_DIR}/spawn.lock"

if [[ "${PURGE_DAEMON}" -eq 1 && -d "${RUNTIME_DIR}/AGComputerUseDaemon.app" ]]; then
  echo "==> Removing daemon bundle ${RUNTIME_DIR}/AGComputerUseDaemon.app..."
  rm -rf "${RUNTIME_DIR}/AGComputerUseDaemon.app"
else
  echo "==> Preserved daemon bundle at ${RUNTIME_DIR}/AGComputerUseDaemon.app (pass --purge-daemon to delete)."
fi

if [[ "${PURGE_POLICY}" -eq 1 && -f "${POLICY_PATH}" ]]; then
  echo "==> Removing policy file ${POLICY_PATH}..."
  rm -f "${POLICY_PATH}"
else
  echo "==> Preserved user policy at ${POLICY_PATH} (pass --purge-policy to delete)."
fi

echo "==> Uninstall complete. Restart Antigravity to refresh plugin list."

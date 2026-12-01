#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_SRC="${REPO_ROOT}/antigravity-plugin"
MCP_ENTRY="${REPO_ROOT}/mcp-server/dist/index.js"

PLUGINS_ROOT="${HOME}/.gemini/config/plugins"
PLUGIN_DEST="${PLUGINS_ROOT}/ag-computer-use"
POLICY_PATH="${AG_CU_POLICY_PATH:-${HOME}/.gemini/config/ag-computer-use-policy.json}"
RUNTIME_DIR="${AG_CU_RUNTIME_DIR:-${HOME}/Library/Application Support/AGComputerUse}"

INSTALL_MODE="symlink"
SKIP_BUILD=0
SCREENSHOT_MODE="${AG_CU_SCREENSHOT_MODE:-file}"

usage() {
  cat <<'EOF'
Usage: scripts/install-plugin.sh [options]

Idempotently builds (unless --skip-build), installs antigravity-plugin/ into
~/.gemini/config/plugins/ag-computer-use, renders Electron-safe mcp_config.json and
hooks.json ONLY into the installed plugin directory (keeping the git working tree clean),
and seeds ~/.gemini/config/ag-computer-use-policy.json if missing.

Options:
  --copy                      Copy static plugin files instead of symlinking them
  --skip-build                Skip rebuilding Swift daemon and TypeScript MCP server
  --screenshot-mode <mode>    Default AG_CU_SCREENSHOT_MODE ('file' | 'inline' | 'none'; default: file)
  -h, --help                  Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --copy)
      INSTALL_MODE="copy"
      shift
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --screenshot-mode)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --screenshot-mode requires a value ('file', 'inline', or 'none')." >&2
        exit 1
      fi
      SCREENSHOT_MODE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "${SCREENSHOT_MODE}" in
  file|inline|none) ;;
  *)
    echo "ERROR: Invalid --screenshot-mode '${SCREENSHOT_MODE}' (expected file, inline, or none)." >&2
    exit 1
    ;;
esac

# 1. Resolve absolute Node.js >= 22 path (Electron does not load .zshrc)
NODE_BIN="$(command -v node || true)"
if [[ -z "${NODE_BIN}" || ! -x "${NODE_BIN}" ]]; then
  echo "ERROR: Could not locate 'node' executable in PATH." >&2
  exit 1
fi
NODE_MAJOR="$("${NODE_BIN}" -p 'Number(process.versions.node.split(".")[0])')"
if [[ "${NODE_MAJOR}" -lt 22 ]]; then
  echo "ERROR: Node.js >= 22 required; found $("${NODE_BIN}" -v) at ${NODE_BIN}." >&2
  exit 1
fi
NODE_DIR="$(dirname "${NODE_BIN}")"
EXPLICIT_PATH="${NODE_DIR}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

echo "==> [1/5] Resolved Node.js binary: ${NODE_BIN} ($("${NODE_BIN}" -v))"

# 2. Build daemon + MCP server unless skipped
if [[ "${SKIP_BUILD}" -eq 0 ]]; then
  echo "==> [2/5] Building native daemon (.app) and TypeScript MCP server..."
  "${SCRIPT_DIR}/build-daemon-app.sh"
  "${SCRIPT_DIR}/build-mcp.sh"
else
  echo "==> [2/5] Skipping builds (--skip-build)."
fi

if [[ ! -f "${MCP_ENTRY}" ]]; then
  echo "ERROR: Compiled MCP entrypoint missing at ${MCP_ENTRY}. Run without --skip-build." >&2
  exit 1
fi

# 3. Install static plugin files into ~/.gemini/config/plugins/ag-computer-use (real directory)
echo "==> [3/5] Installing plugin (${INSTALL_MODE} mode) -> ${PLUGIN_DEST}..."
chmod +x "${PLUGIN_SRC}/scripts/pre-tool-guard.mjs"
mkdir -p "${PLUGINS_ROOT}"

# Clean up legacy whole-directory symlink or stale copy so rendered configs live only in PLUGIN_DEST
if [[ -L "${PLUGIN_DEST}" ]]; then
  rm -f "${PLUGIN_DEST}"
elif [[ -d "${PLUGIN_DEST}" && "${INSTALL_MODE}" == "copy" ]]; then
  rm -rf "${PLUGIN_DEST}"
fi
mkdir -p "${PLUGIN_DEST}"

STATIC_ITEMS=(
  "plugin.json"
  "README.md"
  "assets"
  "rules"
  "skills"
  "scripts"
)

for item in "${STATIC_ITEMS[@]}"; do
  src_item="${PLUGIN_SRC}/${item}"
  dst_item="${PLUGIN_DEST}/${item}"
  if [[ ! -e "${src_item}" ]]; then
    echo "ERROR: Missing expected plugin asset: ${src_item}" >&2
    exit 1
  fi

  if [[ "${INSTALL_MODE}" == "symlink" ]]; then
    if [[ -L "${dst_item}" ]]; then
      if [[ "$(readlink "${dst_item}")" != "${src_item}" ]]; then
        rm -f "${dst_item}"
        ln -s "${src_item}" "${dst_item}"
      fi
    elif [[ -e "${dst_item}" ]]; then
      rm -rf "${dst_item}"
      ln -s "${src_item}" "${dst_item}"
    else
      ln -s "${src_item}" "${dst_item}"
    fi
  else
    rm -rf "${dst_item}"
    cp -R "${src_item}" "${dst_item}"
  fi
done

if [[ "${INSTALL_MODE}" == "copy" ]]; then
  chmod +x "${PLUGIN_DEST}/scripts/pre-tool-guard.mjs"
fi

# 4. Render Electron-safe mcp_config.json & hooks.json ONLY into PLUGIN_DEST (never mutating repo)
echo "==> [4/5] Rendering Electron-safe mcp_config.json and hooks.json into ${PLUGIN_DEST}..."
"${NODE_BIN}" -e '
const fs = require("node:fs");
const [pluginDest, nodeBin, mcpEntry, explicitPath, runtimeDir, policyPath, screenshotMode] = process.argv.slice(1);

function shQuote(val) {
  return "\x27" + String(val).replace(/\x27/g, "\x27\\\x27\x27") + "\x27";
}

const mcpConfig = {
  mcpServers: {
    "ag-computer-use": {
      command: nodeBin,
      args: [mcpEntry],
      env: {
        PATH: explicitPath,
        AG_CU_RUNTIME_DIR: runtimeDir,
        AG_CU_POLICY_PATH: policyPath,
        AG_CU_SCREENSHOT_MODE: screenshotMode,
      },
    },
  },
};
fs.writeFileSync(
  `${pluginDest}/mcp_config.json`,
  JSON.stringify(mcpConfig, null, 2) + "\n",
  "utf8"
);

const hookCommand =
  `AG_CU_RUNTIME_DIR=${shQuote(runtimeDir)} ` +
  `AG_CU_POLICY_PATH=${shQuote(policyPath)} ` +
  `${shQuote(nodeBin)} ./scripts/pre-tool-guard.mjs`;

const hooksConfig = {
  "ag-computer-use-policy-guard": {
    enabled: true,
    PreToolUse: [
      {
        matcher: "mcp_.*ag[-_]computer[-_]use_.*|call_mcp_tool",
        hooks: [
          {
            type: "command",
            command: hookCommand,
            timeout: 5,
          },
        ],
      },
    ],
  },
};
fs.writeFileSync(
  `${pluginDest}/hooks.json`,
  JSON.stringify(hooksConfig, null, 2) + "\n",
  "utf8"
);
' "${PLUGIN_DEST}" "${NODE_BIN}" "${MCP_ENTRY}" "${EXPLICIT_PATH}" "${RUNTIME_DIR}" "${POLICY_PATH}" "${SCREENSHOT_MODE}"

# 5. Idempotently seed ~/.gemini/config/ag-computer-use-policy.json (0600) if missing
echo "==> [5/5] Checking security policy file at ${POLICY_PATH}..."
mkdir -p "$(dirname "${POLICY_PATH}")"
if [[ ! -f "${POLICY_PATH}" ]]; then
  cat > "${POLICY_PATH}" <<'EOF'
{
  "version": 1,
  "default_tier": "ask",
  "require_ask_for_foreground": true,
  "rules": {
    "deny": [
      "com.google.antigravity*",
      "com.1password.*",
      "com.agilebits.onepassword*",
      "com.bitwarden.desktop",
      "com.dashlane.*",
      "org.keepassxc.keepassxc",
      "com.apple.Passbook",
      "com.apple.Finance"
    ],
    "view_only": [
      "com.apple.Safari",
      "com.google.Chrome",
      "com.google.Chrome.canary",
      "company.thebrowser.Browser",
      "org.mozilla.firefox",
      "com.brave.Browser",
      "com.microsoft.edgemac"
    ],
    "ask": [
      "com.apple.Terminal",
      "com.googlecode.iterm2",
      "dev.warp.Warp-Stable",
      "net.kovidgoyal.kitty",
      "com.mitchellh.ghostty",
      "com.microsoft.VSCode",
      "com.todesktop.230313mzl4w4u92",
      "com.apple.dt.Xcode",
      "com.tinyspeck.slackmacgap",
      "com.apple.mail"
    ],
    "allow": [
      "com.apple.Notes",
      "com.apple.calculator",
      "com.apple.TextEdit",
      "com.apple.Preview",
      "com.apple.iCal",
      "com.apple.reminders"
    ]
  }
}
EOF
  chmod 600 "${POLICY_PATH}"
  echo "    Seeded default policy file (mode 0600): ${POLICY_PATH}"
else
  echo "    Preserving existing policy file: ${POLICY_PATH}"
fi

# Validate installed JSON manifests
"${NODE_BIN}" -e '
const fs = require("node:fs");
for (const f of process.argv.slice(1)) {
  JSON.parse(fs.readFileSync(f, "utf8"));
}
' "${PLUGIN_DEST}/plugin.json" "${PLUGIN_DEST}/mcp_config.json" "${PLUGIN_DEST}/hooks.json" "${POLICY_PATH}"

echo ""
echo "==> AGComputerUse plugin installed cleanly at: ${PLUGIN_DEST}"
echo "    - Opt-in default : disabled=true in plugin.json"
echo "    - Policy file    : ${POLICY_PATH}"
echo "    - Daemon bundle  : ${RUNTIME_DIR}/AGComputerUseDaemon.app"
echo ""
echo "Next steps:"
echo "  1. Restart Google Antigravity so it discovers the new plugin directory."
echo "  2. Open Antigravity Plugins settings and toggle 'AG Computer Use' ON when ready."

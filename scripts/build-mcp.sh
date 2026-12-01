#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
MCP_DIR="${REPO_ROOT}/mcp-server"

echo "==> Building @agcomputeruse/mcp-server (Node $(node -v))..."
cd "${MCP_DIR}"
if [[ ! -d "node_modules" ]]; then
  npm install
fi
npm run build
chmod +x "${MCP_DIR}/dist/index.js" "${MCP_DIR}/dist/policyCli.js"
echo "==> Successfully built MCP server into ${MCP_DIR}/dist"

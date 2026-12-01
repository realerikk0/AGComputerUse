# AGComputerUse Plugin for Google Antigravity

Background, non-intrusive macOS Computer Use stack for Google Antigravity.

## What's Included
- **Stdio MCP Server (`ag-computer-use`):** Exposes 9 focused tools (`health_check`, `list_windows`, `get_window_state`, `act_element`, `bg_click`, `bg_type`, `bg_key`, `bg_scroll`, `manage_window`) talking to singleton `AGComputerUseDaemon.app` over `~/Library/Application Support/AGComputerUse/daemon.sock`.
- **PreToolUse Security Guard (`hooks.json` + `scripts/pre-tool-guard.mjs`):** Enforces `~/.gemini/config/ag-computer-use-policy.json` (`deny`, `view_only`, `ask`, `allow`) before tool execution for both eager and lazy `call_mcp_tool` invocations.
- **Rules (`rules/AGENTS.md`) & Operational Playbook (`skills/ag-computer-use/SKILL.md`):** Guides AX-first perception, coordinate-space discipline, and subagent context isolation.

## Default Opt-In State
This plugin ships with `"disabled": true` in `plugin.json`. After running `scripts/install-plugin.sh` and restarting Antigravity, enable **`AG Computer Use`** from the Antigravity **Plugins** settings page.

## macOS Permissions (TCC)
`AGComputerUseDaemon.app` (`~/Library/Application Support/AGComputerUse/AGComputerUseDaemon.app`) is automatically signed using your Keychain's Developer ID, Apple Development, or self-signed `AGComputerUse Local Signing` certificate (configurable via `CODESIGN_IDENTITY`, with an ad-hoc fallback). Using a stable signing identity lets TCC grants survive rebuilds:
1. **System Settings → Privacy & Security → Accessibility** → Toggle **AGComputerUseDaemon** ON.
2. **System Settings → Privacy & Security → Screen & System Audio Recording** → Toggle **AGComputerUseDaemon** ON (Quit & Reopen when prompted).

## Security Policy & Emergency Stop
- Edit `~/.gemini/config/ag-computer-use-policy.json` to move apps between `deny`, `view_only`, `ask`, and `allow`.
- Use the **`AG·CU`** Menu Bar icon at any time to **Pause All Automation** or **Terminate Daemon Now**.

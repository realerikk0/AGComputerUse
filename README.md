# AGComputerUse

[![Platform: macOS 15+](https://img.shields.io/badge/platform-macOS%2015%2B-000000?logo=apple)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Node.js 22+](https://img.shields.io/badge/Node.js-22%2B-339933?logo=node.js&logoColor=white)](https://nodejs.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)

**English** | [简体中文](./README.zh-CN.md)

**Background, non-intrusive macOS Computer Use plugin for Google Antigravity.**

AGComputerUse lets Antigravity agents inspect and operate macOS desktop apps **in the background** — without stealing your keyboard focus, bringing occluded windows to the front, or moving your mouse cursor — so you can keep working while the agent handles desktop tasks safely under your control.

---

## Features

- **Hands-Off Background Automation:** Inspect, click, type, press shortcuts, scroll, and manage macOS windows behind the scenes without interrupting your active window or hijacking your mouse cursor.
- **Fast & Token-Efficient Inspection:** Understands window UI structure directly without relying on constant screenshots, and captures clean single-window snapshots only when visual grounding is actually needed — keeping conversations lean and battery/CPU usage low.
- **Broad App, Text & Multi-Monitor Support:** Works across native macOS apps, Electron/Chromium desktop apps, and browsers, with full Unicode/CJK typing, layout-aware shortcuts, and accurate multi-monitor Retina coordinate handling.
- **Safe Foreground Fallback (Only With Your Approval):** Starts with completely non-intrusive background interactions; if an app genuinely requires foreground focus, it asks for explicit confirmation first, performs the step briefly, and immediately restores your previous app and cursor position.
- **Built-In App Safety Guardrails:** Ships with practical per-app permission tiers (`deny`, `view_only`, `ask`, `allow`) — system security dialogs, Touch ID prompts, and password managers are strictly protected, browsers default to read-only, terminals/IDEs prompt before writing, and everyday productivity apps work smoothly out of the box.
- **Live Menu Bar Visibility & Kill Switch:** A lightweight **`AG·CU`** Menu Bar icon shows when automation is active, checks macOS permission status at a glance, and lets you **Pause All Automation** or **Terminate Daemon Now** at any instant.
- **Opt-In by Default & Hassle-Free Setup:** Ships turned off until you explicitly enable it in Antigravity, with guided macOS permission setup, hot-reloading security rules, and clean one-command installation and removal.

---

## Architecture

```text
Google Antigravity
 ├── PreToolUse Hook (hooks.json -> scripts/pre-tool-guard.mjs)
 │     └── Enforces policy & records short-lived gate ticket on daemon.sock
 ├── Rules & Skill (rules/AGENTS.md, skills/ag-computer-use/SKILL.md)
 └── Stdio MCP Server (mcp-server/dist/index.js — Node.js 22+ / TypeScript)
       │  JSON-RPC 2.0 over AF_UNIX (0600, same-UID)
       ▼
 AGComputerUseDaemon.app (Swift 6 LSUIElement Singleton + Menu Bar AG·CU)
  ├── Perception : WindowRegistry · AXTreeExtractor · SnapshotStore · WindowCapturer
  ├── Execution  : Tier1AXExecutor · Tier2BackgroundInput · Tier3ForegroundInput · WindowManager
  └── Security   : PolicyEngine · PeerVerifier (KERN_PROCARGS2) · ApprovalAlertPresenter
```

---

## Prerequisites

- **macOS 15.0+** (Apple Silicon or Intel)
- **Xcode Command Line Tools** with **Swift 6.0+** (`swift --version`)
- **Node.js >= 22.0.0** (`node -v`)
- **Google Antigravity**

---

## Quick Start

### 1. Clone, Build & Install

```bash
git clone https://github.com/realerikk0/AGComputerUse.git
cd AGComputerUse
make install
```

What `make install` (`./scripts/install-plugin.sh`) does:
1. Builds and code-signs `AGComputerUseDaemon.app` into `~/Library/Application Support/AGComputerUse/AGComputerUseDaemon.app`.
2. Installs dependencies and compiles `mcp-server/` into `mcp-server/dist/`.
3. Installs the plugin into `~/.gemini/config/plugins/ag-computer-use` (use `make install-copy` to copy static files instead of symlinking) and renders Electron-safe `mcp_config.json` and `hooks.json` **only inside the installed plugin directory**.
4. Seeds `~/.gemini/config/ag-computer-use-policy.json` (mode `0600`) if it does not already exist.

> **Tip:** To customize the default screenshot delivery mode (`file`, `inline`, or `none`), pass `--screenshot-mode`:
> ```bash
> ./scripts/install-plugin.sh --screenshot-mode none
> ```

### 2. Enable the Plugin in Antigravity

1. Restart **Google Antigravity** so it discovers `~/.gemini/config/plugins/ag-computer-use`.
2. Open **Settings → Plugins** and toggle **AG Computer Use** ON (the plugin ships with `"disabled": true` for explicit opt-in).

### 3. Grant macOS TCC Permissions

Run `health_check` from Antigravity (or click the **`AG·CU`** Menu Bar icon) to open macOS System Settings and grant:

1. **System Settings → Privacy & Security → Accessibility** → Toggle **AGComputerUseDaemon** ON.
2. **System Settings → Privacy & Security → Screen & System Audio Recording** → Toggle **AGComputerUseDaemon** ON (only needed for `screenshot_mode: "file"` or `"inline"`; AX-only `"none"` mode works without Screen Recording).

---

## Code Signing & TCC Persistence

macOS binds Accessibility and Screen Recording permissions to the app bundle's code-signing identity. [`scripts/build-daemon-app.sh`](./scripts/build-daemon-app.sh) automatically selects the best available signing identity in this order:

1. Explicit `CODESIGN_IDENTITY` environment variable (if set)
2. Existing valid signing identity on the currently installed `AGComputerUseDaemon.app` (preserves TCC grants across rebuilds on multi-certificate machines)
3. Any valid `Developer ID Application: ...` certificate in your Keychain
4. Any valid `Apple Development: ...` certificate in your Keychain
5. A local self-signed certificate named `AGComputerUse Local Signing`
6. Ad-hoc signing (`-`) fallback

> **No Apple Developer account?** Ad-hoc signing works immediately, though macOS may ask you to re-toggle TCC permissions after rebuilding the daemon. To persist permissions across rebuilds without a paid Apple Developer account, create a self-signed Code Signing certificate named **`AGComputerUse Local Signing`** in **Keychain Access → Certificate Assistant → Create a Certificate** and re-run `make build-daemon`.

---

## Security Policy (`~/.gemini/config/ag-computer-use-policy.json`)

Precedence order: **Hardcoded System Floor** > `deny` > `view_only` > `ask` > `allow` > `default_tier` (`ask`).

| Tier | Read (`get_window_state`) | Write (`act_element`, `bg_*`, `manage_window`) | Default Examples |
| :--- | :---: | :---: | :--- |
| **`deny`** | Blocked (no AX IPC, title redacted) | Blocked | Antigravity, 1Password, Bitwarden, KeePassXC, Dashlane, Passbook, Finance + hardcoded OS security floor |
| **`view_only`** | Allowed | Blocked | Safari, Chrome, Arc, Firefox, Brave, Edge |
| **`ask`** | Allowed | Requires user confirmation | Terminal, iTerm2, Warp, Kitty, Ghostty, VS Code, Cursor, Xcode, Slack, Mail, unknown apps |
| **`allow`** | Allowed | Allowed in background (`allow_foreground: true` still asks) | Notes, Calculator, TextEdit, Preview, Calendar, Reminders |

You can edit `~/.gemini/config/ag-computer-use-policy.json` at any time — changes hot-reload automatically without restarting the daemon. If the JSON file is corrupted or contains an invalid tier, both the hook and daemon **fail closed (`deny`)**.

---

## Exposed MCP Tools

| Tool | Description |
| :--- | :--- |
| `health_check` | Reports daemon PID, macOS version, TCC permissions, SkyLight probe status, pause state, and active policy summary. |
| `list_windows` | Lists open macOS windows with `window_id`, `bundle_id`, `title`, screen bounds, minimized state, and `policy_tier`. |
| `get_window_state` | Extracts a pruned interactive AX tree (`e1`, `e2`, ...), multi-monitor/Retina coordinate transform metadata, and optional `<=1280px` JPEG screenshot (`file` / `inline` / `none`). |
| `act_element` | Tier 1 semantic AX actions (`press`, `confirm`, `set_value`, `focus`, `show_menu`, `increment`, `decrement`) with automatic Tier 2/3 fallback when appropriate. |
| `bg_click` | Background click at `(x, y)` in `window_points`, `image_px`, or `screen_points` with button, click count, and modifier support. |
| `bg_type` | Background Unicode/CJK text input (optionally targeting an AX `ref_id` first) with `clear_existing` and `submit`. |
| `bg_key` | Background layout-aware key press or shortcut chord (`cmd`, `shift`, `alt`, `ctrl`) with repeat support. |
| `bg_scroll` | Background scroll wheel events at `(x, y)` using positive-down web semantics. |
| `manage_window` | Move, resize, set bounds, minimize, unminimize, close, or explicitly activate (`allow_foreground: true`) a window. |

---

## Development, Testing & Uninstall

```bash
make build        # Build Swift daemon .app + TypeScript MCP server
make test         # Run Swift unit tests (-warnings-as-errors) + MCP server tests
make smoke        # Run live background smoke test against Calculator.app
make verify       # Run end-to-end plugin & stripped-PATH Electron verification
make uninstall    # Remove installed plugin & runtime cache (preserves policy & .app by default)
```

For a complete cleanup including the daemon bundle and user policy file:

```bash
./scripts/uninstall-plugin.sh --purge-all
```

---

## Technical Notes & Limitations

- **Private SkyLight Symbols:** Tier 2 synthetic focus-without-raise dynamically loads `SLPSPostEventRecordTo` (`SkyLight.framework`) and `_AXUIElementGetWindow` / `GetProcessForPID` (`HIServices.framework`) via `dlopen`/`dlsym`. If a future macOS release removes or changes these private symbols, the daemon degrades gracefully to `CGEvent.postToPid` and explicit Tier 3 fallback rather than crashing.
- **Secure Fields & Redaction:** Secure password inputs (`AXSecureTextField` role or subrole) are never read from the Accessibility API; common API tokens/keys are redacted before returning AX state to the model. Note that visual screenshots (`file` / `inline`) capture whatever pixels are visibly rendered on screen — keep sensitive apps in `deny`.
- **Single-User Local IPC:** `daemon.sock` is created with `0600` permissions inside a `0700` directory and verifies connecting peers via `getpeereid` (same UID) and `LOCAL_PEERPID` / `KERN_PROCARGS2`.

---

## License

Released under the [MIT License](./LICENSE).

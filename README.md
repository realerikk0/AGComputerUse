# AGComputerUse

[![Platform: macOS 15+](https://img.shields.io/badge/platform-macOS%2015%2B-000000?logo=apple)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Node.js 22+](https://img.shields.io/badge/Node.js-22%2B-339933?logo=node.js&logoColor=white)](https://nodejs.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)

**Background, non-intrusive macOS Computer Use plugin for Google Antigravity.**

AGComputerUse lets Antigravity agents inspect and automate native macOS application windows **in the background** — without stealing keyboard focus, raising occluded windows, or moving your physical mouse cursor — using an Accessibility-first (AX-first) sparse UI tree, on-demand single-window ScreenCaptureKit snapshots, and a 3-tier execution engine guarded by a dual-layer security policy and a Menu Bar kill switch.

---

## Features

- **AX-First Sparse Perception:** Extracts pruned, interactive macOS Accessibility trees with ephemeral handles (`e1`, `e2`, ...) and window-local coordinates (`window_points`), including automatic `AXManualAccessibility` / `AXEnhancedUserInterface` activation for Electron & Chromium apps.
- **On-Demand Single-Window Capture:** Uses `SCScreenshotManager.captureImage` (never a persistent `SCStream`) capped at `<=1280px` JPEG with `file` (default), `inline`, and `none` modes to avoid context bloat and `replayd` CPU spikes.
- **3-Tier Non-Intrusive Execution:**
  1. **Tier 1 (Semantic AX):** Direct `AXPress`, `AXConfirm`, `AXShowMenu`, `AXValue` writes with zero cursor or focus disruption.
  2. **Tier 2 (Background Targeted Input):** Scoped SkyLight synthetic window focus + `CGEvent.postToPid` clicks, layout-aware keyboard chords, Unicode/CJK text entry, and scrolling — keeping your active app and physical cursor untouched.
  3. **Tier 3 (Explicit Opt-In Foreground Fallback):** Only when `allow_foreground: true` is explicitly passed and approved; briefly activates the target window, dispatches HID input, and restores your previous app and cursor position.
- **Defense-in-Depth Security Model:**
  - **4-tier policy** (`deny` > `view_only` > `ask` > `allow`) configured in `~/.gemini/config/ag-computer-use-policy.json` (mode `0600`), failing closed on malformed JSON.
  - **Hardcoded OS security floor** blocking Antigravity's daemon itself, macOS System Settings, Keychain, Passwords, `SecurityAgent`, `CoreAuthUI` (Touch ID prompts), `LocalAuthentication`, `tccd`, and `loginwindow`.
  - **PreToolUse Hook + Daemon Attestation:** Enforces policy before tool execution for both eager and lazy `call_mcp_tool` invocations, backed by peer UID/argv verification and a non-blocking macOS approval panel.
  - **Menu Bar Kill Switch (`AG·CU`):** Pause all automation or terminate the singleton daemon immediately at any time.
- **Zero Repo Pollution:** Ships opt-in (`"disabled": true`), renders Electron-safe paths exclusively into `~/.gemini/config/plugins/ag-computer-use`, and keeps your Git checkout clean.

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
2. Any valid `Developer ID Application: ...` certificate in your Keychain
3. Any valid `Apple Development: ...` certificate in your Keychain
4. A local self-signed certificate named `AGComputerUse Local Signing`
5. Ad-hoc signing (`-`) fallback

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

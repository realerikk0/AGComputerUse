---
name: ag-computer-use
description: Operational SOP for macOS background Computer Use via AGComputerUse (AX-first sparse accessibility trees, on-demand single-window ScreenCaptureKit snapshots, 3-tier SkyLight background execution, coordinate transforms, and subagent context isolation). Use whenever automating or inspecting native macOS desktop windows in the background.
---

# AGComputerUse Operational SOP

AGComputerUse lets you inspect and automate macOS application windows in the background without stealing the user's keyboard focus, raising occluded windows, or moving the physical mouse cursor.

## 1. Subagent Isolation Guidance (Read First)

Desktop GUI loops generate multi-turn accessibility trees and window screenshots that rapidly bloat a main coding session's context window.

- **Single-shot inspection** (1–2 calls like `list_windows` + `get_window_state`): Run directly in the main conversation.
- **Multi-step GUI workflows** (3+ interactions, visual grounding retries, filling forms, verifying UI transitions): **Delegate to a `self` subagent** via `invoke_subagent` with:
  1. The exact goal, target app/window, and allowed operations.
  2. Strict instruction to prefer `screenshot_mode: "none"` or `"file"` and return only a concise structured outcome (final state, observed values, and any saved screenshot path if visual review is requested).
- This keeps intermediate AX snapshots and visual debugging loops completely isolated from the parent conversation context.

---

## 2. Standard Background Automation Loop

Follow this deterministic 4-step cycle:

### Step 1: Preflight & Target Discovery
1. Call `health_check` if this is the first Computer Use call in the session (or if any call returns `TCC_*` or `DAEMON_UNAVAILABLE`):
   - Verify `permissions.accessibility === true` and `permissions.screen_recording === true`.
   - Verify `paused === false` and `skylight.tier2FocusWithoutRaiseAvailable === true`.
2. Call `list_windows({ app: "<name or bundle substring>" })` to obtain the exact `window_id`, `bundle_id`, `bounds_screen`, and `policy_tier`.
   - Check `policy_tier` before attempting writes:
     - `allow`: read + background write permitted.
     - `ask`: read permitted; writes prompt the user via `PreToolUse`.
     - `view_only`: read-only (`get_window_state` only; writes are denied).
     - `deny`: both read and write are blocked.

### Step 2: AX-First Perception (`get_window_state`)
1. Start with `get_window_state({ window_id, screenshot_mode: "none" })` for `<40ms` sparse AX extraction with zero vision tokens.
2. Inspect returned `tree` nodes for interactive `ref_id` handles (`e1`, `e2`, ...), `role`, `title`, `description`, `value`, `actions`, and `rect` (normalized to `window_points`).
3. If the AX tree is sparse (e.g., canvas/game/custom WebView) or visual verification is needed:
   - Prefer `screenshot_mode: "file"` (default when omitted) and call `read_file` on `screenshot.path` only when you actually need to view pixels.
   - Use `screenshot_mode: "inline"` only when immediate multimodal grounding is required in a single turn.
4. **Electron / Chromium apps** (VS Code, Slack, Chrome, Notion, Obsidian): The daemon automatically activates `AXManualAccessibility` and `AXEnhancedUserInterface` with a warmup retry. If the very first call still returns an empty tree, wait ~200ms and call `get_window_state` once more.

### Step 3: 3-Tier Execution Strategy
1. **Tier 1 (Preferred — Semantic AX):** Use `act_element({ window_id, ref_id, snapshot_id, action })`:
   - `press`, `confirm`, `show_menu`, `increment`, `decrement`, `focus`, or `set_value` (with `value` and optional `submit: true`; supports full Unicode/CJK).
   - Never moves the cursor or raises the window.
2. **Tier 2 (Background Coordinate / Keyboard Fallback):**
   - Use `bg_click`, `bg_type`, `bg_key`, or `bg_scroll` when a control has no usable AX action or requires canvas/coordinate clicks.
   - **Coordinate Space Rules (CRITICAL):**
     - Every AX node's `rect` is in **`window_points`** (`(0, 0)` = top-left of window). When clicking the center of an AX rect (`x + width/2, y + height/2`), pass `coord_space: "window_points"`.
     - When reading coordinates visually from a `<=1280px` screenshot (`screenshot_mode: "file"` or `"inline"`), pass **`coord_space: "image_px"`** — the daemon automatically handles Retina `2x` scaling, `<=1280px` downscaling, and negative multi-monitor offsets!
     - Never manually multiply by `2.0` or add `window_bounds_screen.x` when using `"window_points"` or `"image_px"`.
   - **Scroll Direction:** `bg_scroll` uses web-style positive-down semantics (`delta_y > 0` scrolls down further into the document; `delta_y < 0` scrolls up).
3. **Tier 3 (Explicit Opt-In Foreground Fallback):**
   - Only pass `allow_foreground: true` if Tier 1 & Tier 2 return `FOREGROUND_REQUIRED`.
   - Tier 3 briefly activates the target window, dispatches a HID event, and restores both the previous frontmost app and cursor position. Because `require_ask_for_foreground` is enabled by default, this triggers a user confirmation prompt.

### Step 4: Verify & Recover
1. After mutating UI state, call `get_window_state({ window_id, screenshot_mode: "none" })` to confirm the expected value/state change (note: every new `get_window_state` invalidates previous `ref_id` handles for that window).
2. On **`ELEMENT_HANDLE_STALE` (`-32007`)**: Call `get_window_state` again to obtain fresh `ref_id` + `snapshot_id` handles and retry once.
3. On **`WINDOW_MINIMIZED_OR_OFFSCREEN` (`-32006`)**: Call `get_window_state({ window_id, screenshot_mode: "none" })` or unminimize via `manage_window({ window_id, operation: "unminimize" })`.
4. On **`TCC_ACCESSIBILITY_MISSING` (`-32001`)** or **`TCC_SCREEN_CAPTURE_MISSING` (`-32002`)**: Stop and give the user the exact macOS System Settings path reported in the tool error.
5. On **`AUTOMATION_PAUSED` (`-32003`)**: Stop immediately; the user paused automation from the `AG·CU` Menu Bar icon.

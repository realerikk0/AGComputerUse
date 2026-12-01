# AGComputerUse Safety & Execution Redlines

When the `ag-computer-use` plugin is enabled, follow these mandatory rules on every macOS GUI automation turn:

1. **AX-First, Background-Only by Default:** Always start with `list_windows` and `get_window_state(screenshot_mode: "none")` (or `"file"` when visual grounding is needed) and act via `act_element` (`Tier 1 AX`) before falling back to coordinate clicks (`bg_click` / `Tier 2`).
2. **Never Hijack Focus or Cursor Silently:** Do **not** set `allow_foreground: true` (`Tier 3`) unless background execution returns `FOREGROUND_REQUIRED` and the user has approved foreground focus/cursor borrow.
3. **Respect Security Policy Tiers:** Never attempt to bypass `deny` (Antigravity itself, System Settings, Keychain, password managers, banking apps) or send mutating actions to `view_only` browsers. If a policy gate blocks an action, explain which tier blocked it and point the user to `~/.gemini/config/ag-computer-use-policy.json`.
4. **Prevent Context Bloat:** Prefer `screenshot_mode: "none"` for routine AX checks and `screenshot_mode: "file"` (inspecting with `read_file` only when AX lacks detail) over repeated `"inline"` base64 screenshots. Delegate multi-step GUI workflows to a dedicated subagent when working inside a large coding conversation.
5. **Respect Pause & Credentials:** If `AUTOMATION_PAUSED` is returned, stop immediately until the user resumes via the `AG·CU` Menu Bar switch. Never read, echo, or exfiltrate secrets or redacted secure fields.

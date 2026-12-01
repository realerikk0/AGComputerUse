#!/usr/bin/env node
/**
 * Antigravity `PreToolUse` Hook Guard for AGComputerUse (`hooks.json`).
 *
 * Self-contained Node.js v22+ ESM script (zero external npm dependencies) so it executes
 * cleanly inside Antigravity's Electron host without requiring `.zshrc` or node_modules.
 *
 * Contract:
 *  - Stdin : Antigravity camelCase PreToolUse JSON (`toolCall.name`, `toolCall.args`, ...)
 *  - Stdout: JSON `{ "decision": "allow" | "ask" | "deny", "reason"?: string }`
 */

import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";

const VALID_TIERS = new Set(["allow", "ask", "view_only", "deny"]);

const HARDCODED_SYSTEM_DENY_FLOOR = new Set([
  "com.agcomputeruse.daemon",
  "com.apple.securityagent",
  "com.apple.coreservicesuiagent",
  "com.apple.coreauthui",
  "com.apple.localauthentication.uiagent",
  "com.apple.loginwindow",
  "com.apple.universalaccessauthwarn",
  "com.apple.usernotificationcenter",
  "com.apple.tccd",
  "com.apple.systempreferences",
  "com.apple.systemsettings",
  "com.apple.keychainaccess",
  "com.apple.passwords",
]);

const HARDCODED_SYSTEM_DENY_OWNER_NAMES = new Set([
  "agcomputerusedaemon",
  "securityagent",
  "coreservicesuiagent",
  "coreauthui",
  "localauthenticationuiagent",
  "loginwindow",
  "universalaccessauthwarn",
  "usernotificationcenter",
  "tccd",
  "system settings",
  "system preferences",
  "keychain access",
  "passwords",
]);

const DEFAULT_POLICY = {
  version: 1,
  default_tier: "ask",
  require_ask_for_foreground: true,
  rules: {
    deny: [
      "com.google.antigravity*",
      "com.1password.*",
      "com.agilebits.onepassword*",
      "com.bitwarden.desktop",
      "com.dashlane.*",
      "org.keepassxc.keepassxc",
      "com.apple.Passbook",
      "com.apple.Finance",
    ],
    view_only: [
      "com.apple.Safari",
      "com.google.Chrome",
      "com.google.Chrome.canary",
      "company.thebrowser.Browser",
      "org.mozilla.firefox",
      "com.brave.Browser",
      "com.microsoft.edgemac",
    ],
    ask: [
      "com.apple.Terminal",
      "com.googlecode.iterm2",
      "dev.warp.Warp-Stable",
      "net.kovidgoyal.kitty",
      "com.mitchellh.ghostty",
      "com.microsoft.VSCode",
      "com.todesktop.230313mzl4w4u92",
      "com.apple.dt.Xcode",
      "com.tinyspeck.slackmacgap",
      "com.apple.mail",
    ],
    allow: [
      "com.apple.Notes",
      "com.apple.calculator",
      "com.apple.TextEdit",
      "com.apple.Preview",
      "com.apple.iCal",
      "com.apple.reminders",
    ],
  },
};

const MUTATING_TOOLS = new Set([
  "act_element",
  "bg_click",
  "bg_type",
  "bg_key",
  "bg_scroll",
  "manage_window",
]);

// Matches both direct (`mcp_ag-computer-use_<tool>`) and plugin-dir-prefixed eager tool names
// (e.g. `mcp_ag-computer-use_ag-computer-use_<tool>`, `mcp_-1870732469773246571_ag-computer-use_<tool>`).
const EAGER_TOOL_REGEX =
  /^mcp_(?:[A-Za-z0-9._-]+[-_])?ag[-_]computer[-_]use_(.+)$/;

function isComputerUseServerName(serverName) {
  if (typeof serverName !== "string") return false;
  return (
    serverName === "ag-computer-use" ||
    serverName.startsWith("ag-computer-use_") ||
    serverName.startsWith("ag-computer-use-") ||
    serverName.endsWith("_ag-computer-use") ||
    serverName.endsWith("-ag-computer-use")
  );
}

function resolveHomePath(custom, fallbackParts) {
  if (custom && custom.trim()) {
    const trimmed = custom.trim();
    return trimmed.startsWith("~/")
      ? path.join(os.homedir(), trimmed.slice(2))
      : path.resolve(trimmed);
  }
  return path.join(os.homedir(), ...fallbackParts);
}

function parseRuleArray(val, name) {
  if (val === undefined) return [];
  if (!Array.isArray(val) || !val.every((item) => typeof item === "string")) {
    throw new Error(`Invalid policy array '${name}'`);
  }
  return val;
}

function loadPolicy() {
  const policyPath = resolveHomePath(process.env.AG_CU_POLICY_PATH, [
    ".gemini",
    "config",
    "ag-computer-use-policy.json",
  ]);
  if (!fs.existsSync(policyPath)) {
    return { policyPath, doc: DEFAULT_POLICY };
  }
  try {
    const parsed = JSON.parse(fs.readFileSync(policyPath, "utf8"));
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      throw new Error("Policy root must be a JSON object");
    }
    if (parsed.version !== undefined && typeof parsed.version !== "number") {
      throw new Error("Invalid version");
    }
    if (parsed.default_tier !== undefined && !VALID_TIERS.has(parsed.default_tier)) {
      throw new Error(`Invalid default_tier '${parsed.default_tier}'`);
    }
    if (
      parsed.require_ask_for_foreground !== undefined &&
      typeof parsed.require_ask_for_foreground !== "boolean"
    ) {
      throw new Error("Invalid require_ask_for_foreground");
    }
    if (
      parsed.rules !== undefined &&
      (typeof parsed.rules !== "object" || parsed.rules === null || Array.isArray(parsed.rules))
    ) {
      throw new Error("Invalid rules object");
    }
    const rawRules = parsed.rules ?? {};
    return {
      policyPath,
      doc: {
        version: typeof parsed.version === "number" ? parsed.version : 1,
        default_tier: parsed.default_tier ?? "ask",
        require_ask_for_foreground:
          typeof parsed.require_ask_for_foreground === "boolean"
            ? parsed.require_ask_for_foreground
            : true,
        rules: {
          deny: parseRuleArray(rawRules.deny, "rules.deny"),
          view_only: parseRuleArray(rawRules.view_only, "rules.view_only"),
          ask: parseRuleArray(rawRules.ask, "rules.ask"),
          allow: parseRuleArray(rawRules.allow, "rules.allow"),
        },
      },
    };
  } catch {
    // Fail closed if policy JSON is corrupted or contains invalid tiers/types!
    return {
      policyPath,
      doc: {
        version: 1,
        default_tier: "deny",
        require_ask_for_foreground: true,
        rules: { deny: ["*"], view_only: [], ask: [], allow: [] },
      },
    };
  }
}

function matchesPattern(bundleId, pattern) {
  const target = String(bundleId || "").trim().toLowerCase();
  const pat = String(pattern || "").trim().toLowerCase();
  if (!pat) return false;
  if (pat === "*") return true;
  if (!pat.includes("*")) return target === pat;
  const escaped = pat.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*");
  return new RegExp(`^${escaped}$`).test(target);
}

function isHardcodedSystemDeny(bundleId, appName) {
  const normBundle = String(bundleId || "").trim().toLowerCase();
  if (HARDCODED_SYSTEM_DENY_FLOOR.has(normBundle)) return true;
  const normOwner = String(appName || "").trim().toLowerCase();
  if (normOwner && HARDCODED_SYSTEM_DENY_OWNER_NAMES.has(normOwner)) return true;
  return false;
}

function classifyBundle(bundleId, appName, doc) {
  if (isHardcodedSystemDeny(bundleId, appName)) return "deny";
  const norm = String(bundleId || "").trim().toLowerCase();
  if (!norm) {
    // Unidentified processes without a bundle ID never silently auto-allow
    return doc.default_tier === "allow" ? "ask" : doc.default_tier;
  }
  if (doc.rules.deny.some((p) => matchesPattern(norm, p))) return "deny";
  if (doc.rules.view_only.some((p) => matchesPattern(norm, p))) return "view_only";
  if (doc.rules.ask.some((p) => matchesPattern(norm, p))) return "ask";
  if (doc.rules.allow.some((p) => matchesPattern(norm, p))) return "allow";
  return doc.default_tier;
}

function extractTargetCall(payload) {
  const name = typeof payload?.toolCall?.name === "string" ? payload.toolCall.name : "";
  const rawArgs = payload?.toolCall?.args;
  const args = rawArgs && typeof rawArgs === "object" && !Array.isArray(rawArgs) ? rawArgs : {};

  const eagerMatch = EAGER_TOOL_REGEX.exec(name);
  if (eagerMatch && eagerMatch[1]) {
    return { isTarget: true, toolName: eagerMatch[1], toolArgs: args };
  }

  if (name === "call_mcp_tool") {
    const serverName = args.ServerName ?? args.serverName;
    if (!isComputerUseServerName(serverName)) {
      return { isTarget: false, toolName: "", toolArgs: {} };
    }
    const toolName = String(args.ToolName ?? args.toolName ?? "");
    const rawNested = args.Arguments ?? args.arguments;
    const nestedArgs =
      rawNested && typeof rawNested === "object" && !Array.isArray(rawNested) ? rawNested : {};
    return { isTarget: true, toolName, toolArgs: nestedArgs };
  }

  return { isTarget: false, toolName: "", toolArgs: {} };
}

function resolveWindowViaDaemon(windowId, hookMeta, timeoutMs = 2200) {
  const runtimeDir = resolveHomePath(process.env.AG_CU_RUNTIME_DIR, [
    "Library",
    "Application Support",
    "AGComputerUse",
  ]);
  const socketPath = path.join(runtimeDir, "daemon.sock");

  return new Promise((resolve, reject) => {
    const sock = net.createConnection(socketPath);
    let settled = false;
    let buf = "";

    const finish = (err, val) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      sock.destroy();
      if (err) reject(err);
      else resolve(val);
    };

    const timer = setTimeout(() => {
      finish(new Error("resolve_window timed out"));
    }, timeoutMs);

    sock.setEncoding("utf8");
    sock.once("error", (err) => finish(err));
    sock.once("connect", () => {
      const req =
        JSON.stringify({
          jsonrpc: "2.0",
          id: 1,
          method: "resolve_window",
          params: {
            window_id: windowId,
            pretool_hook: hookMeta,
          },
        }) + "\n";
      sock.write(req);
    });

    sock.on("data", (chunk) => {
      buf += chunk;
      const idx = buf.indexOf("\n");
      if (idx === -1) return;
      try {
        const msg = JSON.parse(buf.slice(0, idx));
        if (msg.error) {
          finish(new Error(msg.error.message || "resolve_window failed"));
        } else {
          finish(null, msg.result);
        }
      } catch (parseErr) {
        finish(parseErr);
      }
    });
  });
}

function emit(obj) {
  process.stdout.write(JSON.stringify(obj) + "\n");
}

async function main() {
  const chunks = [];
  for await (const chunk of process.stdin) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
  }
  const raw = Buffer.concat(chunks).toString("utf8").trim();
  if (!raw) {
    emit({ decision: "allow" });
    return;
  }

  let payload;
  try {
    payload = JSON.parse(raw);
  } catch {
    emit({ decision: "deny", reason: "Malformed PreToolUse hook JSON input." });
    return;
  }

  const { isTarget, toolName, toolArgs } = extractTargetCall(payload);
  if (!isTarget) {
    emit({ decision: "allow" });
    return;
  }

  if (toolName === "health_check" || toolName === "list_windows") {
    emit({ decision: "allow" });
    return;
  }

  const windowId = Number(toolArgs?.window_id);
  if (!Number.isInteger(windowId) || windowId <= 0) {
    // Allow invalid params through so MCP Zod schema returns a structured validation error
    emit({ decision: "allow" });
    return;
  }

  const { policyPath, doc } = loadPolicy();
  const allowForeground = Boolean(toolArgs?.allow_foreground);

  let winInfo;
  try {
    winInfo = await resolveWindowViaDaemon(windowId, {
      tool_name: toolName,
      allow_foreground: allowForeground,
    });
  } catch (err) {
    // If daemon is not yet booted or window ID cannot be resolved, fail safe to ask on mutating calls
    if (MUTATING_TOOLS.has(toolName)) {
      emit({
        decision: "ask",
        reason: `AGComputerUse could not pre-resolve window_id=${windowId} (${err.message}). Confirm '${toolName}'?`,
      });
    } else {
      emit({ decision: "allow" });
    }
    return;
  }

  const bundleId = String(winInfo?.bundle_id ?? "");
  const appName = String(winInfo?.app_name ?? "Unknown App");
  const title = String(winInfo?.title ?? "");
  const tier = classifyBundle(bundleId, appName, doc);
  const label = `${appName} (${bundleId || "unknown"})`;
  const titleNote = title ? ` — "${title}"` : "";

  if (tier === "deny") {
    const source = isHardcodedSystemDeny(bundleId, appName)
      ? "hardcoded system security floor"
      : policyPath;
    emit({
      decision: "deny",
      reason: `AGComputerUse policy denies '${toolName}' on ${label}${titleNote} (${source}).`,
    });
    return;
  }

  const isMutating = MUTATING_TOOLS.has(toolName);
  if (!isMutating) {
    emit({ decision: "allow" });
    return;
  }

  if (tier === "view_only") {
    emit({
      decision: "deny",
      reason: `AGComputerUse policy denies mutating tool '${toolName}' on view_only app ${label}. Use read-only inspection or update ${policyPath}.`,
    });
    return;
  }

  if (tier === "ask") {
    emit({
      decision: "ask",
      reason: `Allow AGComputerUse to run '${toolName}' on ${label}${titleNote}?`,
    });
    return;
  }

  if (allowForeground && doc.require_ask_for_foreground) {
    emit({
      decision: "ask",
      reason: `Allow foreground focus/cursor borrow (allow_foreground=true) for '${toolName}' on ${label}${titleNote}?`,
    });
    return;
  }

  if (tier === "allow") {
    emit({ decision: "allow" });
    return;
  }

  // Defensive fail-closed fallback for any unexpected tier value
  emit({
    decision: "deny",
    reason: `AGComputerUse policy encountered unexpected tier '${tier}' for ${label}.`,
  });
}

main().catch((err) => {
  emit({
    decision: "deny",
    reason: `AGComputerUse PreToolUse guard error: ${err instanceof Error ? err.message : String(err)}`,
  });
});

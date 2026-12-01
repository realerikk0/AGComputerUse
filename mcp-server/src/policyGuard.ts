import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { PolicyDocument, PolicyTier } from "./types.js";

export const HARDCODED_SYSTEM_DENY_FLOOR = new Set<string>([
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

export const HARDCODED_SYSTEM_DENY_OWNER_NAMES = new Set<string>([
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

export const DEFAULT_POLICY_DOCUMENT: PolicyDocument = {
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

export const READ_ONLY_TOOLS = new Set<string>([
  "health_check",
  "list_windows",
  "get_window_state",
]);

export const MUTATING_TOOLS = new Set<string>([
  "act_element",
  "bg_click",
  "bg_type",
  "bg_key",
  "bg_scroll",
  "manage_window",
]);

export interface PolicyEvaluation {
  decision: "allow" | "ask" | "deny";
  tier: PolicyTier;
  reason: string;
}

export function resolveDefaultPolicyPath(env: NodeJS.ProcessEnv = process.env): string {
  const custom = env.AG_CU_POLICY_PATH?.trim();
  if (custom) {
    return custom.startsWith("~/")
      ? path.join(os.homedir(), custom.slice(2))
      : path.resolve(custom);
  }
  return path.join(os.homedir(), ".gemini", "config", "ag-computer-use-policy.json");
}

export function matchesBundlePattern(bundleId: string, pattern: string): boolean {
  const target = bundleId.trim().toLowerCase();
  const pat = pattern.trim().toLowerCase();
  if (!pat) return false;
  if (pat === "*") return true;
  if (!pat.includes("*")) return target === pat;

  const escaped = pat.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*");
  return new RegExp(`^${escaped}$`).test(target);
}

function isValidTier(val: unknown): val is PolicyTier {
  return val === "allow" || val === "ask" || val === "view_only" || val === "deny";
}

function parseStringArrayField(val: unknown, fieldName: string): string[] {
  if (val === undefined) return [];
  if (!Array.isArray(val) || !val.every((item) => typeof item === "string")) {
    throw new Error(`Invalid policy field '${fieldName}'`);
  }
  return val;
}

export class PolicyGuard {
  private readonly policyPath: string;
  private cachedDoc: PolicyDocument = DEFAULT_POLICY_DOCUMENT;
  private cachedMtimeMs: number | null = null;
  private fileExists = false;

  constructor(policyPath: string = resolveDefaultPolicyPath()) {
    this.policyPath = policyPath;
    this.reloadIfNeeded();
  }

  public getPolicyPath(): string {
    return this.policyPath;
  }

  public reloadIfNeeded(): void {
    if (!fs.existsSync(this.policyPath)) {
      if (this.fileExists) {
        this.cachedDoc = DEFAULT_POLICY_DOCUMENT;
        this.cachedMtimeMs = null;
        this.fileExists = false;
      }
      return;
    }

    try {
      const stat = fs.statSync(this.policyPath);
      if (!this.fileExists || this.cachedMtimeMs !== stat.mtimeMs) {
        const raw = fs.readFileSync(this.policyPath, "utf8");
        const parsed = JSON.parse(raw) as Record<string, unknown>;
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
          throw new Error("Policy root must be an object");
        }
        if (parsed.version !== undefined && typeof parsed.version !== "number") {
          throw new Error("Invalid version field");
        }
        if (parsed.default_tier !== undefined && !isValidTier(parsed.default_tier)) {
          throw new Error("Invalid default_tier");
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
          throw new Error("Invalid rules field");
        }
        const rawRules = (parsed.rules ?? {}) as Record<string, unknown>;
        this.cachedDoc = {
          version: typeof parsed.version === "number" ? parsed.version : 1,
          default_tier: isValidTier(parsed.default_tier) ? parsed.default_tier : "ask",
          require_ask_for_foreground:
            typeof parsed.require_ask_for_foreground === "boolean"
              ? parsed.require_ask_for_foreground
              : true,
          rules: {
            deny: parseStringArrayField(rawRules.deny, "rules.deny"),
            view_only: parseStringArrayField(rawRules.view_only, "rules.view_only"),
            ask: parseStringArrayField(rawRules.ask, "rules.ask"),
            allow: parseStringArrayField(rawRules.allow, "rules.allow"),
          },
        };
        this.cachedMtimeMs = stat.mtimeMs;
        this.fileExists = true;
      }
    } catch {
      // Fail closed to deny if the policy file is corrupted or malformed!
      this.cachedDoc = {
        version: 1,
        default_tier: "deny",
        require_ask_for_foreground: true,
        rules: { deny: ["*"], view_only: [], ask: [], allow: [] },
      };
      this.fileExists = true;
    }
  }

  public isHardcodedSystemDeny(bundleId: string, ownerName?: string): boolean {
    if (HARDCODED_SYSTEM_DENY_FLOOR.has(bundleId.trim().toLowerCase())) {
      return true;
    }
    if (ownerName && HARDCODED_SYSTEM_DENY_OWNER_NAMES.has(ownerName.trim().toLowerCase())) {
      return true;
    }
    return false;
  }

  public classifyBundleId(bundleId: string, ownerName?: string): PolicyTier {
    this.reloadIfNeeded();
    const trimmed = bundleId.trim();
    if (this.isHardcodedSystemDeny(trimmed, ownerName)) {
      return "deny";
    }
    if (!trimmed) {
      // Unidentified processes without a bundle ID never silently auto-allow
      return this.cachedDoc.default_tier === "allow" ? "ask" : this.cachedDoc.default_tier;
    }

    const { rules } = this.cachedDoc;
    if (rules.deny.some((p) => matchesBundlePattern(trimmed, p))) return "deny";
    if (rules.view_only.some((p) => matchesBundlePattern(trimmed, p))) return "view_only";
    if (rules.ask.some((p) => matchesBundlePattern(trimmed, p))) return "ask";
    if (rules.allow.some((p) => matchesBundlePattern(trimmed, p))) return "allow";
    return this.cachedDoc.default_tier;
  }

  public evaluateToolAccess(opts: {
    toolName: string;
    bundleId: string;
    appName: string;
    windowTitle?: string;
    allowForeground?: boolean;
  }): PolicyEvaluation {
    const { toolName, bundleId, appName, windowTitle, allowForeground } = opts;

    if (toolName === "health_check" || toolName === "list_windows") {
      return { decision: "allow", tier: "allow", reason: "Global read-only discovery tool." };
    }

    const tier = this.classifyBundleId(bundleId, appName);
    const label = `${appName || "Unknown App"} (${bundleId || "unknown-bundle"})`;
    const winSuffix = windowTitle ? ` window "${windowTitle}"` : "";

    if (tier === "deny") {
      const floorNote = this.isHardcodedSystemDeny(bundleId, appName)
        ? "hardcoded system security floor"
        : this.policyPath;
      return {
        decision: "deny",
        tier: "deny",
        reason: `Policy denies '${toolName}' on ${label}${winSuffix} (blocked by ${floorNote}).`,
      };
    }

    const isMutating = MUTATING_TOOLS.has(toolName);
    if (!isMutating) {
      // Read-only `get_window_state` is permitted on view_only, ask, and allow
      return {
        decision: "allow",
        tier,
        reason: `Read-only '${toolName}' permitted on ${tier} app ${label}.`,
      };
    }

    if (tier === "view_only") {
      return {
        decision: "deny",
        tier: "view_only",
        reason: `Policy denies mutating tool '${toolName}' on view_only application ${label}. Only read-only inspection (list_windows, get_window_state) is allowed unless updated in ${this.policyPath}.`,
      };
    }

    if (tier === "ask") {
      return {
        decision: "ask",
        tier: "ask",
        reason: `Confirm '${toolName}' on ${label}${winSuffix}?`,
      };
    }

    if (allowForeground && this.cachedDoc.require_ask_for_foreground) {
      return {
        decision: "ask",
        tier: "allow",
        reason: `Confirm foreground focus/cursor borrow (allow_foreground=true) for '${toolName}' on ${label}${winSuffix}?`,
      };
    }

    return {
      decision: "allow",
      tier: "allow",
      reason: `Permitted on allowlisted application ${label}.`,
    };
  }
}

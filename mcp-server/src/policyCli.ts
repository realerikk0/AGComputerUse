#!/usr/bin/env node
/**
 * Standalone `PreToolUse` hook evaluator CLI for Google Antigravity (`hooks.json`).
 * Reads Antigravity camelCase `PreToolUse` JSON from `stdin` and outputs
 * `{ decision: "allow" | "ask" | "deny", reason?: string }` on `stdout`.
 */

import fs from "node:fs";
import { pathToFileURL } from "node:url";
import { DaemonClient } from "./daemonClient.js";
import { MUTATING_TOOLS, PolicyGuard } from "./policyGuard.js";
import type { WindowInfoDTO } from "./types.js";

interface PreToolUseStdin {
  toolCall?: {
    name?: string;
    args?: Record<string, unknown>;
  };
}

export interface PreToolUseOutput {
  decision: "allow" | "ask" | "deny" | "force_ask";
  reason?: string;
}

const EAGER_PREFIX_REGEX =
  /^mcp_(?:[A-Za-z0-9._-]+[-_])?ag[-_]computer[-_]use_(.+)$/;

export function isComputerUseServerName(serverName: string | undefined): boolean {
  if (!serverName) return false;
  return (
    serverName === "ag-computer-use" ||
    serverName.startsWith("ag-computer-use_") ||
    serverName.startsWith("ag-computer-use-") ||
    serverName.endsWith("_ag-computer-use") ||
    serverName.endsWith("-ag-computer-use")
  );
}

export function extractTargetMcpCall(input: PreToolUseStdin): {
  isComputerUseTool: boolean;
  toolName: string;
  toolArgs: Record<string, unknown>;
} {
  const rawName = input.toolCall?.name ?? "";
  const rawArgs =
    input.toolCall?.args && typeof input.toolCall.args === "object"
      ? input.toolCall.args
      : {};

  // 1. Eagerly bound MCP tool: supports any plugin directory prefix (including Marketplace hash dirs)
  const eagerMatch = EAGER_PREFIX_REGEX.exec(rawName);
  if (eagerMatch?.[1]) {
    return {
      isComputerUseTool: true,
      toolName: eagerMatch[1],
      toolArgs: rawArgs,
    };
  }

  // 2. Lazily bound MCP tool via call_mcp_tool
  if (rawName === "call_mcp_tool") {
    const serverName =
      (typeof rawArgs.ServerName === "string" ? rawArgs.ServerName : undefined) ??
      (typeof rawArgs.serverName === "string" ? rawArgs.serverName : undefined);

    if (!isComputerUseServerName(serverName)) {
      return { isComputerUseTool: false, toolName: "", toolArgs: {} };
    }

    const toolName =
      (typeof rawArgs.ToolName === "string" ? rawArgs.ToolName : undefined) ??
      (typeof rawArgs.toolName === "string" ? rawArgs.toolName : "") ??
      "";
    const nestedArgs =
      (typeof rawArgs.Arguments === "object" && rawArgs.Arguments !== null
        ? (rawArgs.Arguments as Record<string, unknown>)
        : undefined) ??
      (typeof rawArgs.arguments === "object" && rawArgs.arguments !== null
        ? (rawArgs.arguments as Record<string, unknown>)
        : {});

    return {
      isComputerUseTool: true,
      toolName,
      toolArgs: nestedArgs,
    };
  }

  return { isComputerUseTool: false, toolName: "", toolArgs: {} };
}

export async function evaluatePreToolUsePayload(
  payload: PreToolUseStdin,
  opts: { policyGuard?: PolicyGuard; daemonClient?: DaemonClient } = {}
): Promise<PreToolUseOutput> {
  const { isComputerUseTool, toolName, toolArgs } = extractTargetMcpCall(payload);
  if (!isComputerUseTool) {
    return { decision: "allow" };
  }

  if (toolName === "health_check" || toolName === "list_windows") {
    return { decision: "allow" };
  }

  const windowId = Number(toolArgs.window_id);
  if (!Number.isInteger(windowId) || windowId <= 0) {
    // Let schema validation inside the MCP server return a structured error
    return { decision: "allow" };
  }

  const guard = opts.policyGuard ?? new PolicyGuard();
  const client = opts.daemonClient ?? new DaemonClient({ preToolUseGated: false });

  try {
    const allowForeground = Boolean(toolArgs.allow_foreground);
    const winInfo = await client.call<WindowInfoDTO>(
      "resolve_window",
      {
        window_id: windowId,
        pretool_hook: {
          tool_name: toolName,
          allow_foreground: allowForeground,
        },
      },
      3_000
    );
    const evaluation = guard.evaluateToolAccess({
      toolName,
      bundleId: winInfo.bundle_id,
      appName: winInfo.app_name,
      windowTitle: winInfo.title,
      allowForeground,
    });
    return {
      decision: evaluation.decision,
      reason: evaluation.reason,
    };
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    // Fail safe to "ask" on mutating calls; allow read-only calls so MCP/daemon can boot & enforce deny
    if (MUTATING_TOOLS.has(toolName)) {
      return {
        decision: "ask",
        reason: `Unable to pre-verify window ${windowId} (${msg}). Confirm '${toolName}'?`,
      };
    }
    return { decision: "allow" };
  } finally {
    if (!opts.daemonClient) {
      await client.close().catch(() => {});
    }
  }
}

async function runCli(): Promise<void> {
  const chunks: Buffer[] = [];
  for await (const chunk of process.stdin) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
  }
  const rawInput = Buffer.concat(chunks).toString("utf8").trim();
  if (!rawInput) {
    process.stdout.write(JSON.stringify({ decision: "allow" }) + "\n");
    return;
  }

  let parsed: PreToolUseStdin;
  try {
    parsed = JSON.parse(rawInput) as PreToolUseStdin;
  } catch {
    process.stdout.write(
      JSON.stringify({ decision: "deny", reason: "Malformed PreToolUse stdin JSON." }) + "\n"
    );
    return;
  }

  const output = await evaluatePreToolUsePayload(parsed);
  process.stdout.write(JSON.stringify(output) + "\n");
}

function isMainModule(): boolean {
  const argv1 = process.argv[1];
  if (!argv1) return false;
  try {
    return import.meta.url === pathToFileURL(fs.realpathSync(argv1)).href;
  } catch {
    return import.meta.url === pathToFileURL(argv1).href;
  }
}

if (isMainModule()) {
  runCli().catch((err) => {
    const msg = err instanceof Error ? err.message : String(err);
    process.stdout.write(
      JSON.stringify({ decision: "deny", reason: `Hook evaluation failed: ${msg}` }) + "\n"
    );
    process.exit(0);
  });
}

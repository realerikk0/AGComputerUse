import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
  type CallToolResult,
} from "@modelcontextprotocol/sdk/types.js";
import { ZodError } from "zod";
import { DaemonClient } from "./daemonClient.js";
import { PolicyGuard } from "./policyGuard.js";
import { sanitizeToolArgsForLog, sanitizeWindowState } from "./sanitizer.js";
import {
  ActElementInputSchema,
  BgClickInputSchema,
  BgKeyInputSchema,
  BgScrollInputSchema,
  BgTypeInputSchema,
  GetWindowStateInputSchema,
  HealthCheckInputSchema,
  ListWindowsInputSchema,
  ManageWindowInputSchema,
  MCP_TOOL_DESCRIPTORS,
  resolveDefaultScreenshotMode,
} from "./schemas.js";
import {
  DaemonClientError,
  type ActionResultDTO,
  type HealthCheckDTO,
  type ScreenshotMode,
  type WindowInfoDTO,
  type WindowStateDTO,
} from "./types.js";

export interface ComputerUseServerOptions {
  daemonClient?: DaemonClient;
  policyGuard?: PolicyGuard;
  screenshotTempDir?: string;
  env?: NodeJS.ProcessEnv;
  enableDebugLog?: boolean;
}

export function resolveScreenshotTempDir(env: NodeJS.ProcessEnv = process.env): string {
  const custom = env.AG_CU_SCREENSHOT_DIR?.trim();
  if (custom) {
    return custom.startsWith("~/")
      ? path.join(os.homedir(), custom.slice(2))
      : path.resolve(custom);
  }
  return path.join(os.homedir(), "Library", "Caches", "AGComputerUse", "screenshots");
}

function formatZodError(toolName: string, err: ZodError): string {
  const details = err.issues
    .map((issue) => {
      const field = issue.path.length > 0 ? issue.path.join(".") : "(root)";
      return `- ${field}: ${issue.message}`;
    })
    .join("\n");
  return `[INVALID_TOOL_INPUT] Validation failed for '${toolName}':\n${details}`;
}

export class ComputerUseToolDispatcher {
  public readonly daemonClient: DaemonClient;
  public readonly policyGuard: PolicyGuard;
  public readonly screenshotTempDir: string;
  private readonly env: NodeJS.ProcessEnv;
  private readonly enableDebugLog: boolean;

  constructor(opts: ComputerUseServerOptions = {}) {
    this.env = opts.env ?? process.env;
    this.daemonClient = opts.daemonClient ?? new DaemonClient();
    this.policyGuard = opts.policyGuard ?? new PolicyGuard();
    this.screenshotTempDir = opts.screenshotTempDir ?? resolveScreenshotTempDir(this.env);
    this.enableDebugLog = opts.enableDebugLog ?? (this.env.AG_CU_DEBUG === "1");
  }

  public async executeTool(
    toolName: string,
    rawArgs: Record<string, unknown> = {}
  ): Promise<CallToolResult> {
    if (this.enableDebugLog) {
      const safeLog = sanitizeToolArgsForLog(toolName, rawArgs);
      process.stderr.write(`[ag-computer-use] call ${toolName} ${JSON.stringify(safeLog)}\n`);
    }

    try {
      switch (toolName) {
        case "health_check": {
          HealthCheckInputSchema.parse(rawArgs);
          const health = await this.daemonClient.call<HealthCheckDTO>("health_check", {});
          return {
            content: [{ type: "text", text: JSON.stringify(health, null, 2) }],
          };
        }

        case "list_windows": {
          const parsed = ListWindowsInputSchema.parse(rawArgs);
          const windows = await this.daemonClient.call<WindowInfoDTO[]>("list_windows", {
            ...(parsed.app !== undefined ? { app: parsed.app } : {}),
            include_minimized: parsed.include_minimized,
            include_utility: parsed.include_utility,
          });
          // Redact any deny-floor system windows defensively on the MCP side as well
          const filtered = windows.filter(
            (w) => !this.policyGuard.isHardcodedSystemDeny(w.bundle_id, w.app_name)
          );
          return {
            content: [{ type: "text", text: JSON.stringify(filtered, null, 2) }],
          };
        }

        case "get_window_state": {
          const parsed = GetWindowStateInputSchema.parse(rawArgs);
          await this.enforceMcpPolicyBeforeForwarding(toolName, parsed.window_id, false);

          const effectiveMode: ScreenshotMode =
            parsed.screenshot_mode ?? resolveDefaultScreenshotMode(this.env);

          const rawState = await this.daemonClient.call<WindowStateDTO>("get_window_state", {
            window_id: parsed.window_id,
            screenshot_mode: effectiveMode,
            max_nodes: parsed.max_nodes,
            ...(parsed.filter_role !== undefined ? { filter_role: parsed.filter_role } : {}),
          });

          const sanitized = sanitizeWindowState(rawState);
          return this.formatWindowStateResult(sanitized, effectiveMode);
        }

        case "act_element": {
          const parsed = ActElementInputSchema.parse(rawArgs);
          await this.enforceMcpPolicyBeforeForwarding(
            toolName,
            parsed.window_id,
            parsed.allow_foreground
          );
          const refId = (parsed.ref_id ?? parsed.element_id)!;
          const res = await this.daemonClient.call<ActionResultDTO>("act_element", {
            window_id: parsed.window_id,
            ref_id: refId,
            ...(parsed.snapshot_id !== undefined ? { snapshot_id: parsed.snapshot_id } : {}),
            action: parsed.action,
            ...(parsed.value !== undefined ? { value: parsed.value } : {}),
            submit: parsed.submit,
            allow_foreground: parsed.allow_foreground,
          });
          return {
            content: [{ type: "text", text: JSON.stringify(res, null, 2) }],
          };
        }

        case "bg_click": {
          const parsed = BgClickInputSchema.parse(rawArgs);
          await this.enforceMcpPolicyBeforeForwarding(
            toolName,
            parsed.window_id,
            parsed.allow_foreground
          );
          const res = await this.daemonClient.call<ActionResultDTO>("bg_click", parsed);
          return {
            content: [{ type: "text", text: JSON.stringify(res, null, 2) }],
          };
        }

        case "bg_type": {
          const parsed = BgTypeInputSchema.parse(rawArgs);
          await this.enforceMcpPolicyBeforeForwarding(
            toolName,
            parsed.window_id,
            parsed.allow_foreground
          );
          const refId = parsed.ref_id ?? parsed.element_id;
          const res = await this.daemonClient.call<ActionResultDTO>("bg_type", {
            window_id: parsed.window_id,
            text: parsed.text,
            ...(refId !== undefined ? { ref_id: refId } : {}),
            ...(parsed.snapshot_id !== undefined ? { snapshot_id: parsed.snapshot_id } : {}),
            clear_existing: parsed.clear_existing,
            submit: parsed.submit,
            allow_foreground: parsed.allow_foreground,
          });
          return {
            content: [{ type: "text", text: JSON.stringify(res, null, 2) }],
          };
        }

        case "bg_key": {
          const parsed = BgKeyInputSchema.parse(rawArgs);
          await this.enforceMcpPolicyBeforeForwarding(
            toolName,
            parsed.window_id,
            parsed.allow_foreground
          );
          const res = await this.daemonClient.call<ActionResultDTO>("bg_key", parsed);
          return {
            content: [{ type: "text", text: JSON.stringify(res, null, 2) }],
          };
        }

        case "bg_scroll": {
          const parsed = BgScrollInputSchema.parse(rawArgs);
          await this.enforceMcpPolicyBeforeForwarding(
            toolName,
            parsed.window_id,
            parsed.allow_foreground
          );
          const res = await this.daemonClient.call<ActionResultDTO>("bg_scroll", parsed);
          return {
            content: [{ type: "text", text: JSON.stringify(res, null, 2) }],
          };
        }

        case "manage_window": {
          const parsed = ManageWindowInputSchema.parse(rawArgs);
          await this.enforceMcpPolicyBeforeForwarding(
            toolName,
            parsed.window_id,
            parsed.allow_foreground
          );
          const res = await this.daemonClient.call<ActionResultDTO>("manage_window", {
            window_id: parsed.window_id,
            operation: parsed.operation,
            ...(parsed.x !== undefined ? { x: parsed.x } : {}),
            ...(parsed.y !== undefined ? { y: parsed.y } : {}),
            ...(parsed.width !== undefined ? { width: parsed.width } : {}),
            ...(parsed.height !== undefined ? { height: parsed.height } : {}),
            allow_foreground: parsed.allow_foreground,
          });
          return {
            content: [{ type: "text", text: JSON.stringify(res, null, 2) }],
          };
        }

        default:
          return {
            isError: true,
            content: [
              {
                type: "text",
                text: `[UNKNOWN_TOOL] Unknown tool '${toolName}'.`,
              },
            ],
          };
      }
    } catch (err) {
      if (err instanceof ZodError) {
        return {
          isError: true,
          content: [{ type: "text", text: formatZodError(toolName, err) }],
        };
      }
      if (err instanceof DaemonClientError) {
        return {
          isError: true,
          content: [{ type: "text", text: err.toActionableMessage() }],
        };
      }
      const message = err instanceof Error ? err.message : String(err);
      return {
        isError: true,
        content: [{ type: "text", text: `[INTERNAL_ERROR] ${message}` }],
      };
    }
  }

  /**
   * Resolves the target window's owning `bundle_id` and enforces `deny` and `view_only`
   * policy walls inside the MCP server BEFORE forwarding the action RPC to the daemon.
   */
  private async enforceMcpPolicyBeforeForwarding(
    toolName: string,
    windowId: number,
    allowForeground: boolean
  ): Promise<WindowInfoDTO> {
    const winInfo = await this.daemonClient.call<WindowInfoDTO>("resolve_window", {
      window_id: windowId,
    });

    const evalResult = this.policyGuard.evaluateToolAccess({
      toolName,
      bundleId: winInfo.bundle_id,
      appName: winInfo.app_name,
      windowTitle: winInfo.title,
      allowForeground,
    });

    if (evalResult.decision === "deny") {
      throw new DaemonClientError({
        code: -32004,
        errorCode: "POLICY_DENIED",
        message: evalResult.reason,
        bundleId: winInfo.bundle_id,
        tier: evalResult.tier,
        recoverable: false,
        hint: `Check ${this.policyGuard.getPolicyPath()} if access to '${winInfo.bundle_id}' is intended.`,
      });
    }

    return winInfo;
  }

  private formatWindowStateResult(
    state: WindowStateDTO,
    mode: ScreenshotMode
  ): CallToolResult {
    if (mode === "none" || !state.screenshot) {
      const cleanState: WindowStateDTO = { ...state, screenshot: null };
      return {
        content: [{ type: "text", text: JSON.stringify(cleanState, null, 2) }],
      };
    }

    if (mode === "inline") {
      const b64 =
        state.screenshot.base64_data ??
        (state.screenshot.path && fs.existsSync(state.screenshot.path)
          ? fs.readFileSync(state.screenshot.path).toString("base64")
          : null);

      const metadataOnly: WindowStateDTO = {
        ...state,
        screenshot: {
          mode: "inline",
          mime_type: state.screenshot.mime_type || "image/jpeg",
          width_px: state.screenshot.width_px,
          height_px: state.screenshot.height_px,
          path: null,
          base64_data: undefined,
        },
      };

      if (!b64) {
        return {
          content: [{ type: "text", text: JSON.stringify(metadataOnly, null, 2) }],
        };
      }

      return {
        content: [
          { type: "text", text: JSON.stringify(metadataOnly, null, 2) },
          {
            type: "image",
            data: b64,
            mimeType: state.screenshot.mime_type || "image/jpeg",
          },
        ],
      };
    }

    // mode === "file"
    let savedPath = state.screenshot.path ?? null;
    if (!savedPath && state.screenshot.base64_data) {
      fs.mkdirSync(this.screenshotTempDir, { recursive: true, mode: 0o700 });
      const fileName = `win_${state.window.window_id}_${state.snapshot_id}.jpg`;
      savedPath = path.join(this.screenshotTempDir, fileName);
      fs.writeFileSync(savedPath, Buffer.from(state.screenshot.base64_data, "base64"), {
        mode: 0o600,
      });
    }

    const fileModeState: WindowStateDTO = {
      ...state,
      screenshot: {
        mode: "file",
        mime_type: state.screenshot.mime_type || "image/jpeg",
        width_px: state.screenshot.width_px,
        height_px: state.screenshot.height_px,
        path: savedPath,
        base64_data: undefined,
      },
    };

    return {
      content: [{ type: "text", text: JSON.stringify(fileModeState, null, 2) }],
    };
  }
}

export function createComputerUseMcpServer(opts: ComputerUseServerOptions = {}): {
  server: Server;
  dispatcher: ComputerUseToolDispatcher;
} {
  const dispatcher = new ComputerUseToolDispatcher(opts);

  const server = new Server(
    {
      name: "ag-computer-use",
      version: "0.1.0",
    },
    {
      capabilities: {
        tools: {},
      },
    }
  );

  server.setRequestHandler(ListToolsRequestSchema, async () => {
    return {
      tools: MCP_TOOL_DESCRIPTORS,
    };
  });

  server.setRequestHandler(CallToolRequestSchema, async (request) => {
    const toolName = request.params.name;
    const rawArgs = (request.params.arguments ?? {}) as Record<string, unknown>;
    return dispatcher.executeTool(toolName, rawArgs);
  });

  return { server, dispatcher };
}

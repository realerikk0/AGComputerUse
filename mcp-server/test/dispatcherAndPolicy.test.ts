import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { DaemonClient } from "../src/daemonClient.js";
import { evaluatePreToolUsePayload } from "../src/policyCli.js";
import { PolicyGuard } from "../src/policyGuard.js";
import { ComputerUseToolDispatcher } from "../src/server.js";
import type { WindowInfoDTO, WindowStateDTO } from "../src/types.js";

const __testDir = path.dirname(fileURLToPath(import.meta.url));
const PRE_TOOL_GUARD_SCRIPT = path.resolve(
  __testDir,
  "../../../antigravity-plugin/scripts/pre-tool-guard.mjs"
);

function runHookAsync(
  env: NodeJS.ProcessEnv,
  payload: unknown
): Promise<{ status: number | null; stdout: string; stderr: string }> {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [PRE_TOOL_GUARD_SCRIPT], {
      env,
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (d) => (stdout += d.toString("utf8")));
    child.stderr.on("data", (d) => (stderr += d.toString("utf8")));
    child.on("error", reject);
    child.on("close", (code) => resolve({ status: code, stdout, stderr }));
    child.stdin.end(JSON.stringify(payload));
  });
}

const MOCK_JPEG_B64 = Buffer.from([0xff, 0xd8, 0xff, 0xd9]).toString("base64");

function makeWindow(
  windowId: number,
  bundleId: string,
  appName: string,
  tier: WindowInfoDTO["policy_tier"]
): WindowInfoDTO {
  return {
    window_id: windowId,
    pid: 1000 + windowId,
    bundle_id: bundleId,
    app_name: appName,
    title: `${appName} Main Window`,
    bounds_screen: { x: 100, y: 100, width: 800, height: 600 },
    layer: 0,
    alpha: 1.0,
    is_minimized: false,
    is_on_screen: true,
    is_active_app: false,
    policy_tier: tier,
  };
}

describe("ComputerUseToolDispatcher policy guard, redaction, screenshot modes & zod validation", () => {
  it("blocks deny-listed and view_only write calls BEFORE forwarding action RPCs to daemon", async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "agcu-pol-"));
    const socketPath = path.join(dir, "daemon.sock");
    const forwardedMethods: string[] = [];

    const windowsById: Record<number, WindowInfoDTO> = {
      101: makeWindow(101, "com.1password.1password", "1Password", "deny"),
      102: makeWindow(102, "com.apple.SystemSettings", "System Settings", "deny"),
      103: makeWindow(103, "com.apple.Safari", "Safari", "view_only"),
      104: makeWindow(104, "com.apple.Notes", "Notes", "allow"),
    };

    const server = net.createServer((conn) => {
      conn.setEncoding("utf8");
      let buf = "";
      conn.on("data", (chunk: string) => {
        buf += chunk;
        let idx;
        while ((idx = buf.indexOf("\n")) !== -1) {
          const line = buf.slice(0, idx).trim();
          buf = buf.slice(idx + 1);
          if (!line) continue;
          const req = JSON.parse(line) as {
            id: number;
            method: string;
            params: Record<string, unknown>;
          };
          forwardedMethods.push(req.method);

          if (req.method === "resolve_window") {
            const win = windowsById[Number(req.params.window_id)];
            conn.write(JSON.stringify({ jsonrpc: "2.0", id: req.id, result: win }) + "\n");
            continue;
          }

          if (req.method === "get_window_state") {
            const win = windowsById[Number(req.params.window_id)]!;
            const mode = String(req.params.screenshot_mode ?? "none");
            const state: WindowStateDTO = {
              snapshot_id: "snap_test_1",
              captured_at: new Date().toISOString(),
              window: win,
              coordinate_space: {
                window_bounds_screen: win.bounds_screen,
                window_size_points: { width: 800, height: 600 },
                display_backing_scale: 2.0,
                image_size_px: { width: 800, height: 600 },
                px_per_point: { x: 1, y: 1 },
                element_rect_space: "window_points",
                default_input_space: "window_points",
              },
              tree: [
                {
                  ref_id: "e1",
                  role: "AXSecureTextField",
                  title: "Master Password",
                  value: "super-secret-password",
                  enabled: true,
                  focused: false,
                  actions: ["AXConfirm"],
                  depth: 0,
                },
                {
                  ref_id: "e2",
                  role: "AXTextField",
                  title: "API Key",
                  value: "my-raw-api-secret",
                  enabled: true,
                  focused: false,
                  actions: [],
                  depth: 0,
                },
                {
                  ref_id: null,
                  role: "AXStaticText",
                  title: "Header Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
                  value: "sk-proj1234567890abcdefghijkl",
                  enabled: true,
                  focused: false,
                  actions: [],
                  depth: 0,
                },
              ],
              interactive_ref_count: 2,
              total_emitted_nodes: 3,
              truncated: false,
              electron_accessibility_activated: false,
              screenshot:
                mode === "none"
                  ? null
                  : {
                      mode,
                      mime_type: "image/jpeg",
                      width_px: 800,
                      height_px: 600,
                      base64_data: MOCK_JPEG_B64,
                    },
            };
            conn.write(JSON.stringify({ jsonrpc: "2.0", id: req.id, result: state }) + "\n");
            continue;
          }

          conn.write(
            JSON.stringify({
              jsonrpc: "2.0",
              id: req.id,
              result: {
                success: true,
                tier_used: "tier1_ax",
                action: req.method,
                window_id: Number(req.params.window_id),
                target_bundle_id: "com.apple.Notes",
              },
            }) + "\n"
          );
        }
      });
    });

    await new Promise<void>((r) => server.listen(socketPath, () => r()));
    const daemonClient = new DaemonClient({ runtimeDir: dir, socketPath });
    const policyGuard = new PolicyGuard(path.join(dir, "nonexistent-default-policy.json"));
    const dispatcher = new ComputerUseToolDispatcher({
      daemonClient,
      policyGuard,
      screenshotTempDir: path.join(dir, "shots"),
      env: {},
    });

    try {
      // 1. 1Password (`deny`) blocked on get_window_state before forwarding get_window_state
      const denyRead = await dispatcher.executeTool("get_window_state", { window_id: 101 });
      assert.equal(denyRead.isError, true);
      assert.match((denyRead.content[0] as { text: string }).text, /POLICY_DENIED/);
      assert.deepEqual(forwardedMethods, ["resolve_window"]);

      // 2. Hardcoded floor (`com.apple.SystemSettings`) blocked on bg_click before forwarding bg_click
      forwardedMethods.length = 0;
      const floorWrite = await dispatcher.executeTool("bg_click", {
        window_id: 102,
        x: 50,
        y: 50,
      });
      assert.equal(floorWrite.isError, true);
      assert.match((floorWrite.content[0] as { text: string }).text, /hardcoded system security floor/);
      assert.deepEqual(forwardedMethods, ["resolve_window"]);

      // 3. Safari (`view_only`) blocks bg_click before forwarding, but ALLOWS get_window_state
      forwardedMethods.length = 0;
      const safariWrite = await dispatcher.executeTool("bg_click", {
        window_id: 103,
        x: 120,
        y: 80,
      });
      assert.equal(safariWrite.isError, true);
      assert.match((safariWrite.content[0] as { text: string }).text, /view_only/);
      assert.deepEqual(forwardedMethods, ["resolve_window"]);

      // 4. Default screenshot_mode ("file") + sensitive AX value redaction on Safari read
      const safariReadFile = await dispatcher.executeTool("get_window_state", {
        window_id: 103,
      });
      assert.notEqual(safariReadFile.isError, true);
      assert.equal(safariReadFile.content.length, 1);
      const parsedFileState = JSON.parse(
        (safariReadFile.content[0] as { text: string }).text
      ) as WindowStateDTO;
      assert.equal(parsedFileState.screenshot?.mode, "file");
      assert.ok(parsedFileState.screenshot?.path && fs.existsSync(parsedFileState.screenshot.path));
      assert.equal(parsedFileState.screenshot?.base64_data, undefined);

      // Verify sensitive field redaction!
      assert.equal(parsedFileState.tree[0]?.value, "[REDACTED_SECURE_FIELD]");
      assert.equal(parsedFileState.tree[1]?.value, "[REDACTED_SENSITIVE_FIELD]");
      assert.equal(parsedFileState.tree[2]?.value, "[REDACTED_TOKEN]");
      assert.match(parsedFileState.tree[2]?.title ?? "", /\[REDACTED_TOKEN\]/);

      // 5. Inline screenshot_mode emits [TextContent, ImageContent] without base64 duplication in JSON
      const safariReadInline = await dispatcher.executeTool("get_window_state", {
        window_id: 103,
        screenshot_mode: "inline",
      });
      assert.equal(safariReadInline.content.length, 2);
      assert.equal(safariReadInline.content[0]?.type, "text");
      assert.equal(safariReadInline.content[1]?.type, "image");
      assert.equal((safariReadInline.content[1] as { data: string }).data, MOCK_JPEG_B64);
      assert.doesNotMatch((safariReadInline.content[0] as { text: string }).text, new RegExp(MOCK_JPEG_B64));

      // 6. None screenshot_mode emits [TextContent] with screenshot: null
      const safariReadNone = await dispatcher.executeTool("get_window_state", {
        window_id: 103,
        screenshot_mode: "none",
      });
      assert.equal(safariReadNone.content.length, 1);
      const parsedNoneState = JSON.parse(
        (safariReadNone.content[0] as { text: string }).text
      ) as WindowStateDTO;
      assert.equal(parsedNoneState.screenshot, null);

      // 7. Zod validation catches invalid parameters
      const badAct = await dispatcher.executeTool("act_element", {
        window_id: 104,
        ref_id: "e1",
        action: "set_value",
        // missing value!
      });
      assert.equal(badAct.isError, true);
      assert.match((badAct.content[0] as { text: string }).text, /INVALID_TOOL_INPUT/);

      const badRef = await dispatcher.executeTool("act_element", {
        window_id: 104,
        ref_id: "button_5",
        action: "press",
      });
      assert.equal(badRef.isError, true);

      // 8. PreToolUse CLI evaluator handles both eager and lazy call_mcp_tool payloads
      const unrelatedLazy = await evaluatePreToolUsePayload(
        {
          toolCall: {
            name: "call_mcp_tool",
            args: { ServerName: "colab-mcp", ToolName: "open_colab", Arguments: {} },
          },
        },
        { policyGuard, daemonClient }
      );
      assert.equal(unrelatedLazy.decision, "allow");

      const lazySafariClick = await evaluatePreToolUsePayload(
        {
          toolCall: {
            name: "call_mcp_tool",
            args: {
              ServerName: "ag-computer-use",
              ToolName: "bg_click",
              Arguments: { window_id: 103, x: 10, y: 10 },
            },
          },
        },
        { policyGuard, daemonClient }
      );
      assert.equal(lazySafariClick.decision, "deny");

      const eagerNotesForeground = await evaluatePreToolUsePayload(
        {
          toolCall: {
            name: "mcp_ag-computer-use_act_element",
            args: {
              window_id: 104,
              ref_id: "e1",
              action: "press",
              allow_foreground: true,
            },
          },
        },
        { policyGuard, daemonClient }
      );
      assert.equal(eagerNotesForeground.decision, "ask");

      // 9. AG_CU_SCREENSHOT_MODE env var overrides default mode when screenshot_mode is omitted
      const envInlineDispatcher = new ComputerUseToolDispatcher({
        daemonClient,
        policyGuard,
        screenshotTempDir: path.join(dir, "shots"),
        env: { AG_CU_SCREENSHOT_MODE: "inline" },
      });
      const envInlineRes = await envInlineDispatcher.executeTool("get_window_state", {
        window_id: 103,
      });
      assert.equal(envInlineRes.content.length, 2);
      assert.equal(envInlineRes.content[1]?.type, "image");

      const envNoneDispatcher = new ComputerUseToolDispatcher({
        daemonClient,
        policyGuard,
        screenshotTempDir: path.join(dir, "shots"),
        env: { AG_CU_SCREENSHOT_MODE: "none" },
      });
      const envNoneRes = await envNoneDispatcher.executeTool("get_window_state", {
        window_id: 103,
      });
      assert.equal(envNoneRes.content.length, 1);
      const parsedEnvNone = JSON.parse(
        (envNoneRes.content[0] as { text: string }).text
      ) as WindowStateDTO;
      assert.equal(parsedEnvNone.screenshot, null);

      // 10. Zod bounds block huge scroll/window coordinates that would trap Int32 in Swift
      const hugeScroll = await dispatcher.executeTool("bg_scroll", {
        window_id: 104,
        x: 10,
        y: 10,
        delta_y: 1e12,
      });
      assert.equal(hugeScroll.isError, true);
      assert.match((hugeScroll.content[0] as { text: string }).text, /INVALID_TOOL_INPUT/);

      const hugeMove = await dispatcher.executeTool("manage_window", {
        window_id: 104,
        operation: "move",
        x: 1e12,
        y: 10,
      });
      assert.equal(hugeMove.isError, true);
      assert.match((hugeMove.content[0] as { text: string }).text, /INVALID_TOOL_INPUT/);

      // 11. PreToolUse guard script fails CLOSED on typo'd default_tier and matches Marketplace hash prefixes
      const typoPolicyPath = path.join(dir, "typo-policy.json");
      fs.writeFileSync(
        typoPolicyPath,
        JSON.stringify({ version: 1, default_tier: "alow", rules: { allow: ["com.apple.Notes"] } }),
        "utf8"
      );
      const typoRun = await runHookAsync(
        {
          ...process.env,
          AG_CU_RUNTIME_DIR: dir,
          AG_CU_POLICY_PATH: typoPolicyPath,
        },
        {
          toolCall: {
            name: "mcp_-1870732469773246571_ag-computer-use_bg_click",
            args: { window_id: 104, x: 10, y: 10 },
          },
        }
      );
      assert.equal(typoRun.status, 0);
      const typoDecision = JSON.parse(typoRun.stdout.trim()) as { decision: string };
      assert.equal(
        typoDecision.decision,
        "deny",
        "Malformed default_tier must fail closed to deny in pre-tool-guard.mjs"
      );

      // 12. Marketplace hash-prefixed call_mcp_tool must still enforce view_only deny on Safari
      const hashLazyRun = await runHookAsync(
        {
          ...process.env,
          AG_CU_RUNTIME_DIR: dir,
          AG_CU_POLICY_PATH: path.join(dir, "nonexistent.json"),
        },
        {
          toolCall: {
            name: "call_mcp_tool",
            args: {
              ServerName: "-1870732469773246571_ag-computer-use",
              ToolName: "bg_click",
              Arguments: { window_id: 103, x: 10, y: 10 },
            },
          },
        }
      );
      assert.equal(hashLazyRun.status, 0);
      const hashDecision = JSON.parse(hashLazyRun.stdout.trim()) as { decision: string };
      assert.equal(hashDecision.decision, "deny");

      // 13. Hardcoded deny floor covers CoreAuthUI & empty bundleId owner fallback
      assert.equal(policyGuard.classifyBundleId("com.apple.CoreAuthUI"), "deny");
      assert.equal(policyGuard.classifyBundleId("", "CoreAuthUI"), "deny");
    } finally {
      await daemonClient.close();
      await new Promise<void>((r) => server.close(() => r()));
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});

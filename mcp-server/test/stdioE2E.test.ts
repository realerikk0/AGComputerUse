import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
// Compiled server entrypoint at mcp-server/dist/index.js
const COMPILED_SERVER_ENTRY = path.resolve(__dirname, "../../dist/index.js");

const EXPECTED_TOOLS = [
  "health_check",
  "list_windows",
  "get_window_state",
  "act_element",
  "bg_click",
  "bg_type",
  "bg_key",
  "bg_scroll",
  "manage_window",
];

describe("End-to-End MCP Stdio Server (tools/list + tools/call against live AGComputerUseDaemon)", () => {
  it("discovers all 9 tools over real stdio and executes health_check + list_windows against live daemon", async () => {
    assert.ok(
      fs.existsSync(COMPILED_SERVER_ENTRY),
      `Compiled MCP server entrypoint missing at ${COMPILED_SERVER_ENTRY}`
    );

    const transport = new StdioClientTransport({
      command: process.execPath,
      args: [COMPILED_SERVER_ENTRY],
      env: {
        ...(process.env as Record<string, string>),
        AG_CU_SCREENSHOT_MODE: "none",
      },
    });

    const client = new Client(
      { name: "phase2-e2e-test-client", version: "0.1.0" },
      { capabilities: {} }
    );

    await client.connect(transport);

    try {
      // 1. Verify tools/list over real stdio
      const listResp = await client.listTools();
      const discoveredNames = listResp.tools.map((t) => t.name);
      assert.deepEqual(discoveredNames, EXPECTED_TOOLS);

      // 2. Verify tools/call -> health_check against live AGComputerUseDaemon.app
      const runtimeApp = path.join(
        os.homedir(),
        "Library",
        "Application Support",
        "AGComputerUse",
        "AGComputerUseDaemon.app"
      );

      if (fs.existsSync(runtimeApp)) {
        const healthCall = await client.callTool({
          name: "health_check",
          arguments: {},
        });
        assert.notEqual(healthCall.isError, true);
        const healthContent = healthCall.content as Array<{ type: string; text?: string }>;
        const healthJson = JSON.parse(healthContent[0]?.text ?? "{}") as {
          status: string;
          bundle_id: string;
          skylight: { tier2FocusWithoutRaiseAvailable: boolean };
        };
        assert.equal(healthJson.status, "ok");
        assert.equal(healthJson.bundle_id, "com.agcomputeruse.daemon");
        assert.equal(healthJson.skylight.tier2FocusWithoutRaiseAvailable, true);

        // 3. Verify tools/call -> list_windows over real stdio
        const winCall = await client.callTool({
          name: "list_windows",
          arguments: { include_minimized: true },
        });
        assert.notEqual(winCall.isError, true);
        const winContent = winCall.content as Array<{ type: string; text?: string }>;
        const windows = JSON.parse(winContent[0]?.text ?? "[]") as Array<{
          window_id: number;
          bundle_id: string;
        }>;
        assert.ok(Array.isArray(windows));

        // 4. Verify live get_window_state (inline ImageContent) on an on-screen non-deny window if TCC granted
        const healthFull = JSON.parse(healthContent[0]?.text ?? "{}") as {
          permissions?: { accessibility?: boolean; screen_recording?: boolean };
        };
        if (healthFull.permissions?.accessibility && healthFull.permissions?.screen_recording) {
          const hadCalcBefore = windows.some((w) => w.bundle_id === "com.apple.calculator");
          if (!hadCalcBefore) {
            execFileSync("/usr/bin/open", ["-g", "-a", "Calculator"]);
            await new Promise((r) => setTimeout(r, 350));
          }

          const onScreenResp = await client.callTool({
            name: "list_windows",
            arguments: { include_minimized: false },
          });
          const onScreenWins = JSON.parse(
            (onScreenResp.content as Array<{ text?: string }>)[0]?.text ?? "[]"
          ) as Array<{ window_id: number; bundle_id: string; policy_tier: string; is_minimized: boolean }>;

          const targetWin =
            onScreenWins.find((w) => w.bundle_id === "com.apple.calculator" && !w.is_minimized) ??
            onScreenWins.find((w) => w.policy_tier !== "deny" && !w.is_minimized);

          try {
            if (targetWin) {
              const inlineStateResp = await client.callTool({
                name: "get_window_state",
                arguments: { window_id: targetWin.window_id, screenshot_mode: "inline" },
              });
              assert.notEqual(
                inlineStateResp.isError,
                true,
                `get_window_state inline failed: ${JSON.stringify(inlineStateResp.content)}`
              );
              const inlineBlocks = inlineStateResp.content as Array<{
                type: string;
                mimeType?: string;
                data?: string;
              }>;
              assert.equal(inlineBlocks.length, 2);
              assert.equal(inlineBlocks[0]?.type, "text");
              assert.equal(inlineBlocks[1]?.type, "image");
              assert.equal(inlineBlocks[1]?.mimeType, "image/jpeg");
              assert.ok((inlineBlocks[1]?.data?.length ?? 0) > 100);
            }
          } finally {
            if (!hadCalcBefore && targetWin?.bundle_id === "com.apple.calculator") {
              await client
                .callTool({
                  name: "manage_window",
                  arguments: { window_id: targetWin.window_id, operation: "close" },
                })
                .catch(() => {});
            }
          }
        }

        // 5. Verify Zod schema error returned cleanly over stdio
        const invalidCall = await client.callTool({
          name: "bg_click",
          arguments: { window_id: -5, x: 10, y: 20 },
        });
        assert.equal(invalidCall.isError, true);
      }
    } finally {
      await client.close();
    }
  });

  it("exits cleanly on stdin EOF without leaking an orphaned process", async () => {
    const child = spawn(process.execPath, [COMPILED_SERVER_ENTRY], {
      stdio: ["pipe", "pipe", "pipe"],
    });

    const exited = await new Promise<number | null>((resolve, reject) => {
      const timer = setTimeout(() => {
        child.kill("SIGKILL");
        reject(new Error("MCP server failed to exit after stdin EOF"));
      }, 3_000);

      child.once("exit", (code) => {
        clearTimeout(timer);
        resolve(code);
      });

      child.stdin.end();
    });

    assert.equal(exited, 0);
  });
});

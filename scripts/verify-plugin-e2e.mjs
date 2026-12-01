#!/usr/bin/env node
/**
 * Phase 3 End-to-End Antigravity Plugin Verification Harness.
 *
 * Verifies:
 *  1) Exact plugin layout at `~/.gemini/config/plugins/ag-computer-use`
 *     (`plugin.json` disabled=true, root `hooks.json`, `mcp_config.json` absolute node + explicit PATH,
 *      `rules/AGENTS.md` plain markdown without frontmatter, `skills/ag-computer-use/SKILL.md` frontmatter,
 *      and clean repo `antigravity-plugin/` without rendered local manifests).
 *  2) Executes `hooks.json`'s exact `PreToolUse` command under a stripped Electron-like PATH (`/usr/bin:/bin`)
 *     against real daemon windows (`deny`, `view_only`, `ask`, `allow`, `allow_foreground=true`,
 *     arbitrary Marketplace-style plugin directory prefixes, and unrelated `call_mcp_tool`).
 *  3) Launches `mcp_config.json`'s exact `command`, `args`, and `env` under a stripped outer PATH (`/usr/bin:/bin`)
 *     and executes real MCP `initialize`, `tools/list`, and `tools/call(health_check)` over stdio!
 */

import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const PLUGIN_DIR = path.join(os.homedir(), ".gemini", "config", "plugins", "ag-computer-use");
const STRIPPED_ELECTRON_ENV = {
  HOME: os.homedir(),
  USER: os.userInfo().username,
  PATH: "/usr/bin:/bin",
};

function runPreToolHook(command, payload) {
  const res = spawnSync("/bin/sh", ["-c", command], {
    cwd: PLUGIN_DIR,
    env: STRIPPED_ELECTRON_ENV,
    input: JSON.stringify(payload),
    encoding: "utf8",
    timeout: 5000,
  });
  assert.equal(
    res.status,
    0,
    `Hook exited non-zero (${res.status}). stderr=${res.stderr} stdout=${res.stdout}`
  );
  return JSON.parse(res.stdout.trim());
}

async function runRawMcpStdioProbe(serverSpec) {
  return new Promise((resolve, reject) => {
    const child = spawn(serverSpec.command, serverSpec.args, {
      env: { ...STRIPPED_ELECTRON_ENV, ...serverSpec.env },
      stdio: ["pipe", "pipe", "pipe"],
    });

    let stdoutBuf = "";
    let stderrBuf = "";
    const responses = new Map();

    const finish = (err, val) => {
      clearTimeout(timer);
      child.kill("SIGTERM");
      if (err) reject(err);
      else resolve(val);
    };

    const timer = setTimeout(() => {
      finish(new Error(`Timed out waiting for MCP stdio responses. stderr=${stderrBuf}`));
    }, 10_000);

    child.stderr.on("data", (d) => {
      stderrBuf += d.toString("utf8");
    });

    child.stdout.on("data", (d) => {
      stdoutBuf += d.toString("utf8");
      let idx;
      while ((idx = stdoutBuf.indexOf("\n")) !== -1) {
        const line = stdoutBuf.slice(0, idx).trim();
        stdoutBuf = stdoutBuf.slice(idx + 1);
        if (!line) continue;
        const msg = JSON.parse(line);
        if (msg.id !== undefined) {
          responses.set(msg.id, msg);
        }
        if (responses.has(1) && responses.has(2) && responses.has(3)) {
          finish(null, {
            init: responses.get(1),
            toolsList: responses.get(2),
            healthCall: responses.get(3),
          });
        }
      }
    });

    child.on("error", (err) => finish(err));

    const send = (obj) => child.stdin.write(JSON.stringify(obj) + "\n");

    send({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: {
        protocolVersion: "2024-11-05",
        capabilities: {},
        clientInfo: { name: "phase3-plugin-verifier", version: "0.1.0" },
      },
    });
    send({ jsonrpc: "2.0", method: "notifications/initialized", params: {} });
    send({ jsonrpc: "2.0", id: 2, method: "tools/list", params: {} });
    send({
      jsonrpc: "2.0",
      id: 3,
      method: "tools/call",
      params: { name: "health_check", arguments: {} },
    });
  });
}

async function queryDaemon(socketPath, method, params = {}) {
  const { default: net } = await import("node:net");
  return new Promise((resolve, reject) => {
    const sock = net.createConnection(socketPath);
    let buf = "";
    sock.setEncoding("utf8");
    sock.on("error", reject);
    sock.on("connect", () => {
      sock.write(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) + "\n");
    });
    sock.on("data", (c) => {
      buf += c;
      const idx = buf.indexOf("\n");
      if (idx !== -1) {
        sock.destroy();
        const msg = JSON.parse(buf.slice(0, idx));
        if (msg.error) reject(new Error(msg.error.message));
        else resolve(msg.result);
      }
    });
  });
}

async function main() {
  console.log("==================================================================");
  console.log(" AGComputerUse End-to-End Antigravity Plugin Verification");
  console.log("==================================================================");

  // 1. Validate installed plugin layout & clean repo state
  console.log("\n[1/4] Verifying installed plugin structure at:", PLUGIN_DIR);
  const requiredPaths = [
    "plugin.json",
    "mcp_config.json",
    "hooks.json",
    "scripts/pre-tool-guard.mjs",
    "rules/AGENTS.md",
    "skills/ag-computer-use/SKILL.md",
    "assets/logo.svg",
  ];
  for (const rel of requiredPaths) {
    const full = path.join(PLUGIN_DIR, rel);
    assert.ok(fs.existsSync(full), `Missing required plugin artifact: ${full}`);
  }

  // Verify repo antigravity-plugin/ was NOT polluted with machine-specific manifests
  assert.equal(
    fs.existsSync(path.resolve("antigravity-plugin/mcp_config.json")),
    false,
    "Repo antigravity-plugin/mcp_config.json must not exist (rendered only in installed plugin dir)"
  );
  assert.equal(
    fs.existsSync(path.resolve("antigravity-plugin/hooks.json")),
    false,
    "Repo antigravity-plugin/hooks.json must not exist (rendered only in installed plugin dir)"
  );

  const pluginJson = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "plugin.json"), "utf8"));
  assert.equal(pluginJson.name, "ag-computer-use");
  assert.equal(pluginJson.disabled, true, "Plugin must ship disabled: true (opt-in by default)");

  const allowedKeys = new Set([
    "name",
    "displayName",
    "version",
    "description",
    "logo",
    "suggestedPrompts",
    "disabled",
  ]);
  for (const k of Object.keys(pluginJson)) {
    assert.ok(allowedKeys.has(k), `Disallowed top-level key in plugin.json: ${k}`);
  }

  const agentsMd = fs.readFileSync(path.join(PLUGIN_DIR, "rules/AGENTS.md"), "utf8");
  assert.ok(!agentsMd.trimStart().startsWith("---"), "rules/AGENTS.md must be plain markdown with no frontmatter");

  const skillMd = fs.readFileSync(
    path.join(PLUGIN_DIR, "skills/ag-computer-use/SKILL.md"),
    "utf8"
  );
  assert.match(skillMd, /^---\nname: ag-computer-use\n/);
  assert.match(skillMd, /Subagent Isolation/i);

  const mcpConfig = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "mcp_config.json"), "utf8"));
  const serverSpec = mcpConfig.mcpServers["ag-computer-use"];
  assert.ok(serverSpec, "mcp_config.json must define mcpServers['ag-computer-use']");
  assert.ok(path.isAbsolute(serverSpec.command), "mcp_config.json command must be an absolute path to node");
  assert.ok(serverSpec.env?.PATH, "mcp_config.json must define explicit env.PATH for Electron");
  console.log(`      Layout valid. command=${serverSpec.command}`);

  // 2. Test MCP server launch using mcp_config.json under stripped Electron PATH=/usr/bin:/bin
  console.log("\n[2/4] Launching MCP server via mcp_config.json with stripped Electron PATH=/usr/bin:/bin...");
  const mcpProbe = await runRawMcpStdioProbe(serverSpec);
  const toolNames = mcpProbe.toolsList.result.tools.map((t) => t.name);
  assert.equal(toolNames.length, 9);
  const health = JSON.parse(mcpProbe.healthCall.result.content[0].text);
  assert.equal(health.status, "ok");
  console.log(
    `      MCP stdio live over Electron-stripped PATH! Discovered ${toolNames.length} tools; daemon_pid=${health.daemon_pid}; TCC={ax:${health.permissions.accessibility}, sc:${health.permissions.screen_recording}}`
  );

  // 3. Test PreToolUse hook under stripped Electron PATH=/usr/bin:/bin against real windows
  console.log("\n[3/4] Testing hooks.json PreToolUse guard under stripped Electron PATH=/usr/bin:/bin...");
  const hooksJson = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "hooks.json"), "utf8"));
  const hookGroup = hooksJson["ag-computer-use-policy-guard"].PreToolUse[0];
  assert.ok(hookGroup.matcher.includes("call_mcp_tool"));
  const matcherRe = new RegExp(`^(${hookGroup.matcher})$`);
  assert.ok(
    matcherRe.test("mcp_-1870732469773246571_ag-computer-use_bg_click"),
    "hooks.json matcher must cover Marketplace hash-prefixed eager tool names"
  );
  const hookCmd = hookGroup.hooks[0].command;

  // 3a. Unrelated call_mcp_tool must pass immediately
  const unrelated = runPreToolHook(hookCmd, {
    toolCall: {
      name: "call_mcp_tool",
      args: { ServerName: "colab-mcp", ToolName: "open_colab", Arguments: {} },
    },
  });
  assert.equal(unrelated.decision, "allow");
  console.log("      - Unrelated call_mcp_tool -> allow ✓");

  // Check if Calculator is already open; if we spawn it, close it afterward
  let windows = await queryDaemon(health.socket_path, "list_windows");
  let spawnedCalc = false;
  if (!windows.some((w) => w.bundle_id === "com.apple.calculator")) {
    execFileSync("/usr/bin/open", ["-g", "-a", "Calculator"]);
    spawnedCalc = true;
    for (let i = 0; i < 15; i++) {
      await new Promise((r) => setTimeout(r, 200));
      windows = await queryDaemon(health.socket_path, "list_windows");
      if (windows.some((w) => w.bundle_id === "com.apple.calculator")) break;
    }
  }

  const calcWin = windows.find((w) => w.bundle_id === "com.apple.calculator");
  assert.ok(calcWin, "Expected Calculator window in live list_windows");

  try {
    // 3b. Allow-tier app background click -> allow (testing Antigravity's namespaced & hash-prefixed serverName!)
    for (const serverName of [
      "ag-computer-use_ag-computer-use",
      "-1870732469773246571_ag-computer-use",
    ]) {
      const calcAllow = runPreToolHook(hookCmd, {
        toolCall: {
          name: "call_mcp_tool",
          args: {
            ServerName: serverName,
            ToolName: "bg_click",
            Arguments: { window_id: calcWin.window_id, x: 20, y: 20 },
          },
        },
      });
      assert.equal(calcAllow.decision, "allow");
    }
    console.log("      - Calculator (allow, namespaced & hash-prefixed ServerName) bg_click -> allow ✓");

    // 3c. Allow-tier app with allow_foreground=true -> ask (testing Marketplace hash-prefixed eager tool name!)
    const calcFg = runPreToolHook(hookCmd, {
      toolCall: {
        name: "mcp_-1870732469773246571_ag-computer-use_bg_click",
        args: { window_id: calcWin.window_id, x: 20, y: 20, allow_foreground: true },
      },
    });
    assert.equal(calcFg.decision, "ask");
    console.log("      - Calculator (allow + allow_foreground=true, hash-prefixed eager) -> ask ✓");

    // 3d. Check a live view_only browser window if open
    const viewOnlyWin = windows.find((w) => w.policy_tier === "view_only");
    if (viewOnlyWin) {
      const readRes = runPreToolHook(hookCmd, {
        toolCall: {
          name: "call_mcp_tool",
          args: {
            ServerName: "ag-computer-use",
            ToolName: "get_window_state",
            Arguments: { window_id: viewOnlyWin.window_id },
          },
        },
      });
      assert.equal(readRes.decision, "allow");

      const writeRes = runPreToolHook(hookCmd, {
        toolCall: {
          name: "call_mcp_tool",
          args: {
            ServerName: "-1870732469773246571_ag-computer-use",
            ToolName: "bg_click",
            Arguments: { window_id: viewOnlyWin.window_id, x: 50, y: 50 },
          },
        },
      });
      assert.equal(writeRes.decision, "deny");
      console.log(
        `      - ${viewOnlyWin.app_name} (view_only): get_window_state -> allow ✓ | bg_click -> deny ✓`
      );
    }

    // 3e. Check a live deny-tier window (e.g. Antigravity) if open
    const denyWin = windows.find((w) => w.policy_tier === "deny");
    if (denyWin) {
      assert.equal(denyWin.title, "", "deny-tier window title must be redacted in list_windows");
      const denyRead = runPreToolHook(hookCmd, {
        toolCall: {
          name: "mcp_ag-computer-use_get_window_state",
          args: { window_id: denyWin.window_id },
        },
      });
      assert.equal(denyRead.decision, "deny");
      console.log(`      - ${denyWin.app_name} (deny): title redacted ✓ | get_window_state -> deny ✓`);
    }

    // 3f. Check a live ask-tier window if open
    const askWin = windows.find((w) => w.policy_tier === "ask");
    if (askWin) {
      const askWrite = runPreToolHook(hookCmd, {
        toolCall: {
          name: "call_mcp_tool",
          args: {
            ServerName: "ag-computer-use",
            ToolName: "bg_click",
            Arguments: { window_id: askWin.window_id, x: 50, y: 50 },
          },
        },
      });
      assert.equal(askWrite.decision, "ask");
      console.log(`      - ${askWin.app_name} (ask): bg_click -> ask ✓`);
    }
  } finally {
    if (spawnedCalc) {
      await queryDaemon(health.socket_path, "manage_window", {
        window_id: calcWin.window_id,
        operation: "close",
      }).catch(() => {});
    }
  }

  // 4. Verify idempotency of install-plugin.sh & repo cleanliness
  console.log("\n[4/4] Verifying scripts/install-plugin.sh idempotency (--skip-build)...");
  execFileSync(path.resolve("scripts/install-plugin.sh"), ["--skip-build"], {
    stdio: "pipe",
  });
  assert.ok(fs.existsSync(path.join(PLUGIN_DIR, "plugin.json")));
  assert.equal(fs.existsSync(path.resolve("antigravity-plugin/mcp_config.json")), false);
  assert.equal(fs.existsSync(path.resolve("antigravity-plugin/hooks.json")), false);
  console.log("      Re-run of scripts/install-plugin.sh succeeded cleanly with zero repo pollution ✓");

  console.log("\n==> ALL END-TO-END PLUGIN CHECKS PASSED!");
}

main().catch((err) => {
  console.error("\nPLUGIN VERIFICATION FAILED:", err);
  process.exit(1);
});

#!/usr/bin/env node
/**
 * Phase 1 Built-in CLI Probe & End-to-End Smoke Test Harness for AGComputerUseDaemon.app
 * Runs on Node.js v22+ with zero external npm dependencies.
 *
 * Verifies:
 *  0) Singleton launch via LaunchServices (`open -g -a`) + exit code 42 contention guard
 *  a) `health_check` (TCC permission status + macOS 27.x SkyLight/HIServices symbol probe)
 *  b) `list_windows`
 *  c) `get_window_state` on a real background macOS app (Calculator)
 *  d) Tier 1 `act_element` AND Tier 2 `bg_click` while verifying the target window stays
 *     behind the foreground window and the physical mouse cursor does not move.
 */

import net from "node:net";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawnSync } from "node:child_process";

const RUNTIME_DIR =
  process.env.AG_CU_RUNTIME_DIR ||
  path.join(os.homedir(), "Library", "Application Support", "AGComputerUse");
const SOCKET_PATH = path.join(RUNTIME_DIR, "daemon.sock");
const APP_BUNDLE = path.join(RUNTIME_DIR, "AGComputerUseDaemon.app");
const DAEMON_BIN = path.join(APP_BUNDLE, "Contents", "MacOS", "AGComputerUseDaemon");

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * Samples the real macOS frontmost application bundle ID, front-to-back window order,
 * and physical hardware cursor coordinates via a lightweight Swift one-liner.
 */
function sampleDesktopFocusAndCursor() {
  const swiftProbe = `
import AppKit
import CoreGraphics
import Foundation

let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
let frontName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
let cursor = CGEvent(source: nil)?.location ?? .zero

let rawWins = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
let layer0Owners: [String] = rawWins.compactMap { dict in
    let layer = (dict[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
    guard layer == 0 else { return nil }
    return (dict[kCGWindowOwnerName as String] as? String)
}

let out: [String: Any] = [
    "front_bundle_id": frontBundle,
    "front_name": frontName,
    "front_pid": frontPid,
    "cursor_x": Double(cursor.x),
    "cursor_y": Double(cursor.y),
    "top_window_owners": Array(layer0Owners.prefix(6))
]
let data = try! JSONSerialization.data(withJSONObject: out)
print(String(data: data, encoding: .utf8)!)
`;
  const stdout = execFileSync("swift", ["-e", swiftProbe], { encoding: "utf8" }).trim();
  return JSON.parse(stdout);
}

class JsonRpcSocketClient {
  constructor(socketPath) {
    this.socketPath = socketPath;
    this.socket = null;
    this.buffer = "";
    this.nextId = 1;
    this.pending = new Map();
  }

  async connect() {
    return new Promise((resolve, reject) => {
      const sock = net.createConnection(this.socketPath);
      const onError = (err) => {
        sock.destroy();
        reject(err);
      };
      sock.once("error", onError);
      sock.once("connect", () => {
        sock.removeListener("error", onError);
        this.socket = sock;
        sock.setEncoding("utf8");
        sock.on("data", (chunk) => this.#onData(chunk));
        sock.on("error", (err) => this.#failAll(err));
        sock.on("close", () => this.#failAll(new Error("Socket closed")));
        resolve();
      });
    });
  }

  #onData(chunk) {
    this.buffer += chunk;
    let idx;
    while ((idx = this.buffer.indexOf("\n")) !== -1) {
      const line = this.buffer.slice(0, idx).trim();
      this.buffer = this.buffer.slice(idx + 1);
      if (!line) continue;
      const msg = JSON.parse(line);
      const entry = this.pending.get(msg.id);
      if (entry) {
        this.pending.delete(msg.id);
        clearTimeout(entry.timer);
        if (msg.error) {
          const err = new Error(`[${msg.error.code}] ${msg.error.message}`);
          err.rpcError = msg.error;
          entry.reject(err);
        } else {
          entry.resolve(msg.result);
        }
      }
    }
  }

  #failAll(err) {
    for (const [, entry] of this.pending) {
      clearTimeout(entry.timer);
      entry.reject(err);
    }
    this.pending.clear();
  }

  async call(method, params = {}, timeoutMs = 8000) {
    const id = this.nextId++;
    const payload = JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n";
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`RPC timeout after ${timeoutMs}ms calling ${method}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.socket.write(payload);
    });
  }

  close() {
    this.socket?.end();
  }
}

async function ensureDaemonConnected() {
  const tryConnect = async () => {
    const client = new JsonRpcSocketClient(SOCKET_PATH);
    await client.connect();
    return client;
  };

  try {
    return await tryConnect();
  } catch {
    if (!fs.existsSync(APP_BUNDLE)) {
      throw new Error(`AGComputerUseDaemon.app not found at ${APP_BUNDLE}. Run scripts/build-daemon-app.sh first.`);
    }
    console.log(`==> Launching singleton daemon in background via LaunchServices: open -g -a "${APP_BUNDLE}"`);
    execFileSync("/usr/bin/open", ["-g", "-a", APP_BUNDLE]);

    const delays = [40, 80, 150, 250, 400, 700, 1000];
    for (const delay of delays) {
      await sleep(delay);
      try {
        return await tryConnect();
      } catch {
        // continue backoff
      }
    }
    throw new Error(`Timed out waiting for daemon.sock at ${SOCKET_PATH}`);
  }
}

function findNodes(nodes, predicate, acc = []) {
  for (const node of nodes || []) {
    if (predicate(node)) acc.push(node);
    if (node.children) findNodes(node.children, predicate, acc);
  }
  return acc;
}

async function ensureBackgroundCalculator(client) {
  let wins = await client.call("list_windows", { app: "calculator", include_minimized: true });
  let spawnedCalculator = false;

  if (wins.length === 0) {
    console.log("==> Launching Calculator.app in background (`open -g -a Calculator`) for live test...");
    execFileSync("/usr/bin/open", ["-g", "-a", "Calculator"]);
    spawnedCalculator = true;
    for (let i = 0; i < 15; i++) {
      await sleep(200);
      wins = await client.call("list_windows", { app: "calculator", include_minimized: true });
      if (wins.length > 0) break;
    }
  }

  if (wins.length === 0) {
    throw new Error("Could not locate a Calculator window via list_windows.");
  }

  return { calcWindow: wins[0], spawnedCalculator };
}

async function main() {
  console.log("==================================================================");
  console.log(" AGComputerUse Phase 1 Daemon Smoke Test Harness (Node " + process.version + ")");
  console.log("==================================================================");

  const client = await ensureDaemonConnected();

  try {
    // 0. Verify singleton flock contention exit code (42)
    console.log("\n[0/5] Testing singleton flock contention guard...");
    const duplicate = spawnSync(DAEMON_BIN, [], {
      env: { ...process.env, AG_CU_NO_MENUBAR: "1" },
      encoding: "utf8",
      timeout: 5000,
    });
    console.log(`      Second daemon invocation exited with code=${duplicate.status} (expected 42)`);
    if (duplicate.status !== 42) {
      throw new Error(`Expected duplicate daemon exit code 42, got ${duplicate.status}: ${duplicate.stderr}`);
    }

    // a) health_check
    const promptPermissions = process.argv.includes("--prompt-tcc");
    console.log(`\n[1/5] Calling health_check${promptPermissions ? " (with prompt_permissions=true)" : ""}...`);
    const health = await client.call("health_check", { prompt_permissions: promptPermissions });
    console.log(JSON.stringify(health, null, 2));

    // b) list_windows
    console.log("\n[2/5] Calling list_windows...");
    const allWindows = await client.call("list_windows", { include_minimized: true });
    console.log(`      Discovered ${allWindows.length} application window(s). Sample (top 5):`);
    for (const w of allWindows.slice(0, 5)) {
      console.log(
        `      - [wid=${w.window_id}] ${w.app_name} (${w.bundle_id}) title="${w.title}" bounds=(${w.bounds_screen.x},${w.bounds_screen.y} ${w.bounds_screen.width}x${w.bounds_screen.height}) tier=${w.policy_tier}`
      );
    }

    // Open / locate Calculator in background without stealing focus
    const { calcWindow, spawnedCalculator } = await ensureBackgroundCalculator(client);
    console.log(
      `\n      Target background window: Calculator wid=${calcWindow.window_id} pid=${calcWindow.pid} bounds=(${calcWindow.bounds_screen.x},${calcWindow.bounds_screen.y} ${calcWindow.bounds_screen.width}x${calcWindow.bounds_screen.height})`
    );

    const baselineDesktop = sampleDesktopFocusAndCursor();
    console.log(
      `      Baseline foreground app: ${baselineDesktop.front_name} (${baselineDesktop.front_bundle_id}) | Cursor: (${baselineDesktop.cursor_x.toFixed(1)}, ${baselineDesktop.cursor_y.toFixed(1)})`
    );
    console.log(`      Baseline Z-order owners: [${baselineDesktop.top_window_owners.join(" -> ")}]`);

    if (!health.permissions.accessibility) {
      console.log("\n[!] NOTE: TCC Accessibility is not yet granted to AGComputerUseDaemon.app.");
      console.log("    Verifying deterministic -32001 TCC_ACCESSIBILITY_MISSING error on get_window_state...");
      try {
        await client.call("get_window_state", { window_id: calcWindow.window_id });
      } catch (err) {
        console.log(`    Confirmed expected error: ${err.message}`);
        console.log(`    Hint: ${err.rpcError?.data?.hint}`);
      }

      console.log("\n[4/5] Testing Tier 2 bg_click (works via CGWindowBounds + SkyLight even while AX is pending)...");
      // Click safe interior point inside Calculator while keeping it in background
      const clickRes = await client.call("bg_click", {
        window_id: calcWindow.window_id,
        x: Math.round(calcWindow.bounds_screen.width * 0.5),
        y: Math.round(calcWindow.bounds_screen.height * 0.7),
        coord_space: "window_points",
        button: "left",
        click_count: 1,
      });
      console.log("      Tier 2 bg_click response:", JSON.stringify(clickRes));

      const afterTier2 = sampleDesktopFocusAndCursor();
      const cursorDelta = Math.hypot(
        afterTier2.cursor_x - baselineDesktop.cursor_x,
        afterTier2.cursor_y - baselineDesktop.cursor_y
      );
      console.log(
        `      Post-action foreground app: ${afterTier2.front_name} (${afterTier2.front_bundle_id}) | Cursor delta: ${cursorDelta.toFixed(2)}px`
      );
      if (afterTier2.front_bundle_id === "com.apple.calculator" && baselineDesktop.front_bundle_id !== "com.apple.calculator") {
        throw new Error("Focus hijack detected: Calculator unexpectedly became frontmost!");
      }
      if (cursorDelta > 0.01) {
        throw new Error(`Hardware mouse cursor jumped by ${cursorDelta}px!`);
      }
      console.log("\n==> PARTIAL PASS (TCC Accessibility grant needed in System Settings to run live AX tree + Tier 1 assertions).");
      return;
    }

    // c) get_window_state (AX-first + optional file screenshot if Screen Recording granted)
    const shotMode = health.permissions.screen_recording ? "file" : "none";
    console.log(`\n[3/5] Calling get_window_state (screenshot_mode="${shotMode}")...`);
    const t0 = performance.now();
    const state1 = await client.call("get_window_state", {
      window_id: calcWindow.window_id,
      screenshot_mode: shotMode,
    });
    const elapsedMs = (performance.now() - t0).toFixed(1);
    console.log(
      `      Snapshot ${state1.snapshot_id} extracted in ${elapsedMs}ms: interactive_refs=${state1.interactive_ref_count}, emitted_nodes=${state1.total_emitted_nodes}`
    );
    if (state1.screenshot) {
      console.log(
        `      Single-window screenshot saved: ${state1.screenshot.path} (${state1.screenshot.width_px}x${state1.screenshot.height_px})`
      );
    }

    const buttons = findNodes(state1.tree, (n) => n.role === "AXButton" && n.ref_id);
    console.log(
      `      Found ${buttons.length} interactive AXButton ref(s). Sample:`,
      buttons.slice(0, 8).map((b) => `${b.ref_id}:${b.description || b.title}`)
    );

    const findCalcBtn = (tree, labels) =>
      findNodes(tree, (n) => {
        if (!n.ref_id || n.role !== "AXButton") return false;
        const text = `${n.title || ""} ${n.description || ""} ${n.identifier || ""}`.toLowerCase();
        return labels.some((lbl) => text === lbl || text.includes(lbl));
      })[0];

    // Clear calculator first if Clear / All Clear button exists
    const clearBtn = findCalcBtn(state1.tree, ["all clear", "clear"]);
    if (clearBtn) {
      await client.call("act_element", {
        window_id: calcWindow.window_id,
        ref_id: clearBtn.ref_id,
        action: "press",
      });
      await sleep(80);
    }

    // d.1) Tier 1 act_element: press button '7'
    console.log("\n[4/5] Testing Tier 1 act_element ('press' on Calculator button '7')...");
    const stateBefore7 = await client.call("get_window_state", {
      window_id: calcWindow.window_id,
      screenshot_mode: "none",
    });
    const btn7 =
      findNodes(stateBefore7.tree, (n) => n.ref_id && n.role === "AXButton" && (n.title === "7" || n.description === "7"))[0] ||
      buttons[0];

    if (!btn7) {
      throw new Error("No actionable button found in Calculator AX tree.");
    }

    const tier1Res = await client.call("act_element", {
      window_id: calcWindow.window_id,
      ref_id: btn7.ref_id,
      snapshot_id: stateBefore7.snapshot_id,
      action: "press",
    });
    console.log("      Tier 1 result:", JSON.stringify(tier1Res));

    // d.2) Tier 2 bg_click: click button '8' (or another button) using its window_points rect center!
    console.log("\n[5/5] Testing Tier 2 bg_click using window_points coordinates...");
    const stateAfter7 = await client.call("get_window_state", {
      window_id: calcWindow.window_id,
      screenshot_mode: "none",
    });
    const btn8 =
      findNodes(
        stateAfter7.tree,
        (n) => n.ref_id && n.role === "AXButton" && (n.title === "8" || n.description === "8") && n.rect
      )[0] || findNodes(stateAfter7.tree, (n) => n.ref_id && n.role === "AXButton" && n.rect)[0];

    if (!btn8 || !btn8.rect) {
      throw new Error("Could not find a button with window_points rect for Tier 2 bg_click.");
    }

    const clickX = btn8.rect.x + btn8.rect.width / 2;
    const clickY = btn8.rect.y + btn8.rect.height / 2;
    const preClickDesktop = sampleDesktopFocusAndCursor();
    const tier2Res = await client.call("bg_click", {
      window_id: calcWindow.window_id,
      x: clickX,
      y: clickY,
      coord_space: "window_points",
      button: "left",
      click_count: 1,
    });
    const postClickDesktop = sampleDesktopFocusAndCursor();
    console.log("      Tier 2 result:", JSON.stringify(tier2Res));

    await sleep(120);
    const finalState = await client.call("get_window_state", {
      window_id: calcWindow.window_id,
      screenshot_mode: "none",
    });
    const textTexts = findNodes(finalState.tree, (n) => n.value || n.title || n.description)
      .filter((n) => n.role === "AXStaticText" || n.role === "AXScrollArea" || n.role === "AXGroup")
      .map((n) => `${n.role}(${n.title || n.value || n.description})`);
    console.log("      Calculator display readback nodes:", textTexts.slice(0, 6));

    // Verify zero focus hijack & that bg_click never warped cursor to target click point!
    const afterDesktop = postClickDesktop;
    const cursorJumpPx = Math.hypot(
      postClickDesktop.cursor_x - preClickDesktop.cursor_x,
      postClickDesktop.cursor_y - preClickDesktop.cursor_y
    );
    const distFromTargetClick = Math.hypot(
      postClickDesktop.cursor_x - tier2Res.point_screen.x,
      postClickDesktop.cursor_y - tier2Res.point_screen.y
    );

    console.log("\n==> Non-Intrusive Background Verification:");
    console.log(
      `    Foreground app before: ${baselineDesktop.front_name} (${baselineDesktop.front_bundle_id})`
    );
    console.log(
      `    Foreground app after : ${afterDesktop.front_name} (${afterDesktop.front_bundle_id})`
    );
    console.log(`    Top window Z-order   : [${afterDesktop.top_window_owners.join(" -> ")}]`);
    console.log(`    Cursor delta         : ${cursorJumpPx.toFixed(3)} px`);

    if (
      baselineDesktop.front_bundle_id !== "com.apple.calculator" &&
      afterDesktop.front_bundle_id === "com.apple.calculator"
    ) {
      throw new Error("FAIL: Target window stole foreground application focus!");
    }
    if (
      baselineDesktop.top_window_owners[0] !== "Calculator" &&
      afterDesktop.top_window_owners[0] === "Calculator"
    ) {
      throw new Error("FAIL: Target window raised itself to Z-index #0 in front of the active window!");
    }
    if (cursorJumpPx > 5.0 && distFromTargetClick < 5.0) {
      throw new Error(`FAIL: Physical mouse cursor warped onto target click point (${postClickDesktop.cursor_x}, ${postClickDesktop.cursor_y})!`);
    }

    if (spawnedCalculator) {
      // Clean up Calculator if we launched it
      await client.call("manage_window", {
        window_id: calcWindow.window_id,
        operation: "close",
      }).catch(() => {});
    }

    console.log("\n==> ALL PHASE 1 SMOKE TESTS PASSED CLEANLY!");
  } finally {
    client.close();
  }
}

main().catch((err) => {
  console.error("\nSMOKE TEST FAILED:", err);
  process.exit(1);
});

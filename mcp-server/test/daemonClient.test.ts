import assert from "node:assert/strict";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { DaemonClient } from "../src/daemonClient.js";
import { DaemonClientError } from "../src/types.js";

function makeTempRuntimeDir(): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), "agcu-client-"));
}

describe("DaemonClient anti-spawn-storm, retry cap & timeout behavior", () => {
  it("coalesces 12 concurrent requests into a single auto-launch and succeeds once socket starts", async () => {
    const dir = makeTempRuntimeDir();
    const socketPath = path.join(dir, "daemon.sock");
    const lockPath = path.join(dir, "spawn.lock");
    let launchCalls = 0;
    let server: net.Server | null = null;

    const client = new DaemonClient({
      runtimeDir: dir,
      socketPath,
      spawnLockPath: lockPath,
      connectTimeoutMs: 80,
      initialBackoffMs: 40,
      backoffMultiplier: 2,
      maxBootRetries: 3,
      launcher: async () => {
        launchCalls += 1;
        // Start mock Unix socket server 60ms after launch (caught by retry #1 or #2)
        setTimeout(() => {
          server = net.createServer((conn) => {
            conn.setEncoding("utf8");
            let buf = "";
            conn.on("data", (chunk: string) => {
              buf += chunk;
              let idx;
              while ((idx = buf.indexOf("\n")) !== -1) {
                const line = buf.slice(0, idx).trim();
                buf = buf.slice(idx + 1);
                if (!line) continue;
                const req = JSON.parse(line) as { id: number; method: string };
                conn.write(
                  JSON.stringify({
                    jsonrpc: "2.0",
                    id: req.id,
                    result: { status: "ok", echoed_method: req.method },
                  }) + "\n"
                );
              }
            });
          });
          server.listen(socketPath);
        }, 60);
      },
    });

    try {
      const results = await Promise.all(
        Array.from({ length: 12 }, () =>
          client.call<{ status: string }>("health_check")
        )
      );

      assert.equal(launchCalls, 1, "Expected single-flight guard to launch daemon exactly once");
      assert.equal(results.length, 12);
      for (const r of results) {
        assert.equal(r.status, "ok");
      }
    } finally {
      await client.close();
      await new Promise<void>((r) => (server ? server.close(() => r()) : r()));
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it("caps boot retries strictly at max 3 with exponential backoff and never spawns runaway processes", async () => {
    const dir = makeTempRuntimeDir();
    const socketPath = path.join(dir, "never-comes-up.sock");
    const lockPath = path.join(dir, "spawn.lock");
    let launchCalls = 0;

    const client = new DaemonClient({
      runtimeDir: dir,
      socketPath,
      spawnLockPath: lockPath,
      connectTimeoutMs: 40,
      initialBackoffMs: 25,
      backoffMultiplier: 2,
      maxBootRetries: 3,
      launcher: async () => {
        launchCalls += 1;
      },
    });

    try {
      await assert.rejects(
        () => client.call("health_check"),
        (err: unknown) => {
          assert.ok(err instanceof DaemonClientError);
          assert.equal(err.errorCode, "DAEMON_UNAVAILABLE");
          assert.match(err.message, /3 backoff retries/);
          return true;
        }
      );

      assert.equal(launchCalls, 1, "Daemon launcher must be invoked only once during boot attempt");
      assert.equal(fs.existsSync(lockPath), false, "spawn.lock must be cleaned up on failure");
    } finally {
      await client.close();
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it("reclaims an empty/corrupted stale spawn.lock without stalling for the full 3s lock deadline", async () => {
    const dir = makeTempRuntimeDir();
    const socketPath = path.join(dir, "never-up.sock");
    const lockPath = path.join(dir, "spawn.lock");
    fs.writeFileSync(lockPath, "", "utf8");
    const oldTime = new Date(Date.now() - 5_000);
    fs.utimesSync(lockPath, oldTime, oldTime);

    let launchCalls = 0;
    const client = new DaemonClient({
      runtimeDir: dir,
      socketPath,
      spawnLockPath: lockPath,
      connectTimeoutMs: 30,
      initialBackoffMs: 15,
      backoffMultiplier: 1,
      maxBootRetries: 1,
      launcher: async () => {
        launchCalls += 1;
      },
    });

    try {
      const t0 = Date.now();
      await assert.rejects(() => client.call("health_check"), DaemonClientError);
      const elapsed = Date.now() - t0;
      assert.equal(launchCalls, 1);
      assert.ok(elapsed < 1_000, `Expected stale empty lock to be reclaimed quickly, took ${elapsed}ms`);
    } finally {
      await client.close();
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it("enforces per-call timeout and formats actionable TCC System Settings errors", async () => {
    const dir = makeTempRuntimeDir();
    const socketPath = path.join(dir, "daemon.sock");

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
          const req = JSON.parse(line) as { id: number; method: string };
          if (req.method === "hang_forever") {
            // Intentionally do not reply to trigger per-call timeout
            return;
          }
          if (req.method === "missing_ax") {
            conn.write(
              JSON.stringify({
                jsonrpc: "2.0",
                id: req.id,
                error: {
                  code: -32001,
                  message: "Accessibility permission is not granted.",
                  data: { error_code: "TCC_ACCESSIBILITY_MISSING", recoverable: true },
                },
              }) + "\n"
            );
            return;
          }
          if (req.method === "missing_sc") {
            conn.write(
              JSON.stringify({
                jsonrpc: "2.0",
                id: req.id,
                error: {
                  code: -32002,
                  message: "Screen Recording permission is not granted.",
                  data: { error_code: "TCC_SCREEN_CAPTURE_MISSING", recoverable: true },
                },
              }) + "\n"
            );
          }
        }
      });
    });

    await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
    const client = new DaemonClient({ runtimeDir: dir, socketPath });

    try {
      await assert.rejects(
        () => client.call("hang_forever", {}, 90),
        (err: unknown) => {
          assert.ok(err instanceof DaemonClientError);
          assert.equal(err.errorCode, "RPC_TIMEOUT");
          return true;
        }
      );

      await assert.rejects(
        () => client.call("missing_ax", {}),
        (err: unknown) => {
          assert.ok(err instanceof DaemonClientError);
          const msg = err.toActionableMessage();
          assert.match(msg, /System Settings > Privacy & Security > Accessibility/);
          assert.match(msg, /Privacy_Accessibility/);
          return true;
        }
      );

      await assert.rejects(
        () => client.call("missing_sc", {}),
        (err: unknown) => {
          assert.ok(err instanceof DaemonClientError);
          const msg = err.toActionableMessage();
          assert.match(msg, /Screen & System Audio Recording/);
          assert.match(msg, /Privacy_ScreenCapture/);
          return true;
        }
      );
    } finally {
      await client.close();
      await new Promise<void>((resolve) => server.close(() => resolve()));
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});

import { execFile } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";
import { DaemonClientError, type JsonRpcErrorObject } from "./types.js";

const execFileAsync = promisify(execFile);

export interface DaemonClientOptions {
  runtimeDir?: string;
  socketPath?: string;
  spawnLockPath?: string;
  appBundlePath?: string;
  connectTimeoutMs?: number;
  defaultCallTimeoutMs?: number;
  maxBootRetries?: number;
  initialBackoffMs?: number;
  backoffMultiplier?: number;
  preToolUseGated?: boolean;
  launcher?: (appBundlePath: string) => Promise<void>;
}

interface PendingRequest {
  method: string;
  resolve: (value: unknown) => void;
  reject: (reason: Error) => void;
  timer: NodeJS.Timeout;
}

const READ_ONLY_IDEMPOTENT_METHODS = new Set<string>([
  "ping",
  "health_check",
  "resolve_window",
  "list_windows",
  "get_window_state",
]);

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function isProcessAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    return code === "EPERM";
  }
}

export function resolveRuntimeDir(env: NodeJS.ProcessEnv = process.env): string {
  const custom = env.AG_CU_RUNTIME_DIR?.trim();
  if (custom) {
    return custom.startsWith("~/")
      ? path.join(os.homedir(), custom.slice(2))
      : path.resolve(custom);
  }
  return path.join(os.homedir(), "Library", "Application Support", "AGComputerUse");
}

export async function defaultDaemonLauncher(appBundlePath: string): Promise<void> {
  if (!fs.existsSync(appBundlePath)) {
    throw new DaemonClientError({
      code: -32010,
      errorCode: "DAEMON_BUNDLE_NOT_FOUND",
      message: `AGComputerUseDaemon.app not found at '${appBundlePath}'.`,
      recoverable: false,
      hint: "Run scripts/build-daemon-app.sh to build and sign AGComputerUseDaemon.app.",
    });
  }
  // Forward custom AG_CU_* environment variables explicitly via `open --env` because
  // macOS LaunchServices does not inherit caller process.env when launching `.app` bundles.
  const openArgs: string[] = [];
  for (const key of [
    "AG_CU_RUNTIME_DIR",
    "AG_CU_POLICY_PATH",
    "AG_CU_SCREENSHOT_DIR",
    "AG_CU_IDLE_TIMEOUT_SECONDS",
  ]) {
    const val = process.env[key]?.trim();
    if (val) {
      openArgs.push("--env", `${key}=${val}`);
    }
  }
  openArgs.push("-g", "-a", appBundlePath);
  await execFileAsync("/usr/bin/open", openArgs);
}

export class DaemonClient {
  public readonly runtimeDir: string;
  public readonly socketPath: string;
  public readonly spawnLockPath: string;
  public readonly appBundlePath: string;

  private readonly connectTimeoutMs: number;
  private readonly defaultCallTimeoutMs: number;
  private readonly maxBootRetries: number;
  private readonly initialBackoffMs: number;
  private readonly backoffMultiplier: number;
  private readonly preToolUseGated: boolean;
  private readonly launcher: (appBundlePath: string) => Promise<void>;

  private socket: net.Socket | null = null;
  private buffer = "";
  private nextRequestId = 1;
  private readonly pending = new Map<number, PendingRequest>();

  /** Single-flight in-process guard preventing concurrent auto-launch storms. */
  private bootPromise: Promise<void> | null = null;

  constructor(opts: DaemonClientOptions = {}) {
    this.runtimeDir = opts.runtimeDir ?? resolveRuntimeDir();
    this.socketPath = opts.socketPath ?? path.join(this.runtimeDir, "daemon.sock");
    this.spawnLockPath = opts.spawnLockPath ?? path.join(this.runtimeDir, "spawn.lock");
    this.appBundlePath =
      opts.appBundlePath ?? path.join(this.runtimeDir, "AGComputerUseDaemon.app");
    this.connectTimeoutMs = opts.connectTimeoutMs ?? 400;
    this.defaultCallTimeoutMs = opts.defaultCallTimeoutMs ?? 10_000;
    this.maxBootRetries = Math.min(Math.max(1, opts.maxBootRetries ?? 3), 3);
    this.initialBackoffMs = opts.initialBackoffMs ?? 300;
    this.backoffMultiplier = opts.backoffMultiplier ?? 2;
    this.preToolUseGated = opts.preToolUseGated ?? true;
    this.launcher = opts.launcher ?? defaultDaemonLauncher;
  }

  public isConnected(): boolean {
    return this.socket !== null && !this.socket.destroyed && this.socket.writable;
  }

  public async close(): Promise<void> {
    const sock = this.socket;
    this.socket = null;
    this.failAllPending(
      new DaemonClientError({
        code: -32010,
        errorCode: "CLIENT_CLOSED",
        message: "DaemonClient connection closed.",
      })
    );
    if (sock && !sock.destroyed) {
      await new Promise<void>((resolve) => {
        sock.once("close", () => resolve());
        sock.end();
        setTimeout(() => {
          if (!sock.destroyed) sock.destroy();
          resolve();
        }, 100);
      });
    }
  }

  public async call<T = unknown>(
    method: string,
    params: Record<string, unknown> = {},
    timeoutMs?: number
  ): Promise<T> {
    const effectiveTimeout = timeoutMs ?? this.defaultTimeoutForMethod(method);
    const enrichedParams: Record<string, unknown> = {
      ...params,
      caller_context: {
        source: "antigravity-mcp",
        pre_tool_use_gated: this.preToolUseGated,
      },
    };

    try {
      await this.ensureConnected();
      return await this.sendRawRpc<T>(method, enrichedParams, effectiveTimeout);
    } catch (err) {
      // Allow at most 1 automatic reconnect retry ONLY on idempotent read methods if socket dropped before response
      const isSocketDrop =
        err instanceof DaemonClientError &&
        (err.errorCode === "SOCKET_DISCONNECTED" || err.errorCode === "SOCKET_WRITE_ERROR");

      if (isSocketDrop && READ_ONLY_IDEMPOTENT_METHODS.has(method)) {
        await this.ensureConnected();
        return await this.sendRawRpc<T>(method, enrichedParams, effectiveTimeout);
      }
      throw err;
    }
  }

  private defaultTimeoutForMethod(method: string): number {
    switch (method) {
      case "ping":
      case "resolve_window":
      case "health_check":
      case "list_windows":
        return Math.min(this.defaultCallTimeoutMs, 4_000);
      case "get_window_state":
        return this.defaultCallTimeoutMs;
      default:
        // Allow enough headroom for the 30s out-of-band macOS approval prompt when triggered
        return Math.max(this.defaultCallTimeoutMs, 35_000);
    }
  }

  /**
   * Single-flight connection & bounded auto-launch orchestrator:
   * 1. Fast-path returns immediately if socket is already connected.
   * 2. Coalesces all concurrent callers onto `this.bootPromise`.
   * 3. Acquires cross-process `spawn.lock`, re-checks `daemon.sock`, launches `open -g -a`
   *    AT MOST ONCE, and retries connecting up to `maxBootRetries` (capped at 3) with
   *    exponential backoff.
   */
  public async ensureConnected(): Promise<void> {
    if (this.isConnected()) return;

    if (this.bootPromise) {
      return this.bootPromise;
    }

    this.bootPromise = this.connectOrAutoLaunchSingleFlight().finally(() => {
      this.bootPromise = null;
    });

    return this.bootPromise;
  }

  private async connectOrAutoLaunchSingleFlight(): Promise<void> {
    // 1. Direct connect probe before touching spawn.lock or LaunchServices
    if (await this.tryOpenSocketOnce()) {
      return;
    }

    fs.mkdirSync(path.dirname(this.spawnLockPath), { recursive: true, mode: 0o700 });
    const releaseLock = await this.acquireCrossProcessSpawnLock();

    try {
      // 2. Double-check socket after acquiring spawn.lock (another client may have booted it!)
      if (await this.tryOpenSocketOnce()) {
        return;
      }

      // 3. Single LaunchServices invocation (`open -g -a`) — never repeated inside retry loop!
      await this.launcher(this.appBundlePath);

      // 4. Exponential backoff connect loop with strict max 3 retries
      let delayMs = this.initialBackoffMs;
      for (let attempt = 1; attempt <= this.maxBootRetries; attempt++) {
        await sleep(delayMs);
        if (await this.tryOpenSocketOnce()) {
          return;
        }
        delayMs = Math.round(delayMs * this.backoffMultiplier);
      }

      throw new DaemonClientError({
        code: -32010,
        errorCode: "DAEMON_UNAVAILABLE",
        message: `Failed to connect to AGComputerUseDaemon socket (${this.socketPath}) after auto-launch and ${this.maxBootRetries} backoff retries.`,
        recoverable: true,
        hint: `Verify '${this.appBundlePath}' is built and signed via scripts/build-daemon-app.sh.`,
      });
    } finally {
      releaseLock();
    }
  }

  private async acquireCrossProcessSpawnLock(): Promise<() => void> {
    const deadline = Date.now() + 3_000;

    while (Date.now() < deadline) {
      try {
        const fd = fs.openSync(this.spawnLockPath, "wx", 0o600);
        const payload = JSON.stringify({ pid: process.pid, ts: Date.now() });
        fs.writeFileSync(fd, payload, "utf8");
        return () => {
          try {
            fs.closeSync(fd);
          } catch {
            // ignore
          }
          try {
            fs.unlinkSync(this.spawnLockPath);
          } catch {
            // ignore
          }
        };
      } catch (err) {
        const code = (err as NodeJS.ErrnoException).code;
        if (code !== "EEXIST") {
          // If filesystem cannot create lockfile, proceed without crashing
          return () => {};
        }

        // Inspect existing lockfile for stale/dead owner process or corrupted/empty lockfile
        try {
          const stat = fs.statSync(this.spawnLockPath);
          const raw = fs.readFileSync(this.spawnLockPath, "utf8").trim();
          const mtimeAgeMs = Date.now() - stat.mtimeMs;
          if (!raw) {
            if (mtimeAgeMs > 500) {
              fs.unlinkSync(this.spawnLockPath);
              continue;
            }
          } else {
            let stale = false;
            try {
              const parsed = JSON.parse(raw) as { pid?: number; ts?: number };
              const ageMs = Date.now() - (parsed.ts ?? stat.mtimeMs);
              stale = (Boolean(parsed.pid) && !isProcessAlive(parsed.pid!)) || ageMs > 10_000;
            } catch {
              // Corrupted lockfile older than 2s can be safely reclaimed
              stale = mtimeAgeMs > 2_000;
            }
            if (stale) {
              fs.unlinkSync(this.spawnLockPath);
              continue;
            }
          }
        } catch {
          // Lockfile may have just been removed by peer
        }

        await sleep(50);
      }
    }

    return () => {};
  }

  private async tryOpenSocketOnce(): Promise<boolean> {
    if (this.isConnected()) return true;

    return new Promise<boolean>((resolve) => {
      const sock = net.createConnection(this.socketPath);
      let settled = false;

      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          sock.destroy();
          resolve(false);
        }
      }, this.connectTimeoutMs);

      const onConnectError = () => {
        clearTimeout(timer);
        if (!settled) {
          settled = true;
          sock.destroy();
          resolve(false);
        }
      };

      sock.once("error", onConnectError);
      sock.once("connect", () => {
        clearTimeout(timer);
        sock.removeListener("error", onConnectError);
        if (settled) {
          sock.destroy();
          return;
        }
        settled = true;
        this.attachConnectedSocket(sock);
        resolve(true);
      });
    });
  }

  private attachConnectedSocket(sock: net.Socket): void {
    this.socket = sock;
    this.buffer = "";
    sock.setEncoding("utf8");

    sock.on("data", (chunk: string) => {
      this.handleIncomingChunk(chunk);
    });

    sock.on("error", (err: Error) => {
      if (this.socket === sock) {
        this.socket = null;
      }
      this.failAllPending(
        new DaemonClientError({
          code: -32010,
          errorCode: "SOCKET_DISCONNECTED",
          message: `Daemon socket error: ${err.message}`,
          recoverable: true,
        })
      );
    });

    sock.on("close", () => {
      if (this.socket === sock) {
        this.socket = null;
      }
      this.failAllPending(
        new DaemonClientError({
          code: -32010,
          errorCode: "SOCKET_DISCONNECTED",
          message: "Daemon Unix socket closed unexpectedly.",
          recoverable: true,
        })
      );
    });
  }

  private handleIncomingChunk(chunk: string): void {
    this.buffer += chunk;
    let newlineIdx = this.buffer.indexOf("\n");

    while (newlineIdx !== -1) {
      const rawLine = this.buffer.slice(0, newlineIdx).trim();
      this.buffer = this.buffer.slice(newlineIdx + 1);
      newlineIdx = this.buffer.indexOf("\n");

      if (!rawLine) continue;

      let msg: { id?: number | string | null; result?: unknown; error?: JsonRpcErrorObject };
      try {
        msg = JSON.parse(rawLine) as typeof msg;
      } catch {
        continue;
      }

      const idNum = typeof msg.id === "number" ? msg.id : Number(msg.id);
      const pending = this.pending.get(idNum);
      if (!pending) continue;

      this.pending.delete(idNum);
      clearTimeout(pending.timer);

      if (msg.error) {
        pending.reject(
          new DaemonClientError({
            code: msg.error.code,
            errorCode: msg.error.data?.error_code ?? "DAEMON_RPC_ERROR",
            message: msg.error.message,
            recoverable: msg.error.data?.recoverable ?? false,
            hint: msg.error.data?.hint,
            bundleId: msg.error.data?.bundle_id,
            tier: msg.error.data?.tier,
          })
        );
      } else {
        pending.resolve(msg.result);
      }
    }
  }

  private sendRawRpc<T>(
    method: string,
    params: Record<string, unknown>,
    timeoutMs: number
  ): Promise<T> {
    const sock = this.socket;
    if (!sock || sock.destroyed || !sock.writable) {
      return Promise.reject(
        new DaemonClientError({
          code: -32010,
          errorCode: "SOCKET_DISCONNECTED",
          message: "Socket is not connected.",
          recoverable: true,
        })
      );
    }

    const id = this.nextRequestId++;
    const line = JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n";

    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(
          new DaemonClientError({
            code: -32009,
            errorCode: "RPC_TIMEOUT",
            message: `Timed out after ${timeoutMs}ms waiting for daemon method '${method}'.`,
            recoverable: true,
            hint: "Target application or daemon may be busy; verify daemon responsiveness via health_check.",
          })
        );
      }, timeoutMs);

      this.pending.set(id, {
        method,
        resolve: resolve as (val: unknown) => void,
        reject,
        timer,
      });

      sock.write(line, (writeErr) => {
        if (writeErr) {
          const entry = this.pending.get(id);
          if (entry) {
            this.pending.delete(id);
            clearTimeout(entry.timer);
            entry.reject(
              new DaemonClientError({
                code: -32010,
                errorCode: "SOCKET_WRITE_ERROR",
                message: `Failed writing RPC '${method}' to daemon.sock: ${writeErr.message}`,
                recoverable: true,
              })
            );
          }
        }
      });
    });
  }

  private failAllPending(err: DaemonClientError): void {
    for (const [, entry] of this.pending) {
      clearTimeout(entry.timer);
      entry.reject(err);
    }
    this.pending.clear();
  }
}

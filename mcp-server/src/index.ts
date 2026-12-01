#!/usr/bin/env node
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { createComputerUseMcpServer } from "./server.js";

async function main(): Promise<void> {
  const { server, dispatcher } = createComputerUseMcpServer();
  const transport = new StdioServerTransport();

  let shuttingDown = false;
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    await dispatcher.daemonClient.close().catch(() => {});
    await server.close().catch(() => {});
    process.exit(0);
  };

  process.on("SIGINT", () => void shutdown());
  process.on("SIGTERM", () => void shutdown());
  // Ensure clean exit if host closes stdio without sending SIGTERM (prevents orphaned node processes)
  process.stdin.once("end", () => void shutdown());
  process.stdin.once("close", () => void shutdown());
  transport.onclose = () => void shutdown();
  server.onclose = () => void shutdown();

  await server.connect(transport);
}

main().catch((err) => {
  const msg = err instanceof Error ? err.stack ?? err.message : String(err);
  process.stderr.write(`[ag-computer-use] Fatal startup error: ${msg}\n`);
  process.exit(1);
});

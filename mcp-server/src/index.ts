#!/usr/bin/env node
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { makeClients } from "./chain.js";
import { loadConfig } from "./config.js";
import { createServer } from "./server.js";
import { TurboService } from "./turbo.js";

async function main() {
  const cfg = loadConfig();
  const clients = makeClients(cfg);
  const server = createServer(new TurboService(cfg, clients));
  await server.connect(new StdioServerTransport());
  // stdout carries the MCP protocol, so logs go to stderr.
  console.error(
    `knockout MCP | ${clients.chain.name} | guard ${cfg.guard} | agent ${clients.agentAddress ?? "none (read-only)"}`,
  );
}

main().catch((e) => {
  console.error(e instanceof Error ? e.message : e);
  process.exit(1);
});

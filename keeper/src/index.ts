#!/usr/bin/env node
import { loadConfig } from "./config.js";
import { explain, Keeper, makeClients, type TickResult } from "./keeper.js";

const once = process.argv.includes("--once");
const log = (msg: string) => console.log(`${new Date().toISOString()} ${msg}`);

function report(r: TickResult) {
  for (const k of r.knockedOut) log(`knocked out series ${k.seriesId} (tx ${k.txHash})`);
  for (const l of r.listed) log(`listed series ${l.seriesId}: ${l.symbol} ${l.leverage}x (tx ${l.txHash})`);
  for (const e of r.errors) {
    log(e.action === "knockOut" ? `could not knock out series ${e.seriesId}: ${e.reason}` : `could not relist: ${e.reason}`);
  }
}

const cfg = loadConfig();
const clients = await makeClients(cfg);
const keeper = new Keeper(cfg, clients);
log(
  `knockout keeper | chain ${clients.chainId} | engine ${cfg.engine} | keeper ${clients.account.address} | ` +
    `relist ${cfg.relist ? cfg.levels.map((l) => `${l}x`).join("/") : "off"} | ${once ? "single pass" : `every ${cfg.pollMs} ms`}`,
);

let stopping = false;
for (const signal of ["SIGINT", "SIGTERM"] as const) process.on(signal, () => (stopping = true));

let failed = false;
while (!stopping) {
  try {
    const r = await keeper.tick();
    report(r);
    failed = r.errors.length > 0;
  } catch (e) {
    failed = true;
    log(`pass failed: ${explain(e)}`);
  }
  if (once) break;
  await new Promise((resolve) => setTimeout(resolve, cfg.pollMs));
}
if (once) process.exit(failed ? 1 : 0);

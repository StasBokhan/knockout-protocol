#!/usr/bin/env node
import { loadConfig } from "./config.js";
import { explain, Keeper, makeClients, type TickResult } from "./keeper.js";

const once = process.argv.includes("--once");
const log = (msg: string) => console.log(`${new Date().toISOString()} ${msg}`);

const messages = {
  relay: "could not relay the price",
  knockOut: "could not knock out series",
  list: "could not list series",
  retire: "could not retire series",
} as const;

function report(r: TickResult) {
  if (r.relayed) {
    const price = (Number(r.relayed.price / 10n ** 14n) / 10_000).toFixed(2);
    log(`relayed $${price} from the ${new Date(r.relayed.updatedAt * 1000).toISOString()} round (tx ${r.relayed.txHash})`);
  }
  for (const k of r.knockedOut) log(`knocked out series ${k.seriesId} (tx ${k.txHash})`);
  for (const l of r.listed) log(`listed series ${l.seriesId}: ${l.symbol} ${l.leverage}x (tx ${l.txHash})`);
  for (const x of r.retired) log(`retired series ${x.seriesId}, now ${x.leverage}x (tx ${x.txHash})`);
  for (const e of r.errors) log(`${messages[e.action]}${e.seriesId === undefined ? "" : ` ${e.seriesId}`}: ${e.reason}`);
  if (!r.relayed && r.knockedOut.length + r.listed.length + r.retired.length + r.errors.length === 0) {
    log(`checked ${r.checked} live series, nothing to do`);
  }
}

const cfg = loadConfig();
const clients = await makeClients(cfg);
const keeper = new Keeper(cfg, clients);
const levels = cfg.levels.map((l) => `${l}x`).join("/");
log(
  `knockout keeper | chain ${clients.chainId} | engine ${cfg.engine} | keeper ${clients.account.address} | ` +
    `${cfg.ladder ? `ladder ${levels}` : cfg.relist ? `relist ${levels}` : "knock-outs only"}` +
    `${cfg.relay ? " | relaying mainnet price" : ""} | ${once ? "single pass" : `every ${cfg.pollMs} ms`}`,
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

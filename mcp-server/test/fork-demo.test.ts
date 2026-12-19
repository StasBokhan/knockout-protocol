// Rehearsal of the demo video on a fork of Robinhood Chain mainnet: a real MCP client plays the storyline from
// demo/DEMO.md against the real engine, real SPY, the real Uniswap v4 pool and the Chainlink feed.
// Run through ../scripts/fork-rehearsal.sh, which starts a fresh fork and deploys first.
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { createPublicClient, erc20Abi, http, type Address } from "viem";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

const RUN = process.env.FORK_DEMO === "1";
const RPC = process.env.RPC_URL ?? "http://127.0.0.1:8545";
const ROOT = join(import.meta.dirname, "..", "..");
const DEPLOYMENT_FILE = process.env.DEPLOYMENT_FILE ?? join(ROOT, "contracts", "deployments", "fork.json");
// Anvil's public dev key for account #1 (the agent). Local use only.
const AGENT_PK = "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d";

type Deployment = Record<"engine" | "guard" | "usdg" | "spy" | "market", Address>;
const deployment: Deployment = RUN ? JSON.parse(readFileSync(DEPLOYMENT_FILE, "utf8")) : ({} as Deployment);
const publicClient = createPublicClient({ transport: http(RPC) });

/** Moves SPY with the same helper the video uses (oracle + pool, then a keeper pass). */
function market(...args: string[]): string {
  return execFileSync("bash", [join(ROOT, "scripts", "market.sh"), ...args], {
    env: { ...process.env, RPC_URL: RPC },
    encoding: "utf8",
  });
}

describe.skipIf(!RUN)("demo storyline on a mainnet fork", { timeout: 300_000 }, () => {
  let client: Client;
  let firstSpend = 0;

  async function call(name: string, args: Record<string, unknown> = {}) {
    const res = await client.callTool({ name, arguments: args });
    const text = (res.content as Array<{ type: string; text: string }>)[0].text;
    const at = text.indexOf("\n\n{");
    return { isError: Boolean(res.isError), text, data: at >= 0 ? JSON.parse(text.slice(at + 2)) : undefined };
  }

  beforeAll(async () => {
    const env = Object.fromEntries(
      Object.entries({ ...process.env, RPC_URL: RPC, DEPLOYMENT_FILE, AGENT_PRIVATE_KEY: AGENT_PK }).filter(
        (e): e is [string, string] => typeof e[1] === "string",
      ),
    );
    client = new Client({ name: "fork-rehearsal", version: "0.0.0" });
    await client.connect(new StdioClientTransport({ command: "npx", args: ["tsx", "src/index.ts"], env }));
  }, 60_000);

  afterAll(async () => {
    await client?.close();
  });

  it("1. reads the limits", async () => {
    const { data } = await call("get_limits");
    expect(data).toMatchObject({ active: true, maxPerTradeUsdg: 250, dailyLimitUsdg: 500, maxLeverage: 10 });
    expect(data.allowedUnderlyings).toEqual(["SPY"]);
  });

  it("2. lists the SPY turbos and flags the 15x one", async () => {
    const { data } = await call("list_turbos");
    expect(data.count).toBe(4);
    expect(data.series[2]).toMatchObject({ underlyingSymbol: "SPY", tradableByAgent: true });
    expect(data.series[2].leverage).toBeCloseTo(10, 0);
    expect(data.series[3].leverage).toBeCloseTo(15, 0);
    expect(data.series[3].tradableByAgent).toBe(false);
  });

  it("3. quotes 200 USDG of the 10x turbo", async () => {
    const { data } = await call("quote_turbo", { seriesId: 2, usdgAmount: 200 });
    expect(data.guardCheck.allowed).toBe(true);
    expect(data.maxLossUsdg).toBe(200);
    expect(Number(data.turbosOut)).toBeGreaterThan(2.4);
  });

  it("4. opens it: real SPY is bought on Uniswap, the unused budget comes back", async () => {
    const { isError, data } = await call("open_turbo", { seriesId: 2, usdgAmount: 200 });
    expect(isError).toBe(false);
    expect(data.usdgSpent).toBeLessThanOrEqual(200);
    expect(data.usdgSpent).toBeGreaterThan(180);
    firstSpend = data.usdgSpent;
    const held = await publicClient.readContract({
      address: deployment.spy,
      abi: erc20Abi,
      functionName: "balanceOf",
      args: [deployment.engine],
    });
    expect(Number(held) / 1e18).toBeCloseTo(Number(data.turbosReceived), 6);
  });

  it("5. refuses the 15x turbo: leverage above the agent's maximum", async () => {
    const { isError, text } = await call("open_turbo", { seriesId: 3, usdgAmount: 50 });
    expect(isError).toBe(true);
    expect(text).toContain("leverage is above the agent's maximum");
  });

  it("6. refuses 300 USDG: above the per-trade limit", async () => {
    const { isError, text } = await call("open_turbo", { seriesId: 0, usdgAmount: 300 });
    expect(isError).toBe(true);
    expect(text).toContain("per-trade limit");
  });

  it("7. SPY +3%: the position shows a profit", async () => {
    expect(market("up", "3")).toContain("Moved SPY by 300 bps");
    const { data } = await call("get_positions");
    const pos = data.positions.find((p: { seriesId: number }) => p.seriesId === 2);
    expect(pos.pnlUsdg).toBeGreaterThan(15);
  });

  it("8. takes the profit", async () => {
    const { isError, data } = await call("close_turbo", { seriesId: 2 });
    expect(isError).toBe(false);
    expect(data.usdgReceived).toBeGreaterThan(firstSpend + 25);
  });

  it("9. back to the real price, opens 250 USDG of the 10x again", async () => {
    market("reset");
    const { isError, data } = await call("open_turbo", { seriesId: 2, usdgAmount: 250 });
    expect(isError).toBe(false);
    expect(data.usdgSpent).toBeGreaterThan(225);
  });

  it("10. SPY -6%: the keeper knocks the 10x series out", async () => {
    const out = market("down", "6");
    expect(out).toContain("knocked out series 2");
    const { data } = await call("get_positions");
    expect(data.positions.find((p: { seriesId: number }) => p.seriesId === 2)).toMatchObject({ knockedOut: true });
  });

  it("11. collects the residual: the loss is capped at what was paid", async () => {
    const { isError, data } = await call("close_turbo", { seriesId: 2 });
    expect(isError).toBe(false);
    expect(data.usdgReceived).toBeGreaterThan(0);
    expect(data.usdgReceived).toBeLessThan(250);
  });

  it("12. the daily limit stops a third trade", async () => {
    const { isError, text } = await call("open_turbo", { seriesId: 0, usdgAmount: 100 });
    expect(isError).toBe(true);
    expect(text).toContain("daily limit");
    const balance = await publicClient.readContract({
      address: deployment.usdg,
      abi: erc20Abi,
      functionName: "balanceOf",
      args: [deployment.guard],
    });
    expect(Number(balance) / 1e6).toBeGreaterThan(500); // started with 1,000 and could risk at most 500 today
  });
});

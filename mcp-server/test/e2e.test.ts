// End-to-end: a real MCP client drives the server against contracts on a local Anvil node.
// Run through ../scripts/e2e.sh, which starts Anvil and deploys the demo world first.
import { readFileSync } from "node:fs";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { createPublicClient, createWalletClient, defineChain, erc20Abi, http, parseUnits, type Address } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { agentGuardAbi, mockOracleAbi } from "../src/abis.js";

const RUN = process.env.E2E === "1";
const RPC = process.env.RPC_URL ?? "http://127.0.0.1:8545";
// Anvil's well-known dev keys. Local use only.
const OWNER_PK = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";
const AGENT_PK = "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d";

type Deployment = Record<"engine" | "guard" | "oracle" | "spy" | "nvda" | "usdg", Address>;
const deployment: Deployment = RUN
  ? JSON.parse(readFileSync(process.env.DEPLOYMENT_FILE ?? "../contracts/deployments/local.json", "utf8"))
  : ({} as Deployment);

const anvil = defineChain({
  id: 31337,
  name: "Anvil",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: [RPC] } },
});
const publicClient = createPublicClient({ chain: anvil, transport: http(RPC) });
const ownerWallet = createWalletClient({ chain: anvil, transport: http(RPC), account: privateKeyToAccount(OWNER_PK) });
const agentWallet = createWalletClient({ chain: anvil, transport: http(RPC), account: privateKeyToAccount(AGENT_PK) });

async function setPrice(token: Address, usdPrice: number) {
  const hash = await ownerWallet.writeContract({
    address: deployment.oracle,
    abi: mockOracleAbi,
    functionName: "setPrice",
    args: [token, parseUnits(String(usdPrice), 18)],
  });
  await publicClient.waitForTransactionReceipt({ hash });
}

describe.skipIf(!RUN)("MCP server end-to-end on Anvil", { timeout: 120_000 }, () => {
  let client: Client;

  async function call(name: string, args: Record<string, unknown> = {}) {
    const res = await client.callTool({ name, arguments: args });
    const text = (res.content as Array<{ type: string; text: string }>)[0].text;
    const at = text.indexOf("\n\n{");
    return { isError: Boolean(res.isError), text, data: at >= 0 ? JSON.parse(text.slice(at + 2)) : undefined };
  }

  beforeAll(async () => {
    const env = Object.fromEntries(
      Object.entries({
        ...process.env,
        RPC_URL: RPC,
        CHAIN_ID: "31337",
        ENGINE_ADDRESS: deployment.engine,
        GUARD_ADDRESS: deployment.guard,
        AGENT_PRIVATE_KEY: AGENT_PK,
      }).filter((e): e is [string, string] => typeof e[1] === "string"),
    );
    client = new Client({ name: "e2e", version: "0.0.0" });
    await client.connect(new StdioClientTransport({ command: "npx", args: ["tsx", "src/index.ts"], env }));
  }, 60_000);

  afterAll(async () => {
    await client?.close();
  });

  it("exposes the nine tools", async () => {
    const { tools } = await client.listTools();
    expect(tools.map((t) => t.name).sort()).toEqual([
      "close_turbo",
      "explain_risk",
      "get_limits",
      "get_positions",
      "list_turbos",
      "open_turbo",
      "quote_roll",
      "quote_turbo",
      "roll_turbo",
    ]);
  });

  it("reads the limits the guard enforces", async () => {
    const { data } = await call("get_limits");
    expect(data.active).toBe(true);
    expect(data.dailyLimitUsdg).toBe(100);
    expect(data.remainingTodayUsdg).toBe(100);
    expect(data.maxPerTradeUsdg).toBe(50);
    expect(data.maxLeverage).toBe(5);
    expect(data.allowedUnderlyings).toEqual(["SPY", "NVDA"]);
  });

  it("lists series and flags what the agent may trade", async () => {
    const { data } = await call("list_turbos");
    expect(data.count).toBe(5);
    expect(data.series[0]).toMatchObject({ underlyingSymbol: "SPY", leverage: 3, tradableByAgent: true });
    expect(data.series[3]).toMatchObject({ underlyingSymbol: "NVDA", leverage: 10, tradableByAgent: false });
  });

  it("quotes with knock-out level, max loss and the guard's verdict", async () => {
    const { data, text } = await call("quote_turbo", { seriesId: 0, usdgAmount: 50 });
    // 50 / (600 * 1.003 * 1.001 - 400): oracle price + expected DEX cost + 10 bps fee, minus F
    expect(Number(data.turbosOut)).toBeCloseTo(0.24703, 4);
    expect(data.maxLossUsdg).toBe(50);
    expect(data.series.knockOutBarrierUsd).toBeCloseTo(420, 0);
    expect(data.guardCheck.allowed).toBe(true);
    expect(text).toContain("Knock-out if SPY falls");
  });

  it("opens a turbo within limits", async () => {
    const { isError, data } = await call("open_turbo", { seriesId: 0, usdgAmount: 50 });
    expect(isError).toBe(false);
    expect(data.txHash).toMatch(/^0x[0-9a-f]{64}$/);
    expect(Number(data.turbosReceived)).toBeCloseTo(0.24703, 4);
    expect(data.entryLeverage).toBe(3);
    expect(data.usdgSpent).toBeLessThanOrEqual(50);
    expect(data.usdgSpent).toBeGreaterThan(49.99);
    expect(data.remainingTodayUsdg).toBeCloseTo(50, 2);
  });

  it("blocks a trade above the per-trade limit", async () => {
    const { isError, text } = await call("open_turbo", { seriesId: 0, usdgAmount: 60 });
    expect(isError).toBe(true);
    expect(text).toContain("per-trade limit");
  });

  it("blocks leverage above the agent's maximum", async () => {
    const { isError, text } = await call("open_turbo", { seriesId: 3, usdgAmount: 10 });
    expect(isError).toBe(true);
    expect(text).toContain("leverage is above the agent's maximum");
  });

  it("blocks the daily limit once it is used up", async () => {
    expect((await call("open_turbo", { seriesId: 2, usdgAmount: 50 })).isError).toBe(false);
    const { isError, text } = await call("open_turbo", { seriesId: 1, usdgAmount: 1 });
    expect(isError).toBe(true);
    expect(text).toContain("daily limit");
  });

  it("enforces limits on-chain even when the MCP checks are skipped", async () => {
    // A raw transaction signed with the agent key, straight to the guard.
    await expect(
      agentWallet.writeContract({
        address: deployment.guard,
        abi: agentGuardAbi,
        functionName: "openTurbo",
        args: [0n, 60_000_000n, 0n],
      }),
    ).rejects.toThrow(/ExceedsPerTrade/);
  });

  it("shows positions with P&L after the price moves", async () => {
    await setPrice(deployment.spy, 660); // +10%
    const { data } = await call("get_positions");
    expect(data.openPositions).toBe(2);
    const spy = data.positions.find((p: { seriesId: number }) => p.seriesId === 0);
    // valued at the exit quote, so the exit spread and fee are already deducted
    expect(spy.pnlUsdg).toBeGreaterThan(13);
    expect(spy.pnlPct).toBeGreaterThan(26);
  });

  it("explains the risk of the open position", async () => {
    const { data } = await call("explain_risk", { seriesId: 0 });
    expect(data.basis).toBe("open position");
    expect(data.scenarios).toHaveLength(9);
    expect(data.summary.join(" ")).toContain("Maximum loss: 50 USDG");
  });

  it("quotes a roll into more leverage and refuses one above the agent's maximum", async () => {
    // SPY at 660: the 3x position (F 400) moves into the 5x series (F 480) and the extra loan comes back.
    const { data, text } = await call("quote_roll", { fromSeriesId: 0, toSeriesId: 1 });
    expect(data.possible).toBe(true);
    expect(data.usdgPaid).toBe(0);
    expect(data.usdgReceived).toBeCloseTo(0.24703 * 80 - data.feeUsdg, 1); // turbos * (480 - 400) - fee
    expect(data.to.leverage).toBeCloseTo(3.67, 2);
    expect(data.guardCheck.allowed).toBe(true);
    expect(text).toContain("pays");

    const tooHigh = await call("quote_roll", { fromSeriesId: 0, toSeriesId: 4 }); // SPY 10x series is 5.5x now
    expect(tooHigh.data.guardCheck).toEqual({ allowed: false, reason: "leverage is above the agent's maximum" });
  });

  it("rolls without a DEX trade, even with the daily limit used up", async () => {
    const stockBefore = await publicClient.readContract({
      address: deployment.spy,
      abi: erc20Abi,
      functionName: "balanceOf",
      args: [deployment.engine],
    });
    const { isError, data } = await call("roll_turbo", { fromSeriesId: 0, toSeriesId: 1 });
    expect(isError).toBe(false);
    expect(data.usdgReceived).toBeGreaterThan(19);
    expect(data.remainingTodayUsdg).toBe(0); // receiving USDG spends nothing
    const stockAfter = await publicClient.readContract({
      address: deployment.spy,
      abi: erc20Abi,
      functionName: "balanceOf",
      args: [deployment.engine],
    });
    expect(stockAfter).toBe(stockBefore);
  });

  it("blocks a roll that costs more than what is left of today's limit", async () => {
    const quote = await call("quote_roll", { fromSeriesId: 1, toSeriesId: 0 });
    expect(quote.data.usdgPaid).toBeGreaterThan(19);
    expect(quote.data.guardCheck.allowed).toBe(false);
    const { isError, text } = await call("roll_turbo", { fromSeriesId: 1, toSeriesId: 0 });
    expect(isError).toBe(true);
    expect(text).toContain("daily limit");
  });

  it("closes a winning position", async () => {
    const { isError, data } = await call("close_turbo", { seriesId: 1 });
    expect(isError).toBe(false);
    // turbos * (660 * (1 - 0.3%) - 480) less the fee; with the roll's 19.6 USDG the profit matches a plain close
    expect(data.usdgReceived).toBeGreaterThan(43);
  });

  it("caps the loss at the premium after a knock-out", async () => {
    await setPrice(deployment.nvda, 125); // below the 126 barrier
    const positions = await call("get_positions");
    expect(positions.data.positions[0]).toMatchObject({ seriesId: 2, knockedOut: true });

    const { data } = await call("close_turbo", { seriesId: 2 });
    // residual after selling the stock at 125 minus 30 bps and repaying F = 120
    expect(data.usdgReceived).toBeGreaterThan(3.5);
    expect(data.usdgReceived).toBeLessThan(4.5);

    const balance = await publicClient.readContract({
      address: deployment.usdg,
      abi: erc20Abi,
      functionName: "balanceOf",
      args: [deployment.guard],
    });
    // started with 1000 USDG and the agent could risk at most 100 today
    expect(Number(balance) / 1e6).toBeGreaterThan(900);
    expect((await call("get_positions")).data.openPositions).toBe(0);
  });
});

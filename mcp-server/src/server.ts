import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { explainError } from "./errors.js";
import type { TurboService } from "./turbo.js";

export const INSTRUCTIONS = `Turbo certificates on Robinhood Chain stock tokens.

A turbo is a leveraged position packaged as a token. It has a fixed knock-out barrier and it can never be worth less than zero, so the amount paid is the maximum loss. There are no margin calls and no funding payments; financing is built into the financing level.

You trade through an AgentGuard contract that the user funded. The guard enforces hard limits on-chain (per-trade and daily USDG caps, maximum leverage, allowed underlyings, key expiry, pause). You cannot change or bypass them.

Recommended flow: get_limits -> list_turbos -> quote_turbo and explain_risk -> open_turbo only after the user agrees -> get_positions -> close_turbo.
To change the leverage of an open position without trading (for example to move the knock-out further away), use quote_roll and then roll_turbo: the position keeps its size in the underlying, only the debt difference is settled, and there are no DEX fees.
Before opening or rolling, always tell the user the knock-out level and what it costs. Never present returns as guaranteed.`;

const json = (data: unknown) =>
  JSON.stringify(data, (_k, v) => (typeof v === "bigint" ? v.toString() : v), 2);

/** Short turbo amount for one-line summaries; the JSON keeps full precision. */
const short = (turbos: string) => String(Number(Number(turbos).toPrecision(6)));

const READ = { readOnlyHint: true, openWorldHint: true } as const;
const WRITE = { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true } as const;

const seriesId = z.number().int().min(0).describe("Series id from list_turbos");
const usdgAmount = z.number().positive().describe("USDG to spend, e.g. 25");
const maxSlippageBps = z
  .number()
  .int()
  .min(0)
  .max(500)
  .default(50)
  .describe("Allowed price move between quote and execution, in basis points (50 = 0.5%)");

export function createServer(service: TurboService): McpServer {
  const server = new McpServer({ name: "knockout", version: "0.1.0" }, { instructions: INSTRUCTIONS });

  async function run<T>(fn: () => Promise<T>, summarize: (result: T) => string) {
    try {
      const result = await fn();
      return { content: [{ type: "text" as const, text: `${summarize(result)}\n\n${json(result)}` }] };
    } catch (e) {
      return { isError: true, content: [{ type: "text" as const, text: explainError(e, service.usdgDecimals) }] };
    }
  }

  server.registerTool(
    "get_limits",
    {
      title: "Agent limits",
      description:
        "Shows the hard limits the AgentGuard contract enforces on this agent: per-trade and daily USDG caps, what is left today, maximum leverage, allowed underlyings, expiry, and whether the owner has paused trading. Call this first.",
      annotations: READ,
    },
    () =>
      run(
        () => service.limits(),
        (r) =>
          `Agent ${r.active ? "active" : "NOT active"}: ${r.remainingTodayUsdg} of ${r.dailyLimitUsdg} USDG left today, max ${r.maxPerTradeUsdg} USDG per trade, max ${r.maxLeverage}x leverage${r.expiresAt ? `, key expires ${r.expiresAt}` : ""}.`,
      ),
  );

  server.registerTool(
    "list_turbos",
    {
      title: "List turbo series",
      description:
        "Lists turbo series with underlying, direction, current leverage, knock-out barrier and distance to it, turbo price, financing rate, and whether this agent may trade it.",
      inputSchema: { underlying: z.string().optional().describe("Filter by ticker, e.g. SPY") },
      annotations: READ,
    },
    ({ underlying }) =>
      run(
        () => service.listSeries(underlying),
        (r) => `${r.count} series found, ${r.tradable} tradable by this agent.`,
      ),
  );

  server.registerTool(
    "quote_turbo",
    {
      title: "Quote a turbo",
      description:
        "Quotes buying a turbo for a USDG amount without trading: turbos received, fee, knock-out level, maximum loss (the full amount), daily financing cost, and whether the guard would allow it. Call before open_turbo and tell the user the knock-out level and the maximum loss.",
      inputSchema: { seriesId, usdgAmount },
      annotations: READ,
    },
    ({ seriesId, usdgAmount }) =>
      run(
        () => service.quote(seriesId, usdgAmount),
        (r) =>
          `${r.usdgAmount} USDG buys ${short(r.turbosOut)} ${r.series.turboSymbol} (${r.series.leverage}x). Knock-out if ${r.knockOutIf}. Maximum loss ${r.maxLossUsdg} USDG. Guard: ${r.guardCheck.allowed ? "allowed" : `blocked (${r.guardCheck.reason})`}.`,
      ),
  );

  server.registerTool(
    "explain_risk",
    {
      title: "Explain the risk",
      description:
        "Scenario table for an open position (omit usdgAmount) or a hypothetical one (pass usdgAmount): value and P&L if the underlying moves -20% to +20%, including knock-out. Use it to explain the risk in plain words.",
      inputSchema: { seriesId, usdgAmount: usdgAmount.optional() },
      annotations: READ,
    },
    ({ seriesId, usdgAmount }) =>
      run(
        () => service.explain(seriesId, usdgAmount),
        (r) => r.summary.join(" "),
      ),
  );

  server.registerTool(
    "open_turbo",
    {
      title: "Open a turbo",
      description:
        "Buys a turbo through the AgentGuard with USDG held by the guard. The most that can be lost is the amount spent. The guard contract rejects anything outside the owner's limits. Only call this after the user has agreed to the quote.",
      inputSchema: { seriesId, usdgAmount, maxSlippageBps },
      annotations: WRITE,
    },
    ({ seriesId, usdgAmount, maxSlippageBps }) =>
      run(
        () => service.open(seriesId, usdgAmount, maxSlippageBps),
        (r) =>
          `Opened ${short(r.turbosReceived)} ${r.turbo} for ${r.usdgSpent} USDG at ${r.entryLeverage}x. Knock-out at $${r.knockOutBarrierUsd} (${r.distanceToKnockOutPct}% away). ${r.remainingTodayUsdg} USDG left today. Tx ${r.txHash}`,
      ),
  );

  server.registerTool(
    "get_positions",
    {
      title: "Open positions",
      description:
        "Turbo positions held by the guard with current value, cost, P&L, leverage, distance to knock-out, and the guard's USDG balance.",
      annotations: READ,
    },
    () =>
      run(
        () => service.positions(),
        (r) =>
          `${r.openPositions} open position(s) worth ${r.totalValueUsdg} USDG (P&L ${r.totalPnlUsdg} USDG). Guard holds ${r.usdgBalance} USDG.`,
      ),
  );

  const rollInput = {
    fromSeriesId: seriesId.describe("Series id of the position to move"),
    toSeriesId: seriesId.describe("Series id to move it into (same underlying)"),
    amount: z
      .union([z.literal("all"), z.number().positive()])
      .default("all")
      .describe('"all" or a number of turbos'),
    maxSlippageBps,
  };

  server.registerTool(
    "quote_roll",
    {
      title: "Quote a roll",
      description:
        "Quotes moving an open position into another series on the same underlying without trading on the DEX: the size in the underlying stays and the leverage and knock-out level change. Shows the USDG the guard would receive (more leverage) or pay (less leverage), the fee, both series' knock-out levels, and whether the guard allows it. Call before roll_turbo.",
      inputSchema: rollInput,
      annotations: READ,
    },
    ({ fromSeriesId, toSeriesId, amount, maxSlippageBps }) =>
      run(
        () => service.quoteRoll(fromSeriesId, toSeriesId, amount, maxSlippageBps),
        (r) =>
          `Moving ${short(r.turbos)} ${r.from.turbo} (${r.from.leverage}x, knock-out ${r.from.distanceToKnockOutPct}% away) into ${r.to.turbo} (${r.to.leverage}x, knock-out ${r.to.distanceToKnockOutPct}% away) ${r.usdgPaid > 0 ? `costs ${r.usdgPaid} USDG` : `pays ${r.usdgReceived} USDG`} (fee ${r.feeUsdg}). ${r.possible ? "" : `Not possible now: ${r.reason}. `}Guard: ${r.guardCheck.allowed ? "allowed" : `blocked (${r.guardCheck.reason})`}.`,
      ),
  );

  server.registerTool(
    "roll_turbo",
    {
      title: "Roll a turbo",
      description:
        "Moves an open position into another series on the same underlying, with no DEX trade: the position keeps its size in the underlying, its leverage and knock-out level change, and only the debt difference is settled in USDG. Less leverage costs USDG (counted against the daily limit); more leverage pays USDG into the guard. Only call this after the user has agreed to the quote.",
      inputSchema: rollInput,
      annotations: WRITE,
    },
    ({ fromSeriesId, toSeriesId, amount, maxSlippageBps }) =>
      run(
        () => service.roll(fromSeriesId, toSeriesId, amount, maxSlippageBps),
        (r) =>
          `Moved ${short(r.turbosMoved)} turbos into ${r.turbo} (${r.leverageNow}x, knock-out at $${r.knockOutBarrierUsd}, ${r.distanceToKnockOutPct}% away) ${r.usdgPaid > 0 ? `for ${r.usdgPaid} USDG` : `and received ${r.usdgReceived} USDG`}. ${r.remainingTodayUsdg} USDG left today. Tx ${r.txHash}`,
      ),
  );

  server.registerTool(
    "close_turbo",
    {
      title: "Close a turbo",
      description:
        "Sells a turbo position back to the engine for USDG, all of it or a number of turbos. Also collects the residual value after a knock-out.",
      inputSchema: {
        seriesId,
        amount: z
          .union([z.literal("all"), z.number().positive()])
          .default("all")
          .describe('"all" or a number of turbos'),
        maxSlippageBps,
      },
      annotations: WRITE,
    },
    ({ seriesId, amount, maxSlippageBps }) =>
      run(
        () => service.close(seriesId, amount, maxSlippageBps),
        (r) => `Closed ${short(r.turbosSold)} turbos of series ${r.seriesId} for ${r.usdgReceived} USDG. Tx ${r.txHash}`,
      ),
  );

  return server;
}

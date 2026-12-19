import { erc20Abi, formatUnits, parseEventLogs, parseUnits, type Address } from "viem";
import { agentGuardAbi, turboEngineAbi } from "./abis.js";
import type { Clients } from "./chain.js";
import type { Config } from "./config.js";
import { PolicyError } from "./errors.js";
import {
  WAD,
  distanceToBarrierPct,
  financingCostPerDayUsd,
  leverage,
  round,
  scenarios,
  turboValueUsd,
  usd,
  type Levels,
} from "./math.js";

interface RawSeries {
  turbo: Address;
  underlying: Address;
  isLong: boolean;
  ratio: bigint;
  financingLevel: bigint;
  barrier: bigint;
  financingRate: bigint;
  knockedOut: boolean;
  active: boolean;
}

const num = (v: bigint, decimals: number) => Number(formatUnits(v, decimals));

/** Everything the MCP tools do, on top of the engine and the agent's guard. */
export class TurboService {
  private readonly symbols = new Map<string, string>();
  private usdgInfo?: { address: Address; decimals: number };

  constructor(
    private readonly cfg: Config,
    private readonly clients: Clients,
  ) {}

  get engine(): Address {
    return this.cfg.engine as Address;
  }

  get guard(): Address {
    return this.cfg.guard as Address;
  }

  get usdgDecimals(): number {
    return this.usdgInfo?.decimals ?? 6;
  }

  private get pc() {
    return this.clients.publicClient;
  }

  private requireAgent(): Address {
    const agent = this.clients.agentAddress;
    if (!agent) throw new Error("No agent configured. Set AGENT_PRIVATE_KEY (or AGENT_ADDRESS for read-only mode).");
    return agent;
  }

  private requireWallet() {
    const { walletClient, account } = this.clients;
    if (!walletClient || !account) throw new Error("Read-only mode. Set AGENT_PRIVATE_KEY to trade.");
    return { walletClient, account };
  }

  // ---------------------------------------------------------------- reads

  async usdg() {
    if (!this.usdgInfo) {
      const address = await this.pc.readContract({ address: this.engine, abi: turboEngineAbi, functionName: "usdg" });
      const decimals = await this.pc.readContract({ address, abi: erc20Abi, functionName: "decimals" });
      this.usdgInfo = { address, decimals };
    }
    return this.usdgInfo;
  }

  private async symbol(token: Address): Promise<string> {
    const key = token.toLowerCase();
    let s = this.symbols.get(key);
    if (!s) {
      s = await this.pc.readContract({ address: token, abi: erc20Abi, functionName: "symbol" });
      this.symbols.set(key, s);
    }
    return s;
  }

  private async rawSeries(id: number): Promise<{ s: RawSeries; spot: bigint }> {
    const [s, spot] = await Promise.all([
      this.pc.readContract({ address: this.engine, abi: turboEngineAbi, functionName: "getSeries", args: [BigInt(id)] }),
      this.pc.readContract({ address: this.engine, abi: turboEngineAbi, functionName: "spotPrice", args: [BigInt(id)] }),
    ]);
    return { s: s as RawSeries, spot };
  }

  private levels(s: RawSeries, spot: bigint): Levels {
    return { spot, financingLevel: s.financingLevel, barrier: s.barrier, ratio: s.ratio, isLong: s.isLong };
  }

  private async turboBalance(turbo: Address): Promise<bigint> {
    return this.pc.readContract({ address: turbo, abi: erc20Abi, functionName: "balanceOf", args: [this.guard] });
  }

  async seriesCount(): Promise<number> {
    return Number(
      await this.pc.readContract({ address: this.engine, abi: turboEngineAbi, functionName: "seriesCount" }),
    );
  }

  async policy() {
    const agent = this.requireAgent();
    const [p, paused, block] = await Promise.all([
      this.pc.readContract({ address: this.guard, abi: agentGuardAbi, functionName: "policies", args: [agent] }),
      this.pc.readContract({ address: this.guard, abi: agentGuardAbi, functionName: "paused" }),
      this.pc.getBlock(),
    ]);
    const [expiresAt, maxLeverageBps, canClose, maxPerTrade, dailyLimit] = p;
    const authorized = expiresAt > 0n;
    const expired = authorized && expiresAt <= block.timestamp;
    return { agent, expiresAt, maxLeverageBps, canClose, maxPerTrade, dailyLimit, paused, authorized, expired };
  }

  async describeSeries(id: number, maxLeverage?: number) {
    const { s, spot } = await this.rawSeries(id);
    const [turboSymbol, underlyingSymbol, allowedByOwner] = await Promise.all([
      this.symbol(s.turbo),
      this.symbol(s.underlying),
      this.pc.readContract({
        address: this.guard,
        abi: agentGuardAbi,
        functionName: "allowedUnderlying",
        args: [s.underlying],
      }),
    ]);
    const lev = leverage(spot, s.financingLevel, s.isLong);
    return {
      seriesId: id,
      turboSymbol,
      turbo: s.turbo,
      underlyingSymbol,
      underlying: s.underlying,
      direction: s.isLong ? ("long" as const) : ("short" as const),
      spotUsd: round(usd(spot)),
      financingLevelUsd: round(usd(s.financingLevel)),
      knockOutBarrierUsd: round(usd(s.barrier)),
      leverage: lev === null ? null : round(lev),
      distanceToKnockOutPct: round(distanceToBarrierPct(spot, s.barrier, s.isLong)),
      turboPriceUsd: round(usd(turboValueUsd(this.levels(s, spot), spot, WAD)), 4),
      financingRatePctPerYear: round(Number((s.financingRate * 10_000n) / WAD) / 100),
      knockedOut: s.knockedOut,
      active: s.active,
      allowedByOwner,
      tradableByAgent:
        allowedByOwner &&
        s.active &&
        !s.knockedOut &&
        lev !== null &&
        (maxLeverage === undefined || lev <= maxLeverage),
    };
  }

  async listSeries(underlying?: string) {
    const count = await this.seriesCount();
    const maxLeverage = this.clients.agentAddress ? (await this.policy()).maxLeverageBps / 10_000 : undefined;
    const all = await Promise.all(Array.from({ length: count }, (_, i) => this.describeSeries(i, maxLeverage)));
    const series = underlying
      ? all.filter((s) => s.underlyingSymbol.toLowerCase() === underlying.toLowerCase())
      : all;
    return { count: series.length, tradable: series.filter((s) => s.tradableByAgent).length, series };
  }

  async limits() {
    const { address: usdgAddress, decimals } = await this.usdg();
    const p = await this.policy();
    const count = await this.seriesCount();
    const [spent, remaining, balance, raws] = await Promise.all([
      this.pc.readContract({ address: this.guard, abi: agentGuardAbi, functionName: "spentToday", args: [p.agent] }),
      this.pc.readContract({ address: this.guard, abi: agentGuardAbi, functionName: "remainingToday", args: [p.agent] }),
      this.pc.readContract({ address: usdgAddress, abi: erc20Abi, functionName: "balanceOf", args: [this.guard] }),
      Promise.all(Array.from({ length: count }, (_, i) => this.rawSeries(i))),
    ]);

    const underlyings = [...new Map(raws.map(({ s }) => [s.underlying.toLowerCase(), s.underlying])).values()];
    const allowedUnderlyings: string[] = [];
    for (const u of underlyings) {
      const ok = await this.pc.readContract({
        address: this.guard,
        abi: agentGuardAbi,
        functionName: "allowedUnderlying",
        args: [u],
      });
      if (ok) allowedUnderlyings.push(await this.symbol(u));
    }

    return {
      agent: p.agent,
      guard: this.guard,
      active: p.authorized && !p.expired && !p.paused,
      authorized: p.authorized,
      paused: p.paused,
      expiresAt: p.authorized ? new Date(Number(p.expiresAt) * 1000).toISOString() : null,
      maxPerTradeUsdg: num(p.maxPerTrade, decimals),
      dailyLimitUsdg: num(p.dailyLimit, decimals),
      spentTodayUsdg: round(num(spent, decimals)),
      remainingTodayUsdg: round(num(remaining, decimals)),
      maxLeverage: p.maxLeverageBps / 10_000,
      canClose: p.canClose,
      guardUsdgBalance: round(num(balance, decimals)),
      allowedUnderlyings,
      note: "These limits are enforced by the AgentGuard contract and cannot be changed by the agent. A turbo can lose at most its price, so the most that can be lost per day is the daily limit.",
    };
  }

  async quote(id: number, usdgAmount: number) {
    const agent = this.requireAgent();
    const { decimals } = await this.usdg();
    const amount = parseUnits(String(usdgAmount), decimals);
    const [{ s, spot }, [turbosOut, fee], [ok, reason], series] = await Promise.all([
      this.rawSeries(id),
      this.pc.readContract({
        address: this.engine,
        abi: turboEngineAbi,
        functionName: "quoteMint",
        args: [BigInt(id), amount],
      }),
      this.pc.readContract({
        address: this.guard,
        abi: agentGuardAbi,
        functionName: "checkOpen",
        args: [agent, BigInt(id), amount],
      }),
      this.describeSeries(id),
    ]);
    const costPerDay = financingCostPerDayUsd(this.levels(s, spot), s.financingRate, turbosOut);
    return {
      series,
      usdgAmount,
      turbosOut: formatUnits(turbosOut, 18),
      feeUsdg: num(fee, decimals),
      maxLossUsdg: usdgAmount,
      knockOutIf: `${series.underlyingSymbol} ${s.isLong ? "falls" : "rises"} to $${series.knockOutBarrierUsd} (${series.distanceToKnockOutPct}% away)`,
      financingCostPerDayUsd: round(usd(costPerDay), 4),
      guardCheck: ok ? { allowed: true as const } : { allowed: false as const, reason },
    };
  }

  async explain(id: number, usdgAmount?: number) {
    const { decimals } = await this.usdg();
    const { s, spot } = await this.rawSeries(id);
    const series = await this.describeSeries(id);
    const toUsd = (usdgUnits: bigint) => usdgUnits * 10n ** BigInt(18 - decimals);

    let turbos: bigint;
    let costUsd: bigint;
    let basis: "hypothetical" | "open position";
    if (usdgAmount !== undefined) {
      const amount = parseUnits(String(usdgAmount), decimals);
      [turbos] = await this.pc.readContract({
        address: this.engine,
        abi: turboEngineAbi,
        functionName: "quoteMint",
        args: [BigInt(id), amount],
      });
      costUsd = toUsd(amount);
      basis = "hypothetical";
    } else {
      turbos = await this.turboBalance(s.turbo);
      if (turbos === 0n) throw new Error(`No open position in series ${id}. Pass usdgAmount for a hypothetical.`);
      const cost = await this.pc.readContract({
        address: this.guard,
        abi: agentGuardAbi,
        functionName: "costBasis",
        args: [BigInt(id)],
      });
      costUsd = toUsd(cost);
      basis = "open position";
    }

    const levels = this.levels(s, spot);
    const perDay = usd(financingCostPerDayUsd(levels, s.financingRate, turbos));
    const lev = series.leverage;
    const sym = series.underlyingSymbol;
    const summary = [
      `${series.turboSymbol}: ${series.direction} ${sym}${lev === null ? " (currently worthless)" : ` at ${lev}x leverage`}.`,
      `Knock-out if ${sym} ${s.isLong ? "falls" : "rises"} ${series.distanceToKnockOutPct}% to $${series.knockOutBarrierUsd}.`,
      `Maximum loss: ${round(usd(costUsd))} USDG, the amount paid. No margin calls and no funding payments.`,
      lev === null ? "" : `Each 1% move in ${sym} moves the position by about ${lev}%.`,
      `Holding costs about $${round(perDay, 4)} per day in financing, built into the financing level.`,
      "After a knock-out the position is closed near the barrier; after a price gap the residual can be lower, down to zero.",
    ].filter(Boolean);

    return {
      series,
      basis,
      costUsdg: round(usd(costUsd)),
      turbos: formatUnits(turbos, 18),
      summary,
      scenarios: scenarios(levels, turbos, costUsd),
    };
  }

  async positions() {
    const { address: usdgAddress, decimals } = await this.usdg();
    const count = await this.seriesCount();
    const positions = [];
    for (let id = 0; id < count; id++) {
      const { s } = await this.rawSeries(id);
      const balance = await this.turboBalance(s.turbo);
      if (balance === 0n) continue;
      const [[valueOut], basis, series] = await Promise.all([
        this.pc.readContract({
          address: this.engine,
          abi: turboEngineAbi,
          functionName: "quoteRedeem",
          args: [BigInt(id), balance],
        }),
        this.pc.readContract({ address: this.guard, abi: agentGuardAbi, functionName: "costBasis", args: [BigInt(id)] }),
        this.describeSeries(id),
      ]);
      const value = num(valueOut, decimals);
      const cost = num(basis, decimals);
      positions.push({
        seriesId: id,
        turbo: series.turboSymbol,
        underlying: series.underlyingSymbol,
        direction: series.direction,
        turbos: formatUnits(balance, 18),
        valueUsdg: round(value),
        costUsdg: round(cost),
        pnlUsdg: round(value - cost),
        pnlPct: cost > 0 ? round(((value - cost) / cost) * 100) : null,
        leverageNow: series.leverage,
        spotUsd: series.spotUsd,
        knockOutBarrierUsd: series.knockOutBarrierUsd,
        distanceToKnockOutPct: series.distanceToKnockOutPct,
        knockedOut: series.knockedOut,
        maxRemainingLossUsdg: round(value),
      });
    }
    const usdgBalance = await this.pc.readContract({
      address: usdgAddress,
      abi: erc20Abi,
      functionName: "balanceOf",
      args: [this.guard],
    });
    const totalValue = positions.reduce((a, p) => a + p.valueUsdg, 0);
    const totalCost = positions.reduce((a, p) => a + p.costUsdg, 0);
    return {
      guard: this.guard,
      usdgBalance: round(num(usdgBalance, decimals)),
      openPositions: positions.length,
      totalValueUsdg: round(totalValue),
      totalPnlUsdg: round(totalValue - totalCost),
      positions,
    };
  }

  // --------------------------------------------------------------- writes

  async open(id: number, usdgAmount: number, maxSlippageBps = 50) {
    const { walletClient, account } = this.requireWallet();
    const { decimals } = await this.usdg();
    const amount = parseUnits(String(usdgAmount), decimals);

    // Ask the guard first so a blocked trade costs no gas and returns a clear reason.
    const [ok, reason] = await this.pc.readContract({
      address: this.guard,
      abi: agentGuardAbi,
      functionName: "checkOpen",
      args: [account.address, BigInt(id), amount],
    });
    if (!ok) throw new PolicyError(reason);

    const [quoted] = await this.pc.readContract({
      address: this.engine,
      abi: turboEngineAbi,
      functionName: "quoteMint",
      args: [BigInt(id), amount],
    });
    const minOut = (quoted * BigInt(10_000 - maxSlippageBps)) / 10_000n;

    const { request } = await this.pc.simulateContract({
      account,
      address: this.guard,
      abi: agentGuardAbi,
      functionName: "openTurbo",
      args: [BigInt(id), amount, minOut],
    });
    const hash = await walletClient.writeContract(request);
    const receipt = await this.pc.waitForTransactionReceipt({ hash });
    if (receipt.status !== "success") throw new Error(`Transaction ${hash} reverted.`);

    const [event] = parseEventLogs({ abi: agentGuardAbi, eventName: "TurboOpened", logs: receipt.logs });
    const [remaining, series] = await Promise.all([
      this.pc.readContract({
        address: this.guard,
        abi: agentGuardAbi,
        functionName: "remainingToday",
        args: [account.address],
      }),
      this.describeSeries(id),
    ]);
    // The engine refunds the part of the budget the fill did not use; the event carries what was paid.
    const paid = event ? num(event.args.usdgIn, decimals) : usdgAmount;
    return {
      txHash: hash,
      seriesId: id,
      turbo: series.turboSymbol,
      usdgSpent: round(paid),
      usdgRefunded: round(usdgAmount - paid),
      turbosReceived: formatUnits(event?.args.turbosOut ?? 0n, 18),
      entryLeverage: event ? round(Number(event.args.leverageBps) / 10_000) : series.leverage,
      knockOutBarrierUsd: series.knockOutBarrierUsd,
      distanceToKnockOutPct: series.distanceToKnockOutPct,
      maxLossUsdg: round(paid),
      remainingTodayUsdg: round(num(remaining, decimals)),
    };
  }

  /** USDG bounds for a roll: what may be paid (capped at what the guard allows) and what must come back. */
  private rollBounds(usdgOut: bigint, usdgIn: bigint, maxSlippageBps: number, spendCap: bigint) {
    const withSlippage = (usdgIn * BigInt(10_000 + maxSlippageBps) + 9_999n) / 10_000n;
    const maxUsdgIn = usdgIn === 0n ? 0n : withSlippage < spendCap ? withSlippage : usdgIn > spendCap ? usdgIn : spendCap;
    const minUsdgOut = (usdgOut * BigInt(10_000 - maxSlippageBps)) / 10_000n;
    return { maxUsdgIn, minUsdgOut };
  }

  private async rollAmount(fromId: number, amount: "all" | number) {
    const { s } = await this.rawSeries(fromId);
    const balance = await this.turboBalance(s.turbo);
    if (balance === 0n) throw new Error(`The guard holds no turbos of series ${fromId}.`);
    const turbosIn = amount === "all" ? balance : parseUnits(String(amount), 18);
    if (turbosIn > balance) throw new Error(`Only ${formatUnits(balance, 18)} turbos of series ${fromId} are held.`);
    return turbosIn;
  }

  private async spendCap(agent: Address) {
    const [p, remaining] = await Promise.all([
      this.policy(),
      this.pc.readContract({ address: this.guard, abi: agentGuardAbi, functionName: "remainingToday", args: [agent] }),
    ]);
    return p.maxPerTrade < remaining ? p.maxPerTrade : remaining;
  }

  /** What moving a position into another series would pay or cost, and whether the guard allows it. */
  async quoteRoll(fromId: number, toId: number, amount: "all" | number, maxSlippageBps = 50) {
    const agent = this.requireAgent();
    const { decimals } = await this.usdg();
    const turbosIn = await this.rollAmount(fromId, amount);
    const [[usdgOut, usdgIn, fee, reason], cap, from, to] = await Promise.all([
      this.pc.readContract({
        address: this.engine,
        abi: turboEngineAbi,
        functionName: "quoteRoll",
        args: [BigInt(fromId), BigInt(toId), turbosIn],
      }),
      this.spendCap(agent),
      this.describeSeries(fromId),
      this.describeSeries(toId),
    ]);
    const { maxUsdgIn } = this.rollBounds(usdgOut, usdgIn, maxSlippageBps, cap);
    const [ok, why] = await this.pc.readContract({
      address: this.guard,
      abi: agentGuardAbi,
      functionName: "checkRoll",
      args: [agent, BigInt(fromId), BigInt(toId), turbosIn, maxUsdgIn],
    });
    const brief = (s: typeof from) => ({
      seriesId: s.seriesId,
      turbo: s.turboSymbol,
      leverage: s.leverage,
      knockOutBarrierUsd: s.knockOutBarrierUsd,
      distanceToKnockOutPct: s.distanceToKnockOutPct,
    });
    return {
      from: brief(from),
      to: brief(to),
      turbos: formatUnits(turbosIn, 18),
      usdgReceived: round(num(usdgOut, decimals)),
      usdgPaid: round(num(usdgIn, decimals)),
      feeUsdg: round(num(fee, decimals)),
      possible: reason === "",
      ...(reason === "" ? {} : { reason }),
      guardCheck: ok ? { allowed: true as const } : { allowed: false as const, reason: why },
      note: `No DEX trade: the position keeps its ${from.underlyingSymbol} exposure and only the debt difference is settled. More leverage pays USDG into the guard; less leverage costs USDG and counts against the daily limit.`,
    };
  }

  async roll(fromId: number, toId: number, amount: "all" | number, maxSlippageBps = 50) {
    const { walletClient, account } = this.requireWallet();
    const { decimals } = await this.usdg();
    const turbosIn = await this.rollAmount(fromId, amount);
    const [[usdgOut, usdgIn, , reason], cap] = await Promise.all([
      this.pc.readContract({
        address: this.engine,
        abi: turboEngineAbi,
        functionName: "quoteRoll",
        args: [BigInt(fromId), BigInt(toId), turbosIn],
      }),
      this.spendCap(account.address),
    ]);
    if (reason) throw new Error(`The engine cannot roll this position: ${reason}.`);
    const { maxUsdgIn, minUsdgOut } = this.rollBounds(usdgOut, usdgIn, maxSlippageBps, cap);

    // Ask the guard first so a blocked roll costs no gas and returns a clear reason.
    const [ok, why] = await this.pc.readContract({
      address: this.guard,
      abi: agentGuardAbi,
      functionName: "checkRoll",
      args: [account.address, BigInt(fromId), BigInt(toId), turbosIn, maxUsdgIn],
    });
    if (!ok) throw new PolicyError(why);

    const { request } = await this.pc.simulateContract({
      account,
      address: this.guard,
      abi: agentGuardAbi,
      functionName: "rollTurbo",
      args: [BigInt(fromId), BigInt(toId), turbosIn, maxUsdgIn, minUsdgOut],
    });
    const hash = await walletClient.writeContract(request);
    const receipt = await this.pc.waitForTransactionReceipt({ hash });
    if (receipt.status !== "success") throw new Error(`Transaction ${hash} reverted.`);

    const [event] = parseEventLogs({ abi: agentGuardAbi, eventName: "TurboRolled", logs: receipt.logs });
    const [remaining, to] = await Promise.all([
      this.pc.readContract({
        address: this.guard,
        abi: agentGuardAbi,
        functionName: "remainingToday",
        args: [account.address],
      }),
      this.describeSeries(toId),
    ]);
    return {
      txHash: hash,
      fromSeriesId: fromId,
      toSeriesId: toId,
      turbo: to.turboSymbol,
      turbosMoved: formatUnits(turbosIn, 18),
      usdgReceived: round(num(event?.args.usdgOut ?? 0n, decimals)),
      usdgPaid: round(num(event?.args.usdgIn ?? 0n, decimals)),
      leverageNow: to.leverage,
      knockOutBarrierUsd: to.knockOutBarrierUsd,
      distanceToKnockOutPct: to.distanceToKnockOutPct,
      remainingTodayUsdg: round(num(remaining, decimals)),
    };
  }

  async close(id: number, amount: "all" | number, maxSlippageBps = 50) {
    const { walletClient, account } = this.requireWallet();
    const { decimals } = await this.usdg();
    const { s } = await this.rawSeries(id);
    const balance = await this.turboBalance(s.turbo);
    if (balance === 0n) throw new Error(`The guard holds no turbos of series ${id}.`);
    const turbosIn = amount === "all" ? balance : parseUnits(String(amount), 18);
    if (turbosIn > balance) throw new Error(`Only ${formatUnits(balance, 18)} turbos of series ${id} are held.`);

    const [quoted] = await this.pc.readContract({
      address: this.engine,
      abi: turboEngineAbi,
      functionName: "quoteRedeem",
      args: [BigInt(id), turbosIn],
    });
    const minOut = (quoted * BigInt(10_000 - maxSlippageBps)) / 10_000n;

    const { request } = await this.pc.simulateContract({
      account,
      address: this.guard,
      abi: agentGuardAbi,
      functionName: "closeTurbo",
      args: [BigInt(id), turbosIn, minOut],
    });
    const hash = await walletClient.writeContract(request);
    const receipt = await this.pc.waitForTransactionReceipt({ hash });
    if (receipt.status !== "success") throw new Error(`Transaction ${hash} reverted.`);

    const [event] = parseEventLogs({ abi: agentGuardAbi, eventName: "TurboClosed", logs: receipt.logs });
    return {
      txHash: hash,
      seriesId: id,
      turbosSold: formatUnits(turbosIn, 18),
      usdgReceived: round(num(event?.args.usdgOut ?? 0n, decimals)),
      wasKnockedOut: s.knockedOut,
    };
  }
}

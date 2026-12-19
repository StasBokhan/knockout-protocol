import type { Address, Hash, PublicClient } from "viem";
import { agentGuardAbi, turboEngineAbi } from "./abis";
import type { Deployment } from "./chain";

export type Activity = {
  key: string;
  block: bigint;
  logIndex: number;
  time: number;
  tx: Hash;
  actor: "agent" | "you" | "trader" | "protocol";
  kind: "bought" | "sold" | "collected" | "knockedOut" | "rolled";
  seriesId: number;
  toSeriesId?: number; // rolls: the series the turbos moved into
  paid?: boolean; // rolls: true if the holder paid `usdg`, false if they received it
  turbos?: bigint;
  usdg?: bigint;
  leverage?: number;
  price?: bigint;
};

type MintLog = { block: bigint; logIndex: number; tx: Hash; seriesId: number; payer: Address; to: Address; usdg: bigint; turbos: bigint };
type RedeemLog = { block: bigint; logIndex: number; tx: Hash; seriesId: number; from: Address; usdg: bigint; turbos: bigint };
type KnockLog = { block: bigint; logIndex: number; tx: Hash; seriesId: number; price: bigint };
type RollLog = {
  block: bigint;
  logIndex: number;
  tx: Hash;
  fromId: number;
  toId: number;
  holder: Address;
  to: Address;
  turbos: bigint;
  usdgOut: bigint;
  usdgIn: bigint;
};
type GuardLog = {
  block: bigint;
  logIndex: number;
  tx: Hash;
  kind: "bought" | "sold";
  seriesId: number;
  usdg: bigint;
  turbos: bigint;
  leverage?: number;
};

// Robinhood Chain makes several blocks a second; its public RPCs accept wide log ranges, others may not.
const INITIAL_LOG_RANGE = 2_000_000n;
const MIN_LOG_RANGE = 1_000n;

const order = (a: { block: bigint; logIndex: number }, b: { block: bigint; logIndex: number }) =>
  a.block === b.block ? a.logIndex - b.logIndex : a.block < b.block ? -1 : 1;

/** Incrementally collects engine and guard events from the deploy block on, for the activity feed and cost basis. */
export class EventStore {
  private next: bigint;
  private logRange = INITIAL_LOG_RANGE;
  private mints: MintLog[] = [];
  private redeems: RedeemLog[] = [];
  private knocks: KnockLog[] = [];
  private rolls: RollLog[] = [];
  private guardLogs: GuardLog[] = [];
  private times = new Map<bigint, number>();

  constructor(private readonly d: Deployment) {
    this.next = BigInt(d.deployBlock);
  }

  /** RPCs cap the block range of a log query differently, so history is read in chunks that shrink when refused. */
  async sync(pc: PublicClient, toBlock: bigint): Promise<void> {
    while (this.next <= toBlock) {
      const end = this.next + this.logRange - 1n < toBlock ? this.next + this.logRange - 1n : toBlock;
      try {
        await this.syncRange(pc, end);
      } catch (e) {
        if (this.logRange <= MIN_LOG_RANGE) throw e;
        this.logRange = this.logRange / 4n > MIN_LOG_RANGE ? this.logRange / 4n : MIN_LOG_RANGE;
      }
    }
  }

  private async syncRange(pc: PublicClient, toBlock: bigint): Promise<void> {
    const range = { fromBlock: this.next, toBlock };
    const engine = { address: this.d.engine, abi: turboEngineAbi } as const;
    const guard = { address: this.d.guard, abi: agentGuardAbi } as const;
    const [minted, redeemed, knocked, rolled, opened, closed] = await Promise.all([
      pc.getContractEvents({ ...engine, eventName: "Minted", ...range }),
      pc.getContractEvents({ ...engine, eventName: "Redeemed", ...range }),
      pc.getContractEvents({ ...engine, eventName: "KnockedOut", ...range }),
      pc.getContractEvents({ ...engine, eventName: "Rolled", ...range }),
      pc.getContractEvents({ ...guard, eventName: "TurboOpened", ...range }),
      pc.getContractEvents({ ...guard, eventName: "TurboClosed", ...range }),
    ]);
    const base = (l: { blockNumber: bigint; logIndex: number; transactionHash: Hash }) => ({
      block: l.blockNumber,
      logIndex: l.logIndex,
      tx: l.transactionHash,
    });
    for (const l of minted) {
      const a = l.args;
      this.mints.push({ ...base(l), seriesId: Number(a.seriesId), payer: a.payer!, to: a.to!, usdg: a.usdgIn!, turbos: a.turbosOut! });
    }
    for (const l of redeemed) {
      const a = l.args;
      this.redeems.push({ ...base(l), seriesId: Number(a.seriesId), from: a.from!, usdg: a.usdgOut!, turbos: a.turbosIn! });
    }
    for (const l of knocked) this.knocks.push({ ...base(l), seriesId: Number(l.args.seriesId), price: l.args.price! });
    for (const l of rolled) {
      const a = l.args;
      this.rolls.push({
        ...base(l),
        fromId: Number(a.fromId),
        toId: Number(a.toId),
        holder: a.holder!,
        to: a.to!,
        turbos: a.turbos!,
        usdgOut: a.usdgOut!,
        usdgIn: a.usdgIn!,
      });
    }
    for (const l of opened) {
      const a = l.args;
      this.guardLogs.push({
        ...base(l),
        kind: "bought",
        seriesId: Number(a.seriesId),
        usdg: a.usdgIn!,
        turbos: a.turbosOut!,
        leverage: Number(a.leverageBps) / 10_000,
      });
    }
    for (const l of closed) {
      const a = l.args;
      this.guardLogs.push({ ...base(l), kind: "sold", seriesId: Number(a.seriesId), usdg: a.usdgOut!, turbos: a.turbosIn! });
    }

    const blocks = new Set(
      [...minted, ...redeemed, ...knocked, ...rolled, ...opened, ...closed].map((l) => l.blockNumber),
    );
    await Promise.all(
      [...blocks]
        .filter((b) => !this.times.has(b))
        .map(async (b) => this.times.set(b, Number((await pc.getBlock({ blockNumber: b })).timestamp))),
    );
    this.next = toBlock + 1n;
  }

  /** Average-cost basis per series for `owner`, from their mints, redeems and rolls. A roll carries the basis
   *  over to the new series, plus what the roll cost or minus what it paid out. */
  costBasis(owner: Address): Map<number, bigint> {
    const state = new Map<number, { cost: bigint; units: bigint }>();
    const get = (id: number) => state.get(id) ?? { cost: 0n, units: 0n };
    const events = [
      ...this.mints.filter((m) => m.to === owner).map((m) => ({ ...m, side: "buy" as const })),
      ...this.redeems.filter((r) => r.from === owner).map((r) => ({ ...r, side: "sell" as const })),
      ...this.rolls.filter((r) => r.holder === owner || r.to === owner).map((r) => ({ ...r, side: "roll" as const })),
    ].sort(order);
    for (const e of events) {
      if (e.side === "roll") {
        let moved = 0n;
        if (e.holder === owner) {
          const from = get(e.fromId);
          moved = from.units > 0n ? (from.cost * e.turbos) / from.units : 0n;
          state.set(e.fromId, { cost: from.cost - moved, units: from.units - e.turbos });
        }
        if (e.to === owner) {
          const to = get(e.toId);
          const cost = moved + e.usdgIn > e.usdgOut ? moved + e.usdgIn - e.usdgOut : 0n;
          state.set(e.toId, { cost: to.cost + cost, units: to.units + e.turbos });
        }
        continue;
      }
      const s = get(e.seriesId);
      if (e.side === "buy") {
        s.cost += e.usdg;
        s.units += e.turbos;
      } else if (s.units > 0n) {
        s.cost -= (s.cost * e.turbos) / s.units;
        s.units -= e.turbos;
      }
      state.set(e.seriesId, s);
    }
    return new Map([...state].map(([id, s]) => [id, s.cost]));
  }

  /** A redeem after its series' knock-out collects the residual instead of selling. */
  private afterKnockOut(r: RedeemLog): boolean {
    const k = this.knocks.find((x) => x.seriesId === r.seriesId);
    return Boolean(k && order(k, r) < 0);
  }

  activity(user: Address | null, limit = 40): Activity[] {
    const time = (b: bigint) => this.times.get(b) ?? 0;
    const guard = this.d.guard;
    const items: Activity[] = [
      ...this.guardLogs.map((g) => ({
        ...g,
        key: `g${g.tx}${g.logIndex}`,
        time: time(g.block),
        actor: "agent" as const,
        kind: g.kind === "sold" && this.afterKnockOut({ ...g, from: guard }) ? ("collected" as const) : g.kind,
      })),
      ...this.knocks.map((k) => ({
        ...k,
        key: `k${k.tx}${k.logIndex}`,
        time: time(k.block),
        actor: "protocol" as const,
        kind: "knockedOut" as const,
      })),
      ...this.mints
        .filter((m) => m.payer !== guard)
        .map((m) => ({
          ...m,
          key: `m${m.tx}${m.logIndex}`,
          time: time(m.block),
          actor: m.to === user ? ("you" as const) : ("trader" as const),
          kind: "bought" as const,
        })),
      ...this.rolls.map((r) => ({
        block: r.block,
        logIndex: r.logIndex,
        tx: r.tx,
        key: `o${r.tx}${r.logIndex}`,
        time: time(r.block),
        actor: r.holder === guard ? ("agent" as const) : r.holder === user ? ("you" as const) : ("trader" as const),
        kind: "rolled" as const,
        seriesId: r.fromId,
        toSeriesId: r.toId,
        paid: r.usdgIn > 0n,
        turbos: r.turbos,
        usdg: r.usdgIn > 0n ? r.usdgIn : r.usdgOut,
      })),
      ...this.redeems
        .filter((r) => r.from !== guard)
        .map((r) => ({
          ...r,
          key: `r${r.tx}${r.logIndex}`,
          time: time(r.block),
          actor: r.from === user ? ("you" as const) : ("trader" as const),
          kind: this.afterKnockOut(r) ? ("collected" as const) : ("sold" as const),
        })),
    ];
    return items.sort((a, b) => order(b, a)).slice(0, limit);
  }
}

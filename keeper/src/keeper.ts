import {
  BaseError,
  ContractFunctionRevertedError,
  createPublicClient,
  createWalletClient,
  defineChain,
  erc20Abi,
  http,
  parseAbi,
  parseEventLogs,
  type Address,
  type Hash,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { relayFeedAbi, turboEngineAbi } from "./abis.js";
import type { Config } from "./config.js";
import { leverageOf, missingLevels, planLadder, rateWad, seriesParams } from "./levels.js";

const aggregatorAbi = parseAbi([
  "function decimals() view returns (uint8)",
  "function latestRoundData() view returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)",
]);

export interface TickResult {
  checked: number;
  relayed?: { price: bigint; updatedAt: number; txHash: Hash };
  knockedOut: { seriesId: number; txHash: Hash }[];
  listed: { seriesId: number; symbol: string; leverage: number; txHash: Hash }[];
  retired: { seriesId: number; leverage: number; txHash: Hash }[];
  errors: { seriesId?: number; action: "relay" | "knockOut" | "list" | "retire"; reason: string }[];
}

export async function makeClients(cfg: Config) {
  const transport = http(cfg.rpcUrl);
  const chainId = await createPublicClient({ transport }).getChainId();
  const chain = defineChain({
    id: chainId,
    name: `chain ${chainId}`,
    nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [cfg.rpcUrl] } },
  });
  const account = privateKeyToAccount(cfg.privateKey as Hash);
  return {
    chainId,
    account,
    publicClient: createPublicClient({ chain, transport }),
    walletClient: createWalletClient({ chain, transport, account }),
    // Testnet: reads the real feed on the source chain (Robinhood Chain mainnet).
    sourceClient: cfg.relay ? createPublicClient({ transport: http(cfg.relay.sourceRpcUrl) }) : undefined,
  };
}

export type Clients = Awaited<ReturnType<typeof makeClients>>;

/**
 * One pass:
 * 0. on testnet, the latest mainnet Chainlink round is relayed into the RelayPriceFeed first;
 * 1. every series whose barrier has been touched (getSeries reports it as knocked out) is knocked out on-chain;
 * 2. with the ladder on, every leverage level is kept listed near the price (missing levels get a series, drifted
 *    duplicates are retired); with only relisting on, levels lost to a knock-out are listed again.
 * knockOut is permissionless; listing and retiring need the engine's keeper key (setKeeper) or the owner's.
 */
export class Keeper {
  private readonly engine: Address;

  constructor(
    private readonly cfg: Config,
    private readonly c: Clients,
  ) {
    this.engine = cfg.engine as Address;
  }

  async tick(): Promise<TickResult> {
    const result: TickResult = { checked: 0, knockedOut: [], listed: [], retired: [], errors: [] };
    if (this.cfg.relay) {
      try {
        await this.relay(result);
      } catch (e) {
        result.errors.push({ action: "relay", reason: explain(e) });
      }
    }

    const live = await this.read("liveSeries");
    const series = await Promise.all(live.map(async (id) => ({ id, s: await this.read("getSeries", [id]) })));
    result.checked = live.length;

    const touchedUnderlyings = new Map<Address, bigint>(); // underlying -> a series id to price it with
    for (const { id, s } of series) {
      if (!s.knockedOut) continue;
      touchedUnderlyings.set(s.underlying, id);
      try {
        const { hash } = await this.knockOut(id);
        result.knockedOut.push({ seriesId: Number(id), txHash: hash });
      } catch (e) {
        result.errors.push({ seriesId: Number(id), action: "knockOut", reason: explain(e) });
      }
    }

    if (this.cfg.ladder) {
      const underlyings = new Map<Address, bigint>();
      for (const { id, s } of series) if (!underlyings.has(s.underlying)) underlyings.set(s.underlying, id);
      for (const [underlying, pricingId] of underlyings) await this.ladder(underlying, pricingId, result);
    } else if (this.cfg.relist && result.knockedOut.length > 0) {
      for (const [underlying, pricingId] of touchedUnderlyings) await this.relist(underlying, pricingId, result);
    }
    return result;
  }

  /** Copies the source feed's latest round into the RelayPriceFeed if it is newer than the relayed one. */
  private async relay(result: TickResult) {
    const relay = this.cfg.relay!;
    const source = this.c.sourceClient!;
    const feed = relay.sourceFeed as Address;
    const [decimals, round] = await Promise.all([
      source.readContract({ address: feed, abi: aggregatorAbi, functionName: "decimals" }),
      source.readContract({ address: feed, abi: aggregatorAbi, functionName: "latestRoundData" }),
    ]);
    const [, answer, , updatedAt] = round;
    if (answer <= 0n) throw new Error(`source feed answered ${answer}`);
    const price = answer * 10n ** BigInt(18 - decimals);
    const [current, currentAt] = await this.c.publicClient.readContract({
      address: relay.feed as Address,
      abi: relayFeedAbi,
      functionName: "latestRound",
      args: [relay.asset as Address],
    });
    if (updatedAt <= currentAt && price === current) return; // already relayed
    if (updatedAt < currentAt) return; // the relay holds a newer round (e.g. pushed by hand)
    const { request } = await this.c.publicClient.simulateContract({
      account: this.c.account,
      address: relay.feed as Address,
      abi: relayFeedAbi,
      functionName: "push",
      args: [relay.asset as Address, price, updatedAt],
    });
    const { hash } = await this.send(request);
    result.relayed = { price, updatedAt: Number(updatedAt), txHash: hash };
  }

  /** Keeps one active series near every level for `underlying`, as the engine's keeper. */
  private async ladder(underlying: Address, pricingId: bigint, result: TickResult) {
    let spot: bigint;
    const active: { id: bigint; leverage: number }[] = [];
    try {
      spot = await this.read("spotPrice", [pricingId]);
      for (const id of await this.read("liveSeries")) {
        const s = await this.read("getSeries", [id]);
        if (s.underlying === underlying && s.active && !s.knockedOut) {
          active.push({ id, leverage: leverageOf(spot, s.financingLevel) });
        }
      }
    } catch (e) {
      result.errors.push({ action: "list", reason: explain(e) });
      return;
    }
    const plan = planLadder(this.cfg.levels, active);
    // List first, so a level is never left without a series while its old one is retired.
    if (plan.list.length > 0) await this.list(underlying, spot, plan.list, result);
    for (const id of plan.retire) {
      try {
        const { request } = await this.c.publicClient.simulateContract({
          account: this.c.account,
          address: this.engine,
          abi: turboEngineAbi,
          functionName: "setActive",
          args: [id, false],
        });
        const { hash } = await this.send(request);
        const leverage = active.find((s) => s.id === id)?.leverage ?? 0;
        result.retired.push({ seriesId: Number(id), leverage: Math.round(leverage * 100) / 100, txHash: hash });
      } catch (e) {
        result.errors.push({ seriesId: Number(id), action: "retire", reason: explain(e) });
      }
    }
  }

  private async relist(underlying: Address, pricingId: bigint, result: TickResult) {
    try {
      const spot = await this.read("spotPrice", [pricingId]);
      const live = await this.read("liveSeries");
      const leverages: number[] = [];
      for (const id of live) {
        const s = await this.read("getSeries", [id]);
        if (s.underlying === underlying && s.active && !s.knockedOut) leverages.push(leverageOf(spot, s.financingLevel));
      }
      await this.list(underlying, spot, missingLevels(this.cfg.levels, leverages), result);
    } catch (e) {
      result.errors.push({ action: "list", reason: explain(e) });
    }
  }

  private async list(underlying: Address, spot: bigint, levels: number[], result: TickResult) {
    try {
      const symbol = await this.c.publicClient.readContract({ address: underlying, abi: erc20Abi, functionName: "symbol" });
      for (const level of levels) {
        const { financingLevel, barrier } = seriesParams(spot, level, this.cfg.barrierBufferBps);
        const { request } = await this.c.publicClient.simulateContract({
          account: this.c.account,
          address: this.engine,
          abi: turboEngineAbi,
          functionName: "createSeries",
          args: [underlying, financingLevel, barrier, rateWad(this.cfg.financingRate)],
        });
        const { hash, logs } = await this.send(request);
        const [created] = parseEventLogs({ abi: turboEngineAbi, eventName: "SeriesCreated", logs });
        result.listed.push({ seriesId: Number(created?.args.seriesId ?? -1n), symbol, leverage: level, txHash: hash });
      }
    } catch (e) {
      result.errors.push({ action: "list", reason: explain(e) });
    }
  }

  private async knockOut(seriesId: bigint) {
    const { request } = await this.c.publicClient.simulateContract({
      account: this.c.account,
      address: this.engine,
      abi: turboEngineAbi,
      functionName: "knockOut",
      args: [seriesId],
    });
    return this.send(request);
  }

  private async send(request: Parameters<Clients["walletClient"]["writeContract"]>[0]) {
    const hash = await this.c.walletClient.writeContract(request);
    const receipt = await this.c.publicClient.waitForTransactionReceipt({ hash });
    if (receipt.status !== "success") throw new Error(`transaction ${hash} reverted`);
    return { hash, logs: receipt.logs };
  }

  private read<F extends "liveSeries" | "getSeries" | "spotPrice">(functionName: F, args?: readonly [bigint]) {
    return this.c.publicClient.readContract({
      address: this.engine,
      abi: turboEngineAbi,
      functionName,
      args,
    } as never) as Promise<ReadResult<F>>;
  }
}

type ReadResult<F> = F extends "liveSeries"
  ? readonly bigint[]
  : F extends "spotPrice"
    ? bigint
    : {
        turbo: Address;
        underlying: Address;
        isLong: boolean;
        ratio: bigint;
        financingLevel: bigint;
        barrier: bigint;
        financingRate: bigint;
        knockedOut: boolean;
        active: boolean;
      };

/** A revert's error name (e.g. MarketIsPaused, TooLittleOut) or the RPC error, in one line. */
export function explain(e: unknown): string {
  if (e instanceof BaseError) {
    const revert = e.walk((err) => err instanceof ContractFunctionRevertedError);
    if (revert instanceof ContractFunctionRevertedError) {
      return revert.data?.errorName ?? revert.reason ?? revert.shortMessage;
    }
    return e.shortMessage;
  }
  return e instanceof Error ? e.message : String(e);
}

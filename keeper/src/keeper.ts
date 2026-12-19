import {
  BaseError,
  ContractFunctionRevertedError,
  createPublicClient,
  createWalletClient,
  defineChain,
  erc20Abi,
  http,
  parseEventLogs,
  type Address,
  type Hash,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { turboEngineAbi } from "./abis.js";
import type { Config } from "./config.js";
import { leverageOf, missingLevels, rateWad, seriesParams } from "./levels.js";

export interface TickResult {
  checked: number;
  knockedOut: { seriesId: number; txHash: Hash }[];
  listed: { seriesId: number; symbol: string; leverage: number; txHash: Hash }[];
  errors: { seriesId?: number; action: "knockOut" | "list"; reason: string }[];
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
  };
}

export type Clients = Awaited<ReturnType<typeof makeClients>>;

/**
 * One pass over the live series:
 * 1. every series whose barrier has been touched (getSeries reports it as knocked out) is knocked out on-chain;
 * 2. with relisting on, each leverage level that lost its series gets a fresh one at the current price.
 * knockOut is permissionless; relisting needs the engine owner's key.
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
    const live = await this.read("liveSeries");
    const series = await Promise.all(live.map(async (id) => ({ id, s: await this.read("getSeries", [id]) })));
    const result: TickResult = { checked: live.length, knockedOut: [], listed: [], errors: [] };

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

    if (this.cfg.relist && result.knockedOut.length > 0) {
      for (const [underlying, pricingId] of touchedUnderlyings) await this.relist(underlying, pricingId, result);
    }
    return result;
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
      const symbol = await this.c.publicClient.readContract({ address: underlying, abi: erc20Abi, functionName: "symbol" });
      for (const level of missingLevels(this.cfg.levels, leverages)) {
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

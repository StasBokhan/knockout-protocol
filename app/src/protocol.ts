import { erc20Abi, parseAbi, type Address, type PublicClient } from "viem";
import { agentGuardAbi, lpVaultAbi, turboEngineAbi } from "./abis";
import type { Deployment } from "./chain";

const WAD = 10n ** 18n;
const priceFeedAbi = parseAbi([
  "function getPrice(address asset) view returns (uint256 price, uint256 updatedAt)",
  "function isPaused(address asset) view returns (bool)",
]);

export type SeriesView = {
  id: number;
  turbo: Address;
  symbol: string;
  underlying: Address;
  underlyingSymbol: string;
  financingLevel: bigint; // USD 1e18
  barrier: bigint; // USD 1e18
  financingRate: bigint; // 1e18 = 100% a year
  active: boolean;
  knockedOut: boolean; // barrier touched (settled or not)
  settled: boolean; // knock-out executed on-chain
  leverage: number;
  distancePct: number; // how far the price may fall before the knock-out
  pricePerTurbo: bigint; // USD 1e18: spot - F, the turbo's intrinsic value
};

export type MarketView = {
  symbol: string;
  spot: bigint;
  updatedAt: number;
  open: boolean;
  paused: boolean;
  oraclePaused: boolean;
  executionCostBps: number;
  openInterest: bigint;
  openInterestCap: bigint;
  mintFeeBps: number;
  redeemFeeBps: number;
};

export type Holding = { series: SeriesView; turbos: bigint; valueUsdg: bigint; costUsdg: bigint | null };

export type VaultView = {
  totalAssets: bigint;
  idle: bigint;
  totalDebt: bigint;
  utilizationBps: number;
  totalSupply: bigint;
  lossPending: boolean;
  availableToLend: bigint;
  insuranceFund: bigint;
  sharePrice: number; // USDG per share-unit, 1 at launch
  maxUtilizationBps: number; // lending stops here
  depositCap: bigint; // total deposits allowed
  depositsPaused: boolean;
};

/** Who controls the engine. The owner may hand it over in two steps, so a pending owner can exist. */
export type AdminView = { owner: Address; pendingOwner: Address };

export type UserView = {
  address: Address;
  eth: bigint; // for gas
  usdg: bigint;
  engineAllowance: bigint;
  vaultAllowance: bigint;
  turbos: Map<number, bigint>;
  vaultShares: bigint;
  vaultAssets: bigint;
  maxWithdraw: bigint;
  maxDeposit: bigint;
  holdings: Holding[];
};

export type GuardView = {
  address: Address;
  agent: Address;
  paused: boolean;
  authorized: boolean;
  expiresAt: number;
  maxLeverage: number;
  maxPerTrade: bigint;
  dailyLimit: bigint;
  spentToday: bigint;
  remainingToday: bigint;
  usdg: bigint;
  holdings: Holding[];
};

export type ProtocolState = {
  blockNumber: bigint;
  timestamp: number;
  market: MarketView;
  series: SeriesView[];
  vault: VaultView;
  user: UserView | null;
  guard: GuardView;
  admin: AdminView;
};

// Immutable per series: cache symbols across polls.
const symbolCache = new Map<Address, string>();
async function symbolOf(pc: PublicClient, token: Address): Promise<string> {
  let s = symbolCache.get(token);
  if (!s) {
    s = await pc.readContract({ address: token, abi: erc20Abi, functionName: "symbol" });
    symbolCache.set(token, s);
  }
  return s;
}

function leverageOf(spot: bigint, f: bigint): number {
  return spot > f ? Number((spot * 10_000n) / (spot - f)) / 10_000 : Number.POSITIVE_INFINITY;
}

export async function readState(pc: PublicClient, d: Deployment, userAddress: Address | null): Promise<ProtocolState> {
  const engine = { address: d.engine, abi: turboEngineAbi } as const;
  const vault = { address: d.vault, abi: lpVaultAbi } as const;
  const guard = { address: d.guard, abi: agentGuardAbi } as const;

  const [block, count, feed, open, mkt, mintFeeBps, redeemFeeBps] = await Promise.all([
    pc.getBlock(),
    pc.readContract({ ...engine, functionName: "seriesCount" }),
    pc.readContract({ ...engine, functionName: "priceFeed" }),
    pc.readContract({ ...engine, functionName: "isMarketOpen" }),
    pc.readContract({ ...engine, functionName: "marketOf", args: [d.spy] }),
    pc.readContract({ ...engine, functionName: "mintFeeBps" }),
    pc.readContract({ ...engine, functionName: "redeemFeeBps" }),
  ]);
  const [[spot, updatedAt], oraclePaused, underlyingSymbol] = await Promise.all([
    pc.readContract({ address: feed, abi: priceFeedAbi, functionName: "getPrice", args: [d.spy] }),
    pc.readContract({ address: feed, abi: priceFeedAbi, functionName: "isPaused", args: [d.spy] }),
    symbolOf(pc, d.spy),
  ]);

  const ids = Array.from({ length: Number(count) }, (_, i) => BigInt(i));
  const raw = await Promise.all(
    ids.map(async (id) => {
      const [s, info] = await Promise.all([
        pc.readContract({ ...engine, functionName: "getSeries", args: [id] }),
        pc.readContract({ ...engine, functionName: "seriesInfo", args: [id] }),
      ]);
      return { id, s, info, symbol: await symbolOf(pc, s.turbo) };
    }),
  );
  const series: SeriesView[] = raw.map(({ id, s, info, symbol }) => ({
    id: Number(id),
    turbo: s.turbo,
    symbol,
    underlying: s.underlying,
    underlyingSymbol,
    financingLevel: s.financingLevel,
    barrier: s.barrier,
    financingRate: s.financingRate,
    active: s.active,
    knockedOut: s.knockedOut,
    settled: info.knockedOut,
    leverage: leverageOf(spot, s.financingLevel),
    distancePct: spot > s.barrier ? Number(((spot - s.barrier) * 1_000_000n) / spot) / 10_000 : 0,
    pricePerTurbo: spot > s.financingLevel && !s.knockedOut ? spot - s.financingLevel : 0n,
  }));

  const [
    totalAssets,
    idle,
    totalDebt,
    utilizationBps,
    totalSupply,
    lossPending,
    availableToLend,
    oneShare,
    insuranceFund,
    maxUtilizationBps,
    depositCap,
    depositsPaused,
    owner,
    pendingOwner,
  ] = await Promise.all([
    pc.readContract({ ...vault, functionName: "totalAssets" }),
    pc.readContract({ ...vault, functionName: "idle" }),
    pc.readContract({ ...vault, functionName: "totalDebt" }),
    pc.readContract({ ...vault, functionName: "utilizationBps" }),
    pc.readContract({ ...vault, functionName: "totalSupply" }),
    pc.readContract({ ...vault, functionName: "lossPending" }),
    pc.readContract({ ...vault, functionName: "availableToLend" }),
    pc.readContract({ ...vault, functionName: "convertToAssets", args: [10n ** 12n] }), // 1 share (12 decimals)
    pc.readContract({ ...engine, functionName: "insuranceFund" }),
    pc.readContract({ ...vault, functionName: "maxUtilizationBps" }),
    pc.readContract({ ...vault, functionName: "depositCap" }),
    pc.readContract({ ...vault, functionName: "depositsPaused" }),
    pc.readContract({ ...engine, functionName: "owner" }),
    pc.readContract({ ...engine, functionName: "pendingOwner" }),
  ]);

  const holdingsOf = async (owner: Address, withCostBasis: boolean): Promise<Holding[]> => {
    const balances = await Promise.all(
      series.map((s) => pc.readContract({ address: s.turbo, abi: erc20Abi, functionName: "balanceOf", args: [owner] })),
    );
    const held = series.map((s, i) => ({ s, turbos: balances[i] })).filter((h) => h.turbos > 0n);
    return Promise.all(
      held.map(async ({ s, turbos }) => {
        const [[valueUsdg], cost] = await Promise.all([
          pc.readContract({ ...engine, functionName: "quoteRedeem", args: [BigInt(s.id), turbos] }),
          withCostBasis ? pc.readContract({ ...guard, functionName: "costBasis", args: [BigInt(s.id)] }) : null,
        ]);
        return { series: s, turbos, valueUsdg, costUsdg: cost };
      }),
    );
  };

  const [policy, remainingToday, spentToday, guardPaused, guardUsdg, guardHoldings] = await Promise.all([
    pc.readContract({ ...guard, functionName: "policies", args: [d.agent] }),
    pc.readContract({ ...guard, functionName: "remainingToday", args: [d.agent] }),
    pc.readContract({ ...guard, functionName: "spentToday", args: [d.agent] }),
    pc.readContract({ ...guard, functionName: "paused" }),
    pc.readContract({ address: d.usdg, abi: erc20Abi, functionName: "balanceOf", args: [d.guard] }),
    holdingsOf(d.guard, true),
  ]);
  const [expiresAt, maxLeverageBps, , maxPerTrade, dailyLimit] = policy;

  let user: UserView | null = null;
  if (userAddress) {
    const [eth, usdg, engineAllowance, vaultAllowance, vaultShares, maxWithdraw, maxDeposit, balances, holdings] =
      await Promise.all([
        pc.getBalance({ address: userAddress }),
        pc.readContract({ address: d.usdg, abi: erc20Abi, functionName: "balanceOf", args: [userAddress] }),
        pc.readContract({ address: d.usdg, abi: erc20Abi, functionName: "allowance", args: [userAddress, d.engine] }),
        pc.readContract({ address: d.usdg, abi: erc20Abi, functionName: "allowance", args: [userAddress, d.vault] }),
        pc.readContract({ ...vault, functionName: "balanceOf", args: [userAddress] }),
        pc.readContract({ ...vault, functionName: "maxWithdraw", args: [userAddress] }),
        pc.readContract({ ...vault, functionName: "maxDeposit", args: [userAddress] }),
        Promise.all(
          series.map((s) =>
            pc.readContract({ address: s.turbo, abi: erc20Abi, functionName: "balanceOf", args: [userAddress] }),
          ),
        ),
        holdingsOf(userAddress, false),
      ]);
    const vaultAssets =
      vaultShares > 0n ? await pc.readContract({ ...vault, functionName: "convertToAssets", args: [vaultShares] }) : 0n;
    user = {
      address: userAddress,
      eth,
      usdg,
      engineAllowance,
      vaultAllowance,
      turbos: new Map(series.map((s, i) => [s.id, balances[i]])),
      vaultShares,
      vaultAssets,
      maxWithdraw,
      maxDeposit,
      holdings,
    };
  }

  return {
    blockNumber: block.number,
    timestamp: Number(block.timestamp),
    market: {
      symbol: underlyingSymbol,
      spot,
      updatedAt: Number(updatedAt),
      open,
      paused: mkt.paused,
      oraclePaused,
      executionCostBps: mkt.executionCostBps,
      openInterest: mkt.openInterest,
      openInterestCap: mkt.openInterestCap,
      mintFeeBps,
      redeemFeeBps,
    },
    series,
    vault: {
      totalAssets,
      idle,
      totalDebt,
      utilizationBps: Number(utilizationBps),
      totalSupply,
      lossPending,
      availableToLend,
      insuranceFund,
      sharePrice: Number(oneShare) / 1e6,
      maxUtilizationBps: Number(maxUtilizationBps),
      depositCap,
      depositsPaused,
    },
    user,
    guard: {
      address: d.guard,
      agent: d.agent,
      paused: guardPaused,
      authorized: expiresAt > 0n,
      expiresAt: Number(expiresAt),
      maxLeverage: maxLeverageBps / 10_000,
      maxPerTrade,
      dailyLimit,
      spentToday,
      remainingToday,
      usdg: guardUsdg,
      holdings: guardHoldings,
    },
    admin: { owner, pendingOwner },
  };
}

/** Exposure in USDG for a number of turbos: each turbo is backed by one underlying token. */
export function exposureUsdg(turbos: bigint, spot: bigint): bigint {
  return (turbos * spot) / WAD / 10n ** 12n;
}

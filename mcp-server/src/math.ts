// Pure turbo math. Prices and levels are USD with 18 decimals; turbo amounts have 18 decimals.

export const WAD = 10n ** 18n;

export interface Levels {
  spot: bigint;
  financingLevel: bigint;
  barrier: bigint;
  ratio: bigint;
  isLong: boolean;
}

/** USD (1e18) -> number rounded to cents. */
export function usd(x: bigint): number {
  return Number(x / 10n ** 14n) / 10_000;
}

export function round(n: number, digits = 2): number {
  const f = 10 ** digits;
  return Math.round(n * f) / f;
}

/** Effective leverage (3 = 3x), or null when the turbo is worthless. */
export function leverage(spot: bigint, financingLevel: bigint, isLong: boolean): number | null {
  const diff = isLong ? spot - financingLevel : financingLevel - spot;
  if (diff <= 0n) return null;
  return Number((spot * 10_000n) / diff) / 10_000;
}

/** How far (in %) the underlying must move against the position to hit the barrier. */
export function distanceToBarrierPct(spot: bigint, barrier: bigint, isLong: boolean): number {
  if (spot === 0n) return 0;
  const diff = isLong ? spot - barrier : barrier - spot;
  return Number((diff * 1_000_000n) / spot) / 10_000;
}

export function isKnockedOutAt(price: bigint, barrier: bigint, isLong: boolean): boolean {
  return isLong ? price <= barrier : price >= barrier;
}

/** USD value (1e18) of `turbos` at an underlying `price`. Never negative. */
export function turboValueUsd(levels: Levels, price: bigint, turbos: bigint): bigint {
  const diff = levels.isLong ? price - levels.financingLevel : levels.financingLevel - price;
  if (diff <= 0n) return 0n;
  return (((diff * levels.ratio) / WAD) * turbos) / WAD;
}

/** Financing cost per day in USD (1e18): F * rate / 365 per underlying unit held. */
export function financingCostPerDayUsd(levels: Levels, annualRate: bigint, turbos: bigint): bigint {
  const perUnitPerDay = (levels.financingLevel * annualRate) / WAD / 365n;
  return (((perUnitPerDay * levels.ratio) / WAD) * turbos) / WAD;
}

export interface ScenarioRow {
  movePct: number;
  priceUsd: number;
  knockedOut: boolean;
  valueUsd: number;
  pnlUsd: number;
  pnlPct: number | null;
}

/**
 * Value of a position for a set of underlying moves. When a move crosses the barrier the
 * turbo is knocked out and closed near the barrier, so the value shown is the residual at the
 * barrier. In a gap the residual can be lower, down to zero, but never below zero.
 */
export function scenarios(
  levels: Levels,
  turbos: bigint,
  costUsd: bigint,
  moves: number[] = [-20, -10, -5, -2, 0, 2, 5, 10, 20],
): ScenarioRow[] {
  return moves.map((movePct) => {
    const price = (levels.spot * BigInt(Math.round((100 + movePct) * 100))) / 10_000n;
    const knockedOut = isKnockedOutAt(price, levels.barrier, levels.isLong);
    const value = turboValueUsd(levels, knockedOut ? levels.barrier : price, turbos);
    const pnl = value - costUsd;
    return {
      movePct,
      priceUsd: usd(price),
      knockedOut,
      valueUsd: round(usd(value)),
      pnlUsd: round(usd(pnl)),
      pnlPct: costUsd > 0n ? round(Number((pnl * 10_000n) / costUsd) / 100) : null,
    };
  });
}

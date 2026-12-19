/** Pure helpers for deciding which leverage levels need a new series. Prices are USD with 18 decimals. */

const WAD = 10n ** 18n;

/** Effective leverage of a turbo long: spot / (spot - financing level). */
export function leverageOf(spot: bigint, financingLevel: bigint): number {
  if (spot <= financingLevel) return Number.POSITIVE_INFINITY;
  return Number((spot * 10_000n) / (spot - financingLevel)) / 10_000;
}

/** Index of the level closest to `leverage` by ratio: 7x is closer to 5x than to 10x. */
export function nearestLevel(levels: readonly number[], leverage: number): number {
  let best = 0;
  let bestRatio = Number.POSITIVE_INFINITY;
  levels.forEach((level, i) => {
    const ratio = leverage > level ? leverage / level : level / leverage;
    if (ratio < bestRatio) {
      best = i;
      bestRatio = ratio;
    }
  });
  return best;
}

/** Levels that no live series is closest to. Each live series covers the level nearest its leverage. */
export function missingLevels(levels: readonly number[], liveLeverages: readonly number[]): number[] {
  const covered = new Set(liveLeverages.filter(Number.isFinite).map((lev) => nearestLevel(levels, lev)));
  return levels.filter((_, i) => !covered.has(i));
}

/**
 * What a ladder pass should change for one underlying, given its active series and their leverage now.
 * Each level keeps the series nearest to it; another series that drifted onto an already covered level is
 * retired (no new buyers; holders can still sell or roll out), and every uncovered level gets a new series.
 */
export function planLadder(
  levels: readonly number[],
  series: readonly { id: bigint; leverage: number }[],
): { list: number[]; retire: bigint[] } {
  const keep = new Map<number, { id: bigint; distance: number }>();
  const retire: bigint[] = [];
  for (const s of series) {
    if (!Number.isFinite(s.leverage)) continue;
    const i = nearestLevel(levels, s.leverage);
    const distance = s.leverage > levels[i] ? s.leverage / levels[i] : levels[i] / s.leverage;
    const kept = keep.get(i);
    if (!kept) keep.set(i, { id: s.id, distance });
    else if (distance < kept.distance) {
      retire.push(kept.id);
      keep.set(i, { id: s.id, distance });
    } else retire.push(s.id);
  }
  return { list: levels.filter((_, i) => !keep.has(i)), retire };
}

/** Financing level and barrier for a new series at `level` leverage, with B = F * buffer. */
export function seriesParams(spot: bigint, level: number, bufferBps: number): { financingLevel: bigint; barrier: bigint } {
  const scaled = BigInt(Math.round(level * 1_000));
  const financingLevel = (spot * (scaled - 1_000n)) / scaled;
  const barrier = (financingLevel * BigInt(10_000 + bufferBps)) / 10_000n;
  return { financingLevel, barrier };
}

/** Annual rate as a WAD (0.07 -> 0.07e18). */
export function rateWad(rate: number): bigint {
  return (BigInt(Math.round(rate * 1_000_000)) * WAD) / 1_000_000n;
}

import { describe, expect, it } from "vitest";
import { leverageOf, missingLevels, nearestLevel, rateWad, seriesParams } from "../src/levels.js";

const usd = (n: number) => BigInt(Math.round(n * 1e6)) * 10n ** 12n;
const LEVELS = [3, 5, 10, 15];

describe("leverage levels", () => {
  it("computes leverage as spot / (spot - F)", () => {
    expect(leverageOf(usd(600), usd(540))).toBe(10);
    expect(leverageOf(usd(600), usd(400))).toBe(3);
    expect(leverageOf(usd(500), usd(540))).toBe(Number.POSITIVE_INFINITY);
  });

  it("picks the nearest level by ratio", () => {
    expect(LEVELS[nearestLevel(LEVELS, 7)]).toBe(5); // 7/5 = 1.4 < 10/7 = 1.43
    expect(LEVELS[nearestLevel(LEVELS, 7.2)]).toBe(10);
    expect(LEVELS[nearestLevel(LEVELS, 12)]).toBe(10); // 1.2 < 1.25
    expect(LEVELS[nearestLevel(LEVELS, 2)]).toBe(3);
  });

  it("finds the levels no live series covers", () => {
    // after a crash: the old 3x now runs at 3.45x, the old 5x at 6.7x, 10x and 15x are gone
    expect(missingLevels(LEVELS, [3.45, 6.7])).toEqual([10, 15]);
    expect(missingLevels(LEVELS, [3, 5, 10, 15])).toEqual([]);
    expect(missingLevels(LEVELS, [])).toEqual(LEVELS);
  });

  it("builds series parameters with the barrier buffer", () => {
    const { financingLevel, barrier } = seriesParams(usd(600), 10, 500);
    expect(financingLevel).toBe(usd(540));
    expect(barrier).toBe(usd(567));
    expect(leverageOf(usd(600), financingLevel)).toBe(10);
  });

  it("converts the financing rate", () => {
    expect(rateWad(0.07)).toBe(7n * 10n ** 16n);
  });
});

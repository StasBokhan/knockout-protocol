import { describe, expect, it } from "vitest";
import {
  WAD,
  distanceToBarrierPct,
  financingCostPerDayUsd,
  leverage,
  scenarios,
  turboValueUsd,
  usd,
} from "../src/math.js";

const $ = (n: number) => BigInt(Math.round(n * 100)) * 10n ** 16n;
const spyLong = { spot: $(600), financingLevel: $(400), barrier: $(420), ratio: WAD, isLong: true };
const spyShort = { spot: $(600), financingLevel: $(800), barrier: $(760), ratio: WAD, isLong: false };

describe("leverage", () => {
  it("is spot / (spot - F) for longs", () => expect(leverage($(600), $(400), true)).toBe(3));
  it("is spot / (F - spot) for shorts", () => expect(leverage($(600), $(800), false)).toBe(3));
  it("is null when the turbo is worthless", () => expect(leverage($(400), $(400), true)).toBeNull());
});

describe("distanceToBarrierPct", () => {
  it("long: 600 -> 420 is 30%", () => expect(distanceToBarrierPct($(600), $(420), true)).toBe(30));
  it("short: 600 -> 760 is 26.67%", () => expect(distanceToBarrierPct($(600), $(760), false)).toBeCloseTo(26.6666, 3));
});

describe("turboValueUsd", () => {
  it("long gains 30% on a 10% move at 3x", () => expect(turboValueUsd(spyLong, $(660), WAD)).toBe($(260)));
  it("short gains when the price falls", () => expect(turboValueUsd(spyShort, $(540), WAD)).toBe($(260)));
  it("is never negative", () => expect(turboValueUsd(spyLong, $(300), WAD)).toBe(0n));
});

describe("financingCostPerDayUsd", () => {
  it("is F * rate / 365 per unit", () => {
    const perDay = usd(financingCostPerDayUsd(spyLong, 7n * 10n ** 16n, WAD));
    expect(perDay).toBeCloseTo((400 * 0.07) / 365, 3);
  });
});

describe("scenarios", () => {
  const rows = scenarios(spyLong, WAD / 4n, $(50), [-35, -20, 0, 10]);

  it("shows leveraged gains", () => {
    const up = rows.find((r) => r.movePct === 10)!;
    expect(up.valueUsd).toBe(65);
    expect(up.pnlPct).toBe(30);
  });

  it("marks knock-outs and never loses more than the cost", () => {
    const crash = rows.find((r) => r.movePct === -35)!;
    expect(crash.knockedOut).toBe(true);
    expect(crash.valueUsd).toBe(5); // residual at the 420 barrier: 0.25 * (420 - 400)
    for (const r of rows) expect(r.pnlUsd).toBeGreaterThanOrEqual(-50);
  });
});

import type { SeriesView } from "../protocol";
import { lev, pct, usd } from "../format";

type Props = {
  spot: bigint;
  symbol: string;
  series: SeriesView[];
  selectedId: number | null;
  onSelect: (id: number) => void;
};

const W = 340;
const H = 600;
const TOP = 28;
const BOTTOM = 44;
const AXIS = 72; // x of the price axis
const RIGHT = W - 10;

const toNum = (v: bigint) => Number(v) / 1e18;

function niceStep(raw: number): number {
  const steps = [1, 2, 2.5, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000];
  return steps.find((s) => s >= raw) ?? 1000;
}

/**
 * The knock-out ladder: a vertical price scale with the live price and every series' knock-out barrier.
 * The selected series also shows its financing level and the room left before the knock-out.
 */
export function Ladder({ spot, symbol, series, selectedId, onSelect }: Props) {
  const s0 = toNum(spot);
  const selected = series.find((s) => s.id === selectedId) ?? null;
  const floor = s0 * 0.8;
  const hi = s0 * 1.035;
  // A knocked-out barrier stays on the ladder only while the price is still below it (and it fits the scale).
  const visible = series.filter(
    (s) => toNum(s.barrier) >= floor && (!s.settled || (s0 <= toNum(s.barrier) && toNum(s.barrier) <= hi * 0.995)),
  );
  const below = series.filter((s) => !s.settled && toNum(s.barrier) < floor);
  const selectedF = selected && !selected.settled ? toNum(selected.financingLevel) : null;

  const lowest = Math.min(s0 * 0.96, ...visible.map((s) => toNum(s.barrier)), ...(selectedF && selectedF >= floor ? [selectedF] : []));
  const lo = Math.max(lowest, floor) * 0.985;
  const y = (p: number) => TOP + ((hi - p) / (hi - lo)) * (H - TOP - BOTTOM);

  const step = niceStep((hi - lo) / 7);
  // Barrier prices and the price tag sit on the axis; regular ticks give way to them.
  const taken = [y(s0), ...visible.map((s) => y(toNum(s.barrier)))];
  const ticks: number[] = [];
  for (let t = Math.ceil(lo / step) * step; t <= hi; t += step) {
    if (taken.every((ty) => Math.abs(ty - y(t)) > 14)) ticks.push(t);
  }

  const label = [
    `${symbol} at ${usd(spot)}.`,
    ...series
      .filter((s) => !s.settled)
      .map((s) => `${lev(s.leverage)} knock-out at ${usd(s.barrier)}, ${pct(s.distancePct)} below.`),
  ].join(" ");

  return (
    <svg className="ladder" viewBox={`0 0 ${W} ${H}`} role="img" aria-label={label}>
      <line className="ladder-axis" x1={AXIS} x2={AXIS} y1={TOP - 8} y2={H - BOTTOM + 8} />
      {ticks.map((t) => (
        <g key={t} className="ladder-tick">
          <line x1={AXIS - 5} x2={AXIS} y1={y(t)} y2={y(t)} />
          <text x={AXIS - 10} y={y(t)} dy="0.32em" textAnchor="end">
            {t.toLocaleString("en-US")}
          </text>
        </g>
      ))}

      {selected && !selected.settled && (
        <SelectedBand s={selected} y={y} lo={lo} spot={s0} barrierYs={visible.map((s) => y(toNum(s.barrier)))} />
      )}

      {visible.map((s) => {
        const yb = y(toNum(s.barrier));
        const isSelected = s.id === selectedId;
        const cls = s.settled ? "barrier settled" : s.knockedOut ? "barrier touched" : isSelected ? "barrier selected" : "barrier";
        return (
          <g key={s.id} className={cls} onClick={() => onSelect(s.id)}>
            <line className="hit" x1={AXIS} x2={RIGHT} y1={yb} y2={yb} />
            <line className="rule" x1={AXIS} x2={RIGHT} y1={yb} y2={yb} />
            <text className="barrier-lev" x={RIGHT} y={yb - 7} textAnchor="end">
              {s.settled ? `${s.symbol} knocked out` : s.knockedOut ? `${lev(s.leverage)} touched` : lev(s.leverage)}
            </text>
            <text className="barrier-price" x={AXIS - 10} y={yb} dy="0.32em" textAnchor="end">
              {usd(s.barrier, 0)}
            </text>
          </g>
        );
      })}

      <g className="price-marker" style={{ transform: `translateY(${y(s0)}px)` }}>
        <line x1={AXIS - 62} x2={RIGHT} y1={0} y2={0} />
        <rect x={2} y={-12} width={AXIS - 8} height={24} rx={2} />
        <text x={(AXIS - 6) / 2 + 2} y={0} dy="0.34em" textAnchor="middle">
          {usd(spot)}
        </text>
      </g>

      {below.length > 0 && (
        <text className="ladder-note" x={AXIS + 6} y={H - 14}>
          {below.map((s) => `${lev(s.leverage)} knock-out at ${usd(s.barrier, 0)}`).join(", ")}: below the scale
        </text>
      )}
    </svg>
  );
}

function SelectedBand({
  s,
  y,
  lo,
  spot,
  barrierYs,
}: {
  s: SeriesView;
  y: (p: number) => number;
  lo: number;
  spot: number;
  barrierYs: number[];
}) {
  const b = toNum(s.barrier);
  const f = toNum(s.financingLevel);
  const yb = y(b);
  const yf = f >= lo ? y(f) : H - BOTTOM + 8;
  // The financing label goes under its line unless a barrier label sits right there.
  const labelBelow = !barrierYs.some((by) => by > yf && by - yf < 30);
  const ys = y(spot);
  const bracketX = AXIS + 20;
  return (
    <g className="selected-band">
      <rect x={AXIS} y={yb} width={RIGHT - AXIS} height={Math.max(0, yf - yb)} />
      {f >= lo ? (
        <g className="financing">
          <line x1={AXIS} x2={RIGHT} y1={yf} y2={yf} />
          <text x={RIGHT} y={labelBelow ? yf + 15 : yf - 7} textAnchor="end">
            financing level {usd(s.financingLevel)}
          </text>
        </g>
      ) : (
        <text className="financing-note" x={RIGHT} y={yf - 6} textAnchor="end">
          financing level {usd(s.financingLevel)} is lower
        </text>
      )}
      {!s.knockedOut && (
        <g className="room">
          <line x1={bracketX} x2={bracketX} y1={ys + 4} y2={yb - 4} />
          <line x1={bracketX - 4} x2={bracketX + 4} y1={ys + 4} y2={ys + 4} />
          <line x1={bracketX - 4} x2={bracketX + 4} y1={yb - 4} y2={yb - 4} />
          <text x={bracketX + 8} y={(ys + yb) / 2} dy="0.32em">
            {pct(s.distancePct)} to knock-out
          </text>
        </g>
      )}
    </g>
  );
}

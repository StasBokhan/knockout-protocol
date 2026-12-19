import type { SeriesView } from "../protocol";
import { lev, pct, usd } from "../format";

function status(s: SeriesView): { text: string; tone: string } {
  if (s.settled) return { text: "Knocked out", tone: "out" };
  if (s.knockedOut) return { text: "Barrier touched", tone: "out" };
  if (!s.active) return { text: "Closed to buyers", tone: "muted" };
  return { text: "Live", tone: "live" };
}

export function SeriesTable({
  series,
  selectedId,
  onSelect,
}: {
  series: SeriesView[];
  selectedId: number | null;
  onSelect: (id: number) => void;
}) {
  // Live series first, highest leverage on top (closest to the price on the ladder), knocked-out ones after.
  const rows = [...series].sort((a, b) =>
    a.settled !== b.settled ? (a.settled ? 1 : -1) : a.settled ? b.id - a.id : b.leverage - a.leverage,
  );
  return (
    <table className="series-table">
      <caption>Turbo longs</caption>
      <thead>
        <tr>
          <th scope="col">Turbo</th>
          <th scope="col" className="num">Leverage</th>
          <th scope="col" className="num">Knock-out at</th>
          <th scope="col" className="num">Room</th>
          <th scope="col" className="num">Value per turbo</th>
          <th scope="col">Status</th>
        </tr>
      </thead>
      <tbody>
        {rows.map((s) => {
          const st = status(s);
          return (
            <tr
              key={s.id}
              className={s.settled ? "settled" : undefined}
              aria-selected={s.id === selectedId}
              tabIndex={s.settled ? undefined : 0}
              onClick={s.settled ? undefined : () => onSelect(s.id)}
              onKeyDown={(e) => !s.settled && (e.key === "Enter" || e.key === " ") && (e.preventDefault(), onSelect(s.id))}
            >
              <th scope="row">{s.symbol}</th>
              <td className="num">{s.settled ? "" : lev(s.leverage)}</td>
              <td className="num">{usd(s.barrier)}</td>
              <td className="num">{s.knockedOut ? "" : pct(s.distancePct)}</td>
              <td className="num">{s.knockedOut ? "" : usd(s.pricePerTurbo)}</td>
              <td>
                <span className={`status ${st.tone}`}>{st.text}</span>
              </td>
            </tr>
          );
        })}
      </tbody>
    </table>
  );
}

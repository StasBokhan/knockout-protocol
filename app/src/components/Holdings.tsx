import type { Holding } from "../protocol";
import { pct, signedUsdg, turbos, usdg } from "../format";

export function Holdings({
  title,
  holdings,
  costs,
  empty,
  onSell,
  onRoll,
  busy,
}: {
  title: string;
  holdings: Holding[];
  costs?: Map<number, bigint>;
  empty: string;
  onSell?: (h: Holding) => void;
  onRoll?: (h: Holding) => void;
  busy?: boolean;
}) {
  if (holdings.length === 0) {
    return (
      <section className="holdings" aria-label={title}>
        <h2>{title}</h2>
        <p className="muted">{empty}</p>
      </section>
    );
  }
  const total = holdings.reduce((a, h) => a + h.valueUsdg, 0n);
  return (
    <section className="holdings" aria-label={title}>
      <h2>
        {title} <span className="total">{usdg(total)} USDG</span>
      </h2>
      <table>
        <thead>
          <tr>
            <th scope="col">Turbo</th>
            <th scope="col" className="num">Turbos</th>
            <th scope="col" className="num">Value now</th>
            <th scope="col" className="num">Paid</th>
            <th scope="col" className="num">Profit</th>
            <th scope="col" className="num">Room</th>
            {onSell && <th scope="col"><span className="sr-only">Action</span></th>}
          </tr>
        </thead>
        <tbody>
          {holdings.map((h) => {
            const cost = h.costUsdg ?? costs?.get(h.series.id) ?? null;
            const pnl = cost !== null ? h.valueUsdg - cost : null;
            return (
              <tr key={h.series.id}>
                <th scope="row">{h.series.symbol}</th>
                <td className="num">{turbos(h.turbos)}</td>
                <td className="num">{usdg(h.valueUsdg)}</td>
                <td className="num">{cost !== null ? usdg(cost) : ""}</td>
                <td className={`num ${pnl === null ? "" : pnl >= 0n ? "gain" : "loss"}`}>
                  {pnl !== null ? signedUsdg(pnl) : ""}
                </td>
                <td className="num">{h.series.knockedOut ? <span className="status out">Knocked out</span> : pct(h.series.distancePct)}</td>
                {onSell && (
                  <td className="action">
                    {onRoll && !h.series.knockedOut && (
                      <button type="button" className="quiet" disabled={busy} onClick={() => onRoll(h)}>
                        Change leverage
                      </button>
                    )}
                    <button type="button" disabled={busy} onClick={() => onSell(h)}>
                      {h.series.knockedOut ? "Collect residual" : "Sell"}
                    </button>
                  </td>
                )}
              </tr>
            );
          })}
        </tbody>
      </table>
    </section>
  );
}

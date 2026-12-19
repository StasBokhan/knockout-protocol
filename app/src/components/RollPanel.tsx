import { useEffect, useState } from "react";
import type { PublicClient } from "viem";
import { turboEngineAbi } from "../abis";
import type { Deployment, Wallet } from "../chain";
import { lev, pct, turbos, usd, usdg } from "../format";
import type { Holding, SeriesView } from "../protocol";

export type RollQuote = { usdgOut: bigint; usdgIn: bigint; fee: bigint; reason: string };

/** Series a position can move into: same underlying, live, and not the one it is in. */
function targetsFor(holding: Holding, series: SeriesView[]): SeriesView[] {
  return series
    .filter(
      (s) =>
        s.id !== holding.series.id &&
        s.underlying === holding.series.underlying &&
        s.active &&
        !s.knockedOut &&
        !s.settled,
    )
    .sort((a, b) => a.leverage - b.leverage);
}

/** Default target: the next step down in leverage (more room to the barrier), else the closest one. */
function defaultTarget(holding: Holding, targets: SeriesView[]): number | null {
  const lower = targets.filter((s) => s.leverage < holding.series.leverage);
  if (lower.length > 0) return lower[lower.length - 1].id;
  return targets[0]?.id ?? null;
}

export function RollPanel({
  pc,
  d,
  wallet,
  holding,
  series,
  balance,
  blockNumber,
  busy,
  onRoll,
  onCancel,
}: {
  pc: PublicClient;
  d: Deployment;
  wallet: Wallet | null;
  holding: Holding;
  series: SeriesView[];
  balance: bigint | null;
  blockNumber: bigint;
  busy: boolean;
  onRoll: (fromId: number, toId: number, turbosIn: bigint, quote: RollQuote) => void;
  onCancel: () => void;
}) {
  const targets = targetsFor(holding, series);
  const [toId, setToId] = useState<number | null>(() => defaultTarget(holding, targets));
  const [quote, setQuote] = useState<RollQuote | null>(null);
  const target = targets.find((s) => s.id === toId) ?? null;

  useEffect(() => {
    if (toId === null) return;
    let stale = false;
    pc.readContract({
      address: d.engine,
      abi: turboEngineAbi,
      functionName: "quoteRoll",
      args: [BigInt(holding.series.id), BigInt(toId), holding.turbos],
    })
      .then(([usdgOut, usdgIn, fee, reason]) => !stale && setQuote({ usdgOut, usdgIn, fee, reason }))
      .catch(() => !stale && setQuote(null));
    return () => {
      stale = true;
    };
  }, [pc, d.engine, holding.series.id, holding.turbos, toId, blockNumber]);

  const from = holding.series;
  const pays = quote !== null && quote.usdgIn > 0n;
  const amount = quote ? (pays ? quote.usdgIn : quote.usdgOut) : 0n;
  const short = pays && balance !== null && quote !== null && quote.usdgIn > balance;
  const blocked = quote?.reason ? quote.reason.charAt(0).toUpperCase() + quote.reason.slice(1) + "." : null;
  const canRoll = Boolean(wallet && target && quote && !quote.reason && !short && !busy);

  return (
    <section className="trade-panel roll-panel" aria-label={`Change leverage of ${from.symbol}`}>
      <h2>Change leverage</h2>
      <p className="subhead">
        {turbos(holding.turbos)} {from.symbol} at {lev(from.leverage)}, knocked out at ${usd(from.barrier)} (
        {pct(from.distancePct)} below). Move it into:
      </p>

      {targets.length === 0 ? (
        <p className="notice">There is no other live {from.underlyingSymbol} series to move into right now.</p>
      ) : (
        <fieldset className="roll-targets">
          <legend className="sr-only">Series to move into</legend>
          {targets.map((s) => (
            <label key={s.id} className={s.id === toId ? "on" : ""}>
              <input type="radio" name="roll-target" checked={s.id === toId} onChange={() => setToId(s.id)} />
              <span className="target-lev">{lev(s.leverage)}</span>
              <span className="target-room">knock-out {pct(s.distancePct)} below</span>
            </label>
          ))}
        </fieldset>
      )}

      {blocked && <p className="notice">{blocked}</p>}
      {short && <p className="field-error">That costs more than your {usdg(balance ?? 0n)} USDG.</p>}

      {target && (
        <dl className="quote">
          <div>
            <dt>{pays ? "You pay" : "You receive"}</dt>
            <dd>{quote && !quote.reason ? `${usdg(amount)} USDG` : ""}</dd>
          </div>
          <div>
            <dt>Leverage</dt>
            <dd>
              {lev(from.leverage)} → {lev(target.leverage)}
            </dd>
          </div>
          <div>
            <dt>Knock-out</dt>
            <dd>
              ${usd(target.barrier)}, {pct(target.distancePct)} below
            </dd>
          </div>
          <div>
            <dt>Position size</dt>
            <dd>
              {turbos(holding.turbos)} {from.underlyingSymbol}, unchanged
            </dd>
          </div>
          <div>
            <dt>Fee</dt>
            <dd>{quote && !quote.reason ? `${usdg(quote.fee)} USDG` : ""}</dd>
          </div>
        </dl>
      )}

      <button
        type="button"
        className="primary"
        disabled={!canRoll}
        onClick={() => target && quote && onRoll(from.id, target.id, holding.turbos, quote)}
      >
        {busy
          ? "Working…"
          : !quote || quote.reason
            ? "Move position"
            : pays
              ? `Pay ${usdg(amount)} USDG and move`
              : `Move and receive ${usdg(amount)} USDG`}
      </button>
      <button type="button" className="text-button" onClick={onCancel}>
        Back to buying
      </button>
      <p className="fineprint">
        No trade on the DEX: your {from.underlyingSymbol} stays where it is and only the loan behind it changes. Less
        leverage costs the difference in the loan; more leverage pays it out.
      </p>
    </section>
  );
}

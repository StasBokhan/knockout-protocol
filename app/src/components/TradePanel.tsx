import { useEffect, useState } from "react";
import type { PublicClient } from "viem";
import { turboEngineAbi } from "../abis";
import type { Deployment, Wallet } from "../chain";
import { lev, parseUsdgInput, pct, turbos, usd, usdg } from "../format";
import { exposureUsdg, type MarketView, type SeriesView } from "../protocol";

type Quote = { turbos: bigint; fee: bigint; ok: boolean; reason: string };

export function TradePanel({
  pc,
  d,
  wallet,
  series,
  market,
  balance,
  blockNumber,
  busy,
  onBuy,
}: {
  pc: PublicClient;
  d: Deployment;
  wallet: Wallet | null;
  series: SeriesView | null;
  market: MarketView;
  balance: bigint | null;
  blockNumber: bigint;
  busy: boolean;
  onBuy: (seriesId: number, usdgIn: bigint, quotedTurbos: bigint) => void;
}) {
  const [amount, setAmount] = useState("100");
  const [quote, setQuote] = useState<Quote | null>(null);
  const value = parseUsdgInput(amount);

  useEffect(() => {
    if (!series) return;
    let stale = false;
    (async () => {
      const [[ok, reason], [t, fee]] = await Promise.all([
        pc.readContract({ address: d.engine, abi: turboEngineAbi, functionName: "canMint", args: [BigInt(series.id)] }),
        value
          ? pc.readContract({ address: d.engine, abi: turboEngineAbi, functionName: "quoteMint", args: [BigInt(series.id), value] })
          : Promise.resolve([0n, 0n] as const),
      ]);
      if (!stale) setQuote({ turbos: t, fee, ok, reason });
    })().catch(() => !stale && setQuote(null));
    return () => {
      stale = true;
    };
  }, [pc, d.engine, series, value, blockNumber]);

  if (!series) {
    return (
      <section className="trade-panel" aria-label="Buy a turbo">
        <p className="muted">Choose a turbo on the ladder or in the table.</p>
      </section>
    );
  }

  const tooMuch = value !== null && balance !== null && value > balance;
  const blocked = quote && !quote.ok ? quote.reason.charAt(0).toUpperCase() + quote.reason.slice(1) + "." : null;
  const canBuy = Boolean(wallet && value && quote?.ok && quote.turbos > 0n && !tooMuch && !busy);

  return (
    <section className="trade-panel" aria-label={`Buy ${series.symbol}`}>
      <h2>Buy {series.symbol}</h2>
      <p className="subhead">
        {lev(series.leverage)} long {series.underlyingSymbol}, knocked out at ${usd(series.barrier)}
      </p>

      {blocked && <p className="notice">{blocked}</p>}

      <label className="amount-field">
        <span>Amount</span>
        <span className="amount-input">
          <input
            inputMode="decimal"
            autoComplete="off"
            value={amount}
            onChange={(e) => setAmount(e.target.value)}
            aria-invalid={value === null || tooMuch}
          />
          <span>USDG</span>
        </span>
      </label>
      <div className="presets" role="group" aria-label="Preset amounts">
        {["50", "100", "250", "1000"].map((p) => (
          <button key={p} type="button" className={amount === p ? "on" : ""} onClick={() => setAmount(p)}>
            {Number(p).toLocaleString("en-US")}
          </button>
        ))}
      </div>
      {tooMuch && <p className="field-error">That is more than your {usdg(balance ?? 0n)} USDG.</p>}

      <dl className="quote">
        <div>
          <dt>You get</dt>
          <dd>{quote && value ? `${turbos(quote.turbos)} turbos` : ""}</dd>
        </div>
        <div>
          <dt>Exposure</dt>
          <dd>{quote && value ? `${usdg(exposureUsdg(quote.turbos, market.spot), 0)} USDG of ${series.underlyingSymbol}` : ""}</dd>
        </div>
        <div>
          <dt>Knock-out</dt>
          <dd>
            ${usd(series.barrier)}, {pct(series.distancePct)} below
          </dd>
        </div>
        <div>
          <dt>Most you can lose</dt>
          <dd>{value ? `${usdg(value)} USDG` : ""}</dd>
        </div>
        <div>
          <dt>Fee</dt>
          <dd>{quote && value ? `about ${usdg(quote.fee)} USDG` : ""}</dd>
        </div>
        <div>
          <dt>Financing</dt>
          <dd>{pct(Number(series.financingRate) / 1e16)} a year, built into the level</dd>
        </div>
      </dl>

      <button
        type="button"
        className="primary"
        disabled={!canBuy}
        onClick={() => value && quote && onBuy(series.id, value, quote.turbos)}
      >
        {busy ? "Working…" : wallet ? "Buy turbo" : "Connect a wallet to buy"}
      </button>
      <p className="fineprint">
        Each turbo is backed by one {series.underlyingSymbol} token bought on {d.testnet ? "the test DEX" : "Uniswap"}.
        Whatever the fill does not use comes back to you.
      </p>
    </section>
  );
}

import { useState } from "react";
import type { Wallet } from "../chain";
import { parseUsdgInput, pct, usdg } from "../format";
import type { ProtocolState } from "../protocol";

export function EarnPage({
  state,
  wallet,
  busy,
  onDeposit,
  onWithdraw,
  closedReason,
}: {
  state: ProtocolState;
  wallet: Wallet | null;
  busy: boolean;
  onDeposit: (amount: bigint) => void;
  onWithdraw: (amount: bigint) => void;
  /** Set when this app does not take deposits from the connected wallet (closed pilot). */
  closedReason?: string;
}) {
  const v = state.vault;
  const u = state.user;
  const [mode, setMode] = useState<"deposit" | "withdraw">("deposit");
  const [amount, setAmount] = useState("1000");
  const value = parseUsdgInput(amount);

  const live = state.series.filter((s) => !s.settled && s.active);
  const rate = live.length ? live.reduce((a, s) => a + Number(s.financingRate) / 1e18, 0) / live.length : 0;
  const utilization = v.utilizationBps / 100;
  const maxUtilization = v.maxUtilizationBps / 100;
  const depositRoom = u ? (u.maxDeposit < u.usdg ? u.maxDeposit : u.usdg) : 0n;
  const limit = mode === "deposit" ? depositRoom : (u?.maxWithdraw ?? 0n);
  const tooMuch = value !== null && value > limit;
  const depositsShut = v.depositsPaused || v.totalAssets >= v.depositCap;
  const blocked = mode === "deposit" && (!!closedReason || depositsShut);

  return (
    <div className="earn">
      <section className="vault-terms" aria-label="LP vault">
        <h1>LP vault</h1>
        <p className="lede">
          Lend USDG to turbo buyers and earn the financing rate. Every loan is backed by the stock tokens the buyer
          paid for, and it is closed out at the knock-out barrier, before the price can reach the loan.
        </p>
        <dl className="terms">
          <div>
            <dt>Deposits</dt>
            <dd>{usdg(v.totalAssets)} USDG</dd>
          </div>
          <div>
            <dt>Lent to turbo buyers</dt>
            <dd>
              {usdg(v.totalDebt)} USDG, {pct(utilization)} of the vault
            </dd>
          </div>
          <div>
            <dt>Free to withdraw</dt>
            <dd>{usdg(v.idle)} USDG</dd>
          </div>
          <div>
            <dt>Financing rate</dt>
            <dd>{pct(rate * 100)} a year on lent USDG</dd>
          </div>
          <div>
            <dt>Yield on the whole vault</dt>
            <dd>about {pct(rate * utilization, 2)} a year at today's use</dd>
          </div>
          <div>
            <dt>Insurance fund</dt>
            <dd>{usdg(v.insuranceFund)} USDG, takes losses from price gaps before LPs do</dd>
          </div>
          <div>
            <dt>Share price</dt>
            <dd>{v.sharePrice.toFixed(6)} USDG</dd>
          </div>
        </dl>
        <div className="meter" aria-label={`Utilization ${pct(utilization)}`}>
          <div className="meter-fill" style={{ width: `${Math.min(100, utilization)}%` }} />
          <div className="meter-cap" style={{ left: `${maxUtilization}%` }} title={`Lending stops at ${pct(maxUtilization, 0)}`} />
        </div>
        <p className="meter-caption">
          Lending stops at {pct(maxUtilization, 0)} use, so part of the vault can always be withdrawn.
        </p>
      </section>

      <section className="vault-panel" aria-label="Deposit or withdraw">
        <div className="segmented" role="tablist">
          {(["deposit", "withdraw"] as const).map((m) => (
            <button key={m} role="tab" aria-selected={mode === m} type="button" onClick={() => setMode(m)}>
              {m === "deposit" ? "Deposit" : "Withdraw"}
            </button>
          ))}
        </div>
        {v.lossPending && (
          <p className="notice">A knock-out is being executed. Deposits and withdrawals resume right after.</p>
        )}
        {mode === "deposit" && (closedReason || depositsShut) && (
          <p className="notice">
            {closedReason ??
              (v.depositsPaused
                ? "Deposits are closed for now. Withdrawals still work."
                : `The vault is full: deposits are capped at ${usdg(v.depositCap)} USDG.`)}
          </p>
        )}
        <label className="amount-field">
          <span>Amount</span>
          <span className="amount-input">
            <input inputMode="decimal" value={amount} onChange={(e) => setAmount(e.target.value)} aria-invalid={tooMuch} />
            <span>USDG</span>
          </span>
        </label>
        <p className="field-hint">
          {mode === "deposit"
            ? `Wallet: ${usdg(u?.usdg ?? 0n)} USDG${u && !depositsShut && u.maxDeposit < u.usdg ? `, room left in the vault: ${usdg(u.maxDeposit)} USDG` : ""}`
            : `You can withdraw ${usdg(u?.maxWithdraw ?? 0n)} USDG now`}
        </p>
        <button
          type="button"
          className="primary"
          disabled={!wallet || !value || tooMuch || busy || v.lossPending || blocked}
          onClick={() => value && (mode === "deposit" ? onDeposit(value) : onWithdraw(value))}
        >
          {busy ? "Working…" : mode === "deposit" ? "Deposit" : "Withdraw"}
        </button>
        <dl className="terms compact">
          <div>
            <dt>Your deposit</dt>
            <dd>{usdg(u?.vaultAssets ?? 0n)} USDG</dd>
          </div>
        </dl>
      </section>
    </div>
  );
}

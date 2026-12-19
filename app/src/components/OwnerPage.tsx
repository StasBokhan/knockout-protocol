import { useEffect, useState } from "react";
import { formatEther, parseUnits, type Address, type PublicClient } from "viem";
import { turboEngineAbi } from "../abis";
import {
  acceptOwnership,
  fundInsurance,
  ownableAbi,
  SESSION,
  setDepositCap,
  setDepositsPaused,
  setOpenInterestCap,
  setSessionHours,
  setTradingPaused,
  withdrawFees,
} from "../actions";
import { explorerAddress, type Deployment, type Wallet } from "../chain";
import { parseUsdgInput, shortAddress, turbos, usd, usdg } from "../format";
import type { ProtocolState } from "../protocol";

type Notify = (text: string) => void;
export type Act = (work: (notify: Notify) => Promise<string>) => void;

type Held = { name: string; address: Address; owner: Address; pendingOwner: Address };
type Admin = {
  contracts: Held[];
  keeper: Address | null; // null on engines deployed before the keeper role (testnet)
  keeperEth: bigint;
  treasury: bigint;
  hours: { open: number; close: number; alwaysOpen: boolean };
};

const KEEPER_GAS_LOW = 500_000_000_000_000n; // 0.0005 ETH: roughly 25 knock-outs or listings at today's gas price
const same = (a?: string, b?: string) => !!a && !!b && a.toLowerCase() === b.toLowerCase();

async function readAdmin(pc: PublicClient, d: Deployment): Promise<Admin> {
  const named: [string, Address | undefined][] = [
    ["Turbo engine", d.engine],
    ["LP vault", d.vault],
    ["Price oracle", d.oracle],
    ["Swap router", d.swapAdapter],
    ["Agent guard", d.guard],
  ];
  const contracts = (
    await Promise.all(
      named
        .filter((n): n is [string, Address] => !!n[1])
        .map(async ([name, address]) => {
          try {
            const [owner, pendingOwner] = await Promise.all([
              pc.readContract({ address, abi: ownableAbi, functionName: "owner" }),
              pc.readContract({ address, abi: ownableAbi, functionName: "pendingOwner" }),
            ]);
            return { name, address, owner, pendingOwner };
          } catch {
            return null; // a contract without two-step ownership (a test stand-in) has nothing to accept
          }
        }),
    )
  ).filter((c): c is Held => c !== null);
  const engine = { address: d.engine, abi: turboEngineAbi } as const;
  const [keeper, treasury, [open, close, alwaysOpen]] = await Promise.all([
    pc.readContract({ ...engine, functionName: "keeper" }).catch(() => null),
    pc.readContract({ ...engine, functionName: "treasury" }),
    pc.readContract({ ...engine, functionName: "marketHours" }),
  ]);
  const keeperEth = keeper ? await pc.getBalance({ address: keeper }) : 0n;
  return { contracts, keeper, keeperEth, treasury, hours: { open, close, alwaysOpen } };
}

/** UTC offset of New York in minutes at `date` (-300 in winter, -240 in summer). */
function newYorkOffset(date: Date): number {
  const part = new Intl.DateTimeFormat("en-US", { timeZone: "America/New_York", timeZoneName: "longOffset" })
    .formatToParts(date)
    .find((p) => p.type === "timeZoneName")?.value;
  const m = /GMT([+-])(\d{2}):(\d{2})/.exec(part ?? "");
  return m ? (m[1] === "-" ? -1 : 1) * (Number(m[2]) * 60 + Number(m[3])) : -300;
}

/** When New York next changes its clocks (to within an hour), and the season it changes to. */
function nextClockChange(now: Date): { date: Date; season: "summer" | "winter" } | null {
  const start = newYorkOffset(now);
  for (let day = 1; day <= 370; day++) {
    const date = new Date(now.getTime() + day * 86_400_000);
    const offset = newYorkOffset(date);
    if (offset === start) continue;
    let [lo, hi] = [date.getTime() - 86_400_000, date.getTime()];
    while (hi - lo > 3_600_000) {
      const mid = (lo + hi) / 2;
      if (newYorkOffset(new Date(mid)) === start) lo = mid;
      else hi = mid;
    }
    return { date: new Date(hi), season: offset > start ? "summer" : "winter" };
  }
  return null;
}

function sessionLabel(h: Admin["hours"]): string {
  if (h.alwaysOpen) return "Always open";
  const at = (s: number) => {
    const day = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"][Math.floor(s / 86_400) % 7];
    const hh = String(Math.floor((s % 86_400) / 3_600)).padStart(2, "0");
    const mm = String(Math.floor((s % 3_600) / 60)).padStart(2, "0");
    return `${day} ${hh}:${mm}`;
  };
  return `${at(h.open)} to ${at(h.close)} UTC`;
}

function parseSpy(input: string): bigint | null {
  const clean = input.replace(/[,\s]/g, "");
  if (!/^\d*\.?\d*$/.test(clean) || clean === "" || clean === ".") return null;
  try {
    return parseUnits(clean, 18);
  } catch {
    return null;
  }
}

export function OwnerPage({
  pc,
  d,
  state,
  wallet,
  busy,
  refreshKey,
  act,
  onGoToEarn,
}: {
  pc: PublicClient;
  d: Deployment;
  state: ProtocolState;
  wallet: Wallet;
  busy: boolean;
  refreshKey: number;
  act: Act;
  onGoToEarn: () => void;
}) {
  const [admin, setAdmin] = useState<Admin | null>(null);
  const [readError, setReadError] = useState<string | null>(null);
  useEffect(() => {
    let stopped = false;
    const load = async () => {
      while (!stopped) {
        try {
          const a = await readAdmin(pc, d);
          if (!stopped) {
            setAdmin(a);
            setReadError(null);
          }
        } catch (e) {
          if (!stopped) setReadError(e instanceof Error ? e.message : String(e));
        }
        await new Promise((r) => setTimeout(r, 4_000));
      }
    };
    load();
    return () => {
      stopped = true;
    };
  }, [pc, d, refreshKey]);

  const v = state.vault;
  const m = state.market;
  const [depositCap, setDepositCapInput] = useState("");
  const [oiCap, setOiCapInput] = useState("");
  const [insurance, setInsurance] = useState("100");

  if (!admin) return <p className="loading">{readError ? `Cannot read the owner settings: ${readError}` : "Reading the owner settings…"}</p>;

  const pending = admin.contracts.filter((c) => same(c.pendingOwner, wallet.address) && !same(c.owner, wallet.address));
  const owned = admin.contracts.filter((c) => same(c.owner, wallet.address));
  const isOwner = same(state.admin.owner, wallet.address);
  const capValue = parseUsdgInput(depositCap);
  const oiValue = parseSpy(oiCap);
  const insuranceValue = parseUsdgInput(insurance);
  const keeperLow = admin.keeper !== null && admin.keeperEth < KEEPER_GAS_LOW;
  const depositsClosed = v.depositsPaused || v.totalAssets >= v.depositCap;
  const winterHours = admin.hours.open === SESSION.winter.open && admin.hours.close === SESSION.winter.close;
  const summerHours = admin.hours.open === SESSION.summer.open && admin.hours.close === SESSION.summer.close;
  const nySummer = newYorkOffset(new Date()) === -240;
  const hoursOff = !admin.hours.alwaysOpen && ((nySummer && winterHours) || (!nySummer && summerHours));
  const change = nextClockChange(new Date());
  const link = (address: string) => explorerAddress(d, address);

  const steps: { label: string; done: boolean; detail: string }[] = [
    { label: "Accept the contracts", done: pending.length === 0 && owned.length > 0, detail: `${owned.length} of ${admin.contracts.length} are yours` },
    { label: "Seed the LP vault", done: v.totalAssets > 0n, detail: `${usdg(v.totalAssets)} USDG deposited` },
    { label: "Fund insurance", done: v.insuranceFund > 0n, detail: `${usdg(v.insuranceFund)} USDG` },
    { label: "Close deposits to others", done: depositsClosed, detail: depositsClosed ? "closed" : `${usdg(v.depositCap - v.totalAssets)} USDG of room left` },
    ...(admin.keeper
      ? [{ label: "Keeper has gas", done: !keeperLow, detail: `${Number(formatEther(admin.keeperEth)).toFixed(4)} ETH` }]
      : []),
  ];

  return (
    <div className="owner">
      <section className="owner-sheet" aria-label="Owner settings">
        <h1>Owner</h1>
        <p className="lede">
          Settings only the owner can change. Each change is one transaction from this wallet, and every limit here can be
          raised later without redeploying anything.
        </p>

        <h2>Contracts</h2>
        {pending.length > 0 && (
          <p className="notice">
            The deployer handed {pending.length === admin.contracts.length ? "these contracts" : `${pending.length} contracts`} to
            your wallet. Until you accept, the deployer key still controls them.
          </p>
        )}
        <ul className="owner-contracts">
          {admin.contracts.map((c) => {
            const href = link(c.address);
            const status = same(c.owner, wallet.address)
              ? "Yours"
              : same(c.pendingOwner, wallet.address)
                ? "Waiting for you"
                : `Owned by ${shortAddress(c.owner)}`;
            return (
              <li key={c.address}>
                <span>{c.name}</span>
                {href ? (
                  <a href={href} target="_blank" rel="noreferrer" className="addr">
                    {shortAddress(c.address)}
                  </a>
                ) : (
                  <span className="addr">{shortAddress(c.address)}</span>
                )}
                <span className={`status ${same(c.owner, wallet.address) ? "live" : "out"}`}>{status}</span>
              </li>
            );
          })}
        </ul>
        {pending.length > 0 && (
          <button
            type="button"
            className="primary"
            disabled={busy}
            onClick={() =>
              act(async (notify) => {
                await acceptOwnership(pc, wallet, pending.map((c) => c.address), notify);
                return `You now own ${pending.length === 1 ? "the contract" : `all ${pending.length} contracts`}.`;
              })
            }
          >
            {busy ? "Working…" : `Accept ${pending.length === 1 ? "the contract" : `all ${pending.length} contracts`}`}
          </button>
        )}

        {isOwner && (
          <>
            <h2>Pilot limits</h2>
            <div className="control">
              <div className="control-head">
                <span>Trading</span>
                <strong>{m.paused ? "Paused" : "Running"}</strong>
                <span className={`status ${m.paused ? "out" : "live"}`}>{m.paused ? "nothing can trade" : m.open ? "market open" : "market closed"}</span>
              </div>
              <div className="control-edit">
                <button
                  type="button"
                  disabled={busy}
                  onClick={() =>
                    act(async (notify) => {
                      await setTradingPaused(pc, wallet, d, !m.paused, notify);
                      return m.paused ? "Trading resumed." : "Trading paused: no buys, sells or knock-outs until you resume.";
                    })
                  }
                >
                  {m.paused ? "Resume trading" : "Pause trading"}
                </button>
              </div>
              <p className="field-hint">
                For emergencies: a pause stops buys, sells and knock-outs alike, so resume as soon as the problem is fixed.
              </p>
            </div>
            <div className="control">
              <div className="control-head">
                <span>LP deposits</span>
                <strong>
                  {usdg(v.totalAssets)} of {usdg(v.depositCap)} USDG
                </strong>
                <span className={`status ${v.depositsPaused ? "out" : "live"}`}>{v.depositsPaused ? "Closed" : "Open"}</span>
              </div>
              <div className="control-edit">
                <label className="inline-field">
                  <span>New cap</span>
                  <input inputMode="decimal" placeholder={usdg(v.depositCap, 0)} value={depositCap} onChange={(e) => setDepositCapInput(e.target.value)} />
                  <span>USDG</span>
                </label>
                <button
                  type="button"
                  disabled={busy || capValue === null}
                  onClick={() =>
                    act(async (notify) => {
                      await setDepositCap(pc, wallet, d, capValue!, notify);
                      setDepositCapInput("");
                      return `Deposit cap is now ${usdg(capValue!)} USDG.`;
                    })
                  }
                >
                  Save cap
                </button>
                <button
                  type="button"
                  disabled={busy}
                  onClick={() =>
                    act(async (notify) => {
                      await setDepositsPaused(pc, wallet, d, !v.depositsPaused, notify);
                      return v.depositsPaused ? "Deposits are open." : "Deposits are closed. Withdrawals still work.";
                    })
                  }
                >
                  {v.depositsPaused ? "Open deposits" : "Close deposits"}
                </button>
              </div>
              <p className="field-hint">Closing deposits stops new money coming in; LPs can still withdraw whatever is not lent out.</p>
            </div>

            <div className="control">
              <div className="control-head">
                <span>Open interest</span>
                <strong>
                  {turbos(m.openInterest)} of {turbos(m.openInterestCap)} {m.symbol}
                </strong>
                <span className="status muted">about ${usd((m.openInterestCap * m.spot) / 10n ** 18n, 0)} of stock</span>
              </div>
              <div className="control-edit">
                <label className="inline-field">
                  <span>New cap</span>
                  <input inputMode="decimal" placeholder={turbos(m.openInterestCap)} value={oiCap} onChange={(e) => setOiCapInput(e.target.value)} />
                  <span>{m.symbol}</span>
                </label>
                <button
                  type="button"
                  disabled={busy || oiValue === null}
                  onClick={() =>
                    act(async (notify) => {
                      await setOpenInterestCap(pc, wallet, d, oiValue!, notify);
                      setOiCapInput("");
                      return `Open interest cap is now ${turbos(oiValue!)} ${m.symbol}.`;
                    })
                  }
                >
                  Save cap
                </button>
              </div>
              <p className="field-hint">
                The most stock the engine may hold across all series. Buyers get a clear error once it is reached.
              </p>
            </div>

            <h2>Insurance and fees</h2>
            <div className="control">
              <div className="control-head">
                <span>Insurance fund</span>
                <strong>{usdg(v.insuranceFund)} USDG</strong>
                <span className="status muted">takes gap losses before LPs do</span>
              </div>
              <div className="control-edit">
                <label className="inline-field">
                  <span>Add</span>
                  <input inputMode="decimal" value={insurance} onChange={(e) => setInsurance(e.target.value)} />
                  <span>USDG</span>
                </label>
                <button
                  type="button"
                  disabled={busy || insuranceValue === null || (state.user?.usdg ?? 0n) < (insuranceValue ?? 0n)}
                  onClick={() =>
                    act(async (notify) => {
                      await fundInsurance(pc, wallet, d, insuranceValue!, notify);
                      return `Added ${usdg(insuranceValue!)} USDG to the insurance fund.`;
                    })
                  }
                >
                  Add to insurance
                </button>
              </div>
            </div>
            <div className="control">
              <div className="control-head">
                <span>Fees collected</span>
                <strong>{usdg(admin.treasury)} USDG</strong>
                <span className="status muted">the other half of every fee goes to insurance</span>
              </div>
              <div className="control-edit">
                <button
                  type="button"
                  disabled={busy || admin.treasury === 0n}
                  onClick={() =>
                    act(async (notify) => {
                      await withdrawFees(pc, wallet, d, admin.treasury, notify);
                      return `Withdrew ${usdg(admin.treasury)} USDG of fees to your wallet.`;
                    })
                  }
                >
                  Withdraw to my wallet
                </button>
              </div>
            </div>

            <h2>Keeper and trading hours</h2>
            {admin.keeper && (
              <div className="control">
                <div className="control-head">
                  <span>Keeper</span>
                  <strong>{shortAddress(admin.keeper)}</strong>
                  <span className={`status ${keeperLow ? "out" : "live"}`}>{Number(formatEther(admin.keeperEth)).toFixed(4)} ETH for gas</span>
                </div>
                <p className="field-hint">
                  {keeperLow
                    ? "Running low: send the keeper a little ETH on Robinhood Chain, or knock-outs and new levels stop."
                    : "Knocks out touched series and keeps 3x, 5x and 10x listed. It can list and retire series, nothing else."}
                </p>
              </div>
            )}
            <div className="control">
              <div className="control-head">
                <span>Trading hours</span>
                <strong>{sessionLabel(admin.hours)}</strong>
                <span className={`status ${hoursOff ? "out" : "live"}`}>
                  {admin.hours.alwaysOpen ? "no session" : winterHours ? "New York winter time" : summerHours ? "New York summer time" : "custom"}
                </span>
              </div>
              {(winterHours || summerHours) && (
                <div className="control-edit">
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() =>
                      act(async (notify) => {
                        const season = winterHours ? "summer" : "winter";
                        await setSessionHours(pc, wallet, d, season, notify);
                        return `Trading hours follow New York ${season} time.`;
                      })
                    }
                  >
                    Switch to {winterHours ? "summer" : "winter"} time
                  </button>
                </div>
              )}
              <p className="field-hint">
                {hoursOff
                  ? "New York has changed its clocks: switch now, or trading opens and closes an hour off."
                  : change
                    ? `Robinhood's session is Sunday 20:00 to Friday 20:00 New York time. Next clock change: ${change.date.toLocaleDateString("en-US", { timeZone: "America/New_York", month: "long", day: "numeric", year: "numeric" })}; switch to ${change.season} time that weekend.`
                    : "Robinhood's session is Sunday 20:00 to Friday 20:00 New York time."}
              </p>
            </div>
          </>
        )}
      </section>

      <aside className="owner-steps" aria-label="Pilot checklist">
        <h2>Pilot checklist</h2>
        <ol>
          {steps.map((s) => (
            <li key={s.label} className={s.done ? "done" : undefined}>
              <span className="step-label">{s.label}</span>
              <span className="step-detail">{s.detail}</span>
            </li>
          ))}
        </ol>
        {v.totalAssets === 0n && isOwner && (
          <button type="button" className="text-button" onClick={onGoToEarn}>
            Deposit in the LP vault
          </button>
        )}
        <p className="fineprint">
          Unaudited contracts with real money: keep the limits small until there is an audit.
        </p>
      </aside>
    </div>
  );
}

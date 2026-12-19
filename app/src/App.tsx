import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { Chain, PublicClient } from "viem";
import { buyTurbo, depositToVault, mintTestUsdg, rollTurbo, sellTurbo, withdrawFromVault } from "./actions";
import {
  browserWallet,
  demoWallet,
  isLocalNode,
  loadDeployment,
  makeChain,
  makePublicClient,
  networkName,
  type Deployment,
  type Wallet,
} from "./chain";
import { AgentsPage, ActivityFeed } from "./components/AgentsPage";
import { EarnPage } from "./components/EarnPage";
import { Holdings } from "./components/Holdings";
import { Ladder } from "./components/Ladder";
import { OwnerPage, type Act } from "./components/OwnerPage";
import { RollPanel, type RollQuote } from "./components/RollPanel";
import { TestnetStart } from "./components/TestnetStart";
import { SeriesTable } from "./components/SeriesTable";
import { TradePanel } from "./components/TradePanel";
import { explain } from "./errors";
import { EventStore } from "./events";
import { ago, shortAddress, turbos, usd, usdg } from "./format";
import { readState, type Holding, type ProtocolState } from "./protocol";

type Boot = { d: Deployment; chain: Chain; pc: PublicClient };
type Toast = { id: number; text: string; tone: "info" | "ok" | "error" };
type Tab = "trade" | "earn" | "agents" | "owner";

const same = (a?: string | null, b?: string | null) => !!a && !!b && a.toLowerCase() === b.toLowerCase();

export default function App() {
  const [boot, setBoot] = useState<Boot | null>(null);
  const [bootError, setBootError] = useState(false);
  useEffect(() => {
    loadDeployment()
      .then((d) => {
        const chain = makeChain(d);
        setBoot({ d, chain, pc: makePublicClient(chain) });
      })
      .catch(() => setBootError(true));
  }, []);

  if (bootError) return <SetupHelp />;
  if (!boot) return <p className="loading">Loading the deployment…</p>;
  return <Desk {...boot} />;
}

function SetupHelp() {
  return (
    <main className="setup">
      <h1>Knockout</h1>
      <p>No deployment found. Start the fork demo first:</p>
      <pre>scripts/fork-demo.sh</pre>
      <p>It deploys the protocol on a local fork of Robinhood Chain and writes the addresses this app reads.</p>
    </main>
  );
}

function useToasts() {
  const [toasts, setToasts] = useState<Toast[]>([]);
  const next = useRef(1);
  const push = useCallback((text: string, tone: Toast["tone"] = "info") => {
    const id = next.current++;
    setToasts((t) => [...t.filter((x) => x.tone === "error"), { id, text, tone }].slice(-4));
    if (tone !== "error") setTimeout(() => setToasts((t) => t.filter((x) => x.id !== id)), 6_000);
  }, []);
  const dismiss = useCallback((id: number) => setToasts((t) => t.filter((x) => x.id !== id)), []);
  return { toasts, push, dismiss };
}

function Desk({ d, chain, pc }: Boot) {
  const [tab, setTab] = useState<Tab>("trade");
  const [wallet, setWallet] = useState<Wallet | null>(() => (isLocalNode ? demoWallet(chain) : null));
  const [state, setState] = useState<ProtocolState | null>(null);
  const [readError, setReadError] = useState<string | null>(null);
  const [selectedId, setSelectedId] = useState<number | null>(null);
  const [rollingId, setRollingId] = useState<number | null>(null); // series of the position being moved
  const [busy, setBusy] = useState(false);
  const [noticeOpen, setNoticeOpen] = useState(true);
  const [refreshKey, setRefreshKey] = useState(0);
  const store = useMemo(() => new EventStore(d), [d]);
  const targetLeverage = useRef(10); // the leverage the trader picked; kept when a series is knocked out
  const { toasts, push, dismiss } = useToasts();
  const refresh = useCallback(() => setRefreshKey((k) => k + 1), []);

  useEffect(() => {
    let stopped = false;
    const run = async () => {
      while (!stopped) {
        try {
          const s = await readState(pc, d, wallet?.address ?? null);
          await store.sync(pc, s.blockNumber);
          if (!stopped) {
            setState(s);
            setReadError(null);
          }
        } catch (e) {
          if (!stopped) setReadError(explain(e));
        }
        await new Promise((r) => setTimeout(r, 2_000));
      }
    };
    run();
    return () => {
      stopped = true;
    };
  }, [pc, d, wallet, store, refreshKey]);

  // Keep a live series selected: at start the one closest to 10x, after a knock-out its closest replacement.
  useEffect(() => {
    if (!state) return;
    const current = state.series.find((s) => s.id === selectedId);
    if (current && !current.settled) return;
    const live = state.series.filter((s) => !s.settled && !s.knockedOut && s.active);
    if (live.length === 0) return;
    const distance = (s: (typeof live)[number]) => Math.abs(Math.log(s.leverage / targetLeverage.current));
    setSelectedId(live.reduce((best, s) => (distance(s) < distance(best) ? s : best)).id);
  }, [state, selectedId]);

  const select = (id: number) => {
    const s = state?.series.find((x) => x.id === id);
    if (!s || s.settled) return;
    targetLeverage.current = s.leverage;
    setSelectedId(id);
  };

  const run = async (work: () => Promise<string>) => {
    setBusy(true);
    try {
      push(await work(), "ok");
    } catch (e) {
      push(explain(e), "error");
    } finally {
      setBusy(false);
      refresh();
    }
  };

  const onBuy = (seriesId: number, usdgIn: bigint, quotedTurbos: bigint) =>
    run(async () => {
      if (!wallet) throw new Error("Connect a wallet first.");
      const r = await buyTurbo(pc, wallet, d, seriesId, usdgIn, quotedTurbos, (t) => push(t));
      const sym = state?.series.find((s) => s.id === seriesId)?.symbol ?? "turbos";
      const refund = usdgIn - r.paid;
      return `Bought ${turbos(r.turbos)} ${sym} for ${usdg(r.paid)} USDG${refund > 0n ? `, ${usdg(refund)} USDG refunded` : ""}.`;
    });

  const onSell = (h: Holding) =>
    run(async () => {
      if (!wallet) throw new Error("Connect a wallet first.");
      const r = await sellTurbo(pc, wallet, d, h.series.id, h.turbos, 200, (t) => push(t));
      return h.series.knockedOut
        ? `Collected ${usdg(r.received)} USDG from ${h.series.symbol}.`
        : `Sold ${turbos(h.turbos)} ${h.series.symbol} for ${usdg(r.received)} USDG.`;
    });

  const onRoll = (fromId: number, toId: number, turbosIn: bigint, quote: RollQuote) =>
    run(async () => {
      if (!wallet) throw new Error("Connect a wallet first.");
      const r = await rollTurbo(pc, wallet, d, fromId, toId, turbosIn, quote, 50, (t) => push(t));
      setRollingId(null);
      const sym = (id: number) => state?.series.find((s) => s.id === id)?.symbol ?? `series ${id}`;
      const moved = `Moved ${turbos(turbosIn)} ${sym(fromId)} into ${sym(toId)}`;
      return r.usdgIn > 0n ? `${moved} for ${usdg(r.usdgIn)} USDG.` : `${moved} and received ${usdg(r.usdgOut)} USDG.`;
    });

  const onFaucet = () =>
    run(async () => {
      if (!wallet) throw new Error("Connect a wallet first.");
      await mintTestUsdg(pc, wallet, d, 10_000_000_000n, (t) => push(t));
      return "Minted 10,000 test USDG.";
    });

  const act: Act = (work) => run(() => work((t) => push(t)));

  const onDeposit = (amount: bigint) =>
    run(async () => {
      if (!wallet) throw new Error("Connect a wallet first.");
      await depositToVault(pc, wallet, d, amount, (t) => push(t));
      return `Deposited ${usdg(amount)} USDG.`;
    });

  const onWithdraw = (amount: bigint) =>
    run(async () => {
      if (!wallet) throw new Error("Connect a wallet first.");
      await withdrawFromVault(pc, wallet, d, amount, (t) => push(t));
      return `Withdrew ${usdg(amount)} USDG.`;
    });

  const chooseWallet = async (kind: string) => {
    if (kind === "demo") return setWallet(demoWallet(chain));
    if (kind === "none") return setWallet(null);
    try {
      setWallet(await browserWallet(chain));
    } catch (e) {
      push(explain(e), "error");
    }
  };

  const selected = state?.series.find((s) => s.id === selectedId) ?? null;
  const rolling = state?.user?.holdings.find((h) => h.series.id === rollingId && !h.series.knockedOut) ?? null;
  const activity = state ? store.activity(wallet?.address ?? null) : [];
  const costs = wallet ? store.costBasis(wallet.address) : undefined;
  // The owner panel shows for the engine's owner, and for the wallet it is being handed to.
  const isAdmin = !!wallet && !!state && (same(state.admin.owner, wallet.address) || same(state.admin.pendingOwner, wallet.address));
  // Closed pilot: this app only trades and takes deposits for the owner and the allowlist. The contracts themselves
  // stay permissionless; the open interest and deposit caps bound what anyone can put in.
  const pilotAllowed =
    !d.pilot ||
    (!!wallet && [d.owner, state?.admin.owner, state?.admin.pendingOwner, ...(d.allowlist ?? [])].some((a) => same(a, wallet.address)));
  const tabs: Tab[] = isAdmin ? ["trade", "earn", "agents", "owner"] : ["trade", "earn", "agents"];
  const shownTab: Tab = tab === "owner" && !isAdmin ? "trade" : tab;

  return (
    <div className="desk">
      <header className="masthead">
        <span className="wordmark">Knockout</span>
        <nav aria-label="Sections">
          {tabs.map((t) => (
            <button key={t} type="button" aria-current={shownTab === t ? "page" : undefined} onClick={() => setTab(t)}>
              {t === "trade" ? "Trade" : t === "earn" ? "Earn" : t === "agents" ? "Agents" : "Owner"}
            </button>
          ))}
        </nav>
        <span className="network">{networkName(d)}</span>
        <div className="account">
          {isLocalNode ? (
            <select aria-label="Account" value={wallet?.kind ?? "none"} onChange={(e) => chooseWallet(e.target.value)}>
              <option value="demo">Demo trader</option>
              <option value="browser">Browser wallet</option>
              <option value="none">Not connected</option>
            </select>
          ) : (
            !wallet && (
              <button type="button" className="connect" onClick={() => chooseWallet("browser")}>
                Connect wallet
              </button>
            )
          )}
          {wallet && state?.user && (
            <span className="account-balance">
              <span className="addr">{shortAddress(wallet.address)}</span> {usdg(state.user.usdg)} USDG
            </span>
          )}
          {d.testnet && wallet && state?.user && state.user.eth > 0n && state.user.usdg > 0n && (
            <button type="button" className="faucet" disabled={busy} onClick={onFaucet}>
              Get 10,000 test USDG
            </button>
          )}
          {wallet && !isLocalNode && (
            <button type="button" className="text-button inline" onClick={() => chooseWallet("none")}>
              Disconnect
            </button>
          )}
        </div>
      </header>

      {noticeOpen && (
        <div className="notice-bar" role="note">
          {d.testnet ? (
            <p>
              Robinhood Chain testnet. USDG and SPY here are test tokens with no value, and the SPY price is relayed from
              Chainlink on mainnet. The contracts are not audited.
            </p>
          ) : d.pilot ? (
            <p>
              Closed pilot on Robinhood Chain mainnet: real USDG and real Stock Tokens, unaudited contracts and small limits.
              Stock Tokens are not available to US persons and are restricted in other countries, including Canada, the UK
              and Switzerland.
            </p>
          ) : (
            <p>
              Stock Tokens are not available to US persons and are restricted in other countries, including Canada, the
              UK and Switzerland. {isLocalNode ? "This is a local fork for demonstration. " : ""}The contracts are not
              audited.
            </p>
          )}
          <button type="button" onClick={() => setNoticeOpen(false)}>
            Dismiss
          </button>
        </div>
      )}

      {readError && <p className="read-error">Cannot read the chain: {readError}</p>}

      {!state ? (
        <p className="loading">Reading the chain…</p>
      ) : shownTab === "trade" ? (
        <main className="trade">
          <div className="quote-line">
            <span className="ticker">{state.market.symbol}</span>
            <span className="spot">{usd(state.market.spot)}</span>
            <span className="quote-meta">
              <span>
                {d.testnet ? "Chainlink price, relayed from mainnet" : "Oracle price"}, updated{" "}
                {ago(state.timestamp - state.market.updatedAt)}
              </span>
              <span className={`status ${state.market.open && !state.market.paused ? "live" : "out"}`}>
                {state.market.paused ? "Trading paused" : state.market.open ? "Market open" : "Market closed"}
              </span>
            </span>
          </div>
          <div className="trade-grid">
            <div className="ladder-col">
              <Ladder
                spot={state.market.spot}
                symbol={state.market.symbol}
                series={state.series}
                selectedId={selectedId}
                onSelect={select}
              />
            </div>
            <div className="book-col">
              <SeriesTable series={state.series} selectedId={selectedId} onSelect={select} />
              <Holdings
                title="Your positions"
                holdings={state.user?.holdings ?? []}
                costs={costs}
                empty={wallet ? "You hold no turbos yet." : "Connect a wallet to see your positions."}
                onSell={wallet ? onSell : undefined}
                onRoll={wallet ? (h) => setRollingId(h.series.id) : undefined}
                busy={busy}
              />
              <section className="recent" aria-label="Recent activity">
                <h2>Recent activity</h2>
                <ActivityFeed state={state} activity={activity.slice(0, 6)} />
              </section>
            </div>
            <div className="panel-col">
              {d.testnet && (
                <TestnetStart
                  wallet={wallet}
                  user={state.user}
                  busy={busy}
                  onConnect={() => chooseWallet("browser")}
                  onFaucet={onFaucet}
                />
              )}
              {!pilotAllowed ? (
                <section className="trade-panel pilot-gate" aria-label="Closed pilot">
                  <h2>Closed pilot</h2>
                  <p className="subhead">
                    Trading on mainnet is open to the team's wallets only while the protocol runs with small limits. Everything
                    else on this page is live.
                  </p>
                  {!wallet && (
                    <button type="button" className="primary" onClick={() => chooseWallet("browser")}>
                      Connect an allowed wallet
                    </button>
                  )}
                </section>
              ) : rolling ? (
                <RollPanel
                  key={rolling.series.id}
                  pc={pc}
                  d={d}
                  wallet={wallet}
                  holding={rolling}
                  series={state.series}
                  balance={state.user?.usdg ?? null}
                  blockNumber={state.blockNumber}
                  busy={busy}
                  onRoll={onRoll}
                  onCancel={() => setRollingId(null)}
                />
              ) : (
                <TradePanel
                  pc={pc}
                  d={d}
                  wallet={wallet}
                  series={selected && !selected.settled ? selected : null}
                  market={state.market}
                  balance={state.user?.usdg ?? null}
                  blockNumber={state.blockNumber}
                  busy={busy}
                  onBuy={onBuy}
                />
              )}
            </div>
          </div>
        </main>
      ) : shownTab === "earn" ? (
        <main>
          <EarnPage
            state={state}
            wallet={wallet}
            busy={busy}
            onDeposit={onDeposit}
            onWithdraw={onWithdraw}
            closedReason={pilotAllowed ? undefined : "Closed pilot: deposits are open to the team's wallets only for now."}
          />
        </main>
      ) : shownTab === "owner" && wallet ? (
        <main>
          <OwnerPage
            pc={pc}
            d={d}
            state={state}
            wallet={wallet}
            busy={busy}
            refreshKey={refreshKey}
            act={act}
            onGoToEarn={() => setTab("earn")}
          />
        </main>
      ) : (
        <main>
          <AgentsPage state={state} activity={activity} />
        </main>
      )}

      <div className="toasts" aria-live="polite">
        {toasts.map((t) => (
          <button key={t.id} type="button" className={`toast ${t.tone}`} onClick={() => dismiss(t.id)}>
            {t.text}
          </button>
        ))}
      </div>
    </div>
  );
}

import type { Activity } from "../events";
import { ago, lev, shortAddress, turbos, usd, usdg } from "../format";
import type { ProtocolState } from "../protocol";
import { Holdings } from "./Holdings";

function describe(a: Activity, symbolOf: (id: number) => string): string {
  const sym = symbolOf(a.seriesId);
  const who = a.actor === "agent" ? "Agent" : a.actor === "you" ? "You" : "A trader";
  if (a.kind === "knockedOut") return `${sym} knocked out at $${usd(a.price ?? 0n)}`;
  if (a.kind === "bought") {
    const at = a.leverage ? ` at ${lev(a.leverage)}` : "";
    return `${who} bought ${turbos(a.turbos ?? 0n)} ${sym} for ${usdg(a.usdg ?? 0n)} USDG${at}`;
  }
  if (a.kind === "collected") return `${who} collected ${usdg(a.usdg ?? 0n)} USDG from knocked-out ${sym}`;
  if (a.kind === "rolled") {
    const into = symbolOf(a.toSeriesId ?? a.seriesId);
    return `${who} moved ${turbos(a.turbos ?? 0n)} ${sym} into ${into} and ${a.paid ? "paid" : "received"} ${usdg(a.usdg ?? 0n)} USDG`;
  }
  return `${who} sold ${turbos(a.turbos ?? 0n)} ${sym} for ${usdg(a.usdg ?? 0n)} USDG`;
}

export function ActivityFeed({ state, activity }: { state: ProtocolState; activity: Activity[] }) {
  const symbolOf = (id: number) => state.series.find((s) => s.id === id)?.symbol ?? `series ${id}`;
  if (activity.length === 0) return <p className="muted">Nothing has happened yet.</p>;
  return (
    <ol className="feed">
      {activity.map((a) => (
        <li key={a.key} className={`feed-${a.actor} feed-${a.kind}`}>
          <span className="feed-text">{describe(a, symbolOf)}</span>
          <time dateTime={new Date(a.time * 1000).toISOString()}>{ago(state.timestamp - a.time)}</time>
        </li>
      ))}
    </ol>
  );
}

export function AgentsPage({ state, activity }: { state: ProtocolState; activity: Activity[] }) {
  const g = state.guard;
  const used = g.dailyLimit > 0n ? Number((g.spentToday * 10_000n) / g.dailyLimit) / 100 : 0;
  return (
    <div className="agents">
      <section className="agent-terms" aria-label="Agent account">
        <h1>Agent account</h1>
        <p className="lede">
          An AI agent trades from this account through the Knockout MCP server. The limits below live in the AgentGuard
          contract: the agent can trade inside them and cannot change them or move the money out.
        </p>
        <dl className="terms">
          <div>
            <dt>Agent key</dt>
            <dd>{g.authorized ? shortAddress(g.agent) : "No agent authorized"}</dd>
          </div>
          <div>
            <dt>Per trade</dt>
            <dd>up to {usdg(g.maxPerTrade, 0)} USDG</dd>
          </div>
          <div>
            <dt>Per day</dt>
            <dd>up to {usdg(g.dailyLimit, 0)} USDG, resets at 00:00 UTC</dd>
          </div>
          <div>
            <dt>Leverage</dt>
            <dd>up to {lev(g.maxLeverage)}</dd>
          </div>
          <div>
            <dt>Key expires</dt>
            <dd>{g.expiresAt ? new Date(g.expiresAt * 1000).toLocaleDateString("en-US", { dateStyle: "medium" }) : ""}</dd>
          </div>
          <div>
            <dt>Kill switch</dt>
            <dd>{g.paused ? "On, trading is stopped" : "Off"}</dd>
          </div>
          <div>
            <dt>Cash in the account</dt>
            <dd>{usdg(g.usdg)} USDG</dd>
          </div>
        </dl>
        <div className="meter" aria-label={`Spent today: ${usdg(g.spentToday)} of ${usdg(g.dailyLimit)} USDG`}>
          <div className={`meter-fill ${used >= 90 ? "hot" : ""}`} style={{ width: `${Math.min(100, used)}%` }} />
        </div>
        <p className="meter-caption">
          Spent today: {usdg(g.spentToday)} of {usdg(g.dailyLimit, 0)} USDG. A turbo can lose at most its price, so this is
          also the most the agent can lose today.
        </p>
        <Holdings title="Agent positions" holdings={g.holdings} empty="The agent holds no turbos right now." />
      </section>
      <section className="agent-feed" aria-label="Activity">
        <h2>Activity</h2>
        <ActivityFeed state={state} activity={activity} />
      </section>
    </div>
  );
}

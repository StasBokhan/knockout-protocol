# Knockout Protocol

**Turbo certificates on Robinhood Stock Tokens: leveraged longs with a knock-out level known in advance and a maximum loss equal to what you paid. Every turbo is backed by a real stock token, LPs finance the leverage, and AI agents can trade within limits a smart contract enforces.**

A turbo is a leveraged position packaged as an ERC-20. There are no margin calls and no funding payments, and it can never be worth less than zero. If the price touches the knock-out barrier, the position closes and the holder keeps whatever is left.

| Part | What | Status |
| --- | --- | --- |
| `contracts/src/core/TurboEngine.sol` | Mints, redeems and knocks out turbos; buys and sells the real stock tokens | done, tested, fork-tested |
| `contracts/src/core/LPVault.sol` | ERC-4626 USDG vault that lends the financing level and earns the financing rate | done, tested |
| `contracts/src/oracles/ChainlinkPriceFeed.sol` | Chainlink feeds with sequencer, sanity-band and corporate-action checks | done, fork-tested |
| `contracts/src/swap/UniswapV4Adapter.sol` | Executes on the Uniswap v4 SPY/USDG pool | done, fork-tested |
| `contracts/src/AgentGuard.sol` | Ring-fenced account: AI agents trade with hard limits set by the owner | done, tested |
| `mcp-server/` | MCP server so Claude, ChatGPT, Cursor or any MCP client can quote, open and close turbos through a guard | done, tested |
| `keeper/` | Keeper bot: knocks out series whose barrier was touched, and can relist leverage levels as the issuer | done, tested |
| `app/` | dApp: trade turbos on a live knock-out ladder, deposit into the LP vault, watch the agent trade | done, browser-tested on the fork |

## How it works

Take a SPY turbo long with financing level **F = 540** and barrier **B = 567** while SPY trades at 600 (10x).

- **Mint.** You pay the premium `S - F` (about 60 USDG per turbo, plus DEX cost and a fee). The LP vault lends `F` (540). The engine buys **one real SPY token per turbo** on Uniswap and holds it.
- **Redeem.** The engine sells the SPY, repays `F` to the vault and pays you the rest.
- **Financing.** `F` and `B` rise linearly at the series' financing rate (say 7% a year). That is the interest the vault earns.
- **Knock-out.** When the Chainlink price touches `B`, anyone can call `knockOut`. The engine sells all the series' SPY, repays the vault and keeps the residual, which holders redeem pro rata.

Because the turbos are physically backed, **LPs are lenders, not the counterparty to traders**. Their loan is overcollateralized by stock tokens and closed out at the barrier, before the price can reach `F`. What LPs bear is gap risk: a price that jumps through `B` and below `F` before the knock-out executes. An insurance fund takes that loss first.

## Safety mechanisms

| Risk | Mechanism |
| --- | --- |
| Sandwiching or a skewed pool | Every buy must fill within `maxDeviationBps` of the oracle on both sides. Sells use a matching minimum output |
| Knock-out sale into a falling market | Wider `knockOutDeviationBps` band. Each series must satisfy `B × (1 − band) ≥ F`, so a fill inside the band repays the vault. `forceKnockOut` is the owner's lever if the pool cannot fill |
| Gaps through the barrier | Insurance fund (50% of fees by default) covers shortfalls before LPs do. `badDebtTotal` tracks the rest |
| LPs exiting ahead of a loss | The vault pauses deposits and withdrawals while any knock-out is due but not executed |
| Weekend and stale prices | Trading follows the 24/5 market (Sunday 20:00 to Friday 20:00 New York). Mint and redeem need a fresh price. Knock-outs work any time on the last price |
| Corporate actions | The stock token's `oraclePaused()` flag blocks mint, redeem and knock-out |
| Misconfigured feed | Per-asset sanity band. RHSPY/USD's first rounds in June 2026 reported 18-decimal answers on an 8-decimal feed; the band turns that into a revert |
| L2 sequencer outage | Optional Chainlink uptime feed with a grace period |
| Faulty adapter | The engine checks its own balances after every swap and never trusts reported fill amounts |
| Inflation attack on the vault | ERC-4626 with a 6-decimal offset |
| Concentration | Per-underlying open-interest cap, vault utilization cap, deposit cap, at most 32 live series |

Mint sizing is exact: the engine sizes the turbos from the oracle price plus the expected execution cost, buys them exact-out and refunds whatever the fill did not use. So `quoteMint` returns exactly what `mint` gives.

## Verified on Robinhood Chain mainnet

All checked on-chain on 2026-12-19 (see `contracts/script/RobinhoodMainnet.sol`):

| What | Value |
| --- | --- |
| SPY Stock Token | `0x117cc2133c37B721F49dE2A7a74833232B3B4C0C` (18 decimals, `uiMultiplier` ≈ 1.004, `oraclePaused()` on the token) |
| USDG | `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` (6 decimals) |
| Uniswap v4 PoolManager | `0x8366a39CC670B4001A1121B8F6A443A643e40951` |
| SPY/USDG pool | SPY/USDG, fee 3000 plus 500 pips protocol fee, tick spacing 60, no hooks. Pool id `0xfe2a…26cd`, about $2M TVL. In-range impact about 0.13% per $10k |
| Chainlink RHSPY/USD | proxy `0x3197…9f6A` (a second proxy `0xa68C…486d` reads the same DualAggregator). 8 decimals, 0.5% deviation, 24h heartbeat on market days, no weekend updates |

Fork tests run the real stack against this state: buying 1 SPY on the pool cost 733.49 USDG and selling it back returned 728.37 (0.7% round trip). A 10x turbo bought with a 1,000 USDG budget held 12.36 real SPY; the engine took 972 USDG and refunded the rest, and the vault lent 8,107. After closing half and a simulated knock-out, the vault was repaid in full.

## Tests

```bash
./setup.sh                                   # Solidity deps + npm packages, builds both parts
cd contracts && forge test                   # 89 tests: unit, fuzz and invariant (fork tests skip)
RH_RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --match-contract RobinhoodForkTest
cd .. && ./scripts/e2e.sh                    # Anvil + real engine + a real MCP client calling every tool
```

- **Engine and vault** (41 tests): exact quotes and refunds, vault accounting, financing accrual, pro-rata residuals, gap losses with and without insurance, every revert path, market hours, stale and paused oracles, guardian pause, and a lying-adapter test.
- **Invariants** (6, 38,400 random calls each, `fail_on_revert` on): turbo supply equals stock units, the stock balance equals open interest, the engine's USDG equals insurance plus treasury plus residuals, total debt equals the sum of series debt, no bad debt with prompt knock-outs, and the vault share price never drops.
- **Agent layer** (38): guard limits on both the reference mock engine and the real engine, including a fuzz test that daily loss never exceeds the daily limit.
- **Fork** (4): Chainlink feed, sanity band, Uniswap v4 round trip, full turbo lifecycle on real SPY.
- **MCP** (11 unit + 13 end-to-end), plus the 12-step demo rehearsal on a mainnet fork (`scripts/fork-rehearsal.sh`).
- **Keeper** (5 unit + 3 end-to-end) and a **dApp** smoke test that clicks through real flows in Chrome against the fork.

## The dApp

![Trade view](docs/trade.png)

The trade view is built around the **knock-out ladder**: a vertical price scale with the live oracle price and every series' barrier. You can see at a glance how far the price can fall before a turbo is knocked out, and watch the price approach a barrier as the market moves. Selecting a series shows its financing level and the room left. Next to it are the series table, your positions with profit and loss, and the trade panel with an exact quote. The Earn tab is the LP vault. The Agents tab shows the guard's limits, its positions and a live feed of what the agent did.

```bash
scripts/fork-demo.sh                    # terminal 1: mainnet fork with everything deployed
cd app && npm run dev                   # terminal 2: http://127.0.0.1:5173
node scripts/ui-smoke.mjs               # optional: clicks through buy, sell, knock-out, deposit in Chrome
```

On a local node the app offers a funded demo trader (Anvil's dev account #2), so nothing needs to be installed in a browser wallet. It also connects browser wallets. It reads `app/public/deployment.json`, which the fork demo writes, and `VITE_RPC_URL` (default `http://127.0.0.1:8545`).

## Keeper

`knockOut` is permissionless, but someone has to call it the moment a barrier is touched. The keeper checks the live series every couple of seconds and knocks out every touched one. With `RELIST=true` and the engine owner's key, it also lists a fresh series at the current price for each leverage level that lost its series.

```bash
cd keeper && npm run build
RPC_URL=... DEPLOYMENT_FILE=../contracts/deployments/fork.json KEEPER_PRIVATE_KEY=0x... node dist/index.js
node dist/index.js --once               # a single pass, e.g. from cron
```

`scripts/keeper-e2e.sh` tests it on a local chain: nothing happens while barriers hold; when a price crashes through two barriers, any address can knock both series out; and only the owner can relist.

## Agent layer

The owner of an `AgentGuard` sets a policy per agent key: `maxPerTrade`, `dailyLimit` (USDG opened per UTC day), `maxLeverageBps`, `canClose`, `expiresAt`. On top of that come an underlying allowlist, a kill switch, `revokeAgent` and `ownerClose`.

- An agent key can only open and close on one immutable engine. It can never move funds out of the guard.
- A turbo is never worth less than zero, so **the most an agent can lose in a day is its daily limit**, whatever the model decides.
- The limits hold even when someone bypasses the MCP server and signs raw transactions.
- The guard books what the engine actually took (after refunds). `checkOpen` also returns the engine's reason, for example `engine: market is closed (stock tokens trade 24/5)`.

| MCP tool | What it does |
| --- | --- |
| `get_limits` | Limits, what is left today, allowed underlyings, expiry, pause state |
| `list_turbos` | Series with leverage, barrier, distance to it, price, and whether this agent may trade it |
| `quote_turbo` | Turbos for a USDG amount, fee, knock-out level, max loss, daily financing cost, the guard's verdict |
| `explain_risk` | Scenario table from −20% to +20%, including the knock-out |
| `open_turbo` | Checks the guard, simulates, then buys through the guard |
| `get_positions` | Positions valued at the exit quote, with P&L, leverage and distance to knock-out |
| `close_turbo` | Sells all or part, or collects the residual after a knock-out |

### Try it with Claude on a local chain

```bash
anvil                                                          # terminal 1
cd contracts && forge script script/DeployLocal.s.sol --rpc-url local --broadcast
```

This deploys the real engine and vault on mock USDG, SPY ($600) and NVDA ($180), with a mock DEX that fills at the oracle price plus 30 bps. It adds five long series (SPY 3x/5x/10x, NVDA 3x/10x), 1M USDG of LP liquidity, and a guard funded with 1,000 USDG. Its agent (Anvil account #1) may trade 50 USDG per trade and 100 per day at up to 5x. Addresses go to `contracts/deployments/local.json`.

```bash
claude mcp add knockout \
  --env DEPLOYMENT_FILE=$PWD/contracts/deployments/local.json \
  --env AGENT_PRIVATE_KEY=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d \
  -- node $PWD/mcp-server/dist/index.js
```

Then ask: *"What are my limits? Quote 25 USDG of the SPY 3x turbo and explain the risk."* That key is Anvil's public dev key; never use it on a real network.

### Demo on a mainnet fork

```bash
scripts/fork-demo.sh          # forks Robinhood Chain mainnet locally and deploys the protocol on it
scripts/market.sh down 6      # in another terminal: SPY -6% on the oracle and the real pool, keeper runs
scripts/fork-rehearsal.sh     # plays the whole video storyline with a real MCP client (12 steps)
```

This runs the real contracts against real SPY, real USDG, the real Uniswap v4 SPY/USDG pool and the real Chainlink feed, inside a local Anvil fork. `ForkDemoMarket` (in `contracts/script/demo/`, never for a live network) simulates market moves. It scales the Chainlink price and trades the real pool to the same level, so the engine's price bands treat the move as a real one. The recording script for the video, with the prompts, market moves and the numbers to expect, is in [`demo/DEMO.md`](demo/DEMO.md).

| Variable | Meaning |
| --- | --- |
| `RPC_URL` | JSON-RPC endpoint (default `http://127.0.0.1:8545`) |
| `CHAIN_ID` | `4663` Robinhood Chain, `46630` testnet, `31337` Anvil (default) |
| `ENGINE_ADDRESS` / `GUARD_ADDRESS` | turbo engine and the agent's guard |
| `AGENT_PRIVATE_KEY` | the agent's key. Omit it for read-only mode (then set `AGENT_ADDRESS`) |
| `DEPLOYMENT_FILE` | JSON with `engine`, `guard`, `chainId` (overridden by the variables above) |

## Proposed parameters for a SPY beta

| Parameter | Value | Why |
| --- | --- | --- |
| Barrier buffer `B / F` | ≥ 1.05 | covers the 0.5% oracle deviation, about 0.35% pool fee, impact and a margin for gaps |
| `executionCostBps` | 60–100 | pool fee plus impact; whatever is not used is refunded |
| `maxDeviationBps` / `knockOutDeviationBps` | 150 / 400 | nested bands; `1.05 × (1 − 4%) ≥ 1` |
| `maxStaleness` | 26 h | the feed's heartbeat is 24 h on market days |
| Open-interest cap | about 150 SPY | keeps a full knock-out sale near 1–1.5% impact on the current pool |
| Vault caps | 80–90% utilization, small deposit cap | beta |
| Fees | 10 bps of notional per side, 50% to insurance | |
| Market hours | 01:00 Mon – 01:00 Sat UTC in winter; 00:00–00:00 after the DST switch on 2027-03-14 | the owner updates them at each switch |

## Known limitations

- **Unaudited.** No real money before an audit.
- **Long only.** Shorts need stock borrowing, which does not exist on-chain yet.
- **Execution cost.** A 10x round trip on the 0.35% pool costs about 9% of the premium. Cheaper routing (other SPY pools, netting mints against redeems) is the next big UX improvement.
- **Trusted owner.** The owner can change the price feed and swap adapter. Put the owner behind a multisig and a timelock before launch.
- Market hours are a weekly window: holidays need a guardian pause, and DST needs an owner update.
- The daily agent limit resets at 00:00 UTC, so around midnight an agent can use two days' limits back to back.
- Before mainnet, confirm the standard RHSPY proxy (versus the SVR variant) on Chainlink's address page and configure the sequencer uptime feed.
- Stock Tokens are not available to US persons and are restricted in other countries (including Canada, the UK and Switzerland). A public front end needs geofencing.

## Next steps

1. Cheaper execution: route across the SPY pools and net mints against redeems. A 10x round trip on the 0.35% pool costs about 9% of the premium today.
2. Mainnet deploy script with the parameters above, a multisig owner and a timelock.
3. Server-side geofencing for the hosted dApp, and an indexer instead of reading events from the chain in the browser.
4. Audit, then a capped mainnet beta on SPY.

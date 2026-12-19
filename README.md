# Knockout Protocol

**Turbo certificates on Robinhood Stock Tokens: leveraged longs with a knock-out level known in advance and a maximum loss equal to what you paid. Every turbo is backed by a real stock token, LPs finance the leverage, and AI agents can trade within limits a smart contract enforces.**

A turbo is a leveraged position packaged as an ERC-20. There are no margin calls and no funding payments, and it can never be worth less than zero. If the price touches the knock-out barrier, the position closes and the holder keeps whatever is left.

| Part | What | Status |
| --- | --- | --- |
| `contracts/src/core/TurboEngine.sol` | Mints, redeems, rolls and knocks out turbos; buys and sells the real stock tokens | done, tested, fork-tested |
| `contracts/src/core/LPVault.sol` | ERC-4626 USDG vault that lends the financing level and earns the financing rate | done, tested |
| `contracts/src/oracles/ChainlinkPriceFeed.sol` | Chainlink feeds with sequencer, sanity-band and corporate-action checks | done, fork-tested |
| `contracts/src/swap/UniswapV4Adapter.sol` | Routes every order across the three hookless Uniswap v4 SPY/USDG pools, cheapest price after fees first | done, fork-tested |
| `contracts/src/AgentGuard.sol` | Ring-fenced account: AI agents trade with hard limits set by the owner | done, tested |
| `mcp-server/` | MCP server so Claude, ChatGPT, Cursor or any MCP client can quote, open and close turbos through a guard | done, tested |
| `keeper/` | Keeper bot: knocks out series whose barrier was touched, and can relist leverage levels as the issuer | done, tested |
| `app/` | dApp: trade turbos on a live knock-out ladder, deposit into the LP vault, watch the agent trade | done, browser-tested on the fork |
| Robinhood Chain testnet | Public deployment with the production contracts, a relayed mainnet SPY price and a keeper on GitHub Actions | live, verified, see [`docs/TESTNET.md`](docs/TESTNET.md) |
| Robinhood Chain mainnet | Closed pilot: small limits, ownership on the owner's wallet, keeper with a list-and-retire role only | deploy script rehearsed on a fork, see [`docs/MAINNET.md`](docs/MAINNET.md) |

**Try it on Robinhood Chain testnet:** https://stasbokhan.github.io/knockout-protocol/ (test tokens, live SPY price relayed from Chainlink on mainnet). Engine [`0xD2C4…3083`](https://explorer.testnet.chain.robinhood.com/address/0xD2C4aFb034a0537ef5c021EA9b27C986c7Fb3083), all addresses in [`docs/TESTNET.md`](docs/TESTNET.md).

## How it works

Take a SPY turbo long with financing level **F = 540** and barrier **B = 567** while SPY trades at 600 (10x).

- **Mint.** You pay the premium `S - F` (about 60 USDG per turbo, plus DEX cost and a fee). The LP vault lends `F` (540). The engine buys **one real SPY token per turbo** on Uniswap and holds it.
- **Redeem.** The engine sells the SPY, repays `F` to the vault and pays you the rest.
- **Financing.** `F` and `B` rise linearly at the series' financing rate (say 7% a year). That is the interest the vault earns.
- **Knock-out.** When the Chainlink price touches `B`, anyone can call `knockOut`. The engine sells all the series' SPY, repays the vault and keeps the residual, which holders redeem pro rata.
- **Roll.** `roll` moves turbos into another series on the same underlying without touching the DEX. The SPY stays in the engine, and only the difference between the two loans changes hands: moving from the 10x (F = 540) to a 5x (F = 480) costs 60 USDG per turbo, moving the other way pays 60 out. The position keeps its size in SPY; its leverage and knock-out level change. A roll pays one mint fee on its notional and no DEX fees.

Because the turbos are physically backed, **LPs are lenders, not the counterparty to traders**. Their loan is overcollateralized by stock tokens and closed out at the barrier, before the price can reach `F`. What LPs bear is gap risk: a price that jumps through `B` and below `F` before the knock-out executes. An insurance fund takes that loss first.

## Safety mechanisms

| Risk | Mechanism |
| --- | --- |
| Sandwiching or a skewed pool | Every buy must fill within `maxDeviationBps` of the oracle on both sides. Sells use a matching minimum output |
| A bad pool in the route | The owner sets the pools; only hookless pools with a static fee are accepted. Each chunk of an order stops at the next pool's price, pools without in-range liquidity are skipped, and the band above applies to the whole fill |
| Rolling on a misread price | A roll has no DEX fill to confirm the oracle, so the target's barrier must clear the price by `maxDeviationBps`. A position whose own barrier was touched cannot be rolled, only knocked out |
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
| SPY/USDG pools | Three hookless pools out of 208 SPY/USDG pools: fee 3000 + 500 protocol (0.35%, tick spacing 60, id `0xfe2a…26cd`, the deepest), fee 500 + 125 (0.0625%, tick spacing 5) and fee 100 + 25 (0.0125%, tick spacing 1) |
| Chainlink RHSPY/USD | proxy `0x3197…9f6A` (a second proxy `0xa68C…486d` reads the same DualAggregator). 8 decimals, 0.5% deviation, 24h heartbeat on market days, no weekend updates |

Fork tests run the real stack against this state: buying 1 SPY through the router cost 731.52 USDG and selling it back returned 731.30 (0.03% round trip; the 0.35% pool alone costs 0.7%). A 10x turbo bought with a 1,000 USDG budget held 12.36 real SPY; the engine took 950.76 USDG and refunded the rest, and the vault lent 8,107. After closing half and a simulated knock-out, the vault was repaid in full. Moving that position from 10x to 5x with `roll` cost 909.83 USDG and no SPY went through the pools.

## Execution cost

Measured on a mainnet fork (`test/fork/ExecutionCost.t.sol`): the cost of buying SPY and selling it back, each leg against the live pools, in basis points of the notional.

| Size | 0.35% pool | 0.0625% pool | 0.0125% pool | Routed across all three |
| --- | --- | --- | --- | --- |
| 1 SPY ($729) | 71 | 17 | 5 | **5** |
| 5 SPY ($3.6k) | 75 | 35 | 14 | **13** |
| 15 SPY ($11k) | 85 | 80 | 37 | **28** |
| 40 SPY ($29k) | 108 | 195 | 94 | **58** |
| 100 SPY ($73k) | 169 | 507 | 233 | **104** |
| 250 SPY ($182k) | 331 | 5,450 | cannot fill | **204** |

The router cuts each order into up to 8 chunks and sends each one to the pool that pays the most at the margin, stopping where the next pool takes over. Small orders fill almost entirely in the 0.0125% pool; large ones spread until the pools' prices meet. A fork test checks that the route is never worse than the best single pool. A routed trade uses 0.2–1.5M gas, a few cents at Robinhood Chain's gas price.

For a 10x turbo the premium is a tenth of the notional, so a round trip on a typical $3.6k position used to cost about 7.5% of the premium in pool fees and now costs about 1.3%. The protocol fee (10 bps per side, 2% of the premium at 10x) is now the larger part. Changing leverage with `roll` costs no DEX fees at all.

## Tests

```bash
./setup.sh                                   # Solidity deps + npm packages, builds both parts
cd contracts && forge test                   # 113 tests: unit, fuzz and invariant (fork tests skip)
RH_RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --match-path "test/fork/*"
RH_RESEARCH=1 RH_RPC_URL=... forge test --match-test ExecutionCostByPoolAndSize -vv   # the cost table above
cd .. && ./scripts/e2e.sh                    # Anvil + real engine + a real MCP client calling every tool
./scripts/mainnet-rehearsal.sh               # the mainnet deployment and the owner's first steps, on a fork
```

- **Engine and vault** (56 tests): exact quotes and refunds, vault accounting, financing accrual, pro-rata residuals, gap losses with and without insurance, every revert path, market hours, stale and paused oracles, guardian pause, the keeper role's limits, a lying-adapter test, and rolls in both directions (value kept up to the fee, no DEX call, exact quotes, de-risking still works when the vault and open interest are full).
- **Invariants** (7, 6,400 random calls each, including rolls): turbo supply equals stock units, the stock balance equals open interest, the engine's USDG equals insurance plus treasury plus residuals, total debt equals the sum of series debt, no bad debt with prompt knock-outs, the vault share price never drops, and every quoted roll goes through.
- **Agent layer** (44): guard limits on both the reference mock engine and the real engine, including rolls and a fuzz test that daily loss never exceeds the daily limit.
- **Fork** (7 + 2 research): Chainlink feed, sanity band, routed round trip, exact router quotes, pool validation, full turbo lifecycle on real SPY, a roll that moves no SPY, and a check that routing never loses to the best single pool.
- **MCP** (14 unit + 16 end-to-end), plus the 15-step demo rehearsal on a mainnet fork (`scripts/fork-rehearsal.sh`).
- **Keeper** (6 unit + 3 end-to-end) and two **dApp** smoke tests in Chrome against a fork: the trading flows (`app/scripts/ui-smoke.mjs`) and the mainnet owner's first steps, from accepting ownership to the closed-pilot gate (`app/scripts/owner-smoke.mjs`).
- **Mainnet rehearsal** (`scripts/mainnet-rehearsal.sh`): the exact mainnet deployment on a fork, ownership accepted and the deployer left with no rights, the vault seeded and closed, a trade through the real pools (buy, sell, roll, sell), and the keeper listing a missing level with its keeper-only key.

## The dApp

![Trade view](docs/trade.png)

The trade view is built around the **knock-out ladder**: a vertical price scale with the live oracle price and every series' barrier. You can see at a glance how far the price can fall before a turbo is knocked out, and watch the price approach a barrier as the market moves. Selecting a series shows its financing level and the room left. Next to it are the series table, your positions with profit and loss, and the trade panel with an exact quote. **Change leverage** on a position opens the roll panel: pick another series, see what it costs or pays out and where the new knock-out is, and move the position without a DEX trade. The Earn tab is the LP vault. The Agents tab shows the guard's limits, its positions and a live feed of what the agent did.

![Changing leverage without a trade](docs/roll.png)

```bash
scripts/fork-demo.sh                    # terminal 1: mainnet fork with everything deployed
cd app && npm run dev                   # terminal 2: http://127.0.0.1:5173
node scripts/ui-smoke.mjs               # optional: clicks through buy, sell, roll, knock-out, deposit in Chrome
```

On a local node the app offers a funded demo trader (Anvil's dev account #2), so nothing needs to be installed in a browser wallet. It also connects browser wallets. It reads `app/public/deployment.json`, which the fork demo writes, and `VITE_RPC_URL` (default `http://127.0.0.1:8545`).

## Keeper

`knockOut` is permissionless, but someone has to call it the moment a barrier is touched. The keeper checks the live series every couple of seconds and knocks out every touched one. With `RELIST=true` and the engine's keeper key (`setKeeper`; the owner's key also works), it also lists a fresh series at the current price for each leverage level that lost its series. With `LADDER=true` it keeps every level listed near the price on each pass, so there is always a series to buy or roll into: a level without a series gets one, and a series that drifted onto a level that is already covered stops taking new buyers. On testnet it also relays Chainlink's mainnet SPY round into the testnet price feed (`RELAY_SOURCE_FEED`).

```bash
cd keeper && npm run build
RPC_URL=... DEPLOYMENT_FILE=../contracts/deployments/fork.json KEEPER_PRIVATE_KEY=0x... node dist/index.js
node dist/index.js --once               # a single pass, e.g. from cron
```

`scripts/keeper-e2e.sh` tests it on a local chain: nothing happens while barriers hold; when a price crashes through two barriers, any address can knock both series out; and only the owner can relist.

The keeper role lets the owner stay a cold wallet: the bot key can create and retire series and nothing else, and the listing checks (barrier buffer, a barrier below the price, a capped financing rate) bind it like the owner. On mainnet it runs from the **Mainnet keeper** workflow or as an always-on container (`keeper/Dockerfile`), see [`docs/MAINNET.md`](docs/MAINNET.md).

## Agent layer

The owner of an `AgentGuard` sets a policy per agent key: `maxPerTrade`, `dailyLimit` (USDG opened per UTC day), `maxLeverageBps`, `canClose`, `expiresAt`. On top of that come an underlying allowlist, a kill switch, `revokeAgent` and `ownerClose`.

- An agent key can only open, close and roll on one immutable engine. It can never move funds out of the guard.
- A roll needs close permission, its target must pass the same checks as an open, and what a roll costs counts against the per-trade and daily limits. A roll that pays out (more leverage) spends nothing.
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
| `quote_roll` | What moving a position into another series pays or costs, both knock-out levels, the guard's verdict |
| `roll_turbo` | Changes leverage without a DEX trade, through the guard |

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
scripts/market.sh down 3      # in another terminal: SPY -3% on the oracle and the real pools, keeper runs
scripts/fork-rehearsal.sh     # plays the whole video storyline with a real MCP client (15 steps)
```

This runs the real contracts against real SPY, real USDG, the three real Uniswap v4 SPY/USDG pools and the real Chainlink feed, inside a local Anvil fork. `ForkDemoMarket` (in `contracts/script/demo/`, never for a live network) simulates market moves. It scales the Chainlink price and trades every routed pool to the same level, so the engine's price bands treat the move as a real one. The recording script for the video, with the prompts, market moves and the numbers to expect, is in [`demo/DEMO.md`](demo/DEMO.md).

| Variable | Meaning |
| --- | --- |
| `RPC_URL` | JSON-RPC endpoint (default `http://127.0.0.1:8545`) |
| `CHAIN_ID` | `4663` Robinhood Chain, `46630` testnet, `31337` Anvil (default) |
| `ENGINE_ADDRESS` / `GUARD_ADDRESS` | turbo engine and the agent's guard |
| `AGENT_PRIVATE_KEY` | the agent's key. Omit it for read-only mode (then set `AGENT_ADDRESS`) |
| `DEPLOYMENT_FILE` | JSON with `engine`, `guard`, `chainId` (overridden by the variables above) |
| `KNOCKOUT_NETWORK` | `testnet` or `mainnet`: use that deployment from this repository and its public RPC |

## Parameters for SPY on mainnet

The closed pilot uses these, with a 2 SPY open-interest cap and a 2,000 USDG deposit cap ([`docs/MAINNET.md`](docs/MAINNET.md)); the right-hand values are where they can go once the limits are raised.

| Parameter | Value | Why |
| --- | --- | --- |
| Barrier buffer `B / F` | ≥ 1.05 | covers the 0.5% oracle deviation, the routed sale's fees and impact, and a margin for gaps |
| `executionCostBps` | 60 | the pools trade continuously while the feed moves in 0.5% steps, so fills can sit up to 0.5% above the oracle, plus routed fees; whatever is not used is refunded |
| `maxDeviationBps` / `knockOutDeviationBps` | 150 / 400 | nested bands; `1.05 × (1 − 4%) ≥ 1` |
| `maxStaleness` | 26 h | the feed's heartbeat is 24 h on market days |
| Open-interest cap | about 250 SPY | a full knock-out sale routed across the three pools stays near 1% |
| Vault caps | 80–90% utilization, small deposit cap | beta |
| Fees | 10 bps of notional per side, 50% to insurance | |
| Market hours | 01:00 Mon – 01:00 Sat UTC in winter; 00:00–00:00 after the DST switch on 2027-03-14 | the owner updates them at each switch |

## Known limitations

- **Unaudited.** No real money before an audit.
- **Long only.** Shorts need stock borrowing, which does not exist on-chain yet.
- **Rolls need targets.** A roll can only go into a series that exists and is clear of the price. The ladder keeper keeps every level listed near the price, but right after a sharp move a target can be missing until its next pass.
- **Contract size.** `TurboEngine` is at 24,213 of the 24,576 bytes a contract may have. The next features (in-kind redeem, shorts) need the quote functions moved into a separate lens contract.
- **Trusted owner.** The owner can change the price feed and swap adapter. Put the owner behind a multisig and a timelock before launch.
- Market hours are a weekly window: holidays need a guardian pause, and DST needs an owner update.
- The daily agent limit resets at 00:00 UTC, so around midnight an agent can use two days' limits back to back.
- Both RHSPY/USD proxies read the same aggregator, and Chainlink publishes no L2 sequencer uptime feed for Robinhood Chain, so the oracle runs without that check: a sequencer outage delays knock-outs, and the insurance fund covers gaps.
- Stock Tokens are not available to US persons and are restricted in other countries (including Canada, the UK and Switzerland). A public front end needs geofencing.

## Next steps

1. Run the closed mainnet pilot ([`docs/MAINNET.md`](docs/MAINNET.md)), with the keeper on an always-on server.
2. Audit, legal review, a Safe multisig owner with a timelock, then raise the limits.
3. Server-side geofencing for the hosted dApp, and an indexer instead of reading events from the chain in the browser.
4. A look at the fee level now that pool fees are small, and more underlyings once SPY has a track record.

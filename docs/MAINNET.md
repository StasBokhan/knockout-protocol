# Mainnet pilot on Robinhood Chain

A closed pilot of the production contracts on Robinhood Chain mainnet (chain id 4663). It uses real SPY Stock Tokens, real USDG, the three hookless Uniswap v4 SPY/USDG pools and Chainlink's RHSPY/USD feed.

**This is real money in unaudited contracts.** The limits are small on purpose, and the owner can raise every one of them later without a redeploy. Stock Tokens are not available to US persons and are restricted in other countries, including Canada, the UK and Switzerland.

The pilot app is at https://stasbokhan.github.io/knockout-protocol/pilot/. It lets only the owner and the allowlist in `contracts/deployments/mainnet.json` trade or deposit. The contracts themselves are permissionless. What anyone can put in is bounded by the open interest cap and the deposit cap.

## Roles and keys

| Role | Who | Can do | If the key leaks |
| --- | --- | --- | --- |
| Owner | your wallet, after accepting ownership | change limits, fees, oracle and swap router; pause trading; withdraw fees | everything: use a hardware wallet, then a Safe |
| Keeper | bot key, in the `MAINNET_KEEPER_KEY` GitHub secret or on a server | list series and retire them (`createSeries`, `setActive(false)`), knock out touched series (open to anyone) | junk listings at most; the owner calls `setKeeper(new)` and retires them |
| Deployer | throwaway key | nothing once the owner accepts; its leftover ETH is sent back to the owner | nothing |
| Agent (optional) | an AI agent's key in the agent guard | trade through the guard within its policy (50 USDG per trade, 150 per day, up to 10x, expires after 30 days) | spends at most the guard's daily limit; the owner revokes it |

Ownership moves in two steps. The deploy script calls `transferOwnership(owner)` on all five contracts: engine, LP vault, price oracle, swap router and agent guard. Nothing changes hands until the owner calls `acceptOwnership()` from their own wallet. The app's **Owner** tab does all five in one click.

## Pilot limits

| Setting | Pilot value | Where to change it |
| --- | --- | --- |
| LP vault deposit cap | 2,000 USDG | Owner tab |
| LP vault max utilization | 80% | `setMaxUtilizationBps` on the vault |
| Open interest cap | 2 SPY (about $1,460 of stock) | Owner tab |
| Leverage levels | 3x, 5x, 10x (the keeper keeps them listed) | `LEVELS` in the keeper workflow |
| Financing rate | 7% a year | keeper `FINANCING_RATE` for new series |
| Barrier | 1.05 × financing level | keeper `BARRIER_BUFFER_BPS` |
| Fees | 10 bps of notional per side, half to insurance | `setFees` on the engine |
| Trading hours | Sunday 20:00 to Friday 20:00 New York time (Mon 01:00 to Sat 01:00 UTC in winter) | Owner tab: switch to summer time on the weekend of March 13 to 14, 2027 |

### Why these market parameters

They come from measurements on mainnet on 2026-12-19:

- **Price feed.** RHSPY/USD moves in 0.5% steps. It has a 24-hour heartbeat during the 24/5 session and no updates on weekends. The longest gap within a week was 21.7 hours, and a fresh round lands at the Sunday 20:00 New York open. So `maxStaleness` is 26 hours.
- **Oracle lag.** The pools trade continuously, but the feed only moves after a 0.5% change, so a pool can sit up to 0.5% away from the oracle. Mints are sized for fills up to 0.6% above the oracle (`executionCostBps = 60`), and the unused budget is refunded. Fills must stay within 1.5% of the oracle; knock-out sales must stay within 4%.
- **Feed proxies.** `0x3197…f9f6A` and `0xa68C…486d` both read the same aggregator (`0x78BC…FBAc`). Chainlink has SVR enabled for Robinhood feeds. The engine uses the first proxy.
- **No sequencer uptime feed.** Chainlink publishes none for Robinhood Chain, so that check is off. If the sequencer stops, knock-outs wait until it is back, and the insurance fund covers gaps through a barrier.

## Runbook

1. **Rehearse.** `scripts/mainnet-rehearsal.sh` runs the exact deployment on a local fork of mainnet. Then it runs the rest of the flow: the owner accepts, seeds the vault and insurance, and closes deposits; a trade goes through the real pools (buy 3x, sell half, roll to 5x, sell); and the keeper lists the missing 10x and then idles. On 2026-12-19 the round trip cost 0.81 USDG on 100. The deployment took 20 transactions and 19M gas, about 0.0004 ETH.
2. **Deploy.** With a throwaway deployer holding about 0.003 ETH:
   ```bash
   OWNER_ADDRESS=0x... KEEPER_ADDRESS=0x... AGENT_ADDRESS=0x... CONFIRM=deploy scripts/mainnet-deploy.sh
   ```
   The script tops up the keeper (0.002 ETH) and the agent (0.0005 ETH). It writes `contracts/deployments/mainnet.json` and `mainnet-created.json`, then sends the deployer's leftover ETH to the owner.
3. **Owner.** Open the pilot app with the owner wallet and go to the Owner tab. Click **Accept all 5 contracts**. On the Earn tab, deposit USDG. Back on the Owner tab, add to insurance and close deposits. The checklist on the right shows what is left.
4. **Keeper.** Add the keeper's private key as the repository secret `MAINNET_KEEPER_KEY`. The **Mainnet keeper** workflow then runs every 5 minutes. GitHub can delay scheduled runs, so before the limits go up, also run the keeper on an always-on server:
   ```bash
   docker build -f keeper/Dockerfile -t knockout-keeper .
   docker run -d --restart unless-stopped -e KEEPER_PRIVATE_KEY=0x... knockout-keeper
   ```
   An Alchemy endpoint (`-e RPC_URL=...`) avoids the public RPC's rate limits.
5. **Verify.** Go to Actions, open **Verify mainnet contracts** and click Run workflow. The explorer blocks some networks, so verification runs from GitHub.
6. **Claude on mainnet.** Add the MCP server with `KNOCKOUT_NETWORK=mainnet` and the agent's `AGENT_PRIVATE_KEY`. The setup is the same as in [`TESTNET.md`](TESTNET.md). Then send USDG to the agent guard.

## Emergencies

| Problem | Action |
| --- | --- |
| Something looks wrong | Owner tab: **Pause trading**. This stops buys, sells and knock-outs until you resume. |
| A knock-out cannot fill inside the 4% band | `forceKnockOut(seriesId, minProceeds)` on the engine, as owner |
| The keeper key leaked | `setKeeper(newKeeper)` on the engine, then retire anything it listed |
| Too much money coming in | Owner tab: close deposits, or lower the caps |
| Keeper out of gas | send it ETH on Robinhood Chain (the Owner tab warns below 0.0005 ETH) |

## Before the limits go up

- An independent audit of the engine, vault, swap router and agent guard.
- Legal advice for the countries you serve. Stock Tokens carry Robinhood's restrictions, and in several countries knock-out products are regulated structured products. In Switzerland, for example, FinSA requires a key information document for private clients.
- Ownership on a Safe multisig, with a timelock on parameter changes.
- An always-on keeper with alerts, plus a second keeper as a backup.
- Geofencing and terms on the public app.

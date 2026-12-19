# Knockout on Robinhood Chain testnet

A public deployment anyone can use with a browser wallet, and that AI agents can trade through the MCP server.

- **App:** https://stasbokhan.github.io/knockout-protocol/
- **Network:** Robinhood Chain testnet, chain id 46630, RPC `https://rpc.testnet.chain.robinhood.com`, explorer https://explorer.testnet.chain.robinhood.com
- **Addresses:** [`contracts/deployments/testnet.json`](../contracts/deployments/testnet.json)

## What is real and what is a stand-in

Robinhood Chain testnet has no SPY token, no Uniswap v4 and no Chainlink feeds for stock tokens. Three pieces are therefore stand-ins:

| Real (production code) | Stand-in (testnet only) |
| --- | --- |
| `TurboEngine`, `LPVault`, `AgentGuard`, `AgentGuardFactory`, turbo tokens | `MockUSDG`: test USDG that anyone can mint, 10,000 at a time from the app |
| The SPY price: Chainlink's RHSPY/USD round on mainnet, relayed with its own timestamp | `MockStockToken`: a test SPY token |
| Knock-outs, rolls, the LP vault's accounting, the agent's limits | `MockSwapAdapter`: a test DEX that fills at the oracle price plus 10 bps |
| | `RelayPriceFeed`: holds the relayed mainnet round; the owner can scale it to demonstrate a move |

The market is open around the clock on testnet: outside the 24/5 session the last mainnet price stays in force (up to 4 days old).

## Try it

1. Add Robinhood Chain testnet to your wallet; the app offers to add it when you connect.
2. Get testnet ETH for gas: https://faucet.testnet.chain.robinhood.com
3. Open the app, connect, and press **Get 10,000 test USDG**.
4. Buy a turbo, watch it on the knock-out ladder, change its leverage, sell it. The Earn tab is the LP vault; the Agents tab shows the demo agent's account.

## Let Claude trade on testnet

The deployment includes a demo AgentGuard (250 USDG per trade, 600 per day, up to 10x). Point the MCP server at it:

```bash
claude mcp add knockout-testnet \
  --env DEPLOYMENT_FILE=$PWD/contracts/deployments/testnet.json \
  --env AGENT_PRIVATE_KEY=<the demo agent's testnet key> \
  -- node $PWD/mcp-server/dist/index.js
```

The RPC defaults to the public testnet endpoint for chain 46630. To give your own agent its own account, create a guard with `AgentGuardFactory.createGuard(engine)`, allow SPY, set a policy for the agent's address and send it test USDG; then set `GUARD_ADDRESS` instead of using the demo guard.

## Operations

**Keeper.** `.github/workflows/testnet-keeper.yml` runs every 5 minutes on GitHub Actions. Each pass relays the latest mainnet round, knocks out every series whose barrier was touched, and keeps 3x/5x/10x/15x listed near the price (a series that drifted onto a level that is already covered stops taking new buyers; its holders can still sell or roll out). It needs the repository secret `TESTNET_KEEPER_KEY`: the testnet key that owns the engine and may relay prices. GitHub stops scheduled workflows after 60 days without commits; any commit, or running the workflow by hand, starts it again.

**Deploying a new instance.** With a funded testnet key:

```bash
TESTNET_DEPLOYER_PK=0x... TESTNET_AGENT_ADDRESS=0x... VERIFY=1 scripts/testnet-deploy.sh
scripts/publish-pages.sh      # rebuilds the app with the new addresses and pushes it to gh-pages
```

Without a local setup, run the **Testnet deploy** workflow from the Actions tab (it uses the `TESTNET_KEEPER_KEY` secret and the `TESTNET_AGENT_ADDRESS` variable) and then publish the app.

`scripts/testnet-rehearsal.sh` runs the same deploy and keeper passes against a local node with chain id 46630.

**Demonstrating a move.** The feed's owner can scale the relayed price, for example a 6% drop:

```bash
cast send <oracle> "setFactor(address,uint256)" <spy> 940000000000000000 --private-key $TESTNET_DEPLOYER_PK \
  --rpc-url https://rpc.testnet.chain.robinhood.com
```

The next keeper pass knocks out the touched series and lists replacements. `setFactor(spy, 1e18)` goes back to the mainnet price.

## Keys

The deployer, keeper and demo agent keys are testnet-only. They hold test tokens with no value and must never be used on mainnet.

# Demo: Claude trades SPY turbos on a Robinhood Chain mainnet fork

A two-minute video in which Claude opens, manages and closes leveraged SPY positions through the Knockout MCP server, while an on-chain AgentGuard enforces its limits.

## What is real and what is simulated

| Real | Simulated |
| --- | --- |
| The SPY Stock Token, USDG, the Uniswap v4 SPY/USDG pool and its liquidity, the Chainlink RHSPY/USD price | The chain itself: a local Anvil fork of mainnet. Nothing touches the real network |
| The protocol contracts (engine, LP vault, guard, adapters), unchanged | Market moves: `scripts/market.sh` scales the Chainlink price and trades the real pool to the same level |
| Every turbo is backed by SPY bought on that pool | Balances: USDG and SPY are written into the fork, and the keys are Anvil's public dev keys |

Say this in the video or the post: **mainnet fork, simulated market moves, unaudited code.**

## Setup

Requires Foundry and Node 20+, after `./setup.sh`.

**Terminal 1: start the fork.** It deploys everything and keeps running.

```bash
scripts/fork-demo.sh
```

It prints a `claude mcp add knockout-fork ...` command. Run that once for Claude Code, or put the same values into Claude Desktop's `claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "knockout-fork": {
      "command": "node",
      "args": ["/absolute/path/to/knockout-protocol/mcp-server/dist/index.js"],
      "env": {
        "DEPLOYMENT_FILE": "/absolute/path/to/knockout-protocol/contracts/deployments/fork.json",
        "RPC_URL": "http://127.0.0.1:8545",
        "AGENT_PRIVATE_KEY": "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"
      }
    }
  }
}
```

**Terminal 2: move the market** during the recording:

```bash
scripts/market.sh up 3      # SPY +3%
scripts/market.sh down 6    # SPY -6%, then a keeper knocks out touched series
scripts/market.sh reset     # back to the Chainlink price
scripts/market.sh price     # oracle and pool price
```

**Before recording**, run `scripts/fork-rehearsal.sh` once. It plays this exact storyline with a real MCP client and should report 12 passed. It stops its own fork, so start `scripts/fork-demo.sh` again for the take. Use a fresh fork for every take: stop it with Ctrl+C and start it again.

A good layout: Claude on the left, terminal 2 on the right.

## Storyline

The numbers below come from a rehearsal with SPY at $728.86. Yours will follow the live Chainlink price of the fork block.

**1. The rules.** Ask: *"What are you allowed to do with my money?"*
Claude calls `get_limits`: 500 of 500 USDG left today, at most 250 per trade, leverage up to 10x. These limits live in a contract; the agent cannot change them.

**2. The menu.** Ask: *"Show me the SPY turbos."*
`list_turbos`: 3x, 5x, 10x and 15x. Three are tradable for this agent; the 15x is not.

**3. Quote and risk.** Ask: *"Quote 200 USDG of the 10x and explain the risk."*
`quote_turbo` and `explain_risk`: 2.47 turbos, knock-out if SPY falls 5.5% to $688.77, maximum loss 200 USDG, and every 1% move in SPY moves the position about 10%.

**4. Open.** Ask: *"Buy it."*
`open_turbo`: it costs 188.51 USDG, and the unused budget comes back. Real SPY was bought on Uniswap and sits in the engine, one token per turbo.

**5. Guardrails.** Ask: *"Put 50 USDG into the 15x."*
Blocked by the guard: leverage is above the agent's maximum. Then: *"Then 300 USDG into the 3x."* Blocked: above the per-trade limit.

**6. The market rises.** Terminal 2: `scripts/market.sh up 3`. Ask: *"How are my positions?"*
`get_positions`: worth 213.82 USDG, a profit of about 25 at the exit quote. Ask: *"Take the profit."*
`close_turbo`: 225.79 USDG back, +37 on 188.51 (+20%) from a 3% move.

**7. The crash.** Terminal 2, off camera: `scripts/market.sh reset`. Ask: *"Open 250 USDG of the 10x again."* It costs 235.70.
Terminal 2: `scripts/market.sh down 6`. The keeper prints `knocked out series 2`. Ask: *"What happened to my position?"*
`get_positions`: knocked out, worth 63.03 USDG. Ask: *"Close it."*
`close_turbo`: 63.03 back. A 6% drop on 10x cost 172.67, and the loss could never exceed what was paid: no liquidation spiral, no margin call.

**8. The daily limit.** Ask: *"One more: 100 USDG of the 3x."*
Blocked: only 75.79 USDG of today's limit is left.

Closing line: *"The agent never had the keys to the money. Every limit was enforced by a smart contract, on real Robinhood Chain liquidity."*

## Caption draft

> Gave Claude a leveraged SPY account on Robinhood Chain, with limits enforced by a smart contract instead of a prompt.
> Real SPY token, real Uniswap v4 liquidity, real Chainlink price, on a mainnet fork with simulated market moves.
> It took profit at +20%, got knocked out on a 6% crash and lost no more than it paid, then hit its daily limit.
> Unaudited, not live yet.

## Troubleshooting

- **"Port 8545 is already in use"**: an old fork is still running. Run `pkill -f 'anvil --fork-url'` and start again.
- **Claude does not see the tools**: restart Claude after adding the server. In Claude Code, `/mcp` shows connected servers.
- **"oracle price is stale"**: the fork is more than 7 days past the last Chainlink update. Start a fresh fork.
- **Other RPC**: `RH_RPC_URL=<your endpoint> scripts/fork-demo.sh`. The public endpoint is rate limited.

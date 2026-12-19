# Knockout Protocol

**An agent layer for turbo certificates on Robinhood Chain: AI agents trade with limits that a smart contract enforces, not a prompt.**

A turbo is a leveraged position packaged as a token. It has a knock-out barrier known in advance, no margin calls and no funding payments, and it can never be worth less than zero. So the price paid is the maximum loss. That makes it a natural instrument for AI agents, which are often bad at managing risk.

This repo is part 3 of the turbo protocol, the AI layer:

| Part | What | Status |
| --- | --- | --- |
| `contracts/src/AgentGuard.sol` | Ring-fenced account. The owner funds it and authorizes agent keys with hard limits | done, tested |
| `mcp-server/` | MCP server: Claude, ChatGPT, Cursor or any MCP client can quote, open and close turbos through the guard | done, tested |
| `contracts/src/interfaces/ITurboEngine.sol` | Interface the turbo core must implement | done |
| `contracts/src/mocks/MockTurboEngine.sol` | Reference payoff for local testing (no LP vault, no stock-token backing) | mock |
| Turbo core: LP vault, Chainlink feeds, stock-token backing | The real engine | next |

## How the guard keeps an agent safe

The owner sets a policy per agent key:

| Field | Meaning |
| --- | --- |
| `maxPerTrade` | max USDG for one open |
| `dailyLimit` | max USDG opened per UTC day. Closing does not give the limit back |
| `maxLeverageBps` | max effective leverage at entry (`50000` = 5x) |
| `canClose` | whether the agent may close positions |
| `expiresAt` | the key stops working at this time |

Plus an allowlist of underlyings, a kill switch (`setPaused`), `revokeAgent`, and `ownerClose`.

Invariants, covered by tests:

- An agent key can only call `openTurbo` and `closeTurbo` on one immutable engine. It can never move USDG or turbos out of the guard. Only the owner can withdraw.
- Since a turbo is worth at least zero, **the most an agent can lose in a day is the daily limit** (plus fees), whatever the model decides. A fuzz test checks this across random trade sequences and price crashes.
- Limits hold even if someone bypasses the MCP server and signs raw transactions with the agent key. The end-to-end test checks this too.

## MCP tools

| Tool | What it does |
| --- | --- |
| `get_limits` | Limits the guard enforces, what is left today, allowed underlyings, expiry, pause state |
| `list_turbos` | Series with leverage, knock-out barrier, distance to it, price, and whether this agent may trade it |
| `quote_turbo` | Turbos for a USDG amount, fee, knock-out level, max loss, daily financing cost, the guard's verdict |
| `explain_risk` | Scenario table from −20% to +20%, including knock-out, for an open or hypothetical position |
| `open_turbo` | Buys a turbo through the guard (checks the guard first, simulates, then sends) |
| `get_positions` | Positions with value, cost, P&L, leverage, distance to knock-out |
| `close_turbo` | Sells all or part of a position, also collects the residual after a knock-out |

Blocked actions come back as one clear sentence, for example `Blocked by the guard: leverage is above the agent's maximum.`

## Quick start

Requires [Foundry](https://book.getfoundry.sh/getting-started/installation) and Node 20+.

```bash
./setup.sh                    # installs Solidity deps and npm packages, builds both parts
cd contracts && forge test    # 34 tests incl. fuzzing
cd .. && ./scripts/e2e.sh     # Anvil + deploy + a real MCP client calling every tool (13 tests)
```

## Try it with Claude on a local chain

```bash
anvil                                                          # terminal 1
cd contracts && forge script script/DeployLocal.s.sol --rpc-url local --broadcast
```

This deploys mock USDG, SPY ($600) and NVDA ($180), five turbo series (3x, 5x, 10x long and a 3x short), and a guard funded with 1,000 USDG. Its agent (Anvil account #1) may trade up to 50 USDG per trade and 100 USDG per day, at 5x leverage at most. Addresses are written to `contracts/deployments/local.json`.

Claude Code:

```bash
claude mcp add knockout \
  --env DEPLOYMENT_FILE=$PWD/contracts/deployments/local.json \
  --env AGENT_PRIVATE_KEY=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d \
  -- node $PWD/mcp-server/dist/index.js
```

Claude Desktop (`claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "knockout": {
      "command": "node",
      "args": ["/absolute/path/to/knockout-protocol/mcp-server/dist/index.js"],
      "env": {
        "RPC_URL": "http://127.0.0.1:8545",
        "CHAIN_ID": "31337",
        "ENGINE_ADDRESS": "0x...",
        "GUARD_ADDRESS": "0x...",
        "AGENT_PRIVATE_KEY": "0x..."
      }
    }
  }
}
```

Then ask: *"What are my limits? Quote 25 USDG of the SPY 3x turbo and explain the risk."*

The private key above is Anvil's public dev key. Never use it on a real network.

## Configuration

| Variable | Meaning |
| --- | --- |
| `RPC_URL` | JSON-RPC endpoint (default `http://127.0.0.1:8545`) |
| `CHAIN_ID` | `4663` Robinhood Chain, `46630` testnet, `31337` Anvil (default) |
| `ENGINE_ADDRESS` / `GUARD_ADDRESS` | turbo engine and the agent's guard |
| `AGENT_PRIVATE_KEY` | the agent's key. Omit it for read-only mode |
| `AGENT_ADDRESS` | agent address in read-only mode |
| `DEPLOYMENT_FILE` | JSON with `engine`, `guard`, `chainId` (overridden by the variables above) |

The server does not read `.env` by itself: use `node --env-file=.env dist/index.js` (see `mcp-server/.env.example`).

## Plugging in the real turbo core

The agent layer only talks to `ITurboEngine`. When the real engine (LP vault, Chainlink price feeds, stock-token backing) implements that interface with the same behaviour as `MockTurboEngine`, point `ENGINE_ADDRESS` at it and create guards with `AgentGuardFactory.createGuard(engine)`. Nothing in the guard or the MCP server changes.

## Testnet demo

`DeployLocal.s.sol` also works on Robinhood Chain testnet (chain id 46630) for a demo with mock tokens. Take the RPC URL from [docs.robinhood.com/chain/connecting](https://docs.robinhood.com/chain/connecting):

```bash
DEPLOYER_PK=0x... AGENT_ADDRESS=0x... forge script script/DeployLocal.s.sol --rpc-url <testnet RPC> --broadcast
```

The agent key needs a little testnet ETH for gas. Do not put mocks on mainnet.

## Security notes

- **Unaudited.** Do not use with real money before the core is built and both parts are audited.
- The agent key is a hot key. Keep only gas ETH on it. All value sits in the guard, behind its limits.
- Keep the owner key separate, ideally on a hardware wallet. `renounceOwnership` is disabled so funds cannot be locked by accident.
- The daily limit resets at 00:00 UTC, so in the minutes around midnight an agent can use two days' limits back to back.
- Stock Tokens are not available to US persons and are restricted in some other countries (including Canada, the UK and Switzerland). A public front end needs geofencing.

## Next steps

1. Turbo core: LP vault in USDG, Chainlink feeds, real stock-token backing, knock-out keeper.
2. x402 endpoints for paid signals (for example knock-out probability) in USDG.
3. ERC-8004 identity so agents can build a public track record.

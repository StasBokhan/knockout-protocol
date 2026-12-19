#!/usr/bin/env bash
# FORK DEMO: runs the real protocol on a local fork of Robinhood Chain mainnet, with the real SPY token, USDG,
# the three Uniswap v4 SPY/USDG pools and the Chainlink RHSPY/USD feed. Nothing is sent to the real chain: the fork
# lives in a local Anvil node and is gone when this script stops.
#
#   scripts/fork-demo.sh              start the fork, deploy, print how to connect Claude, keep running
#   DETACH=1 scripts/fork-demo.sh     same, but return and leave Anvil running in the background
#
# Environment: RH_RPC_URL (default https://rpc.mainnet.chain.robinhood.com), PORT (default 8545).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8545}"
RPC="http://127.0.0.1:${PORT}"
FORK_URL="${RH_RPC_URL:-https://rpc.mainnet.chain.robinhood.com}"
DEPLOYMENT="$ROOT/contracts/deployments/fork.json"
# Anvil's public dev accounts: #0 deploys and moves the market, #1 is the agent, #2 is the dApp's demo trader.
# Local use only.
DEPLOYER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
TRADER=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
AGENT_PK=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d
USDG=0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168
SPY=0x117cc2133c37B721F49dE2A7a74833232B3B4C0C

if (echo >"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
  echo "Port $PORT is already in use (an old fork?). Stop it, e.g. pkill -f 'anvil --fork-url', or set PORT=..." >&2
  exit 1
fi

echo "==> forking Robinhood Chain mainnet ($FORK_URL)"
ANVIL_LOG="${TMPDIR:-/tmp}/knockout-fork-anvil.log"
# Short upstream timeout with retries: a stalled request to the RPC is retried instead of blocking the fork.
anvil --fork-url "$FORK_URL" --port "$PORT" --timeout 10000 --retries 10 > "$ANVIL_LOG" 2>&1 &
ANVIL_PID=$!
trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT
for i in $(seq 1 120); do
  timeout 5 cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break
  kill -0 "$ANVIL_PID" 2>/dev/null || { echo "Anvil exited, see $ANVIL_LOG" >&2; exit 1; }
  [ "$i" = 120 ] && { echo "The fork did not come up, see $ANVIL_LOG" >&2; exit 1; }
  sleep 0.25
done
echo "    fork block $(cast block-number --rpc-url "$RPC"), chain id $(cast chain-id --rpc-url "$RPC")"

cd "$ROOT/contracts"
fund() { # token holder amount
  forge script script/demo/FundForkAccount.s.sol --rpc-url "$RPC" --no-storage-caching \
    --sig "run(address,address,uint256)" "$1" "$2" "$3" --silent
}
echo "==> funding the deployer (5M USDG, 3,000 SPY) and the demo trader (10,000 USDG) on the fork"
fund "$USDG" "$DEPLOYER" 5000000000000
fund "$SPY" "$DEPLOYER" 3000000000000000000000
fund "$USDG" "$TRADER" 10000000000
cast rpc evm_mine --rpc-url "$RPC" >/dev/null # new block number, so no cached pre-funding state is reused
[ "$(cast call "$USDG" "balanceOf(address)(uint256)" "$DEPLOYER" --rpc-url "$RPC" | awk '{print $1}')" = "5000000000000" ] ||
  { echo "Funding failed: the deployer has no USDG on the fork." >&2; exit 1; }

echo "==> deploying vault, engine, guard and the demo market"
# --no-storage-caching: forge caches fork state per chain id and block, and this fork shares mainnet's chain id
forge script script/demo/DeployFork.s.sol --rpc-url "$RPC" --broadcast --no-storage-caching --silent

mkdir -p "$ROOT/app/public" && cp "$DEPLOYMENT" "$ROOT/app/public/deployment.json"
MARKET=$(node -p "require('$DEPLOYMENT').market")
PRICE=$(cast to-unit "$(cast call "$MARKET" "getPrice(address)(uint256,uint256)" "$SPY" --rpc-url "$RPC" | head -1 | awk '{print $1}')" ether | awk '{printf "%.2f", $1}')

cat <<EOF

Ready. SPY oracle price: \$${PRICE}. Series: SPY 3x, 5x, 10x, 15x.
The agent's guard holds 1,000 USDG: max 250 USDG per trade, 600 per day, leverage up to 10x.

Connect Claude Code:
  claude mcp add knockout-fork \\
    --env DEPLOYMENT_FILE=$DEPLOYMENT \\
    --env RPC_URL=$RPC \\
    --env AGENT_PRIVATE_KEY=$AGENT_PK \\
    -- node $ROOT/mcp-server/dist/index.js

Open the dApp (the demo trader holds 10,000 USDG):
  cd app && npm run dev        then http://127.0.0.1:5173

Move the market from another terminal (oracle and Uniswap pools move together, then a keeper pass runs):
  scripts/market.sh up 3      scripts/market.sh down 6      scripts/market.sh reset      scripts/market.sh price

The recording script is in demo/DEMO.md.
EOF

if [ "${DETACH:-0}" = "1" ]; then
  trap - EXIT
  echo "Anvil keeps running in the background (pid $ANVIL_PID, log $ANVIL_LOG)."
  exit 0
fi
echo "The fork is running. Press Ctrl+C to stop it."
wait "$ANVIL_PID"

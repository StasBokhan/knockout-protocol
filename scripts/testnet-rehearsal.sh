#!/usr/bin/env bash
# Rehearses the testnet deployment on a local node with chain id 46630: deploys with scripts/testnet-deploy.sh,
# then runs the keeper the way the scheduled GitHub workflow does (relay the mainnet SPY price, knock out,
# keep the ladder) and checks a knock-out and a relist after a demo price move.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8547}"
RPC="http://127.0.0.1:${PORT}"
OUT="$ROOT/contracts/deployments/testnet-rehearsal.json" # forge may only write under contracts/deployments
# Anvil's public dev keys (#0 deployer and keeper, #1 agent). Local use only.
PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
AGENT=0x70997970C51812dc3A010C7d01b50e0d17dc79C8
FEED=0x319724394D3A0e3669269846abE664Cd621f9f6A

if (echo >"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
  echo "Port $PORT is in use; set PORT=..." >&2
  exit 1
fi
anvil --port "$PORT" --chain-id 46630 --silent &
ANVIL_PID=$!
trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 0.2; done

TESTNET_RPC_URL="$RPC" TESTNET_DEPLOYER_PK="$PK" TESTNET_AGENT_ADDRESS="$AGENT" DEPLOYMENT_OUT="$OUT" \
  "$ROOT/scripts/testnet-deploy.sh" | grep -vE "^\s*$"

keeper() {
  (cd "$ROOT/keeper" && RPC_URL="$RPC" DEPLOYMENT_FILE="$OUT" KEEPER_PRIVATE_KEY="$PK" LADDER=true \
    RELAY_SOURCE_FEED="$FEED" node dist/index.js --once)
}

echo "==> keeper pass 1: relays the mainnet round (already there from the deploy), ladder complete"
keeper

ORACLE=$(node -p "require('$OUT').oracle")
SPY=$(node -p "require('$OUT').spy")
ENGINE=$(node -p "require('$OUT').engine")
echo "==> demo move: SPY -6% on the relay feed"
cast send --private-key "$PK" --rpc-url "$RPC" "$ORACLE" "setFactor(address,uint256)" "$SPY" 940000000000000000 >/dev/null
echo "==> keeper pass 2: knocks out the touched series and lists replacements"
out=$(keeper)
echo "$out"
echo "$out" | grep -q "knocked out series 2" || { echo "expected series 2 (10x) to be knocked out" >&2; exit 1; }
echo "$out" | grep -q "knocked out series 3" || { echo "expected series 3 (15x) to be knocked out" >&2; exit 1; }
echo "$out" | grep -q "listed series" || { echo "expected the ladder to list replacements" >&2; exit 1; }
echo "==> keeper pass 3: nothing left to do"
keeper | grep -q "nothing to do" || { echo "expected an idle pass" >&2; exit 1; }
echo "live series: $(cast call "$ENGINE" "liveSeries()(uint256[])" --rpc-url "$RPC")"
echo "Testnet rehearsal passed."

#!/usr/bin/env bash
# Starts a local Anvil node, deploys the demo world (LP vault + TurboEngine on mocks), then tests the keeper
# against it: knock-outs, permissionless execution, and relisting as the issuer.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8546}"
RPC="http://127.0.0.1:${PORT}"

anvil --port "$PORT" --silent &
ANVIL_PID=$!
trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do
  cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break
  sleep 0.2
done

echo "==> deploying demo contracts"
(cd "$ROOT/contracts" && forge script script/DeployLocal.s.sol --rpc-url "$RPC" --broadcast --silent)

echo "==> running keeper end-to-end tests"
(cd "$ROOT/keeper" && RPC_URL="$RPC" DEPLOYMENT_FILE="$ROOT/contracts/deployments/local.json" npm run --silent test:e2e)

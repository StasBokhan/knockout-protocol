#!/usr/bin/env bash
# Builds the dApp for Robinhood Chain testnet into app/dist-testnet: static files that work under any path
# (GitHub Pages serves them under /knockout-protocol/), with the testnet addresses as deployment.json.
#   DEPLOYMENT_FILE  default contracts/deployments/testnet.json
#   VITE_RPC_URL     default https://rpc.testnet.chain.robinhood.com
set -euo pipefail
APP="$(cd "$(dirname "$0")/.." && pwd)"
DEPLOYMENT_FILE="${DEPLOYMENT_FILE:-$APP/../contracts/deployments/testnet.json}"
RPC="${VITE_RPC_URL:-https://rpc.testnet.chain.robinhood.com}"
[ -f "$DEPLOYMENT_FILE" ] || { echo "No testnet deployment at $DEPLOYMENT_FILE. Run scripts/testnet-deploy.sh first." >&2; exit 1; }
cd "$APP"
npx tsc --noEmit -p .
VITE_RPC_URL="$RPC" npx vite build --outDir dist-testnet --emptyOutDir
cp "$DEPLOYMENT_FILE" dist-testnet/deployment.json
touch dist-testnet/.nojekyll # serve files as they are, without Jekyll
echo "built app/dist-testnet for $(node -p "require('./dist-testnet/deployment.json').engine") on $RPC"

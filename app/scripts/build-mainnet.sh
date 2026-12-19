#!/usr/bin/env bash
# Builds the dApp for Robinhood Chain mainnet into app/dist-mainnet: static files that work under any path,
# with the mainnet addresses as deployment.json.
#   DEPLOYMENT_FILE  default contracts/deployments/mainnet.json
#   VITE_RPC_URL     default https://rpc.mainnet.chain.robinhood.com
#   OUT_DIR          default dist-mainnet (relative to app/)
set -euo pipefail
APP="$(cd "$(dirname "$0")/.." && pwd)"
DEPLOYMENT_FILE="${DEPLOYMENT_FILE:-$APP/../contracts/deployments/mainnet.json}"
RPC="${VITE_RPC_URL:-https://rpc.mainnet.chain.robinhood.com}"
OUT="${OUT_DIR:-dist-mainnet}"
[ -f "$DEPLOYMENT_FILE" ] || { echo "No mainnet deployment at $DEPLOYMENT_FILE. Run scripts/mainnet-deploy.sh first." >&2; exit 1; }
cd "$APP"
npx tsc --noEmit -p .
VITE_RPC_URL="$RPC" npx vite build --outDir "$OUT" --emptyOutDir
cp "$DEPLOYMENT_FILE" "$OUT/deployment.json"
touch "$OUT/.nojekyll"
echo "built app/$OUT for $(node -p "require('./$OUT/deployment.json').engine") on $RPC"

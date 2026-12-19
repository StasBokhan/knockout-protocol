#!/usr/bin/env bash
# Installs dependencies and builds the contracts, the MCP server, the keeper and the dApp.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"

echo "==> Solidity dependencies"
cd "$ROOT/contracts"
[ -d lib/forge-std ] || forge install foundry-rs/forge-std@v1.18.0 --no-git
[ -d lib/openzeppelin-contracts ] || forge install OpenZeppelin/openzeppelin-contracts@v5.1.0 --no-git
forge build

echo "==> MCP server"
cd "$ROOT/mcp-server"
npm install
npm run abis
npm run build

echo "==> Keeper"
cd "$ROOT/keeper"
npm install
npm run abis
npm run build

echo "==> dApp"
cd "$ROOT/app"
npm install
npm run abis

echo "Done. Next: 'cd contracts && forge test', './scripts/e2e.sh', or 'scripts/fork-demo.sh' for the full demo."

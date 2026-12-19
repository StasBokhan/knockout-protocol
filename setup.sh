#!/usr/bin/env bash
# Installs dependencies and builds both parts.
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

echo "Done. Next: 'cd contracts && forge test' and './scripts/e2e.sh'."

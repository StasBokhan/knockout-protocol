#!/usr/bin/env bash
# Rehearses the demo video end to end: starts a fresh fork of Robinhood Chain mainnet, deploys, and lets a real
# MCP client play the storyline from demo/DEMO.md (test/fork-demo.test.ts). Stops the fork afterwards.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8545}"

DETACH=1 PORT="$PORT" "$ROOT/scripts/fork-demo.sh" >/dev/null
trap 'pkill -f "anvil --fork-url .* --port $PORT" 2>/dev/null || true' EXIT

echo "==> rehearsing the storyline with a real MCP client"
(cd "$ROOT/mcp-server" && RPC_URL="http://127.0.0.1:${PORT}" FORK_DEMO=1 npx vitest run test/fork-demo.test.ts)

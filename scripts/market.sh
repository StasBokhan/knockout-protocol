#!/usr/bin/env bash
# FORK DEMO: moves SPY on the local fork started by scripts/fork-demo.sh. The demo oracle and the three real
# Uniswap v4 SPY/USDG pools move to the same price, then a keeper pass knocks out every series whose barrier was
# touched and lists fresh series at the new price where a leverage level (3x, 5x, 10x, 15x) went missing.
#
#   scripts/market.sh up 3       SPY +3%
#   scripts/market.sh down 6     SPY -6%
#   scripts/market.sh reset      back to the real Chainlink price
#   scripts/market.sh price      show the oracle and pool prices
#
# Set NO_KEEPER=1 to skip the keeper pass (then the knock-out happens when someone redeems).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RPC="${RPC_URL:-http://127.0.0.1:8545}"
DEPLOYMENT="$ROOT/contracts/deployments/fork.json"
OWNER_PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 # Anvil dev key, local only

[ -f "$DEPLOYMENT" ] || { echo "No fork deployment found. Run scripts/fork-demo.sh first." >&2; exit 1; }
MARKET=$(node -p "require('$DEPLOYMENT').market")
ENGINE=$(node -p "require('$DEPLOYMENT').engine")
SPY=$(node -p "require('$DEPLOYMENT').spy")

usd() { cast to-unit "$(echo "$1" | awk '{print $1}')" ether | awk '{printf "%.2f", $1}'; }
show() {
  local oracle pools list=""
  oracle=$(cast call "$MARKET" "getPrice(address)(uint256,uint256)" "$SPY" --rpc-url "$RPC" | head -1)
  pools=$(cast call "$MARKET" "poolPrices()(uint256[])" --rpc-url "$RPC" | grep -oE '[0-9]{12,}')
  for p in $pools; do list="$list \$$(usd "$p")"; done
  echo "SPY oracle \$$(usd "$oracle") | Uniswap pools (0.35%, 0.0625%, 0.0125%):$list"
}
# Options go first: arguments after "--" (needed for negative moves) are all positional.
send() { cast send --private-key "$OWNER_PK" --rpc-url "$RPC" "$MARKET" "$@" >/dev/null; }

case "${1:-price}" in
  up | down)
    pct="${2:?give a percentage, e.g. scripts/market.sh down 6}"
    bps=$(awk -v p="$pct" 'BEGIN { printf "%d", p * 100 }')
    [ "$1" = "down" ] && bps="-$bps"
    send "move(int256)" -- "$bps"
    echo "Moved SPY by ${bps} bps."
    ;;
  reset)
    send "reset()"
    echo "Back to the Chainlink price."
    ;;
  price) ;;
  *)
    echo "usage: scripts/market.sh up <pct> | down <pct> | reset | price" >&2
    exit 1
    ;;
esac
show

if [ "${1:-price}" != "price" ] && [ "${NO_KEEPER:-0}" != "1" ]; then
  (cd "$ROOT/contracts" && forge script script/demo/Keeper.s.sol --rpc-url "$RPC" --broadcast --no-storage-caching \
    --sig "run(address)" "$ENGINE" 2>/dev/null | grep -E "knocked out|listed new" || echo "Keeper: no barrier touched.")
fi

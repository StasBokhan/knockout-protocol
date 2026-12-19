#!/usr/bin/env bash
# Rehearses the mainnet deployment on a local Anvil fork of Robinhood Chain mainnet. Nothing is sent to the real chain.
#
# Runs the same DeployMainnet script with the same parameters, then everything that happens after it on mainnet:
#   1. the owner accepts ownership of all five contracts and the deployer is left with no rights,
#   2. the owner seeds the LP vault and the insurance fund, and closes deposits,
#   3. a trade through the real Uniswap v4 pools: buy 3x, sell half, roll the rest to 5x, sell,
#   4. keeper passes with the keeper key: it lists the missing 10x level, then has nothing to do,
#   5. the gas the deployment used, priced at today's mainnet gas price.
#
# Weekend forks carry Friday's price and a closed market, so the rehearsal opens the market and relaxes staleness
# for step 3 only, then restores the mainnet settings.
#
# Environment: RH_RPC_URL (default https://rpc.mainnet.chain.robinhood.com), PORT (default 8548), KEEP=1 to leave
# the fork running afterwards.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8548}"
RPC="http://127.0.0.1:${PORT}"
FORK_URL="${RH_RPC_URL:-https://rpc.mainnet.chain.robinhood.com}"
OUT="$ROOT/contracts/deployments/mainnet-rehearsal.json"
# Anvil's public dev accounts, local use only: #0 deploys, #1 is the agent, #3 the owner, #4 the keeper.
DEPLOYER_PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
DEPLOYER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
AGENT=0x70997970C51812dc3A010C7d01b50e0d17dc79C8
OWNER_PK=0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6
OWNER=0x90F79bf6EB2c4f870365E785982E1f101E93b906
KEEPER_PK=0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a
KEEPER=0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65
USDG=0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168
SPY=0x117cc2133c37B721F49dE2A7a74833232B3B4C0C
BIG=115792089237316195423570985008687907853269984665640564039457584007913129639935

if (echo >"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
  echo "Port $PORT is already in use. Stop the old node or set PORT=..." >&2
  exit 1
fi

MAINNET_GAS_PRICE=$(cast gas-price --rpc-url "$FORK_URL")
echo "==> forking Robinhood Chain mainnet ($FORK_URL)"
ANVIL_LOG="${TMPDIR:-/tmp}/knockout-mainnet-rehearsal.log"
anvil --fork-url "$FORK_URL" --port "$PORT" --timeout 10000 --retries 10 >"$ANVIL_LOG" 2>&1 &
ANVIL_PID=$!
[ "${KEEP:-}" = 1 ] || trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT
for i in $(seq 1 120); do
  timeout 5 cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break
  kill -0 "$ANVIL_PID" 2>/dev/null || { echo "Anvil exited, see $ANVIL_LOG" >&2; exit 1; }
  [ "$i" = 120 ] && { echo "The fork did not come up, see $ANVIL_LOG" >&2; exit 1; }
  sleep 0.25
done
echo "    fork block $(cast block-number --rpc-url "$RPC"), chain id $(cast chain-id --rpc-url "$RPC")"

num() { awk '{print $1}'; }
call() { cast call "$@" --rpc-url "$RPC" | num; }
send() { # pk to sig args...
  local pk=$1; shift
  cast send "$@" --private-key "$pk" --rpc-url "$RPC" --json >/dev/null
}
usd() { python3 -c "print(f'{int(\"$1\")/1e6:,.2f}')"; }
check() { [ "$1" = "$2" ] || { echo "FAILED: $3 (got $1, want $2)" >&2; exit 1; }; }

cd "$ROOT/contracts"
echo "==> deploying exactly as on mainnet (levels 3x and 5x; the keeper must list 10x itself)"
MAINNET_DEPLOYER_PK=$DEPLOYER_PK OWNER_ADDRESS=$OWNER KEEPER_ADDRESS=$KEEPER AGENT_ADDRESS=$AGENT \
  LEVELS=3,5 DEPLOYMENT_OUT=./deployments/mainnet-rehearsal.json \
  forge script script/mainnet/DeployMainnet.s.sol --rpc-url "$RPC" --broadcast --slow --no-storage-caching --silent
j() { node -p "require('$OUT').$1"; }
ENGINE=$(j engine); VAULT=$(j vault); ORACLE=$(j oracle); ADAPTER=$(j swapAdapter); GUARD=$(j guard)

BROADCAST="$ROOT/contracts/broadcast/DeployMainnet.s.sol/4663/run-latest.json"
GAS=$(node -e "const r=require('$BROADCAST');let g=0n;for(const x of r.receipts)g+=BigInt(x.gasUsed);console.log(g.toString())")
TXS=$(node -p "require('$BROADCAST').receipts.length")

echo "==> 1. ownership: pending until the owner accepts"
for c in $ORACLE $ADAPTER $VAULT $ENGINE $GUARD; do
  check "$(cast call "$c" "pendingOwner()(address)" --rpc-url "$RPC")" "$OWNER" "pending owner of $c"
  send "$OWNER_PK" "$c" "acceptOwnership()"
  check "$(cast call "$c" "owner()(address)" --rpc-url "$RPC")" "$OWNER" "owner of $c"
done
check "$(cast call "$ENGINE" "keeper()(address)" --rpc-url "$RPC")" "$KEEPER" "engine keeper"
if cast send "$ENGINE" "setKeeper(address)" "$DEPLOYER" --private-key "$DEPLOYER_PK" --rpc-url "$RPC" >/dev/null 2>&1; then
  echo "FAILED: the deployer still has rights" >&2; exit 1
fi
echo "    owner accepted all five; the deployer can no longer change anything"
python3 -c "import sys; sys.exit(0 if int('$(cast balance "$KEEPER" --rpc-url "$RPC")') >= 2*10**15 else 1)" ||
  { echo "FAILED: keeper has no gas" >&2; exit 1; }

echo "==> 2. owner seeds the vault (1,500 USDG) and insurance (100 USDG), then closes deposits"
forge script script/demo/FundForkAccount.s.sol --rpc-url "$RPC" --no-storage-caching \
  --sig "run(address,address,uint256)" "$USDG" "$OWNER" 5000000000 --silent
cast rpc evm_mine --rpc-url "$RPC" >/dev/null
send "$OWNER_PK" "$USDG" "approve(address,uint256)" "$VAULT" "$BIG"
send "$OWNER_PK" "$VAULT" "deposit(uint256,address)" 1500000000 "$OWNER"
send "$OWNER_PK" "$USDG" "approve(address,uint256)" "$ENGINE" "$BIG"
send "$OWNER_PK" "$ENGINE" "fundInsurance(uint256)" 100000000
check "$(call "$VAULT" "maxDeposit(address)(uint256)" "$AGENT")" 500000000 "room under the 2,000 cap"
send "$OWNER_PK" "$VAULT" "setDepositsPaused(bool)" true
check "$(call "$VAULT" "maxDeposit(address)(uint256)" "$AGENT")" 0 "deposits closed"
echo "    vault $(usd "$(call "$VAULT" "totalAssets()(uint256)")") USDG, insurance $(usd "$(call "$ENGINE" "insuranceFund()(uint256)")") USDG, deposits closed"

echo "==> 3. trade through the real pools (rehearsal only: market opened, staleness relaxed)"
MARKET=$(cast call "$ENGINE" "marketOf(address)((bool,bool,uint32,uint16,uint16,uint16,uint128,uint128))" "$SPY" --rpc-url "$RPC")
echo "    mainnet market: $MARKET"
send "$OWNER_PK" "$ENGINE" "setMarketHours(uint32,uint32,bool)" 0 0 true
send "$OWNER_PK" "$ENGINE" "setMarket(address,uint32,uint16,uint16,uint16,uint128)" "$SPY" 604800 60 150 400 2000000000000000000
SPOT=$(call "$ENGINE" "spotPrice(uint256)(uint256)" 0)
echo "    oracle SPY \$$(python3 -c "print(f'{$SPOT/1e18:.2f}')")"
BAL0=$(call "$USDG" "balanceOf(address)(uint256)" "$OWNER")
QUOTE=$(cast call "$ENGINE" "quoteMint(uint256,uint256)(uint256,uint256)" 0 100000000 --rpc-url "$RPC" | head -1 | num)
send "$OWNER_PK" "$ENGINE" "mint(uint256,uint256,uint256,address)" 0 100000000 "$QUOTE" "$OWNER"
TURBO=$(cast call "$ENGINE" "getSeries(uint256)((address,address,bool,uint256,uint256,uint256,uint256,bool,bool))" 0 --rpc-url "$RPC" | tr -d '()' | cut -d, -f1)
T=$(call "$TURBO" "balanceOf(address)(uint256)" "$OWNER")
BAL1=$(call "$USDG" "balanceOf(address)(uint256)" "$OWNER")
# At least the quote: the financing level accrues between the quote's block and the mint's, so a little more.
python3 -c "import sys; sys.exit(0 if $T >= $QUOTE else 1)" || { echo "FAILED: fewer turbos than quoted" >&2; exit 1; }
echo "    bought $(python3 -c "print(f'{$T/1e18:.4f}')") TL-SPY 3x for $(usd $((BAL0 - BAL1))) USDG (budget 100, rest refunded)"
HALF=$((T / 2))
send "$OWNER_PK" "$ENGINE" "redeem(uint256,uint256,uint256,address)" 0 "$HALF" 0 "$OWNER"
BAL2=$(call "$USDG" "balanceOf(address)(uint256)" "$OWNER")
echo "    sold half for $(usd $((BAL2 - BAL1))) USDG"
REST=$(call "$TURBO" "balanceOf(address)(uint256)" "$OWNER")
ROLL=$(cast call "$ENGINE" "quoteRoll(uint256,uint256,uint256)(uint256,uint256,uint256,string)" 0 1 "$REST" --rpc-url "$RPC")
echo "    roll quote 3x -> 5x: $(echo "$ROLL" | tr '\n' ' ')"
send "$OWNER_PK" "$ENGINE" "roll(uint256,uint256,uint256,uint256,uint256,address)" 0 1 "$REST" 0 0 "$OWNER"
BAL3=$(call "$USDG" "balanceOf(address)(uint256)" "$OWNER")
TURBO5=$(cast call "$ENGINE" "getSeries(uint256)((address,address,bool,uint256,uint256,uint256,uint256,bool,bool))" 1 --rpc-url "$RPC" | tr -d '()' | cut -d, -f1)
T5=$(call "$TURBO5" "balanceOf(address)(uint256)" "$OWNER")
echo "    rolled to 5x with no trade, received $(usd $((BAL3 - BAL2))) USDG of freed margin"
send "$OWNER_PK" "$ENGINE" "redeem(uint256,uint256,uint256,address)" 1 "$T5" 0 "$OWNER"
BAL4=$(call "$USDG" "balanceOf(address)(uint256)" "$OWNER")
echo "    sold the 5x for $(usd $((BAL4 - BAL3))) USDG; round trip cost $(usd $((BAL0 - BAL4))) USDG on 100"
check "$(call "$ENGINE" "totalDebt()(uint256)")" 0 "vault fully repaid"
send "$OWNER_PK" "$ENGINE" "setMarketHours(uint32,uint32,bool)" 3600 435600 false
send "$OWNER_PK" "$ENGINE" "setMarket(address,uint32,uint16,uint16,uint16,uint128)" "$SPY" 93600 60 150 400 2000000000000000000
check "$(cast call "$ENGINE" "marketHours()(uint32,uint32,bool)" --rpc-url "$RPC" | num | tr '\n' ' ')" "3600 435600 false " "mainnet hours restored"
echo "    mainnet market settings restored"

echo "==> 4. keeper passes with the keeper key (ladder 3x/5x/10x)"
cd "$ROOT/keeper"
[ -f dist/index.js ] || npm run build --silent
RPC_URL=$RPC DEPLOYMENT_FILE=$OUT KEEPER_PRIVATE_KEY=$KEEPER_PK LADDER=true LEVELS=3,5,10 node dist/index.js --once | tee /tmp/knockout-keeper-1.log
grep -q "listed series 2: .* 10x" /tmp/knockout-keeper-1.log || { echo "FAILED: the keeper did not list 10x" >&2; exit 1; }
RPC_URL=$RPC DEPLOYMENT_FILE=$OUT KEEPER_PRIVATE_KEY=$KEEPER_PK LADDER=true LEVELS=3,5,10 node dist/index.js --once | tee /tmp/knockout-keeper-2.log
grep -q "nothing to do" /tmp/knockout-keeper-2.log || { echo "FAILED: the second pass should be idle" >&2; exit 1; }

echo "==> 5. deployment gas"
python3 - "$GAS" "$TXS" "$MAINNET_GAS_PRICE" <<'EOF'
import sys
gas, txs, price = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
eth = gas * price / 1e18
print(f"    {txs} transactions, {gas:,} gas; at today's {price/1e9:.3f} gwei that is {eth:.6f} ETH before L1 data fees")
EOF

echo
echo "Rehearsal passed. Deployment file: $OUT"
[ "${KEEP:-}" = 1 ] && echo "Fork left running at $RPC (pid $ANVIL_PID)."
exit 0

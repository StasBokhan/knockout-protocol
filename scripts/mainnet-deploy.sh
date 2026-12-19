#!/usr/bin/env bash
# Deploys Knockout to Robinhood Chain mainnet (chain id 4663) as a closed pilot. Real money: see docs/MAINNET.md.
#
#   OWNER_ADDRESS=0x... KEEPER_ADDRESS=0x... [AGENT_ADDRESS=0x...] CONFIRM=deploy scripts/mainnet-deploy.sh
#
# The deployer is a throwaway key: MAINNET_DEPLOYER_PK, or KEY_FILE (default ~/.knockout/mainnet.env) that sets it.
# It needs about 0.0005 ETH for gas plus whatever it forwards: KEEPER_GAS (default 0.002 ETH) to the keeper and
# AGENT_GAS (default 0.0005 ETH) to the agent, each only if that key holds less. Afterwards it sends what is left
# back to the owner (SWEEP=0 keeps it).
#
# Pilot limits (DeployMainnet.s.sol): PILOT_DEPOSIT_CAP, PILOT_OI_CAP, MAX_UTILIZATION_BPS, LEVELS.
# Run scripts/mainnet-rehearsal.sh first: it runs this exact deployment on a local fork.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RPC="${RPC_URL:-https://rpc.mainnet.chain.robinhood.com}"
KEY_FILE="${KEY_FILE:-$HOME/.knockout/mainnet.env}"
NAME="${DEPLOYMENT_NAME:-mainnet}" # another name only for trying this script on a fork
OUT="$ROOT/contracts/deployments/$NAME.json"

if [ -z "${MAINNET_DEPLOYER_PK:-}" ] && [ -f "$KEY_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  . "$KEY_FILE"
  set +a
fi
: "${MAINNET_DEPLOYER_PK:?set MAINNET_DEPLOYER_PK, or KEY_FILE pointing at a file that sets it}"
: "${OWNER_ADDRESS:?set OWNER_ADDRESS to your own wallet (it becomes the owner of every contract)}"
: "${KEEPER_ADDRESS:?set KEEPER_ADDRESS to the address of the keeper bot key}"

chain=$(cast chain-id --rpc-url "$RPC")
[ "$chain" = "4663" ] || { echo "Expected Robinhood Chain mainnet (4663), got chain id $chain." >&2; exit 1; }
if [ -f "$OUT" ] && [ "${FORCE:-0}" != "1" ]; then
  echo "There already is a mainnet deployment ($OUT). FORCE=1 deploys a second one." >&2
  exit 1
fi

deployer=$(cast wallet address --private-key "$MAINNET_DEPLOYER_PK")
balance=$(cast balance "$deployer" --rpc-url "$RPC")
keeper_gas="${KEEPER_GAS:-2000000000000000}"
agent_gas="${AGENT_GAS:-500000000000000}"
need=$(node -e '
  const [bal, kb, kg, ab, ag] = process.argv.slice(1).map((x) => BigInt(x || "0"));
  const short = (have, want) => (have >= want ? 0n : want - have);
  console.log((500000000000000n + short(kb, kg) + short(ab, ag)).toString());
' "$balance" "$(cast balance "$KEEPER_ADDRESS" --rpc-url "$RPC")" "$keeper_gas" \
  "$( [ -n "${AGENT_ADDRESS:-}" ] && cast balance "$AGENT_ADDRESS" --rpc-url "$RPC" || echo 0)" \
  "$( [ -n "${AGENT_ADDRESS:-}" ] && echo "$agent_gas" || echo 0)")

echo "==> Robinhood Chain mainnet, block $(cast block-number --rpc-url "$RPC")"
echo "    deployer $deployer: $(cast from-wei "$balance") ETH (needs about $(cast from-wei "$need"))"
echo "    owner    $OWNER_ADDRESS (accepts ownership afterwards)"
echo "    keeper   $KEEPER_ADDRESS"
[ -n "${AGENT_ADDRESS:-}" ] && echo "    agent    $AGENT_ADDRESS"
node -e 'process.exit(BigInt(process.argv[1]) >= BigInt(process.argv[2]) ? 0 : 1)' "$balance" "$need" ||
  { echo "Not enough ETH on the deployer. Send at least $(cast from-wei "$need") ETH to $deployer on Robinhood Chain." >&2; exit 1; }
if [ "${CONFIRM:-}" != "deploy" ]; then
  echo "Dry run. Set CONFIRM=deploy to broadcast." >&2
  exit 1
fi

echo "==> deploying"
cd "$ROOT/contracts"
export MAINNET_DEPLOYER_PK OWNER_ADDRESS KEEPER_ADDRESS
[ -n "${AGENT_ADDRESS:-}" ] && export AGENT_ADDRESS
export DEPLOYMENT_OUT="./deployments/$NAME.json"
# shellcheck disable=SC2086 # FORGE_ARGS is a list of flags
forge script script/mainnet/DeployMainnet.s.sol --rpc-url "$RPC" --broadcast --slow ${FORGE_ARGS:-}

if [ "$NAME" = "mainnet" ]; then
  echo "==> saving what was created (for explorer verification from CI)"
  SAVE_ONLY=1 node "$ROOT/scripts/verify-contracts.mjs" mainnet
fi

if [ "${SWEEP:-1}" = "1" ]; then
  left=$(cast balance "$deployer" --rpc-url "$RPC")
  price=$(cast gas-price --rpc-url "$RPC")
  gas=$(cast estimate "$OWNER_ADDRESS" --value 1 --from "$deployer" --rpc-url "$RPC")
  fee=$(node -e 'console.log((BigInt(process.argv[1]) * BigInt(process.argv[2]) * 3n).toString())' "$gas" "$price")
  send=$(node -e 'const v = BigInt(process.argv[1]) - BigInt(process.argv[2]); console.log(v > 0n ? v.toString() : "0")' "$left" "$fee")
  if [ "$send" != "0" ]; then
    cast send "$OWNER_ADDRESS" --value "$send" --gas-limit "$((gas * 2))" --private-key "$MAINNET_DEPLOYER_PK" --rpc-url "$RPC" >/dev/null
    echo "    sent the deployer's remaining $(cast from-wei "$send") ETH back to the owner"
  fi
fi

echo "==> done: $OUT"
node -e "const d=require('$OUT'); for (const k of ['engine','vault','oracle','swapAdapter','guard','factory']) console.log('    ' + k.padEnd(12) + d[k])"
cat <<EOF

Next, from the owner wallet ($OWNER_ADDRESS):
  1. accept ownership of the five contracts (the app's Owner tab does it in one go),
  2. deposit USDG in the LP vault and add some to the insurance fund,
  3. add the keeper key as the MAINNET_KEEPER_KEY secret in GitHub so the keeper workflow runs.
EOF

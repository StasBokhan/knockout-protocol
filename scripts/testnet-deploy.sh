#!/usr/bin/env bash
# Deploys Knockout to Robinhood Chain testnet (chain id 46630) and writes contracts/deployments/testnet.json.
# See docs/TESTNET.md for what is real on testnet and what is a stand-in.
#
#   TESTNET_DEPLOYER_PK=0x... TESTNET_AGENT_ADDRESS=0x... scripts/testnet-deploy.sh
#
# Optional:
#   TESTNET_RPC_URL         default https://rpc.testnet.chain.robinhood.com
#   MAINNET_RPC_URL         where the live SPY price comes from (default https://rpc.mainnet.chain.robinhood.com)
#   TESTNET_KEEPER_ADDRESS  who may relay prices (default: the deployer)
#   VERIFY=1                verify the contracts on the testnet explorer (Blockscout)
#   DEPLOYMENT_OUT          where to write the addresses (default contracts/deployments/testnet.json)
#   FORGE_ARGS              extra flags for forge script, e.g. "--gas-estimate-multiplier 200"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TESTNET_RPC="${TESTNET_RPC_URL:-https://rpc.testnet.chain.robinhood.com}"
MAINNET_RPC="${MAINNET_RPC_URL:-https://rpc.mainnet.chain.robinhood.com}"
FEED=0x319724394D3A0e3669269846abE664Cd621f9f6A # Chainlink RHSPY/USD on Robinhood Chain mainnet
EXPLORER_API="${EXPLORER_API:-https://explorer.testnet.chain.robinhood.com/api/}"

: "${TESTNET_DEPLOYER_PK:?set TESTNET_DEPLOYER_PK (a testnet-only key with some testnet ETH)}"
: "${TESTNET_AGENT_ADDRESS:?set TESTNET_AGENT_ADDRESS (address of the demo agent key)}"

chain=$(cast chain-id --rpc-url "$TESTNET_RPC")
if [ "$chain" != "46630" ] && [ "${ALLOW_LOCAL:-0}" != "1" ]; then
  echo "Expected Robinhood Chain testnet (46630), got chain id $chain." >&2
  exit 1
fi
deployer=$(cast wallet address "$TESTNET_DEPLOYER_PK")
balance=$(cast balance "$deployer" --rpc-url "$TESTNET_RPC")
echo "==> deployer $deployer on chain $chain, balance $(cast to-unit "$balance" ether) ETH"
if [ "$balance" = "0" ]; then
  echo "The deployer has no testnet ETH. Fund it from https://faucet.testnet.chain.robinhood.com" >&2
  exit 1
fi

echo "==> reading SPY from Chainlink on mainnet"
decimals=$(cast call "$FEED" "decimals()(uint8)" --rpc-url "$MAINNET_RPC")
round=$(cast call "$FEED" "latestRoundData()(uint80,int256,uint256,uint256,uint80)" --rpc-url "$MAINNET_RPC")
answer=$(echo "$round" | sed -n 2p | awk '{print $1}')
updated_at=$(echo "$round" | sed -n 4p | awk '{print $1}')
SPY_PRICE=$(node -e "console.log((BigInt('$answer') * 10n ** BigInt(18 - $decimals)).toString())")
SPY_PRICE_AT="$updated_at"
echo "    \$$(cast to-unit "$SPY_PRICE" ether) from the round of $(date -u -d "@$updated_at" '+%Y-%m-%d %H:%M UTC')"

export TESTNET_DEPLOYER_PK TESTNET_AGENT_ADDRESS SPY_PRICE SPY_PRICE_AT
export TESTNET_KEEPER_ADDRESS="${TESTNET_KEEPER_ADDRESS:-$deployer}"
export DEPLOYMENT_OUT="${DEPLOYMENT_OUT:-./deployments/testnet.json}"

verify=()
if [ "${VERIFY:-0}" = "1" ]; then
  verify=(--verify --verifier blockscout --verifier-url "$EXPLORER_API")
fi

echo "==> deploying"
cd "$ROOT/contracts"
# shellcheck disable=SC2086 # FORGE_ARGS is a list of flags
forge script script/testnet/DeployTestnet.s.sol --rpc-url "$TESTNET_RPC" --broadcast --slow \
  "${verify[@]}" ${FORGE_ARGS:-}

echo "==> done: $(cd "$ROOT/contracts" && realpath "$DEPLOYMENT_OUT")"
node -e "const d=require(require('path').resolve('$DEPLOYMENT_OUT')); for (const k of ['engine','vault','guard','oracle','usdg','spy']) console.log('    ' + k.padEnd(7) + d[k])"

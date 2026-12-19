#!/usr/bin/env bash
# Publishes the dApp to the gh-pages branch (GitHub Pages: Settings > Pages > Deploy from a branch, gh-pages,
# / (root)): the testnet app at https://<owner>.github.io/knockout-protocol/ and, once there is a mainnet
# deployment, the closed mainnet pilot at .../knockout-protocol/pilot/ (it only trades for the owner and allowlist).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/app/scripts/build-testnet.sh"
REMOTE=$(git -C "$ROOT" remote get-url origin)
SITE="$ROOT/app/dist-testnet"
TMP=$(mktemp -d)
cp -R "$SITE"/. "$TMP"/
if [ -f "$ROOT/contracts/deployments/mainnet.json" ]; then
  "$ROOT/app/scripts/build-mainnet.sh"
  mkdir -p "$TMP/pilot"
  cp -R "$ROOT/app/dist-mainnet"/. "$TMP/pilot"/
fi
cd "$TMP"
git init -q -b gh-pages
git add -A
git -c user.name="$(git -C "$ROOT" config user.name || echo knockout)" -c user.email="$(git -C "$ROOT" config user.email || echo knockout@users.noreply.github.com)" \
  commit -q -m "Publish the dApp ($(git -C "$ROOT" rev-parse --short HEAD))"
git push -q --force "$REMOTE" gh-pages
echo "pushed gh-pages ($(git rev-parse --short HEAD)); the site updates within a minute or two"

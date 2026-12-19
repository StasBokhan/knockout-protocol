#!/usr/bin/env bash
# Publishes the testnet dApp to the gh-pages branch (GitHub Pages: Settings > Pages > Deploy from a branch,
# gh-pages, / (root)). The site then lives at https://<owner>.github.io/knockout-protocol/.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/app/scripts/build-testnet.sh"
REMOTE=$(git -C "$ROOT" remote get-url origin)
SITE="$ROOT/app/dist-testnet"
TMP=$(mktemp -d)
cp -R "$SITE"/. "$TMP"/
cd "$TMP"
git init -q -b gh-pages
git add -A
git -c user.name="$(git -C "$ROOT" config user.name || echo knockout)" -c user.email="$(git -C "$ROOT" config user.email || echo knockout@users.noreply.github.com)" \
  commit -q -m "Publish the testnet dApp ($(git -C "$ROOT" rev-parse --short HEAD))"
git push -q --force "$REMOTE" gh-pages
echo "pushed gh-pages ($(git rev-parse --short HEAD)); the site updates within a minute or two"

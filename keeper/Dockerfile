# Always-on keeper for Robinhood Chain mainnet: knocks out touched series within seconds and keeps the ladder listed.
# Build from the repository root (the image bakes in contracts/deployments/mainnet.json):
#   docker build -f keeper/Dockerfile -t knockout-keeper .
#   docker run -d --restart unless-stopped --name knockout-keeper -e KEEPER_PRIVATE_KEY=0x... knockout-keeper
# Optional: -e RPC_URL=https://robinhood-mainnet.g.alchemy.com/v2/<key> (the public RPC is rate-limited),
#           -e POLL_MS=3000, -e LEVELS=3,5,10,15
FROM node:22-slim AS build
WORKDIR /keeper
COPY keeper/package.json keeper/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY keeper/tsconfig.json ./
COPY keeper/src ./src
RUN npm run build && npm prune --omit=dev

FROM node:22-slim
WORKDIR /keeper
COPY --from=build /keeper/node_modules ./node_modules
COPY --from=build /keeper/dist ./dist
COPY keeper/package.json ./
COPY contracts/deployments/mainnet.json ./deployment.json
ENV NODE_ENV=production \
    DEPLOYMENT_FILE=/keeper/deployment.json \
    RPC_URL=https://rpc.mainnet.chain.robinhood.com \
    LADDER=true \
    LEVELS=3,5,10 \
    POLL_MS=5000
USER node
CMD ["node", "dist/index.js"]

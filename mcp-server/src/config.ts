import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { z } from "zod";

const address = z.string().regex(/^0x[0-9a-fA-F]{40}$/, "must be a 0x-prefixed 20-byte address");
const privateKey = z.string().regex(/^0x[0-9a-fA-F]{64}$/, "must be a 0x-prefixed 32-byte private key");

const schema = z.object({
  rpcUrl: z.string().min(1),
  chainId: z.coerce.number().int().positive(),
  engine: address,
  guard: address,
  agentPrivateKey: privateKey.optional(),
  agentAddress: address.optional(),
});

export type Config = z.infer<typeof schema>;

const PUBLIC_RPC: Record<number, string> = {
  4663: "https://rpc.mainnet.chain.robinhood.com",
  46630: "https://rpc.testnet.chain.robinhood.com",
};

/**
 * Reads configuration from the environment.
 *
 *   RPC_URL            JSON-RPC endpoint (default: the public RPC of CHAIN_ID, or http://127.0.0.1:8545)
 *   CHAIN_ID           4663 = Robinhood Chain, 46630 = testnet, 31337 = Anvil (default)
 *   ENGINE_ADDRESS     turbo engine
 *   GUARD_ADDRESS      AgentGuard that holds the funds and enforces the limits
 *   AGENT_PRIVATE_KEY  the agent's session key (omit for read-only mode)
 *   AGENT_ADDRESS      agent address for read-only mode
 *   DEPLOYMENT_FILE    optional JSON with { engine, guard, chainId } (e.g. contracts/deployments/local.json)
 *   KNOCKOUT_NETWORK   "testnet" or "mainnet" to use that Robinhood Chain deployment from this repository
 */
export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  let fromFile: { engine?: string; guard?: string; chainId?: number } = {};
  const network = env.KNOCKOUT_NETWORK;
  if (network && network !== "testnet" && network !== "mainnet") {
    throw new Error(`KNOCKOUT_NETWORK must be "testnet" or "mainnet", got "${network}"`);
  }
  const deploymentFile =
    env.DEPLOYMENT_FILE ??
    (network ? fileURLToPath(new URL(`../../contracts/deployments/${network}.json`, import.meta.url)) : undefined);
  if (deploymentFile) {
    if (!env.DEPLOYMENT_FILE && !existsSync(deploymentFile)) {
      throw new Error(`No ${network} deployment in this repository yet (${deploymentFile}). Pull the latest version.`);
    }
    fromFile = JSON.parse(readFileSync(deploymentFile, "utf8"));
  }
  const chainId = Number(env.CHAIN_ID ?? fromFile.chainId ?? 31337);
  const result = schema.safeParse({
    rpcUrl: env.RPC_URL ?? PUBLIC_RPC[chainId] ?? "http://127.0.0.1:8545",
    chainId,
    engine: env.ENGINE_ADDRESS ?? fromFile.engine,
    guard: env.GUARD_ADDRESS ?? fromFile.guard,
    agentPrivateKey: env.AGENT_PRIVATE_KEY || undefined,
    agentAddress: env.AGENT_ADDRESS || undefined,
  });
  if (!result.success) {
    const issues = result.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ");
    throw new Error(`Invalid configuration: ${issues}`);
  }
  return result.data;
}

import { readFileSync } from "node:fs";
import { z } from "zod";

const address = z.string().regex(/^0x[0-9a-fA-F]{40}$/, "must be a 0x-prefixed 20-byte address");
const privateKey = z.string().regex(/^0x[0-9a-fA-F]{64}$/, "must be a 0x-prefixed 32-byte private key");

const schema = z.object({
  rpcUrl: z.string().min(1),
  engine: address,
  privateKey,
  pollMs: z.coerce.number().int().min(250),
  relist: z.boolean(),
  levels: z.array(z.number().gt(1)).min(1),
  barrierBufferBps: z.coerce.number().int().min(1).max(5_000),
  financingRate: z.coerce.number().min(0).max(0.5),
});

export type Config = z.infer<typeof schema>;

/**
 * Reads configuration from the environment.
 *
 *   RPC_URL              JSON-RPC endpoint (default http://127.0.0.1:8545)
 *   ENGINE_ADDRESS       TurboEngine (or DEPLOYMENT_FILE with { engine })
 *   KEEPER_PRIVATE_KEY   key that sends knockOut transactions (needs a little ETH for gas)
 *   POLL_MS              how often to check, in ms (default 2000)
 *   RELIST               "true" to list fresh series after a knock-out. The key must own the engine.
 *   LEVELS               leverage levels to keep listed (default 3,5,10,15)
 *   BARRIER_BUFFER_BPS   barrier above the financing level for new series (default 500 = 5%)
 *   FINANCING_RATE       annual financing rate for new series (default 0.07)
 */
export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  let fromFile: { engine?: string } = {};
  if (env.DEPLOYMENT_FILE) fromFile = JSON.parse(readFileSync(env.DEPLOYMENT_FILE, "utf8"));
  const result = schema.safeParse({
    rpcUrl: env.RPC_URL ?? "http://127.0.0.1:8545",
    engine: env.ENGINE_ADDRESS ?? fromFile.engine,
    privateKey: env.KEEPER_PRIVATE_KEY,
    pollMs: env.POLL_MS ?? 2_000,
    relist: env.RELIST === "true",
    levels: (env.LEVELS ?? "3,5,10,15").split(",").map(Number),
    barrierBufferBps: env.BARRIER_BUFFER_BPS ?? 500,
    financingRate: env.FINANCING_RATE ?? 0.07,
  });
  if (!result.success) {
    const issues = result.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ");
    throw new Error(`Invalid keeper configuration: ${issues}`);
  }
  return result.data;
}

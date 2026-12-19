// End-to-end: the keeper against the real engine on a local Anvil chain (DeployLocal).
// Run through ../scripts/keeper-e2e.sh, which starts Anvil and deploys first.
import { readFileSync } from "node:fs";
import { createWalletClient, http, parseAbi, parseUnits, type Address } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { describe, expect, it } from "vitest";
import { turboEngineAbi } from "../src/abis.js";
import { loadConfig } from "../src/config.js";
import { Keeper, makeClients } from "../src/keeper.js";

const RUN = process.env.KEEPER_E2E === "1";
const RPC = process.env.RPC_URL ?? "http://127.0.0.1:8546";
const DEPLOYMENT_FILE = process.env.DEPLOYMENT_FILE ?? "../contracts/deployments/local.json";
// Anvil's public dev keys: #0 owns the engine, #2 is an unrelated keeper. Local use only.
const OWNER_PK = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";
const STRANGER_PK = "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a";

const deployment = RUN ? JSON.parse(readFileSync(DEPLOYMENT_FILE, "utf8")) : {};

async function keeperWith(privateKey: string, relist: boolean) {
  const cfg = loadConfig({
    RPC_URL: RPC,
    DEPLOYMENT_FILE,
    KEEPER_PRIVATE_KEY: privateKey,
    RELIST: String(relist),
  });
  return new Keeper(cfg, await makeClients(cfg));
}

describe.skipIf(!RUN)("keeper on a local chain", { timeout: 120_000 }, () => {
  it("does nothing while every barrier holds", async () => {
    const keeper = await keeperWith(OWNER_PK, true);
    const r = await keeper.tick();
    expect(r.checked).toBe(5);
    expect(r.knockedOut).toEqual([]);
    expect(r.errors).toEqual([]);
  });

  it("knocks out both NVDA series when NVDA crashes, and anyone may do it", async () => {
    const owner = createWalletClient({ transport: http(RPC), account: privateKeyToAccount(OWNER_PK), chain: null });
    const hash = await owner.writeContract({
      address: deployment.oracle as Address,
      abi: parseAbi(["function setPrice(address token, uint256 newPrice)"]),
      functionName: "setPrice",
      args: [deployment.nvda, parseUnits("120", 18)], // below the 126 and 170.1 barriers
    });
    const keeper = await keeperWith(STRANGER_PK, true); // not the owner: knock-outs work, relisting is refused
    const { publicClient } = await makeClients(loadConfig({ RPC_URL: RPC, DEPLOYMENT_FILE, KEEPER_PRIVATE_KEY: STRANGER_PK }));
    await publicClient.waitForTransactionReceipt({ hash });

    const r = await keeper.tick();
    expect(r.knockedOut.map((k) => k.seriesId).sort()).toEqual([2, 3]);
    expect(r.listed).toEqual([]);
    expect(r.errors).toEqual([{ action: "list", reason: "OwnableUnauthorizedAccount" }]);

    for (const id of [2n, 3n]) {
      const info = await publicClient.readContract({
        address: deployment.engine,
        abi: turboEngineAbi,
        functionName: "seriesInfo",
        args: [id],
      });
      expect(info.knockedOut).toBe(true);
    }
    expect((await keeper.tick()).knockedOut).toEqual([]); // nothing left to do
  });

  it("as the issuer, relists the missing leverage levels after a knock-out", async () => {
    const keeper = await keeperWith(OWNER_PK, true);
    const owner = createWalletClient({ transport: http(RPC), account: privateKeyToAccount(OWNER_PK), chain: null });
    const { publicClient } = await makeClients(loadConfig({ RPC_URL: RPC, DEPLOYMENT_FILE, KEEPER_PRIVATE_KEY: OWNER_PK }));
    const hash = await owner.writeContract({
      address: deployment.oracle as Address,
      abi: parseAbi(["function setPrice(address token, uint256 newPrice)"]),
      functionName: "setPrice",
      args: [deployment.spy, parseUnits("560", 18)], // through the SPY 10x barrier at 567 only
    });
    await publicClient.waitForTransactionReceipt({ hash });

    const r = await keeper.tick();
    expect(r.knockedOut.map((k) => k.seriesId)).toEqual([4]);
    // the SPY 3x and 5x series now run at about 3.5x and 7.4x; 10x and 15x are missing
    expect(r.listed.map((l) => `${l.symbol} ${l.leverage}x`)).toEqual(["SPY 10x", "SPY 15x"]);
    expect(r.errors).toEqual([]);
  });
});

import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { loadConfig } from "../src/config.js";

describe("loadConfig network presets", () => {
  it("KNOCKOUT_NETWORK=testnet reads the testnet deployment and its public RPC", () => {
    const cfg = loadConfig({ KNOCKOUT_NETWORK: "testnet" });
    expect(cfg.chainId).toBe(46630);
    expect(cfg.rpcUrl).toBe("https://rpc.testnet.chain.robinhood.com");
  });

  it("KNOCKOUT_NETWORK=mainnet reads the mainnet deployment and its public RPC", () => {
    const file = fileURLToPath(new URL("../../contracts/deployments/mainnet.json", import.meta.url));
    if (!existsSync(file)) {
      expect(() => loadConfig({ KNOCKOUT_NETWORK: "mainnet" })).toThrow(/No mainnet deployment/);
      return;
    }
    const cfg = loadConfig({ KNOCKOUT_NETWORK: "mainnet" });
    expect(cfg.chainId).toBe(4663);
    expect(cfg.rpcUrl).toBe("https://rpc.mainnet.chain.robinhood.com");
  });

  it("rejects a misspelled network instead of falling back to a local node", () => {
    expect(() => loadConfig({ KNOCKOUT_NETWORK: "mainet" })).toThrow(/"testnet" or "mainnet"/);
  });
});

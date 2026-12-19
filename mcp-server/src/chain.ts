import { createPublicClient, createWalletClient, defineChain, http, type Address } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import type { Config } from "./config.js";

const CHAIN_NAMES: Record<number, string> = {
  4663: "Robinhood Chain",
  46630: "Robinhood Chain Testnet",
  31337: "Anvil (local)",
};

export function makeClients(cfg: Config) {
  const chain = defineChain({
    id: cfg.chainId,
    name: CHAIN_NAMES[cfg.chainId] ?? `Chain ${cfg.chainId}`,
    nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [cfg.rpcUrl] } },
  });
  const transport = http(cfg.rpcUrl);
  const publicClient = createPublicClient({ chain, transport });
  const account = cfg.agentPrivateKey ? privateKeyToAccount(cfg.agentPrivateKey as `0x${string}`) : undefined;
  const walletClient = account ? createWalletClient({ chain, transport, account }) : undefined;
  const agentAddress: Address | undefined = account?.address ?? (cfg.agentAddress as Address | undefined);
  return { chain, publicClient, walletClient, account, agentAddress };
}

export type Clients = ReturnType<typeof makeClients>;

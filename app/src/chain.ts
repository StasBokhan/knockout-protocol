import {
  createPublicClient,
  createWalletClient,
  custom,
  defineChain,
  http,
  numberToHex,
  type Address,
  type Chain,
  type EIP1193Provider,
  type PublicClient,
  type WalletClient,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";

export type Deployment = {
  chainId: number;
  deployBlock: number;
  engine: Address;
  vault: Address;
  guard: Address;
  agent: Address;
  usdg: Address;
  spy: Address;
};

export const RPC_URL: string = import.meta.env.VITE_RPC_URL ?? "http://127.0.0.1:8545";

/** Anvil's public dev account #2, funded with USDG by the demo scripts. Only offered on a local node. */
const DEMO_TRADER_KEY = "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a";

export const isLocalNode = /\/\/(127\.0\.0\.1|localhost)(:|\/|$)/.test(RPC_URL);

export async function loadDeployment(): Promise<Deployment> {
  const res = await fetch("/deployment.json", { cache: "no-store" });
  if (!res.ok) throw new Error("No deployment found.");
  return res.json();
}

export function networkName(d: Deployment): string {
  if (d.chainId === 4663) return isLocalNode ? "Robinhood Chain, mainnet fork" : "Robinhood Chain";
  if (d.chainId === 46630) return "Robinhood Chain testnet";
  if (d.chainId === 31337) return "Local chain";
  return `Chain ${d.chainId}`;
}

export function makeChain(d: Deployment): Chain {
  return defineChain({
    id: d.chainId,
    name: networkName(d),
    nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [RPC_URL] } },
  });
}

export function makePublicClient(chain: Chain): PublicClient {
  return createPublicClient({ chain, transport: http(RPC_URL, { batch: true }) });
}

export type Wallet = { kind: "demo" | "browser"; address: Address; client: WalletClient };

export function demoWallet(chain: Chain): Wallet {
  const account = privateKeyToAccount(DEMO_TRADER_KEY);
  return { kind: "demo", address: account.address, client: createWalletClient({ chain, transport: http(RPC_URL), account }) };
}

export async function browserWallet(chain: Chain): Promise<Wallet> {
  const ethereum = (window as unknown as { ethereum?: EIP1193Provider }).ethereum;
  if (!ethereum) throw new Error("No browser wallet found. Install one, or use the demo trader on a local node.");
  const [address] = (await ethereum.request({ method: "eth_requestAccounts" })) as Address[];
  const chainId = numberToHex(chain.id);
  try {
    await ethereum.request({ method: "wallet_switchEthereumChain", params: [{ chainId }] });
  } catch {
    await ethereum.request({
      method: "wallet_addEthereumChain",
      params: [{ chainId, chainName: chain.name, nativeCurrency: chain.nativeCurrency, rpcUrls: [RPC_URL] }],
    });
  }
  return { kind: "browser", address, client: createWalletClient({ chain, transport: custom(ethereum), account: address }) };
}

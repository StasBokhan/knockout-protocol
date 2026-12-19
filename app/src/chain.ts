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
  /** Robinhood Chain testnet: test USDG anyone can mint and a price relayed from mainnet. */
  testnet?: boolean;
  /** Closed mainnet pilot: this app only lets the owner and `allowlist` trade or deposit. */
  pilot?: boolean;
  allowlist?: Address[];
  /** The owner the deployer handed the contracts to (pending until accepted). */
  owner?: Address;
  oracle?: Address;
  swapAdapter?: Address;
  keeper?: Address;
};

export const TESTNET_FAUCET = "https://faucet.testnet.chain.robinhood.com";
const EXPLORERS: Record<number, string> = {
  4663: "https://robinhoodchain.blockscout.com",
  46630: "https://explorer.testnet.chain.robinhood.com",
};

export const RPC_URL: string = import.meta.env.VITE_RPC_URL ?? "http://127.0.0.1:8545";

export const isLocalNode = /\/\/(127\.0\.0\.1|localhost)(:|\/|$)/.test(RPC_URL);

/** Link to a transaction or address on the chain's explorer, if it has one (a local fork has none). */
export function explorerTx(d: Deployment, hash: string): string | null {
  const base = isLocalNode ? undefined : EXPLORERS[d.chainId];
  return base ? `${base}/tx/${hash}` : null;
}

export function explorerAddress(d: Deployment, address: string): string | null {
  const base = isLocalNode ? undefined : EXPLORERS[d.chainId];
  return base ? `${base}/address/${address}` : null;
}

/** Anvil's public dev account #2, funded with USDG by the demo scripts. Only offered on a local node. */
const DEMO_TRADER_KEY = "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a";

export async function loadDeployment(): Promise<Deployment> {
  // Relative to the app's base path, so the same build works at / and under a GitHub Pages project path.
  const res = await fetch(`${import.meta.env.BASE_URL}deployment.json`, { cache: "no-store" });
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
    const explorer = EXPLORERS[chain.id];
    await ethereum.request({
      method: "wallet_addEthereumChain",
      params: [
        {
          chainId,
          chainName: chain.name,
          nativeCurrency: chain.nativeCurrency,
          rpcUrls: [RPC_URL],
          ...(explorer ? { blockExplorerUrls: [explorer] } : {}),
        },
      ],
    });
  }
  return { kind: "browser", address, client: createWalletClient({ chain, transport: custom(ethereum), account: address }) };
}

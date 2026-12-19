import { erc20Abi, maxUint256, parseAbi, parseEventLogs, type Address, type PublicClient } from "viem";
import { lpVaultAbi, turboEngineAbi } from "./abis";
import type { Deployment, Wallet } from "./chain";

type Notify = (text: string) => void;

async function sendAndWait(pc: PublicClient, wallet: Wallet, request: Parameters<Wallet["client"]["writeContract"]>[0]) {
  const hash = await wallet.client.writeContract(request);
  const receipt = await pc.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error("The transaction failed on-chain.");
  return receipt;
}

async function ensureAllowance(
  pc: PublicClient,
  wallet: Wallet,
  token: Address,
  spender: Address,
  amount: bigint,
  notify: Notify,
) {
  const allowance = await pc.readContract({ address: token, abi: erc20Abi, functionName: "allowance", args: [wallet.address, spender] });
  if (allowance >= amount) return;
  notify("Approving USDG…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: token,
    abi: erc20Abi,
    functionName: "approve",
    args: [spender, maxUint256],
  });
  await sendAndWait(pc, wallet, request);
}

/** Buys turbos with a USDG budget. The engine refunds whatever the fill did not use. */
export async function buyTurbo(
  pc: PublicClient,
  wallet: Wallet,
  d: Deployment,
  seriesId: number,
  usdgIn: bigint,
  quotedTurbos: bigint,
  notify: Notify,
) {
  await ensureAllowance(pc, wallet, d.usdg, d.engine, usdgIn, notify);
  notify("Buying…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "mint",
    args: [BigInt(seriesId), usdgIn, (quotedTurbos * 995n) / 1_000n, wallet.address],
  });
  const receipt = await sendAndWait(pc, wallet, request);
  const [minted] = parseEventLogs({ abi: turboEngineAbi, eventName: "Minted", logs: receipt.logs });
  return { paid: minted?.args.usdgIn ?? usdgIn, turbos: minted?.args.turbosOut ?? quotedTurbos };
}

/** Sells turbos (or collects the residual after a knock-out). */
export async function sellTurbo(
  pc: PublicClient,
  wallet: Wallet,
  d: Deployment,
  seriesId: number,
  turbosIn: bigint,
  slippageBps: number,
  notify: Notify,
) {
  const [quoted] = await pc.readContract({
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "quoteRedeem",
    args: [BigInt(seriesId), turbosIn],
  });
  notify("Selling…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "redeem",
    args: [BigInt(seriesId), turbosIn, (quoted * BigInt(10_000 - slippageBps)) / 10_000n, wallet.address],
  });
  const receipt = await sendAndWait(pc, wallet, request);
  const [redeemed] = parseEventLogs({ abi: turboEngineAbi, eventName: "Redeemed", logs: receipt.logs });
  return { received: redeemed?.args.usdgOut ?? 0n };
}

/** Moves turbos into another series without a DEX trade: pays or receives the difference in the loan. */
export async function rollTurbo(
  pc: PublicClient,
  wallet: Wallet,
  d: Deployment,
  fromId: number,
  toId: number,
  turbosIn: bigint,
  quoted: { usdgOut: bigint; usdgIn: bigint },
  slippageBps: number,
  notify: Notify,
) {
  const maxUsdgIn = quoted.usdgIn === 0n ? 0n : (quoted.usdgIn * BigInt(10_000 + slippageBps)) / 10_000n + 1n;
  const minUsdgOut = (quoted.usdgOut * BigInt(10_000 - slippageBps)) / 10_000n;
  if (maxUsdgIn > 0n) await ensureAllowance(pc, wallet, d.usdg, d.engine, maxUsdgIn, notify);
  notify("Moving the position…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "roll",
    args: [BigInt(fromId), BigInt(toId), turbosIn, maxUsdgIn, minUsdgOut, wallet.address],
  });
  const receipt = await sendAndWait(pc, wallet, request);
  const [rolled] = parseEventLogs({ abi: turboEngineAbi, eventName: "Rolled", logs: receipt.logs });
  return { usdgOut: rolled?.args.usdgOut ?? 0n, usdgIn: rolled?.args.usdgIn ?? 0n };
}

/** Testnet only: the test USDG token lets anyone mint. */
export async function mintTestUsdg(pc: PublicClient, wallet: Wallet, d: Deployment, amount: bigint, notify: Notify) {
  notify("Minting test USDG…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.usdg,
    abi: parseAbi(["function mint(address to, uint256 amount)"]),
    functionName: "mint",
    args: [wallet.address, amount],
  });
  await sendAndWait(pc, wallet, request);
}

export async function depositToVault(pc: PublicClient, wallet: Wallet, d: Deployment, amount: bigint, notify: Notify) {
  await ensureAllowance(pc, wallet, d.usdg, d.vault, amount, notify);
  notify("Depositing…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.vault,
    abi: lpVaultAbi,
    functionName: "deposit",
    args: [amount, wallet.address],
  });
  await sendAndWait(pc, wallet, request);
}

export async function withdrawFromVault(pc: PublicClient, wallet: Wallet, d: Deployment, amount: bigint, notify: Notify) {
  notify("Withdrawing…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.vault,
    abi: lpVaultAbi,
    functionName: "withdraw",
    args: [amount, wallet.address, wallet.address],
  });
  await sendAndWait(pc, wallet, request);
}

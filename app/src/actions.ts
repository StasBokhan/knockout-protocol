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

// ------------------------------------------------------------------ owner

/** Ownable2Step, shared by the engine, vault, oracle, swap adapter and agent guard. */
export const ownableAbi = parseAbi([
  "function owner() view returns (address)",
  "function pendingOwner() view returns (address)",
  "function acceptOwnership()",
]);

/** Accepts the two-step ownership transfer on each contract, one transaction each. */
export async function acceptOwnership(pc: PublicClient, wallet: Wallet, contracts: Address[], notify: Notify) {
  for (const [i, address] of contracts.entries()) {
    notify(`Accepting ownership ${i + 1} of ${contracts.length}…`);
    const { request } = await pc.simulateContract({
      account: wallet.client.account ?? wallet.address,
      address,
      abi: ownableAbi,
      functionName: "acceptOwnership",
    });
    await sendAndWait(pc, wallet, request);
  }
}

export async function setDepositCap(pc: PublicClient, wallet: Wallet, d: Deployment, cap: bigint, notify: Notify) {
  notify("Saving the deposit cap…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.vault,
    abi: lpVaultAbi,
    functionName: "setDepositCap",
    args: [cap],
  });
  await sendAndWait(pc, wallet, request);
}

export async function setDepositsPaused(pc: PublicClient, wallet: Wallet, d: Deployment, paused: boolean, notify: Notify) {
  notify(paused ? "Closing deposits…" : "Opening deposits…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.vault,
    abi: lpVaultAbi,
    functionName: "setDepositsPaused",
    args: [paused],
  });
  await sendAndWait(pc, wallet, request);
}

/** Changes only the open interest cap: the market's other parameters are read and sent back unchanged. */
export async function setOpenInterestCap(pc: PublicClient, wallet: Wallet, d: Deployment, cap: bigint, notify: Notify) {
  const m = await pc.readContract({ address: d.engine, abi: turboEngineAbi, functionName: "marketOf", args: [d.spy] });
  notify("Saving the open interest cap…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "setMarket",
    args: [d.spy, m.maxStaleness, m.executionCostBps, m.maxDeviationBps, m.knockOutDeviationBps, cap],
  });
  await sendAndWait(pc, wallet, request);
}

export async function fundInsurance(pc: PublicClient, wallet: Wallet, d: Deployment, amount: bigint, notify: Notify) {
  await ensureAllowance(pc, wallet, d.usdg, d.engine, amount, notify);
  notify("Adding to the insurance fund…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "fundInsurance",
    args: [amount],
  });
  await sendAndWait(pc, wallet, request);
}

export async function withdrawFees(pc: PublicClient, wallet: Wallet, d: Deployment, amount: bigint, notify: Notify) {
  notify("Withdrawing fees…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "withdrawTreasury",
    args: [wallet.address, amount],
  });
  await sendAndWait(pc, wallet, request);
}

/**
 * Robinhood's 24/5 session runs Sunday 20:00 to Friday 20:00 New York time: Mon 01:00 to Sat 01:00 UTC in winter,
 * Mon 00:00 to Sat 00:00 UTC in summer. The engine counts seconds from Monday 00:00 UTC.
 */
export const SESSION = {
  winter: { open: 3_600, close: 5 * 86_400 + 3_600 },
  summer: { open: 0, close: 5 * 86_400 },
} as const;

export async function setSessionHours(
  pc: PublicClient,
  wallet: Wallet,
  d: Deployment,
  season: keyof typeof SESSION,
  notify: Notify,
) {
  notify(`Switching to New York ${season} time…`);
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "setMarketHours",
    args: [SESSION[season].open, SESSION[season].close, false],
  });
  await sendAndWait(pc, wallet, request);
}

/** Emergency halt: blocks buys, sells and knock-outs on the market until the owner resumes it. */
export async function setTradingPaused(pc: PublicClient, wallet: Wallet, d: Deployment, paused: boolean, notify: Notify) {
  notify(paused ? "Pausing trading…" : "Resuming trading…");
  const { request } = await pc.simulateContract({
    account: wallet.client.account ?? wallet.address,
    address: d.engine,
    abi: turboEngineAbi,
    functionName: "setMarketPaused",
    args: [d.spy, paused],
  });
  await sendAndWait(pc, wallet, request);
}

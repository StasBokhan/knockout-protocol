import { BaseError, ContractFunctionRevertedError, formatUnits } from "viem";

/** A rule the guard would reject, caught before sending a transaction. */
export class PolicyError extends Error {}

/** Turns contract reverts and RPC errors into one sentence an agent can act on. */
export function explainError(e: unknown, usdgDecimals = 6): string {
  if (e instanceof PolicyError) return `Blocked by the guard: ${e.message}.`;

  if (e instanceof BaseError) {
    const revert = e.walk((err) => err instanceof ContractFunctionRevertedError);
    if (revert instanceof ContractFunctionRevertedError) {
      const name = revert.data?.errorName;
      const args = (revert.data?.args ?? []) as readonly unknown[];
      const u = (v: unknown) => `${formatUnits(v as bigint, usdgDecimals)} USDG`;
      const x = (v: unknown) => `${(Number(v as bigint) / 10_000).toFixed(2)}x`;
      switch (name) {
        case "NotAgent":
          return "This agent key is not authorized on the guard.";
        case "AgentExpired":
          return "The agent key has expired. The owner has to renew it.";
        case "GuardPaused":
          return "The owner has paused the guard (kill switch). Nothing can be traded until it is unpaused.";
        case "ZeroAmount":
          return "The amount must be greater than zero.";
        case "ExceedsPerTrade":
          return `${u(args[0])} is above the per-trade limit of ${u(args[1])}.`;
        case "ExceedsDailyLimit":
          return `${u(args[0])} is above what is left of today's limit (${u(args[1])}).`;
        case "UnderlyingNotAllowed":
          return `The owner has not allowed trading this underlying (${String(args[0])}).`;
        case "SeriesNotTradable":
          return `Series ${String(args[0])} is knocked out or inactive.`;
        case "LeverageTooHigh":
          return `Leverage ${x(args[0])} is above this agent's maximum of ${x(args[1])}.`;
        case "CloseNotAllowed":
          return "This agent is not allowed to close positions.";
        case "Slippage":
          return "The price moved more than the allowed slippage. Quote again and retry.";
        case "SeriesKnockedOut":
          return "This series has been knocked out. It can only be redeemed for its residual value.";
        case "SeriesInactive":
          return "New turbos of this series cannot be minted right now.";
        case "ZeroOutput":
          return "This amount would buy zero turbos.";
        case "UnknownSeries":
          return `Series ${String(args[0])} does not exist.`;
        case "NoPrice":
          return "The oracle has no price for this underlying.";
        case "ERC20InsufficientBalance":
          return "Not enough balance for this transaction.";
      }
      if (revert.reason) return `Transaction reverted: ${revert.reason}`;
      if (name) return `Transaction reverted with ${name}.`;
    }
    return e.shortMessage;
  }
  return e instanceof Error ? e.message : String(e);
}

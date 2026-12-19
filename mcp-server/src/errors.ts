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
        case "MarketClosed":
          return "The stock market is closed. Stock tokens trade 24/5 (Sunday 8 pm to Friday 8 pm New York time).";
        case "MarketIsPaused":
          return "Trading in this underlying is paused by the protocol (holiday or incident).";
        case "MarketNotEnabled":
          return "This underlying is not enabled for trading.";
        case "OraclePaused":
          return "The issuer has paused the price feed for a corporate action. Try again after it is processed.";
        case "StalePrice":
          return "The oracle price is too old to trade on. Wait for the next price update.";
        case "OpenInterestCapExceeded":
          return "This amount would exceed the open-interest cap for the underlying. Try a smaller amount.";
        case "ExceedsLendable":
          return "The LP vault does not have enough free liquidity to finance this position. Try a smaller amount.";
        case "ExecutionOutOfBand":
          return "The DEX price is too far from the oracle price, so the trade was refused to protect you and the vault.";
        case "TooMuchIn":
        case "TooLittleOut":
          return "The DEX could not fill within the allowed price band. Try a smaller amount or retry later.";
        case "BarrierTooClose":
          return "The target series' knock-out barrier is too close to the price to roll into. Pick a series with more room.";
        case "RollCostTooHigh":
          return `The roll would cost ${u(args[0])}, more than the ${u(args[1])} allowed. Quote again and retry.`;
        case "NoLiquidity":
        case "PartialFill":
          return "The DEX pools do not have enough liquidity for this amount. Try a smaller amount.";
        case "BarrierNotTouched":
          return "The knock-out barrier has not been touched yet.";
        case "Undercollateralized":
          return "The stock sale would not cover the financing. The series is about to be knocked out.";
        case "PriceOutOfBounds":
        case "InvalidAnswer":
          return "The oracle returned an implausible price, so trading is halted for safety.";
        case "SequencerDown":
        case "SequencerGracePeriod":
          return "The chain's sequencer was recently down. Prices are not trusted until the grace period ends.";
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

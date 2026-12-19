import { BaseError, ContractFunctionRevertedError, UserRejectedRequestError } from "viem";

const MESSAGES: Record<string, string> = {
  MarketClosed: "The stock market is closed. Stock tokens trade 24/5, Sunday 8 pm to Friday 8 pm New York time.",
  MarketIsPaused: "Trading in this stock is paused by the protocol.",
  OraclePaused: "The issuer has paused the price feed for a corporate action. Try again once it is processed.",
  StalePrice: "The price is too old to trade on. Wait for the next price update.",
  SeriesKnockedOut: "This turbo has been knocked out. You can only collect its residual value.",
  SeriesInactive: "This turbo is not open for new buyers.",
  OpenInterestCapExceeded: "This amount would exceed the open-interest cap. Try a smaller amount.",
  ExceedsLendable: "The LP vault does not have enough free liquidity to finance this. Try a smaller amount.",
  ExecutionOutOfBand: "The DEX price is too far from the oracle price, so the trade was refused to protect you.",
  TooMuchIn: "The DEX could not fill within the allowed price range. Try a smaller amount.",
  TooLittleOut: "The DEX could not fill within the allowed price range. Try a smaller amount.",
  Slippage: "The price moved more than allowed. Check the new quote and try again.",
  ZeroOutput: "This amount is too small to buy a turbo.",
  ERC20InsufficientBalance: "Not enough balance for this transaction.",
  ERC20InsufficientAllowance: "Approve USDG first.",
  ERC4626ExceededMaxWithdraw: "That is more than you can withdraw right now: lent funds come back as traders close.",
  ERC4626ExceededMaxDeposit: "Deposits are paused or the vault is full.",
  Undercollateralized: "The stock sale would not cover the financing. The turbo is about to be knocked out.",
  RollCostTooHigh: "Moving this position now costs more than quoted. Check the new quote and try again.",
  NoLiquidity: "The DEX pools do not have enough liquidity for this amount. Try a smaller amount.",
};

/** One sentence that says what went wrong and what to do. */
export function explain(e: unknown): string {
  if (e instanceof BaseError) {
    if (e.walk((err) => err instanceof UserRejectedRequestError)) return "You rejected the transaction in your wallet.";
    const revert = e.walk((err) => err instanceof ContractFunctionRevertedError);
    if (revert instanceof ContractFunctionRevertedError) {
      const name = revert.data?.errorName;
      if (name === "RollRejected") {
        const reason = String(revert.data?.args?.[0] ?? "");
        return `This position cannot be moved there: ${reason}.`;
      }
      if (name && MESSAGES[name]) return MESSAGES[name];
      if (name) return `The transaction was refused (${name}).`;
      if (revert.reason) return revert.reason;
    }
    return e.shortMessage;
  }
  return e instanceof Error ? e.message : String(e);
}

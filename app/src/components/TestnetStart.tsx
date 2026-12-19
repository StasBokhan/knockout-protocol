import { useState } from "react";
import { TESTNET_FAUCET, type Wallet } from "../chain";
import type { UserView } from "../protocol";

/**
 * Testnet onboarding: the three things a new visitor needs before the first trade, in order.
 * Shown until the connected wallet holds test USDG.
 */
export function TestnetStart({
  wallet,
  user,
  busy,
  onConnect,
  onFaucet,
}: {
  wallet: Wallet | null;
  user: UserView | null;
  busy: boolean;
  onConnect: () => void;
  onFaucet: () => void;
}) {
  const [copied, setCopied] = useState(false);
  const connected = Boolean(wallet && user);
  const hasGas = Boolean(user && user.eth > 0n);
  const hasUsdg = Boolean(user && user.usdg > 0n);
  if (hasUsdg) return null;

  const copy = async () => {
    if (!wallet) return;
    try {
      await navigator.clipboard.writeText(wallet.address);
      setCopied(true);
      setTimeout(() => setCopied(false), 2_000);
    } catch {
      // Clipboard can be unavailable (insecure context); the address stays visible to select by hand.
    }
  };

  const state = (done: boolean, current: boolean) => (done ? "done" : current ? "current" : "todo");

  return (
    <section className="testnet-start" aria-label="Start trading on testnet">
      <h2>Start on testnet</h2>
      <p className="subhead">Three steps, about a minute. Everything here uses test tokens with no value.</p>
      <ol>
        <li className={state(connected, !connected)}>
          <span className="step-title">Connect a wallet</span>
          {connected ? (
            <span className="step-note">Connected to Robinhood Chain testnet.</span>
          ) : (
            <>
              <span className="step-note">MetaMask or any browser wallet. The app adds the testnet network for you.</span>
              <button type="button" className="step-action" onClick={onConnect}>
                Connect wallet
              </button>
            </>
          )}
        </li>
        <li className={state(hasGas, connected && !hasGas)}>
          <span className="step-title">Get testnet ETH for gas</span>
          {hasGas ? (
            <span className="step-note">Your wallet has testnet ETH.</span>
          ) : (
            <>
              <span className="step-note">
                Paste your address into Robinhood's faucet. It is free; a few cents of testnet ETH lasts for hundreds of
                trades.
              </span>
              {wallet && (
                <span className="step-address">
                  <code>{wallet.address}</code>
                  <button type="button" className="text-button inline" onClick={copy}>
                    {copied ? "Copied" : "Copy"}
                  </button>
                </span>
              )}
              <a className="step-action" href={TESTNET_FAUCET} target="_blank" rel="noreferrer">
                Open the faucet
              </a>
            </>
          )}
        </li>
        <li className={state(hasUsdg, hasGas && !hasUsdg)}>
          <span className="step-title">Get 10,000 test USDG</span>
          <span className="step-note">Test dollars to buy turbos with or to deposit into the LP vault.</span>
          <button type="button" className="step-action" disabled={!hasGas || busy} onClick={onFaucet}>
            Get 10,000 test USDG
          </button>
        </li>
      </ol>
    </section>
  );
}

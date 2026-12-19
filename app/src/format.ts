const num = (v: number, digits: number) =>
  v.toLocaleString("en-US", { minimumFractionDigits: digits, maximumFractionDigits: digits });

/** USD amount with 18 decimals (prices and levels). */
export const usd = (v: bigint, digits = 2) => num(Number(v) / 1e18, digits);
/** USDG amount with 6 decimals. */
export const usdg = (v: bigint, digits = 2) => num(Number(v) / 1e6, digits);
/** Turbo amount with 18 decimals. */
export const turbos = (v: bigint) => {
  const n = Number(v) / 1e18;
  return n.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: n < 10 ? 4 : 2 });
};
export const pct = (v: number, digits = 1) => `${num(v, digits)}%`;
export const lev = (v: number) => (Number.isFinite(v) ? `${num(v, 1)}x` : "n/a");
export const signedUsdg = (v: bigint) => `${v > 0n ? "+" : v < 0n ? "−" : ""}${usdg(v < 0n ? -v : v)}`;
export const shortAddress = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`;

export function ago(secondsAgo: number): string {
  if (secondsAgo < 45) return "just now";
  if (secondsAgo < 3_600) return `${Math.round(secondsAgo / 60)} min ago`;
  if (secondsAgo < 86_400) return `${Math.round(secondsAgo / 3_600)} h ago`;
  const days = Math.round(secondsAgo / 86_400);
  return `${days} day${days === 1 ? "" : "s"} ago`;
}

/** Parses a user-typed USDG amount ("1,250.5") into 6-decimal units, or null if it is not a positive number. */
export function parseUsdgInput(input: string): bigint | null {
  const clean = input.replace(/[,\s]/g, "");
  if (!/^\d*\.?\d*$/.test(clean) || clean === "" || clean === ".") return null;
  const [whole, frac = ""] = clean.split(".");
  const value = BigInt(whole || "0") * 1_000_000n + BigInt((frac + "000000").slice(0, 6));
  return value > 0n ? value : null;
}

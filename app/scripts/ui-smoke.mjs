// UI smoke test against the fork demo: clicks through the real flows in Chrome and checks the confirmations.
// Needs scripts/fork-demo.sh running and `npm run dev` serving the app.
//   node scripts/ui-smoke.mjs                 (SHOTS=dir saves screenshots of each step)
import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import puppeteer from "puppeteer-core";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const URL = process.env.APP_URL ?? "http://127.0.0.1:5173";
const RPC = process.env.RPC_URL ?? "http://127.0.0.1:8545";
const SHOTS = process.env.SHOTS;
const AGENT_PK = "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"; // Anvil dev key #1
const deployment = JSON.parse(readFileSync(join(ROOT, "app", "public", "deployment.json"), "utf8"));

const market = (...args) => execFileSync("bash", [join(ROOT, "scripts", "market.sh"), ...args], { encoding: "utf8" });
const agent = (sig, ...args) =>
  execFileSync("cast", ["send", "--private-key", AGENT_PK, "--rpc-url", RPC, deployment.guard, sig, ...args], {
    encoding: "utf8",
  });

const browser = await puppeteer.launch({
  executablePath: process.env.CHROME_PATH ?? "/usr/bin/google-chrome",
  headless: true,
  args: ["--no-sandbox", "--disable-gpu"],
});
const page = await browser.newPage();
const errors = [];
page.on("pageerror", (e) => errors.push(e.message));
await page.setViewport({ width: 1440, height: 1000 });
if (SHOTS) mkdirSync(SHOTS, { recursive: true });

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const shot = async (name) => SHOTS && page.screenshot({ path: join(SHOTS, `${name}.png`) });
const toast = async (text) => {
  await page.waitForFunction(
    (t) => [...document.querySelectorAll(".toast")].some((el) => el.textContent.includes(t)),
    { timeout: 90_000 },
    text,
  );
  const all = await page.$$eval(".toast", (els) => els.map((e) => e.textContent));
  return all.find((t) => t.includes(text));
};
const click = (text) => page.locator(`button::-p-text(${text})`).click();
const step = (msg) => console.log(`- ${msg}`);

await page.goto(URL, { waitUntil: "networkidle0" });
await page.waitForSelector(".ladder");
await sleep(2_500);
await shot("1-trade");

step("buy 250 USDG of the selected 10x turbo");
await click("250");
await sleep(2_500);
step(await toast("Bought").catch(async () => (await click("Buy turbo"), toast("Bought"))));
await sleep(2_500);
await shot("2-bought");

step(`market up 3%: ${market("up", "3").split("\n")[1]}`);
await sleep(5_000);
await shot("3-up");
await page.locator(".holdings button::-p-text(Sell)").click();
step(await toast("Sold"));
await sleep(2_500);

step("buy again and move it to lower leverage without a DEX trade");
market("reset");
await sleep(4_000);
await click("250");
await sleep(2_500);
await click("Buy turbo");
step(await toast("Bought"));
await sleep(2_500);
await page.locator(".holdings button::-p-text(Change leverage)").click();
await page.waitForFunction(() => document.querySelector(".roll-panel .primary")?.textContent?.includes("USDG"), {
  timeout: 30_000,
});
await shot("4-roll");
await page.locator(".roll-panel .primary").click();
step(await toast("Moved"));
await sleep(2_500);

step("buy the 10x once more, then a 6% crash knocks it out while the moved position survives");
await click("100");
await sleep(2_500);
await click("Buy turbo");
step(await toast("Bought"));
step(`market down 6%: ${market("down", "6").trim().split("\n").slice(1).join(" | ")}`);
await sleep(5_000);
await shot("5-crash");
await page.locator(".holdings button::-p-text(Collect residual)").click();
step(await toast("Collected"));
await sleep(2_500);
const survivors = await page.$$eval(".holdings tbody tr", (rows) =>
  rows.filter((r) => r.textContent.includes("Change leverage")).map((r) => r.querySelector("th")?.textContent),
);
if (survivors.length !== 1) throw new Error(`expected the moved position to survive, found ${survivors.length}`);
step(`still open: ${survivors[0]}`);
await page.locator(".holdings button::-p-text(Sell)").click();
step(await toast("Sold"));
await sleep(2_000);

step("deposit 1,000 USDG into the LP vault");
await page.locator("nav button::-p-text(Earn)").click();
await sleep(1_500);
await page.locator(".vault-panel .primary").click();
step(await toast("Deposited"));
await sleep(2_500);
await shot("6-earn");

step("the agent trades through its guard");
market("reset");
agent("openTurbo(uint256,uint256,uint256)", "4", "200000000", "0"); // the relisted 10x
agent("openTurbo(uint256,uint256,uint256)", "1", "150000000", "0"); // 5x
await page.locator("nav button::-p-text(Agents)").click();
await sleep(5_000);
await shot("7-agents");

await page.locator("nav button::-p-text(Trade)").click();
await sleep(3_000);
await shot("8-trade-after");

await browser.close();
if (errors.length) {
  console.log(`page errors:\n${errors.join("\n")}`);
  process.exit(1);
}
console.log("UI smoke test passed.");

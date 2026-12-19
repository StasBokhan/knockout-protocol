// Owner-flow smoke test for a fresh mainnet-style deployment on a local fork: the app is driven in Chrome by an
// injected wallet that forwards to the fork (Anvil signs for its unlocked dev accounts).
//   1. the pending owner connects, sees the Owner tab, accepts all contracts in one click,
//   2. adds insurance, deposits in the LP vault, closes deposits, pauses and resumes trading, raises the OI cap,
//   3. a wallet outside the pilot allowlist sees the closed-pilot panel and no Owner tab.
// Needs the fork running, the deployment's app build served at APP_URL, and USDG on OWNER.
//   APP_URL=http://127.0.0.1:4175 RPC_URL=http://127.0.0.1:8549 OWNER=0x... OTHER=0x... node scripts/owner-smoke.mjs
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import puppeteer from "puppeteer-core";

const URL = process.env.APP_URL ?? "http://127.0.0.1:4175";
const RPC = process.env.RPC_URL ?? "http://127.0.0.1:8549";
const OWNER = process.env.OWNER ?? "0x90F79bf6EB2c4f870365E785982E1f101E93b906"; // Anvil dev account #3
const OTHER = process.env.OTHER ?? "0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc"; // Anvil dev account #5
const SHOTS = process.env.SHOTS;

const browser = await puppeteer.launch({
  executablePath: process.env.CHROME_PATH ?? "/usr/bin/google-chrome",
  headless: true,
  args: ["--no-sandbox", "--disable-gpu"],
});
const errors = [];
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const step = (msg) => console.log(`- ${msg}`);
if (SHOTS) mkdirSync(SHOTS, { recursive: true });

/** A page whose window.ethereum is `address`, forwarding every call to the fork. */
async function openAs(address) {
  const page = await browser.newPage();
  page.on("pageerror", (e) => errors.push(e.message));
  await page.setViewport({ width: 1440, height: 1100 });
  await page.evaluateOnNewDocument(
    (rpc, account) => {
      let id = 1;
      window.ethereum = {
        isMetaMask: true,
        on() {},
        removeListener() {},
        async request({ method, params }) {
          if (method === "eth_requestAccounts" || method === "eth_accounts") return [account];
          if (method === "wallet_switchEthereumChain" || method === "wallet_addEthereumChain") return null;
          const res = await fetch(rpc, {
            method: "POST",
            headers: { "content-type": "application/json" },
            body: JSON.stringify({ jsonrpc: "2.0", id: id++, method, params }),
          });
          const body = await res.json();
          if (body.error) throw Object.assign(new Error(body.error.message), body.error);
          return body.result;
        },
      };
    },
    RPC,
    address,
  );
  await page.goto(URL, { waitUntil: "networkidle0" });
  await page.waitForSelector(".masthead");
  return page;
}

const toast = (page, text) =>
  page
    .waitForFunction(
      (t) => [...document.querySelectorAll(".toast")].some((el) => el.textContent.includes(t)),
      { timeout: 90_000 },
      text,
    )
    .then(() => page.$$eval(".toast", (els) => els.map((e) => e.textContent)))
    .then((all) => all.find((t) => t.includes(text)));
const click = (page, text) => page.locator(`button::-p-text(${text})`).click();
/** On a local node the app offers an account picker (demo trader by default); elsewhere a Connect button. */
const connect = async (page) => {
  if (await page.$('select[aria-label="Account"]')) await page.select('select[aria-label="Account"]', "browser");
  else await click(page, "Connect wallet");
};
const shot = (page, name) => SHOTS && page.screenshot({ path: join(SHOTS, `${name}.png`), fullPage: true });
const textOf = (page) => page.evaluate(() => document.body.innerText);

// ---------------------------------------------------------------- the owner
const owner = await openAs(OWNER);
await connect(owner);
await owner.waitForFunction(() => [...document.querySelectorAll("nav button")].some((b) => b.textContent === "Owner"), {
  timeout: 30_000,
});
step("the pending owner sees the Owner tab");
await click(owner, "Owner");
await owner.waitForSelector(".owner-contracts li");
await sleep(1_000);
await shot(owner, "1-owner-pending");
const pendingRows = await owner.$$eval(".owner-contracts .status", (els) => els.map((e) => e.textContent));
if (!pendingRows.every((s) => s === "Waiting for you")) throw new Error(`expected all pending, got ${pendingRows}`);
await click(owner, "Accept all");
step(await toast(owner, "You now own"));
await owner.waitForFunction(
  () => [...document.querySelectorAll(".owner-contracts .status")].every((e) => e.textContent === "Yours"),
  { timeout: 30_000 },
);

await owner.waitForSelector("button::-p-text(Add to insurance)");
await click(owner, "Add to insurance");
step(await toast(owner, "Added 100.00 USDG"));

await click(owner, "Earn");
await owner.waitForSelector(".vault-panel");
await owner.locator(".vault-panel input").fill("1000");
await owner.locator(".vault-panel .primary").click();
step(await toast(owner, "Deposited"));

await click(owner, "Owner");
await owner.waitForSelector("button::-p-text(Close deposits)");
await click(owner, "Close deposits");
step(await toast(owner, "Deposits are closed"));

await click(owner, "Pause trading");
step(await toast(owner, "Trading paused"));
await owner.waitForSelector("button::-p-text(Resume trading)");
await click(owner, "Resume trading");
step(await toast(owner, "Trading resumed"));

const oiInput = await owner.$$(".control-edit input");
await oiInput[1].type("3");
await owner.locator(".control:nth-of-type(2) button::-p-text(Save cap)").click().catch(async () => {
  const buttons = await owner.$$("button::-p-text(Save cap)");
  await buttons[1].click();
});
step(await toast(owner, "Open interest cap is now"));
await sleep(5_000);
await shot(owner, "2-owner-done");
const ownerText = await textOf(owner);
for (const want of ["1,000.00 of 2,000.00 USDG", "Closed", "3.00", "100.00 USDG"]) {
  if (!ownerText.includes(want)) throw new Error(`owner page should show "${want}"`);
}
const done = await owner.$$eval(".owner-steps li.done", (els) => els.length);
step(`pilot checklist: ${done} of 5 done`);

await click(owner, "Trade");
await owner.waitForSelector(".ladder");
await sleep(1_500);
if ((await textOf(owner)).includes("Closed pilot\n")) throw new Error("the owner should be able to trade");
await shot(owner, "3-owner-trade");

// ------------------------------------------------------ someone outside the pilot
const other = await openAs(OTHER);
await connect(other);
await other.waitForSelector(".pilot-gate");
await sleep(1_500);
if (await other.$("nav button::-p-text(Owner)")) throw new Error("an outsider must not see the Owner tab");
step("a wallet outside the allowlist gets the closed-pilot panel");
await shot(other, "4-outsider");
await click(other, "Earn");
await other.waitForFunction(() => document.body.innerText.includes("Closed pilot: deposits are open to the team"));
step("and cannot deposit from the app");

await browser.close();
if (errors.length) {
  console.log(`page errors:\n${errors.join("\n")}`);
  process.exit(1);
}
console.log("owner smoke passed");

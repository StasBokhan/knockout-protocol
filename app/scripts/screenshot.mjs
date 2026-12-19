// Takes a screenshot of the running app with a local Chrome, for docs and posts.
// node scripts/screenshot.mjs [url] [out.png] [width] [height]   (CHROME_PATH overrides the browser)
import puppeteer from "puppeteer-core";

const [, , url = "http://127.0.0.1:5173", out = "screenshot.png", width = "1440", height = "1000"] = process.argv;
const browser = await puppeteer.launch({
  executablePath: process.env.CHROME_PATH ?? "/usr/bin/google-chrome",
  headless: true,
  args: ["--no-sandbox", "--disable-gpu"],
});
const page = await browser.newPage();
const logs = [];
page.on("console", (m) => logs.push(`[${m.type()}] ${m.text()}`));
page.on("pageerror", (e) => logs.push(`[pageerror] ${e.message}`));
await page.setViewport({ width: Number(width), height: Number(height), deviceScaleFactor: 1 });
await page.goto(url, { waitUntil: "networkidle0", timeout: 60_000 });
await page.waitForSelector(".ladder, .terms, .setup", { timeout: 30_000 }).catch(() => {});
await new Promise((r) => setTimeout(r, 3_000));
await page.screenshot({ path: out });
if (logs.length) console.log(logs.slice(0, 20).join("\n"));
await browser.close();

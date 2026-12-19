// Verifies every contract from a deployment on Robinhood Chain's explorer (Blockscout), including the ones created
// inside other contracts (turbo tokens, the token factory, the agent guard). It builds the standard JSON input from
// the Foundry artifacts' metadata and posts it to Blockscout's API, so no compiler download is needed.
//   node scripts/verify-contracts.mjs testnet   (after scripts/testnet-deploy.sh)
//   node scripts/verify-contracts.mjs mainnet   (after scripts/mainnet-deploy.sh; also run by the "Verify mainnet
//                                                contracts" workflow, since the explorer may block some networks)
// What to verify comes from the forge broadcast, or from contracts/deployments/<network>-created.json, the
// committed copy of it (contract names, addresses and init code, all public on-chain anyway).
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..", "contracts");
const NETWORKS = {
  testnet: { explorer: "https://explorer.testnet.chain.robinhood.com", script: "DeployTestnet.s.sol", chainId: 46630 },
  mainnet: { explorer: "https://robinhoodchain.blockscout.com", script: "DeployMainnet.s.sol", chainId: 4663 },
};
const network = process.argv[2] ?? "testnet";
if (!NETWORKS[network]) throw new Error(`usage: verify-contracts.mjs testnet|mainnet`);
const EXPLORER = process.env.EXPLORER_URL ?? NETWORKS[network].explorer;
const BROADCAST = join(ROOT, "broadcast", NETWORKS[network].script, String(NETWORKS[network].chainId), "run-latest.json");
const CREATED = join(ROOT, "deployments", `${network}-created.json`);

/** Artifact of a contract compiled from src/, by name. */
function artifact(name) {
  for (const dir of readdirSync(join(ROOT, "out"))) {
    const file = join(ROOT, "out", dir, `${name}.json`);
    if (!existsSync(file)) continue;
    const a = JSON.parse(readFileSync(file, "utf8"));
    const target = Object.keys(a.metadata.settings.compilationTarget)[0];
    if (target.startsWith("src/")) return { a, target };
  }
  throw new Error(`no artifact for ${name}`);
}

function standardInput(meta) {
  const { compilationTarget, ...settings } = meta.settings;
  return {
    language: "Solidity",
    sources: Object.fromEntries(
      Object.keys(meta.sources).map((path) => [path, { content: readFileSync(join(ROOT, path), "utf8") }]),
    ),
    settings: { ...settings, outputSelection: { "*": { "*": ["abi", "evm.bytecode", "evm.deployedBytecode", "metadata"] } } },
  };
}

async function isVerified(address) {
  const res = await fetch(`${EXPLORER}/api/v2/smart-contracts/${address}`);
  if (!res.ok) return false;
  const body = await res.json();
  return Boolean(body.is_verified);
}

async function verify({ name, address, initCode }) {
  if (await isVerified(address)) return `${name} ${address}: already verified`;
  const { a, target } = artifact(name);
  const creation = a.bytecode.object.replace(/^0x/, "");
  const init = initCode.replace(/^0x/, "");
  if (!init.startsWith(creation)) throw new Error(`${name}: deployed init code does not match the local build`);
  const form = new FormData();
  form.append("compiler_version", `v${a.metadata.compiler.version}`);
  form.append("license_type", "mit");
  form.append("contract_name", name);
  form.append("autodetect_constructor_args", "false");
  form.append("constructor_args", init.slice(creation.length));
  const input = JSON.stringify(standardInput(a.metadata));
  form.append("files[0]", new Blob([input], { type: "application/json" }), `${target.split("/").pop()}.json`);
  const res = await fetch(`${EXPLORER}/api/v2/smart-contracts/${address}/verification/via/standard-input`, {
    method: "POST",
    body: form,
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`${name}: HTTP ${res.status} ${text.slice(0, 200)}`);
  for (let i = 0; i < 30; i++) {
    await new Promise((r) => setTimeout(r, 4_000));
    if (await isVerified(address)) return `${name} ${address}: verified`;
  }
  return `${name} ${address}: submitted, not verified yet (${text.slice(0, 120)})`;
}

/** Every contract the deploy created, from the broadcast (and saved next to the deployment), or the saved copy. */
function createdContracts() {
  if (!existsSync(BROADCAST)) {
    if (!existsSync(CREATED)) throw new Error(`no broadcast at ${BROADCAST} and no ${CREATED}`);
    return JSON.parse(readFileSync(CREATED, "utf8"));
  }
  const run = JSON.parse(readFileSync(BROADCAST, "utf8"));
  const created = [];
  for (const tx of run.transactions) {
    if (tx.transactionType === "CREATE") {
      created.push({ name: tx.contractName, address: tx.contractAddress, initCode: tx.transaction.input });
    }
    for (const c of tx.additionalContracts ?? []) {
      created.push({ name: c.contractName, address: c.address, initCode: c.initCode });
    }
  }
  if (process.env.SAVE_CREATED === "1" || process.env.SAVE_ONLY === "1") {
    writeFileSync(CREATED, JSON.stringify(created, null, 2) + "\n");
  }
  return created;
}

const targets = createdContracts();
if (process.env.SAVE_ONLY === "1") {
  console.log(`saved ${targets.length} contracts to ${CREATED}`);
  process.exit(0);
}

let failed = 0;
for (const t of targets) {
  try {
    console.log(await verify(t));
  } catch (e) {
    failed++;
    console.log(`FAILED ${e.message}`);
  }
}
process.exit(failed ? 1 : 0);

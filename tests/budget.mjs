// Budgets (docs/prd.md, Phase 9): a $1 mission whose two sessions report $1.10
// between them is paused within a minute: both stopped, one inbox card, nothing
// more started. Raise budget queues them again.
//
//   node tests/budget.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0, running: 0});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const report = (name, usd) => fetch(`${it.hooks}/hook/${name}?state=spend`, {method: "POST",
  body: JSON.stringify({cost: {total_cost_usd: usd}}),
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const missions = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;
await fetch(missions, {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({
  apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name: "pricey"},
  spec: {brief: "Do it.", strategy: "parallel", items: ["a", "b", "c"], maxRunning: 2, budget: 1, agent: "claude"}})});
const ours = async () => (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.mission === "pricey");
const running = (list) => list.filter((s) => !["queued", "stopped"].includes(s.state));
check(await until(async () => running(await ours()).length === 2, 20), "two run, one queued");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 3, 30);
await evaluate(`select({kind: "inbox"}); true`);

const [a, b] = running(await ours());
await report(a.name, 0.60);
await sleep(1500);
check(running(await ours()).length === 2, "under budget ($0.60 of $1), both still run");
const start = Date.now();
await report(b.name, 0.50);
check(await until(async () => running(await ours()).length === 0, 60), "past it ($1.10), both are stopped");
console.log(`     (in ${((Date.now() - start) / 1000).toFixed(1)} s)`);
await sleep(2500);
const list = await ours();
check(list.filter((s) => s.state === "queued").length === 1 && running(list).length === 0, "and the queued one doesn't start");
check(await until(async () => (await evaluate(`document.querySelectorAll("#inbox .budget-card").length`)) === 1, 5), "one inbox card says so");
check((await evaluate(`document.querySelector("#inbox .budget-card").textContent`)).includes("≈$1.10 of its $1 budget"), "with what was spent");
check(Number(await evaluate(`document.querySelector('[data-nav="inbox:"] .nav-count').textContent`)) >= 1, "and the inbox counts it");

await evaluate(`window.prompt = () => "5"; document.querySelector('#inbox [data-act="raise budget"]').click(); true`);
check(await until(async () => running(await ours()).length === 2, 20), "Raise budget: they run again");
check(await until(async () => (await evaluate(`document.querySelectorAll("#inbox .budget-card").length`)) === 0, 5), "and the card goes");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

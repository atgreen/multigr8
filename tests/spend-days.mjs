// Spend per day (docs/prd.md, Phase 9): each report adds what was spent since the
// session's last one to today's total, which is kept in the cluster, in the
// ConfigMap multigr8-spend, and shown by day.
//
//   node tests/spend-days.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const report = (name, usd) => fetch(`${it.hooks}/hook/${name}?state=spend`, {method: "POST",
  body: JSON.stringify({cost: {total_cost_usd: usd}}),
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const today = new Date().toISOString().slice(0, 10);
const todays = async () => (await (await fetch(`${it.base}/api/spend`)).json()).days.at(-1);

await report("s-load-0000", 0.40);
await report("s-load-0000", 0.55);   // 0.15 more
await report("s-load-0001", 0.35);
await sleep(500);
const day = await todays();
check(day.day === today && Math.abs(day.usd - 0.90) < 1e-6, `today's spend is what was spent since each last report: 0.40 + 0.15 + 0.35 (${day.usd})`);
const spend = await (await fetch(`${it.base}/api/spend`)).json();
check(spend.days.length === 30 && spend.estimate === true, "30 days, marked as an estimate");
const configMap = `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/configmaps/multigr8-spend`;
check(await until(async () => {
  const response = await fetch(configMap);
  return response.ok && Math.abs(Number((await response.json()).data[today]) - 0.90) < 1e-6;
}, 15), "kept in the cluster, in the ConfigMap multigr8-spend");
check(!fs.existsSync(path.join(it.work, "data", "spend.json")), "not in a file of the GUI's");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 2, 30);
await until(async () => (await evaluate(`document.querySelector("#list-head").textContent`)).includes("≈$"), 5);
await evaluate(`document.querySelector("#list-head").click(); true`);
check(await until(async () => (await evaluate(`document.querySelector("#drawer-title").textContent`)) === "Spend by day", 5),
      "clicking the spend opens Spend by day");
check((await evaluate(`document.querySelector("#drawer-body").textContent`)).includes("≈$0.90"), "with today's ≈$0.90");
check(await evaluate(`document.querySelector('#drawer-body [data-day="${today}"] .spend-bar').style.height === "100%"`),
      "today's bar the tallest");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

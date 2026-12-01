// Spend (docs/prd.md, Phase 9): two sessions of a mission report what they spent
// through their status lines; each shows it, the mission shows the sum, both as
// estimates, and the claim keeps it for a restarted GUI.
//
//   node tests/spend.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 3, running: 3, missions: 1});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const report = (name, usd) => fetch(`${it.hooks}/hook/${name}?state=spend`, {method: "POST",
  body: JSON.stringify({model: {display_name: "Opus"}, cost: {total_cost_usd: usd}, context_window: {total_input_tokens: 1000, total_output_tokens: 200}}),
  headers: {"Content-Type": "application/json",
            Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
// The fake deals sessions to missions in turn: with one mission, all three are in it.
await report("s-load-0000", 0.40);
await report("s-load-0001", 0.35);
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
check(await until(async () => (await sessions()).find((s) => s.name === "s-load-0000").spend?.usd > 0.39, 5),
      "a session keeps what its agent reported");
const mission = (await (await fetch(`${it.base}/api/missions`)).json())[0];
check(Math.abs(mission.spend - 0.75) < 1e-6, `the mission's spend is its sessions' sum (${mission.spend})`);
const claim = await (await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/persistentvolumeclaims/s-load-0000`)).json();
check(JSON.parse(claim.metadata.annotations["multigr8.gr8s.io/spend"] || "{}").usd > 0.39, "and the claim keeps it");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 3, 30);
await evaluate(`select({kind: "mission", key: ${JSON.stringify(mission.name)}}); true`);
check(await until(async () => (await evaluate(`document.querySelector("#list-head").textContent`)).includes("≈$0.75 (estimated)"), 5),
      "the mission's wall shows ≈$0.75, as an estimate");
check(await until(async () => (await evaluate(`document.querySelector('#session-list [data-name="s-load-0000"] .session-meta')?.textContent || ""`)).includes("≈$0.40"), 5),
      "and a tile its session's ≈$0.40");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

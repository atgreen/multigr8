// Capacity (docs/prd.md, Phase 9): on one node of 2 CPUs, four standard sessions
// (half a CPU each) run and a fifth waits; a large one (4 CPUs) waits while no
// node can hold it; stopping one lets the fifth start; the Capacity page shows
// the node, what is free, and its sessions.
//
//   node tests/capacity.mjs
//
// A GUI on the fake API, with nodes, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0, running: 0, nodes: [{name: "n1", cpu: "2", memory: "8Gi"}],
  env: {MULTIGR8_SIZES: JSON.stringify({large: {cpu: "4", memory: "8Gi"}})}});
const call = (method, p, body) => fetch(it.base + p, {method, headers: {Origin: it.base, "Content-Type": "application/json"},
                                                     body: body && JSON.stringify(body)}).then((r) => r.json());
const sessions = () => call("GET", "/api/sessions");
const make = (title, size = "") => call("POST", "/api/sessions", {agent: "bash", title, prompt: "", repo: "", size});

const names = [];
for (let i = 1; i <= 5; i++) names.push((await make(`std ${i}`)).name);
const large = (await make("big one", "large")).name;
const state = async (name) => (await sessions()).find((s) => s.name === name)?.state;
await until(async () => (await sessions()).filter((s) => s.state === "working").length === 4, 15);
await sleep(1500);
const list = await sessions();
check(list.filter((s) => s.state === "working").length === 4, "four standard sessions fit the node's 2 CPUs");
check(list.find((s) => s.name === names[4]).state === "queued", "the fifth waits");
check(list.find((s) => s.name === large).state === "queued", "so does the large one, which no node can hold");

const capacity = await call("GET", "/api/capacity");
const n1 = capacity.nodes[0];
check(capacity.known && n1.name === "n1" && n1.freeCpu === 0 && n1.sessions.length === 4,
      `the capacity API: n1, 0 CPUs free, 4 sessions (${n1.freeCpu}, ${n1.sessions.length})`);

await call("POST", `/api/sessions/${names[0]}/stop`);
check(await until(async () => (await state(names[4])) === "working", 15), "stopping one lets the fifth start");
await sleep(2000);
check((await state(large)) === "queued", "the large one still waits");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 6, 30);
await evaluate(`document.querySelector("#capacity").click(); true`);
check(await until(async () => (await evaluate(`document.querySelector('#drawer-body [data-node="n1"]')?.textContent || ""`)).includes("0 of 2"), 5),
      "the Capacity page shows n1 with 0 of 2 CPUs free");
const row = await evaluate(`document.querySelector('#drawer-body [data-node="n1"] .node-sessions').textContent`);
check(row.includes("std 5") && !row.includes("std 1"), `and the sessions on it (${row})`);
check((await evaluate(`document.querySelector("#drawer-body").textContent`)).includes("1 queued"), "and how many wait");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

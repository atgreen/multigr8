// Per-mission caps and priority (docs/prd.md, Phase 6): a mission of 10 with
// maxRunning 3 never runs more than 3, stopping one starts the next, and when the
// whole GUI is full, a higher-priority mission's queued session starts first.
//
//   node tests/caps.mjs
//
// A GUI on the fake API.
import {sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0, running: 0, env: {MULTIGR8_MAX_RUNNING: "5"}});
const missions = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;
const mission = (name, spec) => fetch(missions, {method: "POST", headers: {"Content-Type": "application/json"},
  body: JSON.stringify({apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name},
                        spec: {brief: `Work on ${name}.`, agent: "claude", ...spec}})});
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
const running = (list, m) => list.filter((s) => s.mission === m && !["queued", "stopped"].includes(s.state)).length;

await mission("capped", {strategy: "parallel", items: Array.from({length: 10}, (_, i) => `item ${i + 1}`), maxRunning: 3});
check(await until(async () => (await sessions()).filter((s) => s.mission === "capped").length === 10, 20), "a mission of 10 makes its 10");
let most = 0;
for (let i = 0; i < 6; i++) { most = Math.max(most, running(await sessions(), "capped")); await sleep(500); }
check(most === 3, `with maxRunning 3, 3 run and the rest queue (at most ${most})`);

const first = (await sessions()).find((s) => s.mission === "capped" && s.state !== "queued");
await fetch(`${it.base}/api/sessions/${first.name}/stop`, {method: "POST", headers: {Origin: it.base}});
check(await until(async () => {
  const list = await sessions();
  return list.find((s) => s.name === first.name).state === "stopped" && running(list, "capped") === 3;
}, 15), "stopping one starts the next");
most = 0;
for (let i = 0; i < 4; i++) { most = Math.max(most, running(await sessions(), "capped")); await sleep(500); }
check(most === 3, `and still no more than 3 (at most ${most})`);

// The GUI's limit is 5: 3 capped and 2 more. Fill it, then queue two missions.
await mission("filler", {strategy: "parallel", items: ["a", "b"]});
await until(async () => running(await sessions(), "filler") === 2, 15);
await mission("low", {strategy: "solo", priority: 0});
await sleep(300);
await mission("urgent", {strategy: "solo", priority: 10});
await until(async () => (await sessions()).filter((s) => ["low", "urgent"].includes(s.mission)).length === 2, 15);
check((await sessions()).filter((s) => ["low", "urgent"].includes(s.mission)).every((s) => s.state === "queued"),
      "with the GUI full, both wait");
const filler = (await sessions()).find((s) => s.mission === "filler");
await fetch(`${it.base}/api/sessions/${filler.name}/stop`, {method: "POST", headers: {Origin: it.base}});
check(await until(async () => running(await sessions(), "urgent") === 1, 15), "a slot frees: the higher priority starts");
check(running(await sessions(), "low") === 0, "before the older, lower one");

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

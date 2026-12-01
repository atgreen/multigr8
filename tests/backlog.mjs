// Backlogs (docs/prd.md, Phase 6): a list of 6 worked through 2 at a time; each
// finished session makes room for the next, a failed item is retried once, and a
// failed retry parks it.
//
//   node tests/backlog.mjs
//
// A GUI on the fake API; agents "finish" and "fail" by their hooks.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0, running: 0});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const hook = (name, state) => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const missions = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;
await fetch(missions, {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({
  apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name: "bl"},
  spec: {brief: "Fix each.", strategy: "backlog", parallel: 2, agent: "claude",
         items: ["one", "two", "three", "four", "five", "six"]}})});
const ours = async () => (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.mission === "bl");
const working = (list) => list.filter((s) => ["starting", "working"].includes(s.state));

check(await until(async () => (await ours()).length === 6, 20), "a backlog of 6 makes its 6");
let most = 0, rounds = 0, handled = new Set();
// Each round: let the two working settle, then finish (or fail, for item three) them.
while (rounds++ < 20) {
  const list = await ours();
  const now = working(list).filter((s) => s.phase === "Running" && !handled.has(s.name));
  most = Math.max(most, working(list).length);
  if (!list.some((s) => ["queued", "starting", "working"].includes(s.state))) break;
  if (now.length === 0) { await sleep(500); continue; }
  const left = list.filter((s) => ["queued", "starting", "working"].includes(s.state)).length;
  // A freed slot refills within a few seconds: hook, then stop, then the queue.
  if (left >= 2) check(await until(async () => working(await ours()).length === 2, 5, 200), `2 working while ${left} remain`);
  for (const s of working(await ours()).filter((s) => s.phase === "Running" && !handled.has(s.name))) {
    handled.add(s.name);
    await hook(s.name, s.name.startsWith("s-bl-3") ? "failed" : "finished");
  }
  await sleep(1500);
}
check(most === 2, `never more than 2 at once (at most ${most})`);
const list = await ours();
check(list.length === 7 && list.some((s) => s.name === "s-bl-3-r"), "the failed item got one retry, and no more");
check(list.every((s) => s.state === "stopped"), "the list is done: everything stopped, workspaces kept");
const status = (await (await fetch(`${missions}/bl`)).json()).status;
check(JSON.stringify(status.parked) === '["three"]', `the twice-failed item is parked (${JSON.stringify(status.parked)})`);

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

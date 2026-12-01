// Scheduled missions (docs/prd.md, Phase 6): a nightly mission last run three days
// ago makes one run now, its latest missed one, named for its date, and not again
// until the next night.
//
//   node tests/schedule.mjs
//
// A GUI on the fake API.
import {sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0, running: 0});
const missions = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;
const ago = new Date(Date.now() - 3 * 86400e3).toISOString().replace(/\.\d+Z$/, "Z");
await fetch(missions, {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({
  apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name: "nightly"},
  spec: {brief: "Update the dependencies.", strategy: "solo", agent: "claude", schedule: "0 0 * * *"},
  status: {lastRun: ago}})});
const today = new Date().toISOString().slice(0, 10).replaceAll("-", "");
const ours = async () => (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.mission === "nightly");

check(await until(async () => (await ours()).length === 1, 15), "a run is due: the mission makes its session");
const [s] = await ours();
check(s.name === `s-nightly-${today}-0000`, `named for the run's date (${s.name})`);
check(s.title.includes(`${today}-0000`), "and titled for it");
await sleep(5000);
check((await ours()).length === 1, "only the latest missed run, and not again until tomorrow");
const status = (await (await fetch(`${missions}/nightly`)).json()).status;
check(status.lastRun === `${today.slice(0, 4)}-${today.slice(4, 6)}-${today.slice(6)}T00:00:00Z`, `status.lastRun (${status.lastRun})`);

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

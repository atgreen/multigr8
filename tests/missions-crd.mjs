// Missions without the Mission resource (multigr8-4h5): the New mission dialog
// says what to install instead of the API's "route not found", the API answers
// 503 with the same words, and once the resource is installed the GUI turns
// Missions on by itself, without a restart.
//
//   node tests/missions-crd.mjs
//
// A GUI on the fake API, which serves no Missions until told to, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1, missionsInstalled: false,
                                 env: {MULTIGR8_RECHECK_SECONDS: "2"}});
const post = (body) => fetch(`${it.base}/api/missions`, {method: "POST", body: JSON.stringify(body),
  headers: {Origin: it.base, "Content-Type": "application/json"}});
const mission = {brief: "Build and test", strategy: "solo", agent: "bash", repo: ""};

await until(async () => !(await (await fetch(`${it.base}/api/missions/status`)).json()).on, 10);
const refused = await post(mission);
const said = (await refused.json()).error || "";
check(refused.status === 503, `creating a mission is refused (${refused.status})`);
check(said.includes("kubectl apply -f deploy/crd.yaml") && !said.includes("route not found"), `saying what to install (${said})`);

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 1, 30);
await evaluate(`$("#new-mission").click(); true`);
check(await until(async () => (await evaluate(`$("#mission-error").textContent`)).includes("deploy/crd.yaml"), 5),
      "the dialog says so as it opens");
check(await evaluate(`$("#mission-create").disabled`), "and Create is off");
await evaluate(`$("#mission-dialog").close(); true`);

it.fake.installMissions();
// As a real API server: fields the CRD doesn't declare are dropped, other strategies refused.
const direct = (spec) => fetch(`${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`,
  {method: "POST", headers: {"Content-Type": "application/json"},
   body: JSON.stringify({apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name: `m-${spec.strategy}`}, spec})});
const pruned = await (await direct({brief: "b", strategy: "solo", bogus: 1, maxRunning: 2})).json();
check(pruned.spec.bogus === undefined && pruned.spec.maxRunning === 2, "the fake API drops a field the CRD lacks, keeps one it has");
check((await direct({brief: "b", strategy: "sideways"})).status === 422, "and refuses a strategy the CRD doesn't allow");
check(await until(async () => (await (await fetch(`${it.base}/api/missions/status`)).json()).on, 15),
      "once the resource is installed, Missions turn on by themselves");
const made = await post(mission);
check(made.status === 201, `and a mission can be made (${made.status})`);
const name = (await made.json()).name;
check(await until(async () => (await (await fetch(`${it.base}/api/missions`)).json()).some((m) => m.name === name), 10),
      "and is listed, so its watch runs");
await evaluate(`$("#new-mission").click(); true`);
check(await until(async () => (await evaluate(`$("#mission-error").textContent`)) === "", 5), "the dialog no longer warns");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// Pipelines (docs/prd.md, Phase 6): a pipeline mission makes one plan session; when
// it finishes, the GUI reads its .multigr8/plan.md and makes one session per item,
// once.
//
//   node tests/pipeline.mjs
//
// A GUI on the fake API, whose exec stands in for the plan file.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
it.fake.onExec(({command}) => command.join(" ").includes("plan.md")
  ? "# Plan\n\n- Add the schema\n- Write the migration\n- Backfill old rows\n" : "");
const missions = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;
await fetch(missions, {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({
  apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name: "db-move"},
  spec: {brief: "Move to Postgres.", strategy: "pipeline", agent: "claude"}})});

const ours = async () => (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.mission === "db-move");
check(await until(async () => (await ours()).length === 1, 20), "a pipeline mission makes one session first");
const [plan] = await ours();
check(plan.name === "s-db-move-plan", `the plan session (${plan.name})`);
await until(async () => (await ours())[0].phase === "Running", 20);
await sleep(1000);
check((await ours()).length === 1, "and nothing else while it plans");

const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
await fetch(`${it.hooks}/hook/${plan.name}?state=finished`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${plan.name}`).digest("base64url")}`}});
check(await until(async () => (await ours()).length === 4, 20), "when it finishes, one session per item of its plan");
const titles = (await ours()).map((s) => s.title).sort();
check(titles.includes("Backfill old rows") && titles.includes("Add the schema"), `titled for the items (${titles.join("; ")})`);
await sleep(4000);
check((await ours()).length === 4, "made once");
const status = (await (await fetch(`${missions}/db-move`)).json()).status;
check(status.plan.length === 3 && status.made.length === 4, "the plan and the sessions are on the mission's status");

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

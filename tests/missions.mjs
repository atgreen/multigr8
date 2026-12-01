// Missions as the GUI sees them (docs/prd.md, Phase 2), against the fake API.
//
//   node tests/missions.mjs
//
// A Mission made in the cluster shows in /api/missions and on the event stream,
// with its project read from its repository, and its removal is announced.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 3});

const missionsUrl = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;

// The event stream, as a tab reads it.
const events = [];
const stream = await fetch(`${it.base}/api/events`);
(async () => {
  const reader = stream.body.getReader();
  let buffer = "";
  for (;;) {
    const {value, done} = await reader.read().catch(() => ({done: true}));
    if (done) return;
    buffer += new TextDecoder().decode(value);
    let end;
    while ((end = buffer.indexOf("\n\n")) >= 0) {
      const block = buffer.slice(0, end);
      buffer = buffer.slice(end + 2);
      const [head, data] = [block.split("\n")[0], block.split("\ndata: ")[1]];
      if (head.startsWith("event: ")) events.push({event: head.slice(7), data: JSON.parse(data)});
    }
  }
})();
check(await until(() => events.some((e) => e.event === "missions"), 10), "the event stream opens with the missions");

const created = await fetch(missionsUrl, {method: "POST", headers: {"Content-Type": "application/json"},
  body: JSON.stringify({apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission",
    metadata: {name: "flaky-tests"},
    spec: {brief: "Fix the flaky tests", strategy: "parallel", items: ["raft", "wal", "snapshot"],
           agent: "claude", repo: "https://github.com/atgreen/gr8s.git"}})});
check(created.status === 201, `the fake API takes a Mission (${created.status})`);

check(await until(async () => (await (await fetch(`${it.base}/api/missions`)).json()).length === 1, 10),
      "/api/missions lists it");
const [mission] = await (await fetch(`${it.base}/api/missions`)).json();
check(mission.name === "flaky-tests" && mission.strategy === "parallel" && mission.items === 3,
      `with its strategy and items (${JSON.stringify(mission)})`);
check(mission.project === "atgreen/gr8s", "and its project, from its repository");
check(events.some((e) => e.event === "mission" && e.data.name === "flaky-tests"), "a mission event announces it");

await fetch(`${missionsUrl}/flaky-tests`, {method: "DELETE"});
check(await until(() => events.some((e) => e.event === "mission-removed" && e.data.name === "flaky-tests"), 10),
      "its removal is announced");
check((await (await fetch(`${it.base}/api/missions`)).json()).length === 0, "and /api/missions forgets it");

// --- The controller (multigr8-bl1.2) ---

const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
const ofMission = async (name) => (await sessions()).filter((s) => s.mission === name);
const makeMission = (name, spec) => fetch(missionsUrl, {method: "POST", headers: {"Content-Type": "application/json"},
  body: JSON.stringify({apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name}, spec})});
const getMission = async (name) => (await fetch(`${missionsUrl}/${name}`)).json();

const items = Array.from({length: 20}, (_, i) => `test ${i + 1}`);
await makeMission("twenty", {brief: "Fix the flaky test named below.", strategy: "parallel", items, agent: "claude"});
check(await until(async () => (await ofMission("twenty")).length === 20, 20), "a 20-item mission makes 20 sessions in one action");
const twenty = await ofMission("twenty");
check(twenty.some((s) => s.title === "test 7"), "each named for its item");

// Reconciling again makes no more, and a session the user deleted stays deleted.
const gone = twenty[0].name;
await fetch(`${it.base}/api/sessions/${gone}`, {method: "DELETE", headers: {Origin: it.base}});
await until(async () => !(await sessions()).some((s) => s.name === gone), 10);
await fetch(`${missionsUrl}/twenty`, {method: "PATCH", headers: {"Content-Type": "application/merge-patch+json"},
  body: JSON.stringify({spec: {size: ""}})});
await sleep(3000);
const after = await ofMission("twenty");
check(after.length === 19 && !after.some((s) => s.name === gone),
      `reconciling again makes none, nor brings back a deleted one (${after.length})`);

// Its status counts its sessions by state, within 2 s of a change.
check(await until(async () => Object.values((await getMission("twenty")).status?.counts || {})
                     .reduce((a, b) => a + b, 0) === 19, 10), "status.counts covers its sessions");
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const hooked = after[0].name;
await fetch(`${it.hooks}/hook/${hooked}?state=needs-input`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${hooked}`).digest("base64url")}`}});
const t0 = Date.now();
check(await until(async () => ((await getMission("twenty")).status?.counts?.["needs-you"] || 0) >= 1, 5, 100),
      `a state change reaches status.counts (${Date.now() - t0} ms; target under 2000)`);
check(Date.now() - t0 < 2000, "within 2 s");

// Best of three: three sessions on the same brief; solo: one.
await makeMission("three-takes", {brief: "Design the onboarding.", strategy: "bestOf", n: 3, agent: "claude"});
await makeMission("just-one", {brief: "Bump the deps.", agent: "claude"});
check(await until(async () => (await ofMission("three-takes")).length === 3, 20), "best of 3 makes 3 sessions");
check(await until(async () => (await ofMission("just-one")).length === 1, 20), "solo makes 1");

// Deleting a mission deletes its sessions.
await fetch(`${missionsUrl}/twenty`, {method: "DELETE"});
check(await until(async () => (await ofMission("twenty")).length === 0, 20), "deleting the mission deletes its sessions");

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

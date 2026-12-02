// A mission has a state, and Pause, Stop and Continue (docs/prd.md, Phase 12;
// multigr8-lck.1): paused, nothing new starts; stopped, its sessions stop too, their
// workspaces kept; Continue starts them again as the caps allow.
//
//   node tests/mission-lifecycle.mjs
//
// A GUI on the fake API; the controls are driven in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
const call = async (method, path, body) => {
  const r = await fetch(it.base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: it.base, ...(body ? {"Content-Type": "application/json"} : {})}});
  return {status: r.status, data: await r.json().catch(() => null)};
};
const mission = async (name) => (await (await fetch(`${it.base}/api/missions`)).json()).find((m) => m.name === name);
const sessionsOf = async (name) => (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.mission === name);
const states = async (name) => (await sessionsOf(name)).map((s) => s.state).sort().join(",");

// One running at a time, three items: one starts, two wait.
const name = (await call("POST", "/api/missions", {brief: "Do three things.", strategy: "parallel", items: ["a", "b", "c"],
                                                  maxRunning: 1, agent: "bash", repo: ""})).data?.name;
check(!!name, `a mission of three, one at a time (${name})`);
check(await until(async () => (await sessionsOf(name)).length === 3, 15), "makes its three sessions");
check(await until(async () => (await mission(name))?.status?.phase === "Running", 15),
      `and is Running (${(await mission(name))?.status?.phase})`);

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(failures ? 1 : 0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);
await evaluate(`select({kind: "mission", key: ${JSON.stringify(name)}})`);
const buttons = () => evaluate(`[...document.querySelectorAll("#mission-summary [data-mission-action]")].map((b) => b.textContent).join(",")`);
const phase = () => evaluate(`document.querySelector("#mission-summary .phase")?.textContent ?? null`);
const click = (verb) => evaluate(`document.querySelector('#mission-summary [data-mission-action="${verb}"]').click()`);
const dot = () => evaluate(`document.querySelector('[data-nav="mission:${name}"] .phase-dot')?.getAttribute("aria-label") ?? null`);

check(await until(async () => (await phase()) === "Running", 10), "the summary says Running");
check(await buttons() === "Pause new sessions,Stop all sessions,Delete…", `with Pause, Stop and Delete (${await buttons()})`);
check(await dot() === "Running", `and the sidebar marks it (${await dot()})`);

// Paused: the running one goes on, nothing new starts.
await click("pause");
check(await until(async () => (await phase()) === "Paused", 10), "Pause: Paused");
check(await buttons() === "Continue,Stop all sessions,Archive,Delete…", `then Continue, Stop, Archive and Delete (${await buttons()})`);
check((await mission(name)).status?.reason?.includes("nothing new starts"), "and says what pausing does");
// Its running session stops, so its cap has room: still nothing starts.
const running = (await sessionsOf(name)).find((s) => s.state === "working");
await call("POST", `/api/sessions/${running.name}/stop`);
check(await until(async () => (await states(name)) === "queued,queued,stopped", 10), `one stops (${await states(name)})`);
await sleep(3000);
check(await states(name) === "queued,queued,stopped", `nothing starts while paused, with room to (${await states(name)})`);

// Stopped: its sessions stop, and Continue starts them again, one at a time.
await call("POST", `/api/sessions/${running.name}/start`);
check(await until(async () => (await states(name)) === "queued,queued,working", 10), "started by hand, it runs");
await click("stop");
check(await until(async () => (await sessionsOf(name)).every((s) => s.state === "stopped"), 15),
      `Stop stops every session (${await states(name)})`);
check(await until(async () => (await buttons()) === "Continue,Archive,Delete…", 10), `then Continue, Archive and Delete, not Pause or Stop (${await buttons()})`);
await click("continue");
check(await until(async () => (await phase()) === "Running", 10), "Continue: Running again");
check(await until(async () => (await sessionsOf(name)).filter((s) => !["queued", "stopped"].includes(s.state)).length === 1, 15),
      `its sessions start again, as its cap allows (${await states(name)})`);

// Counts hold only the states its sessions are in now.
check(await until(async () => {
  const counts = (await mission(name))?.status?.counts || {};
  return !("stopped" in counts) && Object.values(counts).reduce((a, b) => a + b, 0) === 3;
}, 15), `status.counts drops states left (${JSON.stringify((await mission(name))?.status?.counts)})`);

// Archive (multigr8-lck.6): only once it isn't working; then out of the sidebar.
check((await call("POST", `/api/missions/${name}/archive`, {archived: true})).status === 400, "a running mission can't be archived");
await click("stop");
check(await until(async () => (await buttons()) === "Continue,Archive,Delete…", 10), `stopped: Continue, Archive, Delete (${await buttons()})`);
await click("archive");
check(await until(async () => (await phase()) === "Archived", 10), "Archive: Archived");
await evaluate(`select({kind: "view", key: "all"})`);
check(await until(async () => (await dot()) === null, 10), "out of the sidebar");
check(await evaluate(`!!document.querySelector("[data-show-archived]")?.textContent.includes("Archived (1)")`), "behind Archived (1)");
await evaluate(`document.querySelector("[data-show-archived]").click()`);
check(await until(async () => (await dot()) === "Archived", 10), "which lists it again");
check((await sessionsOf(name)).length === 3, "its sessions stay");

// Delete, keeping the sessions as plain ones.
await evaluate(`select({kind: "mission", key: ${JSON.stringify(name)}})`);
await until(async () => (await buttons()).includes("Delete"), 10);
await click("delete");
const dialog = () => evaluate(`document.querySelector("#delete-mission")?.textContent ?? null`);
check(await until(async () => (await dialog())?.includes("It has 3 sessions"), 10), `Delete says what goes (${await dialog()})`);
// A claim of the mission that this GUI hasn't seen, as one made a moment ago: kept too.
const template = it.fake.get("persistentvolumeclaims", (await sessionsOf(name))[0].name);
const unseen = JSON.parse(JSON.stringify(template));
unseen.metadata.name = `s-${name}-unseen`;
unseen.metadata.uid = `uid-${unseen.metadata.name}`;
unseen.metadata.ownerReferences = [{apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", name,
                                    uid: it.fake.get("missions", name).metadata.uid}];
it.fake.putUnseen("persistentvolumeclaims", unseen);
await evaluate(`document.querySelector('#delete-mission [data-choice="keep"]').click()`);
check(await until(async () => !(await mission(name)), 15), "the mission goes");
await sleep(1500);
const kept = it.fake.get("persistentvolumeclaims", unseen.metadata.name);
check(kept && !kept.metadata.ownerReferences && !kept.metadata.labels?.["multigr8.gr8s.io/mission"],
      `a claim the GUI hadn't seen stays, let go (${JSON.stringify(kept?.metadata.ownerReferences)}, ${kept?.metadata.labels?.["multigr8.gr8s.io/mission"]})`);
const names = (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.name.startsWith(`s-${name}`));
await sleep(2000);
const after = (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.name.startsWith(`s-${name}`));
check(after.length === 4 && after.every((s) => !s.mission), `its sessions stay, as plain sessions (${after.length}, ${after.map((s) => s.mission)})`);

// Delete with its sessions.
const other = (await call("POST", "/api/missions", {brief: "Do one thing.", strategy: "solo", agent: "bash", repo: ""})).data?.name;
check(await until(async () => (await sessionsOf(other)).length === 1, 15), "another mission, with a session");
await evaluate(`select({kind: "mission", key: ${JSON.stringify(other)}})`);
await until(async () => (await buttons()).includes("Delete"), 10);
await click("delete");
await until(async () => (await dialog())?.includes("It has 1 session"), 10);
await evaluate(`document.querySelector('#delete-mission [data-choice="all"]').click()`);
check(await until(async () => !(await mission(other)), 15), "goes");
check(await until(async () => !(await (await fetch(`${it.base}/api/sessions`)).json()).some((s) => s.name.startsWith(`s-${other}`)), 15),
      "and its session with it");

it.stop();
console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

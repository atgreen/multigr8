// Rewind (docs/prd.md, Phase 10): a finished turn takes a snapshot, noted on the
// session's claim and timeline; Rewind here in the timeline forks the session as
// of that snapshot; a snapshot it never took is refused.
//
//   node tests/rewind.mjs
//
// A GUI on the fake API, whose exec stands in for the snapshot script and whose
// copier Pods succeed at once, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
// sh -c SCRIPT snapshot STAMP prints STAMP when it has taken the snapshot.
it.fake.onExec(({command}) => command[3] === "snapshot" ? `${command[4]}\n` : "");
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const name = "s-load-0000";
await fetch(`${it.hooks}/hook/${name}?state=finished`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});

const snapshots = async () => (await (await fetch(`${it.base}/api/sessions/${name}/snapshots`)).json());
check(await until(async () => (await snapshots()).length === 1, 10), "a finished turn takes a snapshot, kept on the claim");
const [stamp] = await snapshots();
check(/^\d{8}-\d{6}$/.test(stamp), `stamped with its time (${stamp})`);
const refused = await fetch(`${it.base}/api/sessions/${name}/rewind`, {method: "POST",
  headers: {Origin: it.base, "Content-Type": "application/json"}, body: JSON.stringify({snapshot: "20200101-000000"})});
check(refused.status === 400, "a snapshot it never took is refused");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 2, 30);
await evaluate(`showTimeline(${JSON.stringify(name)}); true`);
check(await until(async () => await evaluate(`!!document.querySelector('#drawer-body button.rewind[data-snapshot="${stamp}"]')`), 5),
      "the timeline shows the snapshot, with Rewind here");
await evaluate(`document.querySelector('#drawer-body button.rewind').click(); true`);
const forkName = () => evaluate(`[...app.sessions.values()].find((s) => s.title === "Load 0 (as of ${stamp})")?.name || ""`);
check(await until(async () => !!(await forkName()), 10), "Rewind here makes a session as of the snapshot");
const fork = await forkName();
check(await until(async () => (await evaluate(`app.sessions.get(${JSON.stringify(fork)})?.phase`)) === "Running", 15),
      "which starts once its copy is restored");
const timeline = await (await fetch(`${it.base}/api/sessions/${name}/timeline`)).json();
check(JSON.stringify(timeline).includes(`rewound it, as of ${stamp}, into ${fork}`), "and the parent's timeline says so");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

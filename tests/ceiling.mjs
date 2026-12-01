// Usage ceilings (multigr8-6lz.2): while the subscription's 5-hour usage is at or
// above the GUI's ceiling (90% here) nothing new starts from the queue, and a held
// session says why; when the window resets, the queue starts it. A mission may set
// a lower ceiling for itself, holding only its own sessions.
//
//   node tests/ceiling.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const report = (five, resetsAt) => fetch(`${it.hooks}/hook/s-load-0000?state=spend`, {method: "POST",
  body: JSON.stringify({rate_limits: {five_hour: {used_percentage: five, resets_at: resetsAt}}}),
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update("hook:s-load-0000").digest("base64url")}`}});
const call = async (method, path, body) => {
  const r = await fetch(it.base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: it.base, ...(body ? {"Content-Type": "application/json"} : {})}});
  return {status: r.status, data: await r.json().catch(() => null)};
};
const session = async (name) => (await (await fetch(`${it.base}/api/sessions`)).json()).find((s) => s.name === name);
const now = () => Math.floor(Date.now() / 1000);

// At 95% of a window that resets in 4 s, a new session waits, saying why.
await report(95, now() + 4);
const held = (await call("POST", "/api/sessions", {agent: "bash", title: "Held", repo: ""})).data.name;
const first = await session(held);
check(first?.state === "queued", `a new session waits above the ceiling (${first?.state})`);
check(/holding: 5-hour usage is at 95%, at or above 90%/.test(first?.detail || ""), `and says why (${first?.detail})`);
check(await until(async () => (await session(held))?.state !== "queued", 15), "once the window resets, it starts");

// A mission's own lower ceiling holds only its sessions.
const later = now() + 5 * 3600;
await report(60, later);
const names = {};
const make = async (key, extra) => {
  const made = await call("POST", "/api/missions", {brief: `Do ${key}.`, strategy: "solo", agent: "bash", repo: "", ...extra});
  names[key] = made.data?.name;
  return made.status;
};
check(await make("frugal", {usageCeiling: 50}) === 201, "a mission with a 50% ceiling");
check(await make("plain", {}) === 201, "and one without");
const ofMission = async (key) => (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.mission === names[key]);
check(await until(async () => (await ofMission("plain")).some((s) => s.state !== "queued"), 15), "at 60%, the plain mission's session starts");
await sleep(1500);
const frugal = await ofMission("frugal");
check(frugal.length === 1 && frugal[0].state === "queued", `the frugal one's waits (${frugal.map((s) => s.state)})`);
check(/at or above 50%/.test(frugal[0]?.detail || ""), `at its own ceiling (${frugal[0]?.detail})`);
const mission = (await (await fetch(`${it.base}/api/missions`)).json()).find((m) => m.name === names.frugal);
check(mission?.usageCeiling === 50, "the mission keeps its ceiling");
check((await call("POST", "/api/missions", {brief: "x", strategy: "solo", agent: "bash", repo: "", usageCeiling: 120})).status === 400,
      "a ceiling above 100% is refused");

// A later window, back under it, starts the held one.
await report(3, later + 5 * 3600);
check(await until(async () => (await ofMission("frugal")).some((s) => s.state !== "queued"), 15), "a new window starts it");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) >= 1, 30);
await evaluate(`$("#new-mission").click(); true`);
check(await until(async () => (await evaluate(`$("#mission-form").usageCeiling?.placeholder`)) === "90", 5),
      "the dialog asks for a usage ceiling, the GUI's own as its hint");
check(!(await evaluate(`!!$("#mission-form").budget`)), "and no longer for dollars");
check(!(await evaluate(`!!document.querySelector(".budget-card")`)), "no budget cards");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

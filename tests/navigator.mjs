// The sidebar navigator (docs/prd.md, Phase 2): its sections' counts match the
// sessions, follow a state change within 2 s, and render inside a frame.
//
//   node tests/navigator.mjs
//
// A GUI on the fake API with 1,000 sessions in 5 missions and 17 projects, in
// headless Chrome. Needs google-chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1000, running: 100, missions: 5});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 1000 &&
                              (await evaluate("app.missions.size")) === 5, 30), "the page knows 1,000 sessions and 5 missions");
await sleep(500);

// What the sidebar says, entry by entry.
// Inbox and Review are counted in the main navigation (multigr8-dmy.4).
const shown = async () => evaluate(`({...Object.fromEntries([...document.querySelectorAll("#navigator .nav-entry:not([data-add-view])")]
  .map((e) => [e.dataset.nav, Number(e.querySelector(".nav-count").textContent)])),
  "inbox:": Number($("#main-inbox-count").textContent || 0), "review:": Number($("#main-review-count").textContent || 0),
  // The built-in views are the Overview's filter bar (multigr8-dmy.5).
  ...Object.fromEntries([...document.querySelectorAll("#filter-bar [data-filter]")]
    .map((b) => ["view:" + b.dataset.filter, Number(b.querySelector(".filter-count").textContent)]))})`);
const sessions = await (await fetch(`${it.base}/api/sessions`)).json();
const expected = {"inbox:": 0, "review:": 0, "view:all": sessions.length};
for (const s of sessions) {
  if (s.state === "needs-you") expected["inbox:"]++;
  if (s.state === "finished") expected["review:"]++;
  if (s.mission) expected[`mission:${s.mission}`] = (expected[`mission:${s.mission}`] || 0) + 1;
  if (s.projectName) expected[`project:${s.projectName}`] = (expected[`project:${s.projectName}`] || 0) + 1;
}
const counts = await shown();
const wrong = Object.entries(expected).filter(([key, n]) => counts[key] !== n);
check(wrong.length === 0, `every count matches /api/sessions${wrong.length ? `: ${JSON.stringify(wrong)}` : ""}`);
check(Object.keys(counts).filter((k) => k.startsWith("project:")).length === 17, "17 projects");
check(Object.keys(counts).filter((k) => k.startsWith("mission:")).length === 5, "5 missions");

// A state change moves the Inbox count within 2 s.
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const target = sessions.find((s) => s.agent === "claude" && s.state === "working").name;
const before = (await shown())["inbox:"];
const t0 = Date.now();
await fetch(`${it.hooks}/hook/${target}?state=needs-input`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${target}`).digest("base64url")}`}});
const moved = await until(async () => (await shown())["inbox:"] === before + 1, 5, 50);
check(moved && Date.now() - t0 < 2000, `Inbox goes ${before} -> ${before + 1} in ${Date.now() - t0} ms (target under 2000)`);

// Rendering the navigator and the list with them takes less than a frame.
const times = await evaluate(`(() => {
  const times = [];
  const names = [...app.sessions.keys()];
  for (let i = 0; i < 20; i++) {
    const name = names[Math.floor(Math.random() * names.length)];
    const s = app.sessions.get(name);
    app.sessions.set(name, {...s, state: s.state === "working" ? "needs-you" : "working"});
    rail.order = null;
    const t = performance.now(); renderRail(); document.body.offsetHeight; times.push(performance.now() - t);
  }
  return times.sort((a, b) => a - b);
})()`);
check(times[10] < 16, `the sidebar renders in ${times[10].toFixed(1)} ms (median; max ${times.at(-1).toFixed(1)}; target under 16)`);

// Choosing a mission shows its sessions alone.
await evaluate(`document.querySelector('#navigator [data-nav="mission:mission-2"]').click(); true`);
await sleep(200);
const listed = await evaluate(`[...document.querySelectorAll("#session-list li")].map((li) => app.sessions.get(li.dataset.name).mission)`);
check(listed.length > 0 && listed.every((m) => m === "mission-2"), `choosing a mission lists its sessions alone (${listed.length} rows shown)`);
check((await evaluate(`document.querySelector("#list-head").textContent`)).startsWith(`Mission: ${await evaluate(`missionTitle("mission-2")`)} · 200`),
      "the list says what it shows, and how many");

// A collapsed section and the choice outlast a reload.
await evaluate(`document.querySelector('#navigator [data-section="projects"]').click(); true`);
await cdp("Page.reload");
await until(async () => (await evaluate("app.sessions.size")) === 1000, 30);
await sleep(300);
check(await evaluate(`!document.querySelector('#navigator [data-nav^="project:"]')`), "a collapsed section stays collapsed after a reload");
check(await evaluate(`app.selection.kind === "mission" && app.selection.key === "mission-2"`), "and the choice stays");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

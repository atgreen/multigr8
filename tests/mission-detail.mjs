// A mission's detail (multigr8-dmy.9): a summary line like "3 of 8 complete · 2
// working · 1 needs attention · 2 queued", one table by work item (each row to its
// session or its changes, items not started listed), Compare once two results of a
// best-of-N are marked, and Pause new sessions apart from Stop all sessions.
//
//   node tests/mission-detail.mjs
//
// A GUI on the fake API, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
const call = async (method, path, body) => {
  const r = await fetch(it.base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: it.base, ...(body ? {"Content-Type": "application/json"} : {})}});
  return {status: r.status, data: await r.json().catch(() => null)};
};
const parallel = (await call("POST", "/api/missions", {brief: "Fix the tests", strategy: "parallel", items: ["raft", "wal", "dns"],
                                                       maxRunning: 1, agent: "bash", repo: ""})).data?.name;
const best = (await call("POST", "/api/missions", {brief: "Three takes", strategy: "bestOf", n: 3, agent: "bash", repo: ""})).data?.name;
const sessionsOf = async (m) => (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.mission === m);
check(await until(async () => (await sessionsOf(parallel)).length === 3 && (await sessionsOf(best)).length === 3, 20), "two missions, three sessions each");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Emulation.setDeviceMetricsOverride", {width: 1600, height: 1000, deviceScaleFactor: 1, mobile: false});
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);
await evaluate(`select({kind: "mission", key: ${JSON.stringify(parallel)}})`);
await until(async () => await evaluate(`!$("#mission-summary").hidden`), 5);
await sleep(500);

// The summary line.
const line = await evaluate(`$(".mission-counts").textContent`);
check(/^0 of 3 complete · /.test(line) && /\d+ working/.test(line) && /\d+ queued/.test(line), `a summary line (${line})`);
// One table by work item.
check(await evaluate(`$("#session-list").classList.contains("table") && !$("#table-head").hidden`), "its items are a table");
const titles = await evaluate(`[...document.querySelectorAll("#session-list li .session-title")].map((e) => e.textContent).sort().join()`);
check(titles === "dns,raft,wal", `one row per item, by its title (${titles})`);
// A row's Changes.
const first = await evaluate(`document.querySelector("#session-list li").dataset.name`);
await evaluate(`document.querySelector("#session-list li .open-changes").click(); true`);
check(await until(async () => await evaluate(`app.panes.find((p) => p.name === ${JSON.stringify(first)})?.element.querySelector("[data-tab][aria-selected=true]")?.dataset.tab`) === "changes", 5),
      "a row's Changes opens its changes");
await evaluate(`$("#show-overview").click(); true`);
// Items not started: listed by title.
await evaluate(`(() => { const m = app.missions.get(${JSON.stringify(parallel)});
  app.missions.set(m.name, {...m, work: [...m.work, {session: "s-later-9", title: "the plan's fourth step"}]}); missionView.key = null; renderRail(); })()`);
check((await evaluate(`$(".mission-unstarted")?.textContent ?? ""`)).includes("Not started (1)") &&
      (await evaluate(`$(".mission-unstarted").textContent`)).includes("the plan's fourth step"), "items not started are listed");
// Pause new sessions, Stop all sessions: their words and what they keep.
const buttons = await evaluate(`[...document.querySelectorAll("#mission-summary [data-mission-action]")].map((b) => [b.textContent, b.title])`);
const pause = buttons.find(([t]) => t === "Pause new sessions"), stop = buttons.find(([t]) => t === "Stop all sessions");
check(!!pause && /already running go on/.test(pause[1]), `Pause says its scope (${pause?.[1]})`);
check(!!stop && /workspaces are kept/.test(stop[1]), `Stop says workspaces are kept (${stop?.[1]})`);

// Best of N: Compare once two results are marked, comparing those.
await evaluate(`select({kind: "mission", key: ${JSON.stringify(best)}})`);
await sleep(400);
check(await evaluate(`$("#compare").hidden`), "Compare waits for two marked results");
const takes = await evaluate(`railOrder()`);
await evaluate(`app.marked.add(${JSON.stringify(takes[0])}); scheduleRail(); true`);
await sleep(200);
check(await evaluate(`$("#compare").hidden`), "one isn't enough");
await evaluate(`app.marked.add(${JSON.stringify(takes[1])}); scheduleRail(); true`);
await sleep(200);
check(await evaluate(`!$("#compare").hidden && $("#compare").textContent === "Compare 2 results"`), "two are: Compare 2 results");
await evaluate(`$("#compare").click(); true`);
check(await until(async () => await evaluate(`document.querySelectorAll("#drawer-body table.compare tbody tr, #drawer-body .compare tr").length >= 2`), 10),
      "it compares them");
const compared = await evaluate(`$("#drawer-body").textContent`);
check(!compared.includes(await evaluate(`titleOf(app.sessions.get(${JSON.stringify(takes[2])}))`)) ||
      (await evaluate(`titleOf(app.sessions.get(${JSON.stringify(takes[2])}))`)) === (await evaluate(`titleOf(app.sessions.get(${JSON.stringify(takes[0])}))`)),
      "and only them");

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

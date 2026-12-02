// Bulk actions (docs/prd.md, Phase 4): marked sessions get one action at once, after
// a count; a broadcast to 50 reaches all 50.
//
//   node tests/bulk.mjs
//
// A GUI on the fake API with 60 sessions, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 60, running: 60});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 60, 30), "the page knows the 60 sessions");
await evaluate(`select({kind: "view", key: "all"}); true`);
await sleep(300);

// Shift-click marks; Escape clears.
const tiles = JSON.parse(await evaluate(`JSON.stringify([...document.querySelectorAll("#session-list li")].slice(0, 3)
  .map((li) => { const r = li.getBoundingClientRect(); return {x: r.left + 120, y: r.top + r.height / 2}; }))`));
for (const {x, y} of tiles) {
  for (const type of ["mousePressed", "mouseReleased"]) {
    await cdp("Input.dispatchMouseEvent", {type, x, y, button: "left", clickCount: 1, modifiers: 8});
  }
}
await sleep(200);
check(await evaluate(`app.marked.size`) === 3 && await evaluate(`app.view`) === "wall", "shift-click marks three tiles, opening none");
check((await evaluate(`document.querySelector("#bulk").textContent`)).startsWith("3 marked"), "the bar says how many are marked");
await cdp("Input.dispatchKeyEvent", {type: "keyDown", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27});
await sleep(200);
check(await evaluate(`app.marked.size`) === 0, "Escape clears them");
await evaluate(`document.querySelector("#select-all").click(); true`);
check(await evaluate(`app.marked.size`) === 60, "Select all marks every session shown");

// A broadcast to 50.
await evaluate(`window.confirm = () => true; window.prompt = () => "Please rebase onto main."; true`);
const fifty = await evaluate(`[...app.sessions.keys()].sort().slice(0, 50)`);
await evaluate(`app.marked = new Set(${JSON.stringify(fifty)}); scheduleRail(); true`);
await sleep(200);
await evaluate(`document.querySelector('[data-bulk="Broadcast"]').click(); true`);
const reached = await until(() => new Set(it.fake.execs().filter((e) => e.command.includes("Please rebase onto main."))
                                            .map((e) => e.pod)).size === 50, 20, 200);
check(reached, `a broadcast to 50 types into all 50 (${new Set(it.fake.execs().filter((e) => e.command.includes("Please rebase onto main.")).map((e) => e.pod)).size})`);
check(!it.fake.execs().some((e) => e.command.includes("Please rebase onto main.") && !fifty.includes(e.pod)), "and into none of the rest");

// Move them to a mission.
await evaluate(`window.prompt = () => "batch-1"; document.querySelector('[data-bulk="Move to mission"]').click(); true`);
check(await until(async () => (await evaluate(`[...app.sessions.values()].filter((s) => s.mission === "batch-1").length`)) === 50, 20),
      "Move to mission relabels all 50");

// Stop ten.
const ten = fifty.slice(0, 10);
const before = it.fake.stats()["delete pods"] || 0;
await evaluate(`app.marked = new Set(${JSON.stringify(ten)}); scheduleRail(); true`);
await sleep(200);
await evaluate(`document.querySelector('[data-bulk="Stop"]').click(); true`);
check(await until(() => (it.fake.stats()["delete pods"] || 0) - before === 10, 20, 200), "Stop on ten stops each of them");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

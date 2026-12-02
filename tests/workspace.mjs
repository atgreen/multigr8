// A session's workspace (multigr8-dmy.6): a header with its title, repository, agent
// and workspace; Terminal, Changes, Activity and Network as tabs in the pane; a
// session opened beside another on purpose, the split resized, a pane maximized,
// panes stacked when side by side would clip the text; and the terminal's scroll
// position kept across Overview and Workspace.
//
//   node tests/workspace.mjs
//
// A GUI on the fake API (100 sessions), in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Emulation.setDeviceMetricsOverride", {width: 1600, height: 1000, deviceScaleFactor: 1, mobile: false});
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);
await evaluate(`select({kind: "view", key: "all"})`);
await sleep(300);
const [a, b] = await evaluate(`railOrder().slice(0, 2)`);

// One generous pane by default.
await evaluate(`openInPane(${JSON.stringify(a)})`);
await until(async () => await evaluate(`app.view === "panes"`), 5);
check(await evaluate(`app.layout === 1 && app.panes.length === 1`), "a session opens in one pane");
const pane = `app.panes[0].element`;
check(await evaluate(`${pane}.querySelector(".pane-title").textContent === titleOf(app.sessions.get(${JSON.stringify(a)}))`), "its header has its title");
const meta = await evaluate(`${pane}.querySelector(".pane-meta").textContent`);
check(/workspace online/.test(meta) && meta.includes(await evaluate(`app.sessions.get(${JSON.stringify(a)}).agent`)), `its agent and workspace (${meta})`);
check(await evaluate(`!!${pane}.querySelector(".badge[data-agent-state], .badge[data-workspace-state]")`), "and its state badge");

// Tabs.
const tabs = await evaluate(`[...${pane}.querySelectorAll("[data-tab]")].map((t) => t.dataset.tab).join()`);
check(tabs === "terminal,changes,activity,network", `Terminal, Changes, Activity and Network tabs (${tabs})`);
check(await evaluate(`${pane}.querySelector('[data-tab="terminal"]').getAttribute("aria-selected") === "true" && !${pane}.querySelector(".terminal-host").hidden`),
      "Terminal first");
for (const [tab, title] of [["changes", "Review"], ["activity", "Timeline"], ["network", "Network"]]) {
  await evaluate(`${pane}.querySelector('[data-tab="${tab}"]').click(); true`);
  await until(async () => (await evaluate(`${pane}.querySelector(".panel-title").textContent`)).startsWith(title), 5);
  check(await evaluate(`!${pane}.querySelector(".pane-panel").hidden && ${pane}.querySelector(".terminal-host").hidden
                        && ${pane}.querySelector('[data-tab="${tab}"]').getAttribute("aria-selected") === "true"`),
        `${tab} shows in the pane, in place of the terminal`);
  check(await evaluate(`!$("#drawer").open`), `${tab} needs no drawer`);
}
await evaluate(`${pane}.querySelector('[data-tab="terminal"]').click(); true`);
check(await evaluate(`${pane}.querySelector(".pane-panel").hidden && !${pane}.querySelector(".terminal-host").hidden`), "and back to the terminal");

// Open beside, on purpose.
await evaluate(`openBeside(${JSON.stringify(b)})`);
await until(async () => await evaluate(`app.panes.length === 2`), 5);
check(await evaluate(`app.layout === 2 && app.panes.map((p) => p.name).join() === ${JSON.stringify(`${a},${b}`)}`), "Open beside makes room and keeps the first");
check(await evaluate(`!$("#panes").classList.contains("stacked")`), "side by side at 1600 wide");
// The split: dragged by keyboard here.
await until(async () => await evaluate(`!!$("#split-handle")`), 3);
const before = await evaluate(`app.panes[0].element.getBoundingClientRect().width`);
await evaluate(`$("#split-handle").dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowRight", bubbles: true})); true`);
await sleep(300);
const after = await evaluate(`app.panes[0].element.getBoundingClientRect().width`);
check(after > before + 20, `the split resizes (${Math.round(before)} -> ${Math.round(after)} px)`);
// Maximize and back.
await evaluate(`app.panes[1].element.querySelector('[data-action="maximize"]').click(); true`);
await sleep(200);
check(await evaluate(`getComputedStyle(app.panes[0].element).display === "none" && app.panes[1].element.getBoundingClientRect().width > 1000`),
      "maximize fills the workspace with one pane");
await evaluate(`app.panes[1].element.querySelector('[data-action="maximize"]').click(); true`);
await sleep(200);
check(await evaluate(`getComputedStyle(app.panes[0].element).display !== "none"`), "and puts it back");

// Too narrow to read side by side: stacked.
await cdp("Emulation.setDeviceMetricsOverride", {width: 1000, height: 1000, deviceScaleFactor: 1, mobile: false});
await evaluate(`fitAll(); true`);
await sleep(300);
check(await evaluate(`$("#panes").classList.contains("stacked")`), "at 1000 wide, two panes stack");
const [r0, r1] = await evaluate(`app.panes.map((p) => { const r = p.element.getBoundingClientRect(); return {left: r.left, top: r.top}; })`);
check(r0.left === r1.left && r1.top > r0.top, "one above the other");
await cdp("Emulation.setDeviceMetricsOverride", {width: 1600, height: 1000, deviceScaleFactor: 1, mobile: false});

// The terminal's scroll position survives Overview and back.
const hasTerm = await until(async () => await evaluate(`!!app.panes[0].term`), 10);
if (hasTerm) {
  // The fake's terminal socket drops and reconnects, and a reconnect resets the
  // terminal; a real session's stays up. Hold this one still to test the switch alone.
  await evaluate(`(() => { const p = app.panes[0]; window.connect = () => {};
    if (p.socket) { p.socket.onclose = null; p.socket.onmessage = null; } })(); true`);
  // Written and scrolled at once: the fake's terminal redraws its screen when it likes.
  const at = await evaluate(`new Promise((done) => { const t = app.panes[0].term;
    t.write(Array.from({length: 400}, (_, i) => "line " + i).join("\\r\\n") + "\\r\\n", () => { t.scrollToLine(120); done(t.buffer.active.viewportY); }); })`);
  await evaluate(`$("#show-overview").click(); true`);
  await sleep(200);
  await evaluate(`$("#view-toggle").click(); true`);
  await sleep(400);
  const back = await evaluate(`app.panes[0].term.buffer.active.viewportY`);
  check(at === 120 && back === at, `the terminal is where it was (${at} -> ${back})`);
  check(await evaluate(`app.panes[0].name`) === a, "and the same session is selected");
} else {
  console.log("SKIP: no terminal (xterm didn't load)");
}

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

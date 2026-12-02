// The look (multigr8-dmy.11, multigr8-dmy.13): Inter and IBM Plex Mono served from the
// GUI itself, the palette's blue accent on the primary action, a visible keyboard focus,
// each state badge with a mark beside its word; rows on hairlines with a state bar,
// their next action readable in full, under headings that line up with their cells.
//
//   node tests/look.mjs
//
// A GUI on the fake API, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100});
for (const f of ["inter-latin-400-normal", "inter-latin-600-normal", "ibm-plex-mono-latin-400-normal", "ibm-plex-mono-latin-600-normal"]) {
  const r = await fetch(`${it.base}/static/${f}.woff2`);
  check(r.ok && r.headers.get("content-type") === "font/woff2" && (await r.arrayBuffer()).byteLength > 10000, `${f} is served as font/woff2`);
}
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Emulation.setEmulatedMedia", {features: [{name: "prefers-color-scheme", value: "light"}]});
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);
await sleep(500);
check(await evaluate(`document.fonts.check('14px "Inter"') && document.fonts.check('13px "IBM Plex Mono"')`), "both fonts load");
check((await evaluate(`getComputedStyle(document.body).fontFamily`)).startsWith('"Inter"') || (await evaluate(`getComputedStyle(document.body).fontFamily`)).startsWith("Inter"),
      `the interface is in Inter (${await evaluate(`getComputedStyle(document.body).fontFamily`)})`);
check(await evaluate(`getComputedStyle($("#new-session")).backgroundColor`) === "rgb(59, 91, 219)", "the primary action is blue");
check(await evaluate(`getComputedStyle(document.body).backgroundColor`) === "rgb(247, 248, 250)", "on cool off-white");

// The table: hairline rows, a bar for the states that want you, actions in full.
await cdp("Emulation.setDeviceMetricsOverride", {width: 1600, height: 1000, deviceScaleFactor: 1, mobile: false});
await evaluate(`select({kind: "view", key: "all"})`);
await sleep(300);
await evaluate(`(() => { const names = railOrder();
  app.sessions.set(names[0], {...app.sessions.get(names[0]), state: "needs-you", agentState: "awaiting", approvals: [{host: "pypi.org"}], since: new Date().toISOString()});
  app.sessions.set(names[1], {...app.sessions.get(names[1]), state: "needs-you", agentState: "awaiting", detail: "Which branch?", since: new Date().toISOString()});
  scheduleRail(); })()`);
await sleep(500);
const row = await evaluate(`(() => { const li = [...document.querySelectorAll("#session-list.table > li")].find((l) => l.querySelector(".row-action"));
  const s = getComputedStyle(li), bar = getComputedStyle(li, "::before"), b = li.querySelector(".row-action");
  return {top: s.borderTopWidth, bottom: s.borderBottomWidth, bar: bar.backgroundColor, label: b.textContent, fits: b.scrollWidth <= b.clientWidth}; })()`);
check(row.top === "0px" && row.bottom === "1px", `a row is a hairline, not a box (${row.top}/${row.bottom})`);
check(row.bar === "rgb(194, 65, 12)", `a row that wants you has an amber bar (${row.bar})`);
check(row.fits, `its next action reads in full (${row.label})`);
const offsets = await evaluate(`(() => { const head = [...$("#table-head").children].map((c) => c.getBoundingClientRect().left);
  const cells = [...document.querySelector("#session-list.table > li").children].filter((c) => c.classList.contains("cell")).map((c) => c.getBoundingClientRect().left);
  return head.map((x, i) => Math.round(Math.abs(x - cells[i]))); })()`);
check(offsets.every((d) => d <= 2), `the headings line up with their cells (${offsets})`);
// A visible focus.
await evaluate(`$("#palette-button").focus({focusVisible: true}); true`);
await cdp("Input.dispatchKeyEvent", {type: "keyDown", key: "Tab", code: "Tab", windowsVirtualKeyCode: 9});
await cdp("Input.dispatchKeyEvent", {type: "keyUp", key: "Tab", code: "Tab", windowsVirtualKeyCode: 9});
await sleep(100);
check(await evaluate(`(() => { const s = getComputedStyle(document.activeElement); return s.outlineStyle === "solid" && parseFloat(s.outlineWidth) >= 2; })()`),
      `keyboard focus is outlined (${await evaluate(`document.activeElement?.id`)})`);
// A state is a word and a mark.
const mark = await evaluate(`(() => { const b = stateBadge({name: "x", state: "working", workspaceState: "online", agentState: "working"});
  document.body.append(b); const m = getComputedStyle(b, "::before").content; b.remove(); return m; })()`);
check(mark === '"●"', `a badge has its mark (${mark})`);
// The terminal font.
await evaluate(`openInPane(railOrder()[0])`);
check(await until(async () => (await evaluate(`app.panes[0]?.term?.options.fontFamily || ""`)).startsWith("'IBM Plex Mono'"), 10), "terminals are in IBM Plex Mono");

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

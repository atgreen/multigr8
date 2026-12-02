// Before the first sessions snapshot (multigr8-154), the page says it is loading,
// or reconnecting, instead of showing zero sessions.
//
//   node tests/loading.mjs
//
// A GUI on the fake API, in headless Chrome. Needs google-chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 10, running: 2, missions: 1});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {evaluate, cdp} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.loaded && app.sessions.size")) === 10, 30), "the snapshot lands");
await sleep(300);

const look = () => evaluate(`(() => { renderRail(); return {
  empty: document.querySelector("#rail-empty").hidden ? null : document.querySelector("#rail-empty").textContent,
  counts: [...document.querySelectorAll("#navigator .nav-count")].map((e) => e.textContent)}; })()`);

let seen = await look();
check(seen.empty === null, "loaded, the list hides its empty note");
check(seen.counts.every((c) => /^\d+$/.test(c)), `loaded, counts are numbers: ${seen.counts.slice(0, 4)}`);

await evaluate(`app.loaded = false; app.connection = "connecting"`);
seen = await look();
check(seen.empty === "Loading sessions…", `before the snapshot, the list says ${JSON.stringify(seen.empty)}`);
check(seen.counts.length > 0 && seen.counts.every((c) => c === "…"), "before the snapshot, no count claims zero");

await evaluate(`app.connection = "reconnecting"`);
seen = await look();
check(seen.empty === "Reconnecting to the server…", `cut off before it, the list says ${JSON.stringify(seen.empty)}`);

await evaluate(`(() => { app.selection = {kind: "inbox", key: ""}; renderRail(); })()`);
const inbox = await evaluate(`document.querySelector("#inbox .inbox-zero")?.textContent`);
check(inbox === "Reconnecting to the server…", `the inbox doesn't say "Nothing needs you." yet: ${JSON.stringify(inbox)}`);

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

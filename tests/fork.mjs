// Fork (docs/prd.md, Phase 10): forking a session makes a new one, stopped until a
// copier Pod has copied the parent's claim into its own, then started; the parent
// is untouched and keeps running.
//
//   node tests/fork.mjs
//
// A GUI on the fake API, whose copier Pods succeed at once, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 2, 30);
await evaluate(`showView("panes"); openInPane("s-load-0000"); true`);
const ran = await evaluate(`(async () => {
  openPalette();
  const i = palette.shown.findIndex((x) => x.label === "Fork this session");
  if (i < 0) { $("#palette").close(); return false; }
  runPalette(i); return true;
})()`);
check(ran, "the palette offers Fork this session for the focused pane");
const forkName = () => evaluate(`[...app.sessions.values()].find((s) => s.title === "Load 0 (fork)")?.name || ""`);
await until(async () => !!(await forkName()), 10);
const fork = await forkName();
check(!!fork, `a fork is made (${fork})`);
const pods = async () => (await (await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/pods`)).json()).items;
check(await until(async () => (await evaluate(`app.sessions.get(${JSON.stringify(fork)})?.phase`)) === "Running", 15),
      "once its copy is made, the fork runs");
check(!(await pods()).some((p) => p.metadata.name === `${fork}-copy`), "and the copier is gone");
const claim = await (await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/persistentvolumeclaims/${fork}`)).json();
check(claim.metadata.annotations["multigr8.gr8s.io/forked-from"] === "s-load-0000", "it says what it was forked from");
check((await evaluate(`app.sessions.get("s-load-0000").phase`)) === "Running", "the parent is untouched, still running");
const timeline = await (await fetch(`${it.base}/api/sessions/s-load-0000/timeline`)).json();
check(JSON.stringify(timeline).includes(`forked it into ${fork}`), "and its timeline says so");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// A session without a title reads as what it is, not a generated name
// (multigr8-a6s), and the name stays on the tile to search by.
//
//   node tests/titles.mjs
//
// A GUI on the fake API, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);

const title = (s) => evaluate(`titleOf(${JSON.stringify(s)})`);
check(await title({name: "s-x", title: "Fix it", brief: "b"}) === "Fix it", "a title wins");
check(await title({name: "s-x", brief: "Write life.c and test it"}) === "Write life.c and test it", "then the prompt's first line");
check(await title({name: "s-x", branch: "multigr8/fix"}) === "multigr8/fix", "then the branch");
check(await title({name: "s-x", agent: "claude", projectName: "libffi"}) === "Claude in libffi", "then agent and project");
const now = new Date().toISOString();
check((await title({name: "s-x", agent: "bash", created: now})).startsWith("Bash shell, started "), "then agent and start time");
check(await title({name: "s-x"}) === "s-x", "the name only when nothing else is known");

const meta = await evaluate(`(() => { const s = [...app.sessions.values()][0];
  return railRowContent({...s, title: null}).find((e) => e.className === "session-meta").textContent; })()`);
check(meta.includes("s-"), `the tile still shows the name: ${meta}`);

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

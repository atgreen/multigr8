// A row that wants you says why and for how long (multigr8-6h3), and a quiet
// shell reads Idle, not Needs you.
//
//   node tests/attention.mjs
//
// A GUI on the fake API, in headless Chrome. Needs google-chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 3, running: 3, missions: 0});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.loaded")) === true, 30), "the page loads");

const ago = (minutes) => new Date(Date.now() - minutes * 60000).toISOString();
const note = (s) => evaluate(`attentionNote(${JSON.stringify(s)})`);
check(await note({state: "needs-you", detail: "Asks which branch", since: ago(5)}) === "Asks which branch · for 5 min",
      "a question says what and how long");
check(await note({state: "needs-you", since: ago(0)}) === "Waiting for your answer · just now", "with no detail, a plain reason");
check((await note({state: "needs-you", approvals: [{host: "ghcr.io"}], since: ago(3)})) === "Wants to reach ghcr.io · for 3 min",
      "an approval names the host");
check((await note({state: "stuck", lastLine: "npm test", since: ago(12)})) === "No change for 12 min · last: npm test",
      "stuck says since when and the last line");
check((await note({state: "idle", since: ago(2)})).startsWith("Quiet for 2 min"), "a quiet shell is quiet, not waiting");
check(await note({state: "failed", detail: "Agent exited · 137", phase: "Running", since: ago(4)}) ===
      "Agent exited · 137 · for 4 min · workspace open", "an exited agent says its code, and that its workspace is open");
check(await note({state: "failed", detail: "Agent exited · 137", phase: "Failed", since: ago(4)}) ===
      "Agent exited · 137 · for 4 min", "with its Pod gone, no workspace is claimed");
check(await note({state: "finished", agent: "claude", detail: "Wrote life.c and smoke-tested it.\nMore.", since: ago(1)}) ===
      "Turn complete · Wrote life.c and smoke-tested it. · for 1 min", "a finished turn says what came of it");
check(await note({state: "finished", agent: "codex", detail: "finished its turn", since: ago(0)}) === "Turn complete · just now",
      "with nothing said, just that the turn is done");
check(await note({state: "working", since: ago(2)}) === null, "a working row has no attention note");
check(await evaluate(`stateLabels.idle`) === "Idle", "Idle has its label");
check(await evaluate(`needsYou({state: "idle"})`) === false, "an idle shell stays out of the inbox");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

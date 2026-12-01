// The New mission dialog (docs/prd.md, Phase 2): pasted items preview the sessions
// they will make, and Create makes the mission and, through its controller, them.
//
//   node tests/new-mission.mjs
//
// A GUI on the fake API, in headless Chrome. Needs google-chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 1, 30), "the page is up");

const setField = (selector, value) => evaluate(`(() => {
  const field = document.querySelector(${JSON.stringify(selector)});
  field.value = ${JSON.stringify(value)};
  field.dispatchEvent(new Event("input", {bubbles: true}));
  return true;
})()`);
const preview = () => evaluate(`document.querySelector("#mission-preview").textContent`);

await evaluate(`document.querySelector("#new-mission").click(); true`);
check(await evaluate(`document.querySelector("#mission-dialog").open`), "New mission opens its dialog");

// Pasted bd list --json becomes items, one per issue.
await setField("#mission-items", JSON.stringify([{id: "mg-1", title: "Flaky raft test"}, {id: "mg-2", title: "WAL replay"}]));
check((await preview()).startsWith("Will make 2 sessions") && (await preview()).includes("mg-1 Flaky raft test"),
      "pasted bd list --json previews one session per issue");

// Twenty lines preview twenty sessions.
const lines = Array.from({length: 20}, (_, i) => `test_case_${i + 1}`).join("\n");
await setField("#mission-items", lines);
check((await preview()).startsWith("Will make 20 sessions"), "20 pasted lines preview 20 sessions");

// No brief: refused, nothing made.
await evaluate(`document.querySelector("#mission-create").click(); true`);
await sleep(500);
check((await evaluate(`document.querySelector("#mission-error").textContent`)).includes("brief"),
      "without a brief, the dialog says so");
check(await evaluate(`app.missions.size === 0`), "and makes nothing");

// With one: the mission, its 20 sessions, and the wall showing them.
await setField("textarea[name=brief]", "Make the named test pass reliably.");
await evaluate(`document.querySelector("#mission-create").click(); true`);
check(await until(async () => (await evaluate(`app.missions.size`)) === 1, 10), "Create makes a mission");
const name = await evaluate(`[...app.missions.keys()][0]`);
check(name.startsWith("make-the-named-test-pass"), `named for its brief (${name})`);
check(await until(async () => (await evaluate(`[...app.sessions.values()].filter((s) => s.mission === ${JSON.stringify(name)}).length`)) === 20, 20),
      "and its controller makes the 20 sessions");
check(await evaluate(`!document.querySelector("#mission-dialog").open && app.selection.kind === "mission" && app.selection.key === ${JSON.stringify(name)}`),
      "the dialog closes and the wall shows the new mission");
check(await until(async () => (await evaluate(`Number(document.querySelector('#navigator [data-nav="mission:${name}"] .nav-count')?.textContent)`)) === 20, 5),
      "the navigator counts its 20 sessions");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

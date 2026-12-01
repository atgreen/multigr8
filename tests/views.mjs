// Tags and saved views (docs/prd.md, Phase 2): tags set through the API reach the
// page, and a saved view shows exactly the sessions its query matches, with a count,
// after a reload too.
//
//   node tests/views.mjs
//
// A GUI on the fake API with 50 sessions, in headless Chrome. Needs google-chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 50, running: 50});
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
const tag = (name, tags) => fetch(`${it.base}/api/sessions/${name}`, {method: "PATCH",
  headers: {Origin: it.base, "Content-Type": "application/json"}, body: JSON.stringify({tags})});

const flaky = (await sessions()).slice(0, 3).map((s) => s.name);
for (const name of flaky) check((await tag(name, ["flaky", "raft"])).status === 200, `tag ${name}`);
check((await tag(flaky[0], ["two words"])).status === 400, "a tag that isn't a slug is refused");
check(await until(async () => (await sessions()).filter((s) => s.tags.includes("flaky")).length === 3, 10),
      "the tags reach the API's sessions");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 50, 30), "the page knows the 50 sessions");

await evaluate(`saveView("Flaky", "tag:flaky"); true`);
await sleep(300);
const count = (key) => evaluate(`Number(document.querySelector('#navigator [data-nav="saved:${key}"] .nav-count')?.textContent)`);
check(await count("Flaky") === 3, "a saved view tag:flaky counts 3");
const tiles = await evaluate(`[...document.querySelectorAll("#session-list li")].map((li) => li.dataset.name).sort()`);
check(JSON.stringify(tiles) === JSON.stringify([...flaky].sort()), "and the wall shows exactly those 3");
check((await evaluate(`document.querySelector('li[data-name="${flaky[0]}"] .session-meta').textContent`)).includes("#flaky"),
      "their tiles show the tag");

const all = await sessions();
const bashWorking = all.filter((s) => s.agent === "bash" && s.state === "working").length;
await evaluate(`saveView("Bash at work", "agent:bash state:working"); true`);
await sleep(300);
check(await count("Bash at work") === bashWorking, `agent:bash state:working counts ${bashWorking}`);

await cdp("Page.reload");
await until(async () => (await evaluate("app.sessions.size")) === 50, 30);
await sleep(300);
check(await count("Flaky") === 3 && await count("Bash at work") === bashWorking, "saved views outlast a reload");
check(await evaluate(`app.selection.kind === "saved" && app.selection.key === "Bash at work"`), "and so does the choice");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// New session leads with agent, repository and prompt; the rest waits under
// Advanced, which says the defaults that will apply (multigr8-5l4).
//
//   node tests/new-session.mjs
//
// A GUI on the fake API, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded && !!app.config")) === true, 30);

await evaluate(`$("#new-session").click(); true`);
check(await until(async () => evaluate(`$("#new-dialog").open`), 5), "the dialog opens");
const visible = await evaluate(`[...$("#new-form").querySelectorAll("input, select, textarea")]
  .filter((e) => e.checkVisibility()).map((e) => e.name)`);
check(JSON.stringify(visible) === JSON.stringify(["agent", "repo", "prompt"]), `only agent, repository and prompt show: ${visible}`);
check((await evaluate(`$("#new-dialog .dialog-lede").textContent`)).startsWith("One agent on one task"), "with a line saying what a session is");
const summary = () => evaluate(`$("#advanced-summary").textContent`);
check((await summary()) === "· the repository's project, on the default branch, standard size, default image, starts now",
      `Advanced says the defaults: ${await summary()}`);
// Beside Start: what will start, resolved (multigr8-dmy.10).
await evaluate(`(() => { const f = $("#new-form"); f.repo.value = "https://github.com/libffi/libffi"; f.repo.dispatchEvent(new Event("input", {bubbles: true})); })()`);
const preflight = await evaluate(`$("#new-preflight").textContent`);
check(/ on libffi\/libffi · .*on the default branch · starts now$/.test(preflight), `a preflight beside Start: ${preflight}`);
check(await evaluate(`$("#create-button").textContent`) === "Start session", "and the button says Start session");
await evaluate(`(() => { const f = $("#new-form"); f.repo.value = ""; f.repo.dispatchEvent(new Event("input", {bubbles: true})); })()`);
await evaluate(`(() => { const f = $("#new-form"); f.image.value = "fedora:44"; f.branch.value = "multigr8/x"; f.hosts.value = "pypi.org, registry.npmjs.org";
  f.dispatchEvent(new Event("input")); })()`);
check((await summary()).includes("image fedora:44") && (await summary()).includes("2 extra hosts") &&
      (await summary()).includes("new branch multigr8/x from the default branch"), "and follows what is set");
await evaluate(`$("#new-advanced").open = true; true`);
check(await evaluate(`$("#new-form").image.checkVisibility()`), "opening Advanced shows the rest");
await evaluate(`$("#new-dialog").close(); $("#new-session").click(); true`);
check(await evaluate(`!$("#new-advanced").open`), "it opens closed again next time");
check((await evaluate(`$("#new-mission").title`)).includes("item each"), "New mission says what it is too");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

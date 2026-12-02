// Review on a workspace without Git lists its files and says why, and a review
// that fails says so with a Retry, instead of reading forever (multigr8-4bv).
//
//   node tests/review-nogit.mjs
//
// A GUI on the fake API, whose exec stands in for the workspace, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
it.fake.onExec(({command}) => {
  const script = command.join(" ");
  if (script.includes("@@nogit")) return "@@nogit\n@@files\nMakefile\nlife.c\n";
  if (script.includes("rev-parse --git-dir")) return "nogit\n";
  return "";
});
const name = (await (await fetch(`${it.base}/api/sessions`)).json())[0].name;

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);

await evaluate(`showReview(${JSON.stringify(name)}); true`);
const body = () => evaluate(`document.querySelector("#drawer-body").textContent`);
check(await until(async () => (await body()).includes("isn't a Git repository"), 5), "it says the workspace has no Git");
check((await body()).includes("life.c") && (await body()).includes("Files (2)"), "and lists its files");
check(await evaluate(`!document.querySelector("#drawer-actions button")`), "with nothing to push");

const summary = await (await fetch(`${it.base}/api/sessions/${name}/summary`)).json();
check(summary.git === false || summary.git === null, `the summary says no Git, not an error: ${JSON.stringify(summary.git)}`);

// A review that fails, then works.
await evaluate(`window.realApi = api; api = async () => { throw new Error("the session didn't answer"); }; showReview(${JSON.stringify(name)}); true`);
check(await until(async () => (await body()).includes("Couldn't read the workspace: the session didn't answer"), 5),
      "a failed review says why in the panel");
await evaluate(`api = window.realApi; document.querySelector("#drawer-actions button").click(); true`);
check(await until(async () => (await body()).includes("isn't a Git repository"), 5), "Retry reads it again");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

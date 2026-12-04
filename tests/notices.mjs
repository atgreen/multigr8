// A session's notice in the tab is one short line (multigr8-dmy.21): what
// happened and to which session, the agent's words on hover only; clicking it
// opens the session, and a session already in front of you gets none.
//
//   node tests/notices.mjs
//
// A GUI on the fake API, in headless Chrome. Needs google-chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 3, running: 3, missions: 0});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.loaded")) === true, 30), "the page loads");
const [first, second] = await evaluate(`[...app.sessions.keys()].sort()`);

const body = "Identify and address areas where gr8 behaviour deviates from k8s. ".repeat(20);
const notice = (name) => evaluate(`sessionNotice(${JSON.stringify({name, state: "finished",
  title: `A very long session title about merkle tree certificates in pure-tls, ${name} finished`, body})}); true`);
const notices = () => evaluate(`[...document.querySelectorAll("#toasts .notice")].map((n) => ({
  text: n.textContent, title: n.title, height: n.getBoundingClientRect().height, width: n.getBoundingClientRect().width}))`);

await notice(first);
const [shown] = await notices();
check(shown && !shown.text.includes("deviates"), "the agent's words aren't on the notice");
check(shown?.title.includes("deviates from k8s"), "they're there on hover");
check(shown && shown.height < 40, `one line (${shown?.height}px high)`);
check(shown && shown.width <= 320, `and narrow (${shown?.width}px)`);

await evaluate(`document.querySelector("#toasts .notice").click(); true`);
check(await until(async () => (await evaluate(`app.panes.some((p) => p.name === ${JSON.stringify(first)})`)), 5),
      "clicking it opens the session");
check((await notices()).length === 0, "and it goes");

await notice(first);
check((await notices()).length === 0, "a session in front of you gets no notice");
await notice(second);
check((await notices()).length === 1, "another session does");
await sleep(6500);
check((await notices()).length === 0, "and it goes by itself");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// A mission selected shows its own summary (multigr8-35l): brief, strategy, progress
// by item, and blocked work first, above its sessions.
//
//   node tests/mission-summary.mjs
//
// A GUI on the fake API, in headless Chrome; the mission and its sessions are put
// into the page.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);

const since = new Date(Date.now() - 3 * 60000).toISOString();
await evaluate(`(() => {
  app.missions.set("flaky", {name: "flaky", brief: "Fix the flaky tests\\nOne test per session.", strategy: "parallel",
                             items: 5, agent: "claude", project: "atgreen/gr8s", maxRunning: 3, spend: {usd: 1.5}, usageCeiling: 80});
  const s = (name, title, state, extra = {}) => app.sessions.set(name, {name, title, state, mission: "flaky", agent: "claude", since: "${since}", ...extra});
  s("s-flaky-1", "raft-test", "finished");
  s("s-flaky-2", "lease-test", "working", {doing: "$ make test"});
  s("s-flaky-3", "watch-test", "needs-you", {detail: "Shall I skip it?"});
  s("s-flaky-4", "dns-test", "failed", {detail: "Agent exited · 137"});
  app.selection = {kind: "mission", key: "flaky"};
  rail.order = null; renderRail();
})()`);
const text = (sel) => evaluate(`document.querySelector(${JSON.stringify(sel)})?.textContent ?? null`);
check(await evaluate(`!$("#mission-summary").hidden`), "the summary shows for a selected mission");
check(await text(".mission-brief") === "Fix the flaky tests", "its brief's first line heads it");
check((await text(".mission-summary details pre"))?.includes("One test per session."), "with the whole brief a click away");
const meta = await text(".mission-meta");
check(meta.includes("One session per item") && meta.includes("at most 3 at once") && meta.includes("80%"),
      `the strategy, in words, and its limits: ${meta}`);
check(await text(".mission-counts") === "1 of 5 done · 1 waiting on you · 1 failed · 1 working · 1 not started",
      `progress by state: ${await text(".mission-counts")}`);
check(await text(".mission-blocked") === "2 blocked: first below", "blocked work is called out");
// Each session once (multigr8-dmy.2): the tiles are the list, blocked work first; the
// summary doesn't list them again.
check(await evaluate(`document.querySelectorAll("#mission-summary li").length`) === 0, "the summary lists no sessions itself");
const order = await evaluate(`railOrder().map((n) => app.sessions.get(n).title)`);
check(JSON.stringify(order.slice(0, 2).sort()) === JSON.stringify(["dns-test", "watch-test"]) && order.at(-1) === "raft-test",
      `the tiles put blocked work first and done last: ${order}`);

// A big mission: still one list, the tiles, blocked first.
await evaluate(`(() => { for (let i = 5; i <= 40; i++) app.sessions.set("s-flaky-" + i,
  {name: "s-flaky-" + i, title: "t" + i, state: "working", mission: "flaky", agent: "claude", since: "${since}"});
  rail.order = null; renderRail(); })()`);
const big = await evaluate(`railOrder().map((n) => app.sessions.get(n).title)`);
check(big.length === 40 && new Set(big).size === 40, `forty tiles, each once (${big.length})`);
check(JSON.stringify(big.slice(0, 2).sort()) === JSON.stringify(["dns-test", "watch-test"]), "blocked first among them");

await evaluate(`app.selection = {kind: "view", key: "all"}; renderRail(); true`);
check(await evaluate(`$("#mission-summary").hidden`), "and it goes when the mission isn't selected");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

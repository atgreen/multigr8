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
check(await text(".mission-counts") === "1 of 5 complete · 1 needs attention · 1 failed · 1 working · 1 not started",
      `progress by state: ${await text(".mission-counts")}`);
check(await text(".mission-blocked") === "2 blocked: first below", "blocked work is called out");
// The bar fills with done work only (multigr8-dmy.3): one of five done is a fifth.
const fill = () => evaluate(`document.querySelector("#mission-summary .mission-progress .fill")?.style.width ?? null`);
check(parseFloat(await fill()) === 20, `one of five done fills a fifth (${await fill()})`);
check(await evaluate(`document.querySelector("#mission-summary .mission-progress").getAttribute("aria-valuenow")`) === "1",
      "and says so to a screen reader");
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

// One session waiting on you, none done: an empty bar, not a full orange one.
await evaluate(`(() => { app.missions.set("solo", {name: "solo", brief: "One thing", strategy: "solo", items: 0, agent: "claude"});
  app.sessions.set("s-solo", {name: "s-solo", title: "One thing", state: "needs-you", mission: "solo", agent: "claude", since: "${since}"});
  select({kind: "mission", key: "solo"}); })()`);
await until(async () => (await text(".mission-counts"))?.startsWith("0 of 1 complete"), 5);
check(parseFloat(await fill()) === 0, `0 of 1 done fills nothing (${await fill()})`);
check((await text(".mission-counts")) === "0 of 1 complete · 1 needs attention", `the rest said beside it (${await text(".mission-counts")})`);
// Still planning its items: a planning bar, and no count of items it hasn't got.
await evaluate(`(() => { const m = app.missions.get("solo"); app.missions.set("solo", {...m, strategy: "pipeline", status: {phase: "Planning"}});
  missionView.key = null; renderRail(); })()`);
check(await evaluate(`!!document.querySelector("#mission-summary .mission-progress.planning") && !document.querySelector("#mission-summary .fill")`),
      "a planning mission shows it is planning");
check((await text(".mission-counts")).startsWith("Planning its items"), `and says so (${await text(".mission-counts")})`);

await evaluate(`app.selection = {kind: "view", key: "all"}; renderRail(); true`);
check(await evaluate(`$("#mission-summary").hidden`), "and it goes when the mission isn't selected");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

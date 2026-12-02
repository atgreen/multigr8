// The Overview (multigr8-dmy.5): what needs you first, then a table of every session
// (Task, Agent, Repository, Latest activity, Updated), filtered from a bar; saved
// views and pins stay in the sidebar; an empty Inbox says you're caught up.
//
//   node tests/overview.mjs
//
// A GUI on the fake API (100 sessions, 2 missions), in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100, missions: 2});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const hook = (name, state, body = "") => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST", body,
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const claude = (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.agent === "claude").map((s) => s.name);
const [asking, other] = claude;
await hook(asking, "needs-input", JSON.stringify({message: "Which branch should I use?"}));
await hook(other, "needs-input", JSON.stringify({message: "May I push?"}));

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Emulation.setDeviceMetricsOverride", {width: 1440, height: 900, deviceScaleFactor: 1, mobile: false});
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);
await evaluate(`select({kind: "view", key: "all"})`);
await sleep(500);

// Needs attention first.
const attention = await evaluate(`[...document.querySelectorAll("#needs-attention [data-attention]")].map((e) => e.dataset.attention)`);
check(attention.includes(asking) && attention.includes(other), `Needs attention lists what needs you (${attention.length})`);
check((await evaluate(`$("#needs-attention .section-title").textContent`)).startsWith("Needs attention · "), "headed with how many");
check(await evaluate(`[...document.querySelectorAll("#needs-attention li")].some((li) => li.textContent.includes("Which branch should I use?"))`),
      "each says why");
check(await evaluate(`$("#needs-attention").compareDocumentPosition($("#session-list")) & Node.DOCUMENT_POSITION_FOLLOWING`) > 0,
      "above the table");

// The table: its columns, and a row per session.
check(await evaluate(`$("#session-list").classList.contains("table") && !$("#table-head").hidden`), "the Overview is a table");
check(await evaluate(`[...$("#table-head").children].map((c) => c.textContent).join()`) === "Task,Agent,Repository,Latest activity,Updated",
      "with Task, Agent, Repository, Latest activity and Updated");
const row = await evaluate(`(() => { const li = document.querySelector('#session-list li[data-name="${asking}"]') || document.querySelector("#session-list li");
  return [...li.querySelectorAll(".cell")].map((c) => c.className.replace("cell ", "").split(" ")[0]); })()`);
check(JSON.stringify(row) === JSON.stringify(["task", "state", "repo", "activity", "updated", "actions"]), `each row has those cells (${row})`);
check(await evaluate(`[...document.querySelectorAll("#session-list li")].every((li) => li.getBoundingClientRect().height <= 52)`), "rows are compact");
check(await evaluate(`new Set([...document.querySelectorAll("#session-list li")].map((li) => li.style.left)).size === 1`), "one per line");
check(await evaluate(`$("#session-list").style.height`) === `${100 * 52}px`, `100 sessions, scrolled not drawn (${await evaluate(`$("#session-list").style.height`)})`);
check(await evaluate(`document.querySelectorAll("#session-list li").length < 60`), `only the rows in view are drawn (${await evaluate(`document.querySelectorAll("#session-list li").length`)})`);
// A row opens its session.
const first = await evaluate(`document.querySelector("#session-list li").dataset.name`);
await evaluate(`document.querySelector("#session-list li .cell.task").click(); true`);
check(await until(async () => await evaluate(`app.panes.some((p) => p.name === ${JSON.stringify(first)})`), 5), "clicking a row opens it");
await evaluate(`$("#show-overview").click(); true`);

// The filter bar replaces the sidebar's built-in views.
check(await evaluate(`[...document.querySelectorAll("#filter-bar [data-filter]")].map((b) => b.dataset.filter).join()`) === "all,running,stuck,queued,finished,failed,stopped",
      "the filter bar has All, Running, Stuck, Queued, Finished, Failed and Stopped");
check(await evaluate(`!document.querySelector('#navigator [data-nav="view:all"]')`), "the sidebar no longer lists them");
check(await evaluate(`Number(document.querySelector('#filter-bar [data-filter="all"] .filter-count').textContent)`) === 100, "each with its count");
await evaluate(`document.querySelector('#filter-bar [data-filter="stopped"]').click(); true`);
await sleep(300);
check(await evaluate(`app.selection.key === "stopped" && document.querySelector('#filter-bar [data-filter="stopped"]').getAttribute("aria-pressed") === "true"`),
      "a filter selects its sessions");
check(await evaluate(`$("#needs-attention").hidden`), "and Needs attention shows only on All");
await evaluate(`document.querySelector('#filter-bar [data-filter="all"]').click(); true`);

// Saved views and pins stay in the sidebar.
check(await evaluate(`!!document.querySelector('#navigator [data-add-view]') && !!document.querySelector('#navigator [data-nav="pinned:"]')`),
      "saved views and pins stay in the sidebar");

// A mission is a table of its work items too (multigr8-dmy.9).
await evaluate(`select({kind: "mission", key: [...app.missions.keys()][0]})`);
await sleep(300);
check(await evaluate(`$("#session-list").classList.contains("table") && !$("#table-head").hidden`), "a mission is a table too");

// An empty Inbox says you're caught up, and what would come.
await evaluate(`app.sessions.forEach((s, n) => { if (needsYou(s) || s.approvals?.length) app.sessions.set(n, {...s, state: "working", approvals: []}); }); select({kind: "inbox"})`);
await sleep(300);
const zero = await evaluate(`$("#inbox").textContent`);
check(zero.includes("You're caught up.") && zero.includes("appear here"), `an empty Inbox says you're caught up (${zero})`);

// A phone keeps cards.
await cdp("Emulation.setDeviceMetricsOverride", {width: 390, height: 844, deviceScaleFactor: 2, mobile: true});
await evaluate(`select({kind: "view", key: "all"})`);
await sleep(400);
check(await evaluate(`!$("#session-list").classList.contains("table") && document.documentElement.scrollWidth <= 390`), "a phone keeps cards, nothing sideways");

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

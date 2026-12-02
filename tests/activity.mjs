// A session's activity line is its last meaningful event, with its age, and a mission
// reads by its short title and lists each of its sessions once (multigr8-dmy.2).
//
//   node tests/activity.mjs
//
// A GUI on the fake API (100 sessions, some in missions), in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100, missions: 3});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const hook = (name, state, body = "") => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST", body,
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
const name = (await sessions()).find((s) => s.agent === "claude").name;

// An earlier screen, then Claude's, with its mode line, prompt box and tmux's status
// line last: the change is the work (the first screen seen is no news).
await hook(name, "screen", "● Reading the advisories.");
await new Promise((r) => setTimeout(r, 200));
await hook(name, "screen", ["● All 17 published advisories are fixed in this checkout.", "",
  "✻ Churned for 12s · done 11:58 AM", "────────────", "❯ ", "────────────",
  "  ⏵⏵ auto mode on (shift+tab to cycle)", "[main] 0:bash*     \"✳ Claude Code\" 11:58"].join("\n"));
await until(async () => !!(await sessions()).find((x) => x.name === name)?.lastLine, 10);
const s = (await sessions()).find((x) => x.name === name);
check(s?.lastLine === "● All 17 published advisories are fixed in this checkout.", `the line is what it did, not its furniture (${s?.lastLine})`);
check(!!s?.lastLineAt && Date.now() - Date.parse(s.lastLineAt) < 60000, `with when (${s?.lastLineAt})`);

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(failures ? 1 : 0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);

// The row's note: the line and its age.
const noteOf = (extra) => evaluate(`(() => { const c = railRowContent({...app.sessions.get(${JSON.stringify(name)}), ...${JSON.stringify(extra)}});
  return c.find((e) => e.classList?.contains("doing"))?.textContent ?? null; })()`);
const line = "● All 17 published advisories are fixed in this checkout.";
check(await noteOf({}) === line, `a working agent's line is live, with no age (${await noteOf({})})`);
check(await noteOf({agentState: "idle"}) === `${line} · just now`, `an idle one's says how old (${await noteOf({agentState: "idle"})})`);
check(await evaluate(`ago(new Date(Date.now() - 5 * 60000).toISOString())`) === "5 min ago", "five minutes reads as 5 min ago");
check(await evaluate(`ago(new Date(Date.now() - 3 * 3600000).toISOString())`) === "3 h ago", "hours as h");

// A mission: its brief's first line in the sidebar, its name on hover and copyable.
const mission = await evaluate(`[...app.missions.values()][0]`);
await evaluate(`app.missions.set(${JSON.stringify(mission.name)}, {...app.missions.get(${JSON.stringify(mission.name)}),
  brief: "Fix the flaky raft tests\\nOne per session."}); rail.order = null; renderRail();`);
const entry = await evaluate(`(() => { const e = document.querySelector('[data-nav="mission:${mission.name}"]');
  return e && [e.querySelector(".nav-label").textContent, e.title]; })()`);
check(entry?.[0] === "Fix the flaky raft tests", `the sidebar shows its short title (${entry?.[0]})`);
check(entry?.[1]?.includes(mission.name), "its name on hover");

await evaluate(`select({kind: "mission", key: ${JSON.stringify(mission.name)}})`);
await until(async () => await evaluate(`!$("#mission-summary").hidden`), 10);
check(await evaluate(`document.querySelector(".mission-name code")?.textContent`) === mission.name, "the summary shows its name to copy");
check(await evaluate(`!!document.querySelector(".mission-name .copy-name")`), "with a Copy button");
// Each session once: the tiles, not again in the summary.
check(await evaluate(`[...document.querySelectorAll("#mission-summary li")].filter((li) => !li.closest(".mission-unstarted")).length`) === 0,
      "the summary doesn't list them again (only items not started)");
const listed = await evaluate(`railOrder()`);
check(listed.length > 0 && new Set(listed).size === listed.length, `each tile once (${listed.length})`);
// A session in a mission names the mission by its title.
const inMission = (await sessions()).find((x) => x.mission === mission.name);
if (inMission) {
  const [meta, title] = await evaluate(`[railRowContent(app.sessions.get(${JSON.stringify(inMission.name)})).find((e) => e.classList?.contains("session-meta"))?.textContent,
    missionTitle(${JSON.stringify(mission.name)})]`);
  check(meta.includes(title) && title !== mission.name && !meta.includes(mission.name), `a row names its mission by title (${meta})`);
}

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);
